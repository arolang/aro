"""The forge's wiring: the ARO orchestrator, the start script, NB22, the
trainer and the gate (GitLab #946)."""

import json
import os
import re
import subprocess
import sys
from pathlib import Path

import pytest

import aro_oracle
import functional_eval
import paths
from forge import gate as G
from forge import state
from forge import trainer as TR

needs_aro = pytest.mark.skipif(aro_oracle.aro_bin() is None,
                               reason='no `aro` binary available')

APP = paths.SCRIPTS_DIR / 'forge'
TRAINING_SH = paths.TRAIN_ROOT / 'training.sh'


@pytest.fixture(autouse=True)
def forge_dir(tmp_path, monkeypatch):
    monkeypatch.setenv('ARO_FORGE_DIR', str(tmp_path / 'forge'))
    return tmp_path / 'forge'


def _app_source():
    return '\n'.join(p.read_text() for p in sorted(APP.glob('*.aro')))


# ── the ARO application ─────────────────────────────────────────────────────

def test_the_round_is_the_issue_event_chain():
    src = _app_source()
    handled = set(re.findall(r'\(\s*[\w -]+:\s*(\w+) Handler', src))
    for event in ('RoundRequested', 'RoundStarted', 'TaskBatchReady', 'SampleProduced',
                  'SampleJudged', 'RepairRequested', 'RepairsDone', 'RoundDataReady',
                  'CandidateTrained', 'CandidateGated', 'Promoted', 'Held', 'Refused',
                  'Skipped', 'RoundFinished'):
        assert event in handled, f'no handler for {event}'
        assert f'<{event}: event>' in src, f'{event} is never delivered'


def test_events_are_delivered_and_the_loop_is_bounded():
    src = _app_source()
    # Emit cascades are abandoned by the shutdown drain after ~20 s without
    # a finished handler; every forge step takes longer.
    assert 'Emit a <' not in src
    assert 'RoundRequested Handler<dedupe:number>' in src
    assert 'parallel for each <shard> in <shards> with <concurrency: 4>' in src
    assert 'Configure the <application: concurrency>' in src
    assert 'timeout: 0' in src and 'captureStderr: false' in src


def test_every_step_the_app_runs_is_a_cli_command():
    steps = set(re.findall(r'step: "(\w+)"', _app_source()))
    assert steps == {'start', 'probe', 'act', 'judge', 'repair', 'curate', 'train',
                     'gate', 'ledger'}
    for step in steps:
        r = subprocess.run([sys.executable, '-m', 'forge', step, '--help'],
                           capture_output=True, text=True,
                           env={**os.environ, 'PYTHONPATH': str(paths.LIB_DIR)})
        assert r.returncode == 0, r.stderr


@needs_aro
def test_the_application_checks_and_its_tests_pass():
    aro = aro_oracle.aro_bin()
    check = subprocess.run([aro, 'check', str(APP)], capture_output=True, text=True,
                           timeout=60)
    assert check.returncode == 0, check.stdout + check.stderr
    test = subprocess.run([aro, 'test', str(APP)], capture_output=True, text=True,
                          timeout=120)
    assert test.returncode == 0, test.stdout + test.stderr
    assert 'Passed: \x1b[32m4' in test.stdout or 'Passed: 4' in test.stdout


# ── the start script ────────────────────────────────────────────────────────

def test_training_sh_forge_runs_the_application_before_any_preflight():
    sh = TRAINING_SH.read_text()
    assert re.search(r'^\s+--forge\)\n\s+FORGE=1', sh, re.M)
    branch = sh.index('if [[ "${FORGE}" -eq 1 ]]')
    assert branch < sh.index('# ── mlx preflight')
    assert branch < sh.index('# ── Model prefetch')
    body = sh[branch:sh.index('# ── mlx preflight')]
    assert 'exec "${ARO_BIN}" run "${TOOLS_DIR}/forge" --rounds "${FORGE_ROUNDS}" --' in body
    assert 'export ARO_FORGE_PYTHON="${PYTHON}"' in body
    assert 'ARO_FORGE_ENGINE' in body and '-m forge round' in body
    assert '--forge [--rounds N] [--tasks N] [--train-student] [--approve]' in sh


