"""The forge curator and repairer: only verified rows, and the guards
against collapse (GitLab #946)."""

import json

import pytest

import student_training
from forge import curator as C
from forge import judge as J
from forge import ledger as L
from forge import repairer as R
from forge import state


class FakeIndex:
    def __init__(self, texts=()):
        self.texts = list(texts)

    def matches(self, text):
        return [(1.0, 'x', t) for t in self.texts if t == text]


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    monkeypatch.setenv('ARO_FORGE_DIR', str(tmp_path / 'forge'))
    monkeypatch.setattr(C, 'system_prompt', lambda: 'You are aro-coder.')
    state.start_round({'tasks': 1}, rid='r0001')
    return tmp_path


def _task(i, cls='semantic:x', job='fix'):
    return {'id': f't{i}', 'job': job, 'cls': cls, 'source': 'mutation',
            'origin': 'example:X', 'prompt': f'Fix program {i}.',
            'grade_by': 'execution_output', 'expected_output': str(i),
            'seed_files': {'main.aro': f'(A: B) {{ broken {i} }}\n'},
            'reference': {'main.aro': f'(A: B) {{ fixed {i} }}\n'}}


def _verdict(task, sample, passed, variant='final', reason='prints 3 not 4'):
    return {'task_id': task['id'], 'sample': sample, 'variant': variant,
            'job': task['job'], 'cls': task['cls'], 'passed': passed,
            'failure_class': None if passed else 'run:wrong_output',
            'reason': 'verified' if passed else reason,
            'weight': 0.8 if passed else 0.0, 'highest_rung': 'run' if passed else 'check',
            'origin': 'reply', 'files': {}}


def _sample(task, sample, reply, first=None):
    return {'task_id': task['id'], 'sample': sample, 'reply': reply,
            'first_answer': first or reply,
            'messages': [{'role': 'user', 'content': task['prompt']},
                         {'role': 'assistant', 'content': reply}],
            'workspace': {}, 'trajectory': []}


def _curate(tasks, verdicts, samples, repairs=(), **kw):
    return C.curate('r0001', tasks, verdicts, samples, list(repairs),
                    bench_index=kw.pop('bench', FakeIndex()),
                    corpus_idx=kw.pop('corpus', FakeIndex()),
                    anchors=kw.pop('anchors', []), log=lambda m: None, **kw)


def _read(name):
    return state.read_jsonl(state.round_dir('r0001') / 'data' / name)


def test_failures_become_reference_rows_and_pairs_in_the_student_schema():
    t = _task(1)
    fail = '```aro\n(A: B) { broken 1 }\n```'
    report = _curate([t], [_verdict(t, 0, False)], [_sample(t, 0, fail)])
    sft, pairs = _read('sft.jsonl'), _read('preference.jsonl')
    assert report['sft'] == 1 and report['preference'] == 1
    assert sft[0]['_forge']['origin'] == 'reference' and not sft[0]['_forge']['generated']
    assert sft[0]['messages'][0]['role'] == 'system'
    assert 'broken 1' in sft[0]['messages'][1]['content']     # the seed is inlined
    p = pairs[0]
    assert p['rejected'] == fail and 'fixed 1' in p['chosen']
    assert p['reason'] == 'prints 3 not 4' and p['reason_class'] == 'run:wrong_output'
    assert p['oracle'] == 'run' and p['kind'] == 'forge' and p['round'] == 'r0001'
    loaded = student_training.load_preference_pairs(
        state.round_dir('r0001') / 'data' / 'preference.jsonl', 'SYS')
    assert len(loaded) == 1 and loaded[0]['chosen'][0]['role'] == 'assistant'


def test_a_tools_reference_is_never_taught_as_a_printed_answer():
    t = dict(_task(10, job='tools'), grade_by='tool_trajectory', must_call=['aro_check'])
    report = _curate([t], [_verdict(t, 0, False)],
                     [_sample(t, 0, '```aro\n(A: B) { broken 10 }\n```')])
    assert report['sft'] == 0 and report['preference'] == 0


