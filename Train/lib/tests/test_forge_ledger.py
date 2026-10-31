"""The forge's failure-class ledger and its stop rule (GitLab #946)."""

import pytest

from forge import ledger as L
from forge import state


@pytest.fixture(autouse=True)
def forge_dir(tmp_path, monkeypatch):
    monkeypatch.setenv('ARO_FORGE_DIR', str(tmp_path / 'forge'))
    return tmp_path / 'forge'


def _v(task, cls, job, passed, sample=0, fc=None, variant='final'):
    return {'task_id': task, 'cls': cls, 'job': job, 'passed': passed, 'sample': sample,
            'failure_class': None if passed else (fc or 'run:wrong_output'),
            'variant': variant}


def _round(n_pass, n, cls='semantic:x', job='fix'):
    return [_v(f't{i}', cls, job, i < n_pass) for i in range(n)]


def test_update_counts_final_answers_with_an_interval():
    led = L.update(L.load(), 'r0001', _round(3, 10) + [
        _v('t0', 'semantic:x', 'fix', True, variant='first_answer'),
        {'task_id': 'u', 'cls': 'semantic:x', 'job': 'fix', 'passed': None}])
    e = led['classes']['semantic:x']['rounds']['r0001']
    assert (e['n'], e['passed'], e['tasks']) == (10, 3, 10)
    assert e['low'] < 0.3 < e['high']
    assert e['failure_modes'] == {'run:wrong_output': 7}
    assert led['jobs']['fix']['rounds']['r0001']['n'] == 10
    assert led['overall']['r0001']['passed'] == 3


def test_update_is_idempotent_and_save_writes_the_table(forge_dir):
    led = L.load()
    L.update(led, 'r0001', _round(3, 10))
    L.update(led, 'r0001', _round(5, 10))
    assert led['rounds'] == ['r0001']
    assert led['classes']['semantic:x']['rounds']['r0001']['passed'] == 5
    path = L.save(led)
    assert path == state.ledger_path()
    table = path.with_suffix('.md').read_text()
    assert 'semantic:x' in table and '50%' in table


def test_rows_added_travel_with_the_class():
    led = L.update(L.load(), 'r0001', _round(1, 4))
    L.set_rows_added(led, 'r0001', {'semantic:x': {'sft': 2, 'preference': 3}})
    assert led['classes']['semantic:x']['rounds']['r0001']['rows_added'] == \
        {'sft': 2, 'preference': 3}


def test_weak_classes_and_streaks():
    led = L.load()
    L.update(led, 'r0001', _round(1, 10, 'a') + _round(10, 10, 'b'))
    L.update(led, 'r0002', _round(2, 10, 'a') + _round(10, 10, 'b'))
    L.update(led, 'r0003', _round(3, 10, 'a'))
    assert L.weak_classes(led, 'r0003') == ['a']
    assert L.failing_streak(led, 'a') == 3
    assert L.failing_streak(led, 'b') == 0        # not measured in r0003
    assert L.failing_streak(led, 'a', upto='r0002') == 2


def test_stop_when_no_class_is_below_target():
    led = L.update(L.load(), 'r0001', _round(10, 10, 'a'))
    assert L.should_stop(led)[0] is True


def test_stop_when_gated_rounds_stop_improving():
    led = L.update(L.load(), 'r0001', _round(1, 10, 'a'))
    decisions = [{'round': 'r0001', 'gated': True, 'improved_jobs': []},
                 {'round': 'r0002', 'gated': True, 'improved_jobs': []}]
    assert L.should_stop(led, decisions)[0] is True
    decisions[-1]['improved_jobs'] = ['served_fix_pass_rate']
    stop, why = L.should_stop(led, decisions)
    assert stop is False


def test_stop_on_convergence_needs_power():
    led = L.load()
    for i, rid in enumerate(('r0001', 'r0002', 'r0003')):
        L.update(led, rid, _round(40, 100, 'a'))
    stop, why = L.should_stop(led)
    assert stop is True and 'converged' in why
    small = L.load()
    for rid in ('r0001', 'r0002', 'r0003'):
        L.update(small, rid, _round(1, 5, 'a'))
    assert L.should_stop(small)[0] is False
