"""Python/Go → ARO translation pairs, verified by execution equivalence
(GitLab #929). A fake teacher, the real interpreters as judges."""

import importlib.util
import json
import shutil
from pathlib import Path

import pytest

import aro_oracle
import paths

TRAIN = Path(__file__).resolve().parents[2]
needs_binary = pytest.mark.skipif(aro_oracle.aro_bin() is None,
                                  reason='no `aro` binary available')
needs_go = pytest.mark.skipif(shutil.which('go') is None, reason='no go toolchain')

spec = importlib.util.spec_from_file_location(
    'translation_pairs', TRAIN / 'scripts' / '39_translation_pairs.py')
tp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tp)

ARO = ('(Application-Start: Count) {\n'
       '    for each <n> in 1->3 {\n'
       '        Log <n> to the <console>.\n'
       '    }\n'
       '    Return an <OK: status> for the <startup>.\n}')
SRC = {'code': ARO, 'output': '1\n2\n3', 'source': 'test:count'}


def fake(reply_for):
    calls = []

    def chat(messages):
        calls.append(messages)
        return reply_for(len(calls), messages)
    chat.calls = calls
    return chat


def test_observable_drops_the_runtimes_own_lines():
    assert tp.observable('1\n2\n[OK] startup\n') == '1\n2'
    assert tp.observable('[Application-Start] hi\n[OK] startup') == 'hi'


def test_code_is_extracted_from_the_last_fence():
    reply = 'thinking\n```python\nprint(0)\n```\nbetter:\n```python\nprint(1)\n```'
    assert tp.extract_code(reply, 'python') == 'print(1)'
    assert tp.extract_code('```golang\npackage main\n```', 'go') == 'package main'
    assert tp.extract_code('no code', 'python') is None


def test_a_matching_python_program_becomes_the_prompt_and_aro_the_answer():
    chat = fake(lambda n, m: '```python\nfor i in range(1, 4):\n    print(i)\n```')
    rows, stats = tp.translate([SRC], chat, langs=('python',))
    assert stats['kept'] == 1, stats
    row = rows[0]
    assert row['task_type'] == 'translation'
    assert row['instruction'].startswith('Translate this Python program to ARO:')
    assert 'range(1, 4)' in row['instruction']
    assert row['output'] == f'```aro\n{ARO}\n```', 'the ARO side is the ground truth'
    assert row['execution_verified'] is True


def test_a_different_output_is_fed_back_once_then_dropped():
    # range(1, 3) — the exclusive-range mistake — prints one line too few.
    chat = fake(lambda n, m: '```python\nfor i in range(1, 3):\n    print(i)\n```')
    rows, stats = tp.translate([SRC], chat, langs=('python',), attempts=2)
    assert rows == []
    assert stats['different_output'] == 2
    assert 'must print exactly' in chat.calls[1][-1]['content']


def test_a_retry_that_fixes_it_is_kept():
    def reply(n, _m):
        body = 'range(1, 3)' if n == 1 else 'range(1, 4)'
        return f'```python\nfor i in {body}:\n    print(i)\n```'
    rows, stats = tp.translate([SRC], fake(reply), langs=('python',))
    assert len(rows) == 1 and 'range(1, 4)' in rows[0]['instruction']


def test_a_crashing_program_is_dropped():
    chat = fake(lambda n, m: '```python\nraise SystemExit(3)\n```')
    rows, stats = tp.translate([SRC], chat, langs=('python',), attempts=1)
    assert rows == [] and stats['did_not_run'] == 1


@needs_go
def test_go_is_run_too():
    go = ('package main\n\nimport "fmt"\n\nfunc main() {\n'
          '\tfor i := 1; i <= 3; i++ {\n\t\tfmt.Println(i)\n\t}\n}\n')
    rows, stats = tp.translate([SRC], fake(lambda n, m: f'```go\n{go}```'),
                               langs=('go',))
    assert stats['kept'] == 1, stats
    assert rows[0]['source'].startswith('translation:go:')


@needs_binary
def test_sources_are_programs_that_run_deterministically(tmp_path):
    corpus = tmp_path / 'c.jsonl'
    corpus.write_text(json.dumps({'instruction': 'count to three',
                                  'output': f'```aro\n{ARO}\n```'}) + '\n')
    prefs = tp._load_preference_stage()
    sources, report = tp.aro_sources(corpus, tmp_path / 'none.jsonl',
                                     max_corpus=0)
    ours = [s for s in sources if s['source'].startswith('curated:')]
    assert ours and ours[0]['output'] == '1\n2\n3'


def test_the_stage_is_declared_and_scheduled():
    import stage_graph
    assert 'pairs:NB39_translation?' in stage_graph.STAGES['39_translation_pairs'].outputs
    meta = json.loads((TRAIN / 'notebooks' / '00_META_PIPELINE.ipynb').read_text())
    src = next(''.join(c['source']) for c in meta['cells'] if c.get('id') == 'meta-setup')
    assert "'39_translation_pairs'" in src


def test_the_benchmark_has_a_translation_stratum():
    tasks = json.loads((paths.EVAL_DIR / 'functional' / 'tasks.json').read_text())['tasks']
    strata = [t for t in tasks if t.get('stratum') == 'translation']
    assert len(strata) >= 3
    assert all(t['grade_by'] == 'execution_output' for t in strata)


def test_each_translation_task_s_source_prints_its_expected_output():
    """The stratum is graded the way the pairs are made: the program the
    prompt shows must itself print what the ARO answer has to print."""
    import functional_eval
    tasks = json.loads((paths.EVAL_DIR / 'functional' / 'tasks.json').read_text())['tasks']
    for task in (t for t in tasks if t.get('stratum') == 'translation'):
        lang = 'go' if '```go' in task['prompt'] else 'python'
        if lang == 'go' and shutil.which('go') is None:
            continue
        code = tp.extract_code(task['prompt'], lang)
        rc, out = tp.run_source(code, lang)
        assert rc == 0, (task['id'], out)
        assert functional_eval.normalise(out) == functional_eval.normalise(
            task['expected_output']), task['id']
