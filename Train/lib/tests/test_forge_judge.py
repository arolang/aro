"""The forge judge: a verdict per rung, from the toolchain alone (GitLab #946)."""

import pytest

import aro_oracle
import functional_eval as fe
from forge import judge as J

needs_aro = pytest.mark.skipif(aro_oracle.aro_bin() is None,
                               reason='no `aro` binary available')

GOOD = '''(Application-Start: Probe) {
    Compute the <result> from 6 * 7.
    Log <result> to the <console>.
    Return an <OK: status> for the <startup>.
}
'''
WRONG = GOOD.replace('6 * 7', '6 * 8')
REBIND = '''(Application-Start: Probe) {
    Create the <x> with 1.
    Create the <x> with 2.
    Log <x> to the <console>.
    Return an <OK: status> for the <startup>.
}
'''

WRITE = {'id': 't:write', 'job': 'write', 'cls': 'domain:arithmetic', 'source': 'taxonomy',
         'prompt': 'compute 6*7', 'grade_by': 'execution_output', 'expected_output': '42'}
QUESTION = {'id': 't:q', 'job': 'question', 'cls': 'meta:facts', 'source': 'taxonomy',
            'prompt': 'Which action keeps the app running?', 'grade_by': 'doc_qa',
            'must_include': ['keepalive'], 'must_not_include': ['sleep']}


# ── classification ───────────────────────────────────────────────────────────

def test_check_diagnostics_name_the_mistake():
    assert J.classify_check("error: Unknown Compute qualifier 'frob'") == 'check:unknown_qualifier'
    assert J.classify_check("error: 'Frob' is not a verb of any action") == 'check:unknown_verb'
    assert J.classify_check("error: Cannot rebind variable 'x' - variables are immutable") \
        == 'check:immutable_rebind'
    assert J.classify_check("error: Expected '.', but got identifier(Return)") \
        == 'check:missing_period'
    assert J.classify_check('something new') == 'check:other'


def test_run_failures_are_classified():
    assert J.classify_run("Runtime error: Entry point not found: 'Application-Start'") \
        == 'run:no_entry_point'
    assert J.classify_run('Cannot extract the z from the xs: 5') == 'run:extract_failed'


# ── what was answered ───────────────────────────────────────────────────────

def test_workspace_wins_over_reply_and_keeps_seed_files():
    task = dict(WRITE, seed_files={'openapi.yaml': 'openapi: 3.0.3\n'})
    files, origin = J.program_of(task, {'reply': '```aro\nX\n```',
                                        'workspace': {'main.aro': GOOD, 'notes.md': 'x'}})
    assert origin == 'workspace'
    assert files == {'openapi.yaml': 'openapi: 3.0.3\n', 'main.aro': GOOD}


def test_reply_code_becomes_main_aro():
    files, origin = J.program_of(WRITE, {'reply': f'Here:\n```aro\n{GOOD}```'})
    assert origin == 'reply' and files['main.aro'].strip() == GOOD.strip()


def test_untouched_fix_task_is_graded_as_the_seed_and_fails():
    task = dict(WRITE, job='fix', seed_files={'main.aro': WRONG})
    v = J.judge(task, {'reply': 'I looked at it.', 'workspace': {}}, run_lint=False)
    assert v['passed'] is False and v['failure_class'] == 'no_change'


def test_no_answer_and_actor_error_are_distinct():
    assert J.judge(WRITE, {'reply': 'no idea'})['failure_class'] == 'no_answer'
    assert J.judge(WRITE, {'reply': '', 'error': 'exit 1'})['failure_class'] == 'actor_error'


# ── rubric and trajectory (no binary needed) ─────────────────────────────────

def test_rubric_rungs():
    ok = J.judge(QUESTION, {'reply': 'Use Keepalive.'})
    assert ok['passed'] is True and ok['highest_rung'] == 'rubric'
    assert ok['rungs']['check']['status'] == J.SKIP
    missing = J.judge(QUESTION, {'reply': 'Use Wait.'})
    assert missing['failure_class'] == 'rubric:missing'
    wrong = J.judge(QUESTION, {'reply': 'Keepalive, or sleep forever.'})
    assert wrong['failure_class'] == 'rubric:forbidden'