def test_nb22_appends_the_forge_rows_to_the_student_set():
    nb = json.loads((paths.NOTEBOOKS_DIR / '22_distillation.ipynb').read_text())
    cell = next(c for c in nb['cells'] if c.get('id') == 'distill_05')
    src = ''.join(cell['source'])
    assert "_os.environ.get('ARO_TRAIN_FORGE_SFT')" in src
    assert 'original_train.extend(_forge_rows)' in src
    assert src.index("ARO_TRAIN_FORGE_SFT") > src.index("orig_path = DATA_ROOT")


# ── CLI ─────────────────────────────────────────────────────────────────────

def test_a_step_prints_one_json_line_even_when_libraries_print(forge_dir):
    env = {**os.environ, 'PYTHONPATH': f'{paths.LIB_DIR}{os.pathsep}{paths.SCRIPTS_DIR}',
           'ARO_FORGE_DIR': str(forge_dir)}
    # A step whose libraries print and whose child process prints: only the
    # summary may reach stdout, or the orchestrator cannot parse it.
    r = subprocess.run([sys.executable, '-c',
                        'import os\n'
                        'from forge import cli\n'
                        'def noisy():\n'
                        '    print("TRAIN_ON_BASE noise"); os.system("echo child noise")\n'
                        '    return cli.status()\n'
                        'cli.dispatch = lambda a: noisy()\n'
                        'raise SystemExit(cli.main(["status"]))\n'],
                       capture_output=True, text=True, env=env, timeout=60)
    assert r.returncode == 0, r.stderr
    lines = [l for l in r.stdout.splitlines() if l.strip()]
    assert len(lines) == 1, r.stdout
    assert json.loads(lines[0])['rounds'] == []
    assert 'child noise' in r.stderr and 'TRAIN_ON_BASE noise' in r.stderr


def test_round_ids_increment_and_are_validated():
    assert state.next_round_id() == 'r0001'
    state.start_round({'k': 1})
    assert state.next_round_id() == 'r0002'
    assert state.config_of('r0001') == {'k': 1}
    with pytest.raises(ValueError):
        state.round_dir('../etc')


# ── trainer ─────────────────────────────────────────────────────────────────

class Done:
    def __init__(self, code=0):
        self.returncode = code


def test_proxy_command_trains_on_the_round_mixture():
    state.start_round({}, rid='r0001')
    argv = TR.proxy_command('r0001', iters=20, limit=5, dry_run=True)
    assert argv[1].endswith('proxy_ablation.py')
    assert argv[argv.index('--data') + 1].endswith('r0001/data')
    assert argv[argv.index('--label') + 1] == 'forge-r0001'
    assert argv[argv.index('--iters') + 1] == '20' and '--dry-run' in argv


