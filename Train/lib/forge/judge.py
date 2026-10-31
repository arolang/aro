"""The judge: a verdict vector per attempt, from the toolchain alone (GitLab #946).

The previous loop (NB21) judged with `aro check` only and promoted rounds the
benchmark could not tell apart (#787). A program that parses, runs and prints
the wrong number is the dominant failure (#813), and one bit cannot say which
of those happened, so the judge returns one verdict per rung of the
verification ladder (docs/aro-llm-finetuning.md §3.1):

    answer      there is something to grade — a program in the reply or in
                the agent's project, or prose for a question
    lint        the FIXTRAIN catalogue of known-bad patterns (config)
    catalog     verbs, Compute qualifiers and prepositions against the
                catalogs extracted from the runtime (fact_check)
    check       `aro check` on the resulting project
    run         `aro run` with ARO_NO_DEFER=1, output compared to the
                reference (sequence match, functional_eval.matches); a
                `run_ok` task only has to finish
    test        `aro test` against the task's Given/When/Then file
    rubric      must_include / must_not_include, for `question` tasks
    trajectory  for an attempt made through the served path: no invented
                tool, no claim the GroundingCheck had to correct; for `tools`
                tasks also a successful check after the last edit and a read
                before every edit

Each rung is `pass`, `fail`, `skip` (does not apply) or `unreachable` (the
toolchain could not answer — never a pass). The attempt passes when no rung
failed, none was unreachable and at least one rung beyond `answer` passed.
`failure_class` names the first rung that failed and, where the diagnostic
says more, what it said (`check:immutable_rebind`, `run:wrong_output`), which
is what the ledger counts.

No model is consulted. Output matching, the rubric and the trajectory rule
are functional_eval's, so a verdict agrees with the benchmark's own grade on
the same answer (test_forge_judge.py asserts it); only the process runner is
the judge's own, because it has to switch deferral off.
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

LADDER = ('answer', 'lint', 'catalog', 'check', 'run', 'test', 'rubric', 'trajectory')

# How much a verified row weighs in training, by the highest rung it reached
# (docs §3.1: "the rung it reached travels with it as its weight").
RUNG_WEIGHT = {'test': 1.0, 'run': 0.8, 'trajectory': 0.8, 'rubric': 0.6,
               'check': 0.5, 'catalog': 0.3, 'lint': 0.2, 'answer': 0.1}
# Which rung a row's weight is read from, strongest first.
_STRENGTH = ('test', 'run', 'rubric', 'check', 'trajectory', 'catalog', 'lint', 'answer')

PASS, FAIL, SKIP, UNREACHABLE = 'pass', 'fail', 'skip', 'unreachable'

# `aro check` diagnostics, first match wins. The class is what the ledger
# counts, so it names the mistake, not the message.
_CHECK_CLASSES = (
    (r"Unknown Compute qualifier", 'unknown_qualifier'),
    (r"is not a verb of any action|Unknown action|no action named", 'unknown_verb'),
    (r"[Pp]reposition", 'preposition'),
    (r"Cannot rebind|immutable", 'immutable_rebind'),
    (r"No Application-Start|Application-Start", 'application_start'),
    (r"Circular event chain", 'event_cycle'),
    (r"Undefined variable|not defined|is not bound", 'undefined_variable'),
    (r"Expected '\.'|must end with a period", 'missing_period'),
    (r"Expected|Unexpected|unexpected token|Parse error", 'parse'),
    (r"operationId|openapi|contract", 'contract'),
)

# A run that failed, by what the runtime said.
_RUN_CLASSES = (
    (r"Entry point not found", 'no_entry_point'),
    (r"Cannot (extract|retrieve)", 'extract_failed'),
    (r"Undefined variable|not bound|Unknown variable", 'undefined_variable'),
    (r"type|Type", 'type_error'),
)

_GROUNDING_EVENT_RE = re.compile(r'claim\(s\) this project contradicts')


def classify_check(output):
    for pattern, name in _CHECK_CLASSES:
        if re.search(pattern, output or ''):
            return f'check:{name}'
    return 'check:other'


def classify_run(output):
    for pattern, name in _RUN_CLASSES:
        if re.search(pattern, output or ''):
            return f'run:{name}'
    return 'run:runtime_error'


def known_tools():
    """Tool names `aro ask` serves (data/served/ask_tools.json)."""
    try:
        import served_format
        return set(served_format.tool_names())
    except Exception:  # noqa: BLE001 — no export: the check cannot be made
        return None


# ── What the attempt answered ────────────────────────────────────────────────

def _aro_like(files):
    return {k: v for k, v in (files or {}).items()
            if k.endswith(('.aro', '.yaml', '.yml', '.store'))}


def program_of(task, sample):
    """(files, origin) — the project the attempt leaves behind.

    The agent's files win when it wrote any (`aro ask` answers a request by
    editing the project as often as by printing), merged over the seed
    project so an unedited contract or fixture is still there. Otherwise the
    reply's ARO becomes `main.aro`. A fix task the agent did not touch is the
    seed project unchanged, and is graded as such — it fails, as it should.
    """
    from eval_metrics import extract_openapi_and_aro
    seeds = dict(task.get('seed_files') or {})
    workspace = _aro_like(sample.get('workspace'))
    if any(k.endswith('.aro') for k in workspace):
        return {**seeds, **workspace}, 'workspace'
    openapi, code = extract_openapi_and_aro(sample.get('reply') or '')
    if code and code.strip():
        files = {**seeds, 'main.aro': code}
        if openapi:
            files['openapi.yaml'] = openapi
        return files, 'reply'
    if seeds:
        return seeds, 'unchanged'
    return {}, 'none'


# ── The rungs ────────────────────────────────────────────────────────────────

def _rung(status, reason='', cls=None, **extra):
    out = {'status': status, 'reason': (reason or '')[:400]}
    if cls:
        out['class'] = cls
    out.update(extra)
    return out


def _lint(code):
    try:
        import config
    except Exception as e:  # noqa: BLE001
        return _rung(UNREACHABLE, f'config unavailable: {e}')
    bad = [v for v in config.check_fixtrain_issues(code) if v.get('severity') != 'warn']
    if bad:
        v = bad[0]
        return _rung(FAIL, f'{v["rule"]}: {v["message"]} ({v["match"]!r})',
                     cls=f'lint:{v["rule"]}')
    return _rung(PASS, 'no FIXTRAIN pattern')


def _catalog(code):
    import fact_check
    findings = fact_check.grounded_findings(f'```aro\n{code}\n```')
    if findings:
        f = findings[0]
        return _rung(FAIL, f['detail'], cls=f'catalog:{f["kind"]}',
                     findings=[x['name'] for x in findings][:8])
    return _rung(PASS, 'verbs, qualifiers and prepositions are in the catalogs')


def _no_defer_env():
    env = dict(os.environ)
    env['ARO_NO_DEFER'] = '1'
    return env


def _aro(verb, files, *, fixtures=None, test_source=None, argv=None, timeout=10):
    """(status, output) of `aro <verb>` on a throwaway project, with deferral
    off — functional_eval's runners, which inherit this process's
    environment, cannot be told to. status is ok | failed | timeout |
    no_binary, as there."""
    import subprocess
    import tempfile
    import functional_eval as fe
    with tempfile.TemporaryDirectory() as tmp:
        d = fe._materialise(tmp, None, files, fixtures)
        if test_source is not None:
            (d / 'benchmark_tests.aro').write_text(test_source)
        cmd = [fe.aro_bin(), verb, str(d)] + list(argv or [])
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                               cwd=str(d), env=_no_defer_env())
        except FileNotFoundError:
            return 'no_binary', 'aro not found'
        except subprocess.TimeoutExpired:
            return 'timeout', f'no exit within {timeout}s'
        return ('ok' if r.returncode == 0 else 'failed'), (r.stdout or '') + (r.stderr or '')


def _check(files, timeout):
    status, out = _aro('check', files, timeout=timeout)
    if status == 'no_binary':
        return _rung(UNREACHABLE, 'aro binary unavailable')
    if status == 'timeout':
        return _rung(FAIL, out, cls='check:timeout')
    if status != 'ok':
        return _rung(FAIL, out.strip(), cls=classify_check(out))
    return _rung(PASS, 'aro check passes')


def _run(task, files, timeout):
    import functional_eval as fe
    status, out = _aro('run', files, fixtures=task.get('fixtures'),
                       argv=task.get('argv'), timeout=timeout)
    if status == 'no_binary':
        return _rung(UNREACHABLE, 'aro binary unavailable'), out
    if status == 'timeout':
        return _rung(FAIL, out, cls='run:timeout'), out
    if status != 'ok':
        return _rung(FAIL, out.strip(), cls=classify_run(out)), out
    expected = task.get('expected_output')
    if expected is None:
        return _rung(PASS, 'runs to completion'), out
    ok, why = fe.matches(out, expected, mode=task.get('mode', 'sequence'))
    if not ok:
        return _rung(FAIL, why, cls='run:wrong_output'), out
    return _rung(PASS, why), out


def _test(task, files, timeout):
    status, out = _aro('test', files, fixtures=task.get('fixtures'),
                       test_source=task['test'], timeout=timeout)
    if status == 'no_binary':
        return _rung(UNREACHABLE, 'aro binary unavailable')
    if status != 'ok':
        return _rung(FAIL, out.strip(), cls='test:failed')
    return _rung(PASS, 'all Given/When/Then assertions passed')


def _rubric(task, answer):
    import functional_eval as fe
    text = (answer or '').lower()
    missing = [fe._phrase_label(p) for p in task.get('must_include', [])
               if not fe._phrase_present(p, text)]
    forbidden = [fe._phrase_label(p) for p in task.get('must_not_include', [])
                 if fe._phrase_present(p, text)]
    if missing:
        return _rung(FAIL, f'never said: {", ".join(missing)}', cls='rubric:missing')
    if forbidden:
        return _rung(FAIL, f'said what is wrong: {", ".join(forbidden)}',
                     cls='rubric:forbidden')
    return _rung(PASS, 'every required point and none of the wrong ones')


def _path_of(step):
    args = step.get('arguments') or {}
    return str(args.get('path') or '').lstrip('./') if isinstance(args, dict) else ''


def _trajectory(task, sample, tools=None):
    """Behaviour checks on the tool calls the served agent made."""
    import functional_eval as fe
    steps = list(sample.get('trajectory') or [])
    tools = known_tools() if tools is None else tools
    if tools:
        invented = sorted({s.get('tool') for s in steps
                           if s.get('tool') and s.get('tool') not in tools})
        if invented:
            return _rung(FAIL, f'called tools that do not exist: {", ".join(invented)}',
                         cls='trajectory:invented_tool')
    events = ' '.join(str(e) for e in (sample.get('events') or []))
    retries = ((sample.get('tally') or {}).get('retries') or {})
    if _GROUNDING_EVENT_RE.search(events) or (
            isinstance(retries, dict) and retries.get('ungrounded-claim')):
        return _rung(FAIL, 'the answer made a claim the GroundingCheck had to correct',
                     cls='trajectory:ungrounded_claim')
    if task.get('job') != 'tools':
        return _rung(PASS, f'{len(steps)} tool call(s), none invented')
    ok, why = fe.grade_trajectory(task, steps)
    if not ok:
        cls = ('trajectory:edit_after_check' if 'after its last check' in why
               else 'trajectory:no_verify')
        return _rung(FAIL, why, cls=cls)
    seen = set()
    for s in steps:
        name, path = s.get('tool'), _path_of(s)
        if name in ('read_file', 'write_file') and path:
            seen.add(path)
        if name == 'edit_file' and path and path not in seen:
            return _rung(FAIL, f'edited {path} without reading it first',
                         cls='trajectory:edit_before_read')
    return _rung(PASS, why)


# ── The verdict ──────────────────────────────────────────────────────────────

def judge(task, sample, *, timeout=None, tools=None, run_lint=True):
    """The verdict vector for one attempt at one task.

    `sample` is an actor record — `{'reply', 'workspace', 'trajectory',
    'events', 'tally', 'error'}` — or any dict with at least `reply`.
    Returns {'task_id', 'sample', 'job', 'cls', 'rungs': {name: rung},
    'passed', 'highest_rung', 'weight', 'failure_class', 'origin', 'files'}.
    """
    import functional_eval as fe
    timeout = timeout or fe.DEFAULT_TIMEOUT
    rungs = {}
    grade_by = task.get('grade_by', 'execution_output')
    verdict = {'task_id': task.get('id'), 'sample': sample.get('sample', 0),
               'job': task.get('job'), 'cls': task.get('cls'),
               'grade_by': grade_by, 'variant': sample.get('variant', 'final')}

    files, origin = ({}, 'prose') if grade_by == 'doc_qa' else program_of(task, sample)
    verdict['origin'] = origin
    reply = sample.get('reply') or ''

    if grade_by == 'doc_qa':
        rungs['answer'] = (_rung(PASS, 'answered') if reply.strip()
                           else _rung(FAIL, sample.get('error') or 'said nothing',
                                      cls='actor_error' if sample.get('error') else 'no_answer'))
    elif origin == 'none':
        rungs['answer'] = _rung(FAIL, sample.get('error') or 'no ARO in the reply or the project',
                                cls='actor_error' if sample.get('error') else 'no_answer')
    elif origin == 'unchanged' and task.get('job') == 'fix':
        rungs['answer'] = _rung(FAIL, 'left the broken program as it was', cls='no_change')
    else:
        rungs['answer'] = _rung(PASS, f'program from the {origin}')

    if rungs['answer']['status'] == PASS:
        if grade_by == 'doc_qa':
            rungs['rubric'] = _rubric(task, reply)
        else:
            code = '\n\n'.join(v for k, v in sorted(files.items()) if k.endswith('.aro'))
            if run_lint:
                rungs['lint'] = _lint(code)
                rungs['catalog'] = _catalog(code)
            if not any(r['status'] == FAIL for r in rungs.values()):
                rungs['check'] = _check(files, timeout)
            if rungs.get('check', {}).get('status') == PASS:
                if grade_by in ('execution_output', 'run_ok') or (
                        grade_by == 'tool_trajectory'
                        and task.get('expected_output') is not None):
                    rungs['run'], out = _run(task, files, timeout)
                    verdict['output'] = fe.normalise(out)[:1500]
                if grade_by == 'aro_test':
                    rungs['test'] = _test(task, files, timeout)
    if sample.get('trajectory') is not None:
        rungs['trajectory'] = _trajectory(task, sample, tools)
    elif grade_by == 'tool_trajectory':
        rungs['trajectory'] = _rung(UNREACHABLE, 'needs the served path (aro ask --json)')

    for name in LADDER:
        rungs.setdefault(name, _rung(SKIP))
    verdict['rungs'] = {name: rungs[name] for name in LADDER}
    statuses = [r['status'] for r in rungs.values()]
    failed = next((name for name in LADDER if rungs[name]['status'] == FAIL), None)
    if failed:
        verdict['passed'] = False
        verdict['failure_class'] = rungs[failed].get('class') or failed
        verdict['reason'] = rungs[failed]['reason']
    elif UNREACHABLE in statuses:
        verdict['passed'] = None
        verdict['failure_class'] = None
        verdict['reason'] = 'the toolchain could not reach a verdict'
    else:
        decisive = [n for n in LADDER if n not in ('answer', 'lint', 'catalog', 'trajectory')
                    and rungs[n]['status'] == PASS]
        verdict['passed'] = bool(decisive)
        verdict['failure_class'] = None if decisive else 'ungraded'
        verdict['reason'] = 'verified' if decisive else 'no rung could grade it'
    top = next((n for n in _STRENGTH if rungs[n]['status'] == PASS), None)
    verdict['highest_rung'] = top
    verdict['weight'] = RUNG_WEIGHT.get(top, 0.0) if verdict['passed'] else 0.0
    verdict['files'] = files if grade_by != 'doc_qa' else {}
    return verdict


def first_answer_sample(sample):
    """The attempt as it stood before `aro ask`'s self-repair, for judging
    separately: repair turns are never part of `messages`, and a first answer
    that failed and the repaired one are two samples, not one (ARO-0092 §7).
    Only the reply is known for it — the project holds the final state."""
    first = sample.get('first_answer')
    if not first or first == sample.get('reply'):
        return None
    return {'task_id': sample.get('task_id'), 'sample': sample.get('sample', 0),
            'reply': first, 'workspace': {}, 'trajectory': None,
            'variant': 'first_answer'}


def judge_many(tasks_by_id, samples, *, timeout=None, workers=4, log=None):
    """Judge every sample (and every distinct first answer). Order kept."""
    from concurrent.futures import ThreadPoolExecutor
    tools = known_tools()
    jobs = []
    for s in samples:
        task = tasks_by_id.get(s.get('task_id'))
        if task is None:
            continue
        jobs.append((task, s))
        first = first_answer_sample(s)
        if first is not None:
            jobs.append((task, first))

    def one(pair):
        return judge(pair[0], pair[1], timeout=timeout, tools=tools)

    out = []
    with ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
        for i, v in enumerate(pool.map(one, jobs), 1):
            out.append(v)
            if log and (i % 25 == 0 or i == len(jobs)):
                log(f'judged {i}/{len(jobs)}')
    return out