def test_a_question_reference_is_taught_at_the_rubric_rung():
    t = {'id': 'q2', 'job': 'question', 'cls': 'catalog:role', 'source': 'taxonomy',
         'prompt': 'Which role does Log have?', 'grade_by': 'doc_qa',
         'must_include': ['response'], 'reference': 'Log is a RESPONSE action.'}
    report = _curate([t], [_verdict(t, 0, False)], [_sample(t, 0, 'Log is an OWN thing.')])
    sft = _read('sft.jsonl')
    assert report['sft'] == 1 and sft[0]['weight'] == 0.6
    assert sft[0]['messages'][-1]['content'] == 'Log is a RESPONSE action.'


def test_passing_samples_become_best_of_k_rft():
    t = _task(2)
    long_ok = '```aro\n(A: B) { fixed 2 }\n```\nAnd a long explanation of why.'
    short_ok = '```aro\n(A: B) { fixed 2 }\n```'
    verdicts = [_verdict(t, 0, True), _verdict(t, 1, True)]
    report = _curate([t], verdicts, [_sample(t, 0, long_ok), _sample(t, 1, short_ok)],
                     opts={'generated_ceiling': 1.0})
    rft = _read('rft.jsonl')
    assert report['rft'] == 1 and rft[0]['messages'][-1]['content'] == short_ok
    assert rft[0]['_forge']['generated'] is True


def test_benchmark_near_duplicates_are_dropped_from_every_kind():
    t = _task(3)
    report = _curate([t], [_verdict(t, 0, False)],
                     [_sample(t, 0, '```aro\n(A: B) { broken 3 }\n```')],
                     bench=FakeIndex([C.T.single_turn_prompt(t)]))
    assert report['sft'] == 0 and report['preference'] == 0
    assert report['drops']['sft: near-duplicate of a benchmark prompt'] == 1
    assert report['drops']['preference: near-duplicate of a benchmark prompt'] == 1


def test_corpus_duplicates_drop_sft_but_not_on_policy_pairs():
    t = _task(4)
    report = _curate([t], [_verdict(t, 0, False)],
                     [_sample(t, 0, '```aro\n(A: B) { broken 4 }\n```')],
                     corpus=FakeIndex([C.T.single_turn_prompt(t)]))
    assert report['sft'] == 0 and report['preference'] == 1


def test_length_mismatched_pairs_are_dropped():
    t = _task(5)
    report = _curate([t], [_verdict(t, 0, False)],
                     [_sample(t, 0, 'I cannot help with that request, sorry, ' * 10)])
    assert report['preference'] == 0
    assert report['drops']['preference: length mismatch'] == 1


def test_class_cap_and_generated_ceiling():
    tasks = [_task(i) for i in range(10)]
    verdicts = [_verdict(t, 0, True) for t in tasks]
    samples = [_sample(t, 0, f'```aro\n(A: B) {{ fixed {i} }}\n```') for i, t in enumerate(tasks)]
    report = _curate(tasks, verdicts, samples, opts={'class_cap': 4, 'anchor_share': 0.0,
                                                    'generated_ceiling': 1.0})
    assert report['rft'] == 4 and report['drops']['rft: class cap'] == 6
    anchors = [{'messages': [{'role': 'user', 'content': f'a{i}'},
                             {'role': 'assistant', 'content': 'b'}],
                '_forge': {'origin': 'anchor:curated', 'generated': False}} for i in range(4)]
    state.start_round({'tasks': 1}, rid='r0001')
    report = _curate(tasks, verdicts, samples, anchors=anchors,
                     opts={'anchor_share': 0.3, 'generated_ceiling': 0.5})
    assert report['generated_share'] <= 0.5
    assert report['anchors'] == 4 and report['rft'] == 4
    assert report['drops']['generated-share ceiling'] == 6
    mixture = _read('train.jsonl') + _read('valid.jsonl')
    assert len(mixture) == report['mixture'] == 8