def test_student_training_hands_nb22_the_round_rows_and_pairs(tmp_path, monkeypatch):
    import config
    base = tmp_path / 'semantic_pairs.jsonl'
    base.write_text(json.dumps({'prompt': 'p', 'chosen': 'a', 'rejected': 'b'}) + '\n')
    monkeypatch.setattr(config, 'STUDENT_PREFERENCE_FILE', base)
    monkeypatch.delenv('ARO_TRAIN_STUDENT_PREFERENCES', raising=False)
    rid = state.start_round({}, rid='r0001')
    d = state.round_dir(rid) / 'data'
    state.write_jsonl(d / 'train.jsonl', [{'messages': []}])
    state.write_jsonl(d / 'sft.jsonl', [{'messages': [], '_forge': {}}])
    state.write_jsonl(d / 'rft.jsonl', [{'messages': [], '_forge': {}}])
    state.write_jsonl(d / 'preference.jsonl', [{'prompt': 'q', 'chosen': 'c',
                                               'rejected': 'r'}])
    runs = []

    def run(cmd, **kw):
        runs.append((cmd, kw))
        return Done()

    report = TR.train(rid, proxy=False, student=True, run=run, log=lambda m: None)
    cmd, kw = runs[0]
    assert cmd[-3:] == [str(paths.TRAIN_ROOT / 'training.sh'), '--exact', '22']
    sft = state.read_jsonl(kw['env']['ARO_TRAIN_FORGE_SFT'])
    assert len(sft) == 2 and all('_forge' not in r for r in sft)
    prefs = state.read_jsonl(kw['env']['ARO_TRAIN_STUDENT_PREFERENCES'])
    assert [p['prompt'] for p in prefs] == ['p', 'q']     # the pipeline's, then the round's
    assert report['candidate'].endswith('distill/student/fused')


# ── gate ────────────────────────────────────────────────────────────────────

TASKS = [{'id': f'g{i}', 'job': 'question', 'prompt': f'q{i}', 'grade_by': 'doc_qa',
          'must_include': ['yes']} for i in range(30)]


class FakeEvaluator:
    wants_task = True
    served = True
    mode = 'json'

    def __init__(self, passing):
        self.passing = passing

    def __call__(self, task):
        ok = int(task['id'][1:]) < self.passing
        return {'reply': 'yes' if ok else 'no', 'trajectory': [], 'workspace': {},
                'telemetry': {'seconds': 1.0}}


def _baseline(passing):
    results = [{'id': f'served:{t["id"]}', 'cat': 'functional', 'job': 'question',
                'served_pass': int(t['id'][1:]) < passing, 'elapsed_s': 1.0} for t in TASKS]
    state.baseline_path().parent.mkdir(parents=True, exist_ok=True)
    state.baseline_path().write_text(json.dumps({'version': 'r0000', 'candidate': 'x',
                                                 'sweep': {'total': len(results),
                                                           'results': results}}))


def test_no_candidate_is_skipped_and_recorded():
    rid = state.start_round({}, rid='r0001')
    d = G.gate(rid, log=lambda m: None)
    assert d['outcome'] == 'skipped' and d['gated'] is False
    assert state.read_jsonl(state.decisions_path())[0]['outcome'] == 'skipped'


def test_gate_refuses_holds_and_promotes(monkeypatch, tmp_path):
    monkeypatch.setattr(functional_eval, 'load_tasks', lambda suite='core', **kw: TASKS)
    runs = []

    def run(cmd, **kw):
        runs.append(cmd)
        return Done()

    _baseline(25)
    rid = state.start_round({}, rid='r0001')
    d = G.gate(rid, candidate=str(tmp_path), evaluator=FakeEvaluator(5), run=run,
               log=lambda m: None)
    assert d['outcome'] == 'refused' and 'regressed' in d['reason']
    rid = state.start_round({}, rid='r0002')
    d = G.gate(rid, candidate=str(tmp_path), evaluator=FakeEvaluator(25), run=run,
               log=lambda m: None)
    assert d['outcome'] == 'held' and runs == []
    rid = state.start_round({}, rid='r0003')
    d = G.gate(rid, candidate=str(tmp_path), evaluator=FakeEvaluator(30), approve=True,
               run=run, log=lambda m: None)
    assert d['outcome'] == 'promoted'
    assert runs[-1][-2:] == ['--exact', '27']
    assert json.loads(state.baseline_path().read_text())['version'] == 'r0003'


def test_a_model_path_score_cannot_promote(tmp_path):
    rid = state.start_round({}, rid='r0001')
    ev = FakeEvaluator(30)
    ev.served = False
    d = G.gate(rid, candidate=str(tmp_path), evaluator=ev, approve=True,
               log=lambda m: None)
    assert d['outcome'] == 'refused' and 'served path' in d['reason']