def test_invented_tool_fails_any_job():
    v = J.judge(QUESTION, {'reply': 'Keepalive.', 'trajectory': [
        {'tool': 'log_elements', 'ok': False}]}, tools={'aro_check', 'read_file'})
    assert v['passed'] is False and v['failure_class'] == 'trajectory:invented_tool'


def test_ungrounded_claim_fails():
    v = J.judge(QUESTION, {'reply': 'Keepalive.', 'trajectory': [],
                           'tally': {'retries': {'ungrounded-claim': 1}}},
                tools={'aro_check'})
    assert v['failure_class'] == 'trajectory:ungrounded_claim'


def test_tools_job_checks_verify_after_edit_and_read_before_edit():
    tools = {'aro_check', 'read_file', 'write_file', 'edit_file'}
    task = {'id': 't', 'job': 'tools', 'must_call': ['aro_check']}
    late = J._trajectory(task, {'trajectory': [
        {'tool': 'write_file', 'arguments': {'path': 'main.aro'}, 'ok': True},
        {'tool': 'aro_check', 'arguments': {'path': '.'}, 'ok': True},
        {'tool': 'edit_file', 'arguments': {'path': 'main.aro'}, 'ok': True}]}, tools)
    assert late['class'] == 'trajectory:edit_after_check'
    blind = J._trajectory(task, {'trajectory': [
        {'tool': 'edit_file', 'arguments': {'path': 'main.aro'}, 'ok': True},
        {'tool': 'aro_check', 'arguments': {'path': '.'}, 'ok': True}]}, tools)
    assert blind['class'] == 'trajectory:edit_before_read'
    good = J._trajectory(task, {'trajectory': [
        {'tool': 'read_file', 'arguments': {'path': './main.aro'}, 'ok': True},
        {'tool': 'edit_file', 'arguments': {'path': 'main.aro'}, 'ok': True},
        {'tool': 'aro_check', 'arguments': {'path': '.'}, 'ok': True}]}, tools)
    assert good['status'] == J.PASS


def test_tool_task_without_trajectory_is_unreachable_not_a_pass():
    task = dict(WRITE, job='tools', grade_by='tool_trajectory', must_call=['aro_check'],
                expected_output=None)
    v = J.judge(task, {'reply': 'done'}, run_lint=False)
    assert v['passed'] is not True


def test_first_answer_is_judged_separately_only_when_it_differs():
    assert J.first_answer_sample({'reply': 'a', 'first_answer': 'a'}) is None
    first = J.first_answer_sample({'task_id': 't', 'sample': 1, 'reply': 'b',
                                   'first_answer': 'a', 'workspace': {'main.aro': 'x'}})
    assert first['variant'] == 'first_answer' and first['workspace'] == {}
    assert first['trajectory'] is None


# ── the ladder against the real toolchain ───────────────────────────────────

@needs_aro
def test_correct_program_reaches_the_run_rung():
    v = J.judge(WRITE, {'reply': f'```aro\n{GOOD}```'})
    assert v['passed'] is True
    assert v['highest_rung'] == 'run' and v['weight'] == J.RUNG_WEIGHT['run']
    assert all(v['rungs'][r]['status'] == J.PASS for r in ('answer', 'lint', 'catalog',
                                                            'check', 'run'))


@needs_aro
def test_wrong_output_and_check_failure_classes():
    assert J.judge(WRITE, {'reply': f'```aro\n{WRONG}```'})['failure_class'] == 'run:wrong_output'
    v = J.judge(WRITE, {'reply': f'```aro\n{REBIND}```'})
    assert v['failure_class'] == 'check:immutable_rebind'
    assert v['rungs']['run']['status'] == J.SKIP


@needs_aro
@pytest.mark.parametrize('code', [GOOD, WRONG, REBIND])
def test_verdict_agrees_with_the_benchmark_grade(code):
    """The judge must not pass what functional_eval fails, or the reverse."""
    mine = J.judge(WRITE, {'reply': f'```aro\n{code}```'}, run_lint=False)
    theirs = fe.grade(WRITE, code)
    assert bool(mine['passed']) == bool(theirs['passed'])


@needs_aro
def test_run_ok_grade_needs_only_completion():
    task = dict(WRITE, grade_by='run_ok', expected_output=None)
    assert J.judge(task, {'reply': f'```aro\n{WRONG}```'})['passed'] is True