def test_an_unverified_row_stops_the_curator():
    t = _task(6)
    v = _verdict(t, 0, True)
    v['weight'] = 0.0
    with pytest.raises(AssertionError, match='unverified'):
        _curate([t], [v], [_sample(t, 0, 'x')])


def test_tool_call_history_is_rendered_as_served_tool_calls():
    t = _task(7, job='tools')
    sample = _sample(t, 0, 'done')
    sample['messages'] = [
        {'role': 'user', 'content': 'make main.aro'},
        {'role': 'assistant', 'tool_calls': json.dumps([{'id': 'call_0', 'type': 'function',
         'function': {'name': 'aro_check', 'arguments': '{"path": "."}'}}])},
        {'role': 'tool', 'content': 'ok', 'tool_call_id': 'call_0'},
        {'role': 'assistant', 'content': 'Checked: it passes.'}]
    row = C.trajectory_row('r0001', t, sample, _verdict(t, 0, True))
    calls = row['messages'][2]['tool_calls']
    assert calls[0]['function']['name'] == 'aro_check'
    assert row['messages'][3]['role'] == 'tool'


# ── repairer ────────────────────────────────────────────────────────────────

def test_self_repair_needs_a_rejected_first_answer_and_an_accepted_final():
    t = _task(8)
    s = _sample(t, 0, 'final fixed', first='first broken')
    verdicts = [_verdict(t, 0, True), _verdict(t, 0, False, variant='first_answer')]
    rows = R.self_repairs({t['id']: t}, verdicts, [s])
    assert len(rows) == 1 and rows[0]['kind'] == 'self'
    assert rows[0]['rejected'] == 'first broken' and rows[0]['chosen'] == 'final fixed'
    verdicts[0]['passed'] = False
    assert R.self_repairs({t['id']: t}, verdicts, [s]) == []


def test_teacher_answers_are_judged_before_they_count():
    t = {'id': 'q1', 'job': 'question', 'cls': 'meta:facts', 'source': 'taxonomy',
         'prompt': 'Which action keeps the app alive?', 'grade_by': 'doc_qa',
         'must_include': ['keepalive']}
    failed = J.judge(t, {'reply': 'Wait.'})
    seen = []

    def teacher(task, attempt, verdict):
        seen.append((attempt, verdict['failure_class']))
        return 'Use Keepalive.' if len(seen) == 1 else 'Use Wait.'

    rows, stats = R.teacher_repairs({'q1': t}, [failed], [{'task_id': 'q1', 'sample': 0,
                                                           'reply': 'Wait.'}], teacher)
    assert seen == [('Wait.', 'rubric:missing')]
    assert stats == {'tried': 1, 'kept': 1, 'rejected': {}}
    assert rows[0]['kind'] == 'teacher' and rows[0]['chosen'] == 'Use Keepalive.'
    rows, stats = R.teacher_repairs({'q1': t}, [failed], [{'task_id': 'q1', 'sample': 0,
                                                           'reply': 'Wait.'}], teacher)
    assert rows == [] and stats['rejected'] == {'rubric:missing': 1}


def test_classes_failing_three_rounds_go_to_the_human_queue():
    t = _task(9, cls='semantic:stuck')
    led = L.load()
    for rid in ('r0001', 'r0002', 'r0003'):
        L.update(led, rid, [_verdict(t, 0, False)])
    s = _sample(t, 0, 'nope')
    rows = R.human_queue('r0003', {t['id']: t}, [_verdict(t, 0, False)], [s], set(), led)
    assert len(rows) == 1 and rows[0]['status'] == 'open' and 'fixed 9' in rows[0]['reference']
    again = R.human_queue('r0003', {t['id']: t}, [_verdict(t, 0, False)], [s], set(), led)
    assert again == []                              # queued once
    led2 = L.load()
    L.update(led2, 'r0001', [_verdict(t, 0, False)])
    assert R.human_queue('r0001', {'t9b': dict(t, id='t9b')},
                         [dict(_verdict(t, 0, False), task_id='t9b')], [s], set(), led2) == []
