"""Preference pairs for the check-passing semantic mistakes (GitLab #927).

lib/semantic_mutations.py proposes the mistakes; scripts/35_preference_pairs.py
keeps a pair only when the mutant still passes `aro check` (with no new
warning) and `aro run` disagrees with the original. The benchmark carries one
`semantic:<class>` stratum per mistake so the effect is measurable.
"""

import importlib.util
import json
from pathlib import Path

import pytest

import aro_oracle
import example_apps
import functional_eval
import paths
import semantic_mutations as sm

TRAIN = Path(__file__).resolve().parents[2]
needs_binary = pytest.mark.skipif(aro_oracle.aro_bin() is None,
                                  reason='no `aro` binary available')


def _load(name, rel):
    spec = importlib.util.spec_from_file_location(name, TRAIN / 'scripts' / rel)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


prefs = _load('preference_pairs_sem', '35_preference_pairs.py')


def app(*body):
    return ('(Application-Start: T) {\n' + '\n'.join('    ' + b for b in body)
            + '\n    Return an <OK: status> for the <startup>.\n}\n')


def classes_of(code):
    return {c for c, _m, _d in sm.mutants(code)}


# ── the mutators ─────────────────────────────────────────────────────────────

def test_each_mistake_is_proposed_where_it_applies():
    cases = {
        'concat_operator': app('Compute the <s> from <a> ++ " " ++ <b>.'),
        'operand_swap': app('Compute the <d> from <a> - <b>.'),
        'wrong_operator': app('Compute the <d> from <a> * <b>.'),
        'comparison_boundary': app('Log "x" to the <console> when <a> >= 18.'),
        'dropped_guard': app('Log "x" to the <console> when <a> > 1.'),
        'wrong_qualifier': app('Compute the <u: uppercase> from <t>.'),
        'list_index': app('Extract the <v> from the <xs: 0>.'),
        'range_end': app('for each <n> in 1->4 {', '    Log <n> to the <console>.', '}'),
        'null_vs_empty': app('Log "none" to the <console> when <users> is empty.'),
        'emit_vs_deliver': app('Emit a <Ping: event> with { n: 1 }.'),
    }
    assert set(cases) == set(sm.CLASSES)
    for cls, code in cases.items():
        assert cls in classes_of(code), cls


def test_mutants_change_exactly_the_mistake():
    code = app('Compute the <d> from <a> - <b>.')
    got = {c: m for c, m, _d in sm.mutants(code)}
    assert 'Compute the <d> from <b> - <a>.' in got['operand_swap']
    assert 'Compute the <d> from <a> + <b>.' in got['wrong_operator']
    assert got['operand_swap'].count('\n') == code.count('\n')


def test_strings_comments_and_names_are_never_touched():
    code = app('(* a - b, x >= 1, 1->3, is empty *)',
               'Log "a - b when c >= 1" to the <console>.',
               'Create the <first-name> with "Ada".')
    assert sm.mutants(code) == []
    banner = '(* Ranges:\n   1->10 includes both ends\n*)\n' + app('Log "x" to the <console>.')
    assert 'range_end' not in classes_of(banner)


def test_hyphenated_names_are_not_subtractions():
    code = app('Compute the <net-total> from <gross-total>.')
    assert 'wrong_operator' not in classes_of(code)
    assert 'operand_swap' not in classes_of(code)


def test_range_end_reads_numeric_separators():
    code = app('for each <n> in 1->10_000 {', '    Log <n> to the <console>.', '}')
    mutant = next(m for c, m, _d in sm.mutants(code) if c == 'range_end')
    assert '1->9999' in mutant


def test_observed_difference():
    assert sm.observed_difference('a\nb', 0, 'a\nb') is None
    assert sm.observed_difference('a', None, 'timeout') is None
    kind, why = sm.observed_difference('15', 0, '-15')
    assert kind == 'output_differs' and "'-15'" in why and "'15'" in why
    kind, why = sm.observed_difference('x', 1, 'header\nError: Type mismatch: + adds numbers')
    assert kind == 'runtime_error' and 'Type mismatch' in why


# ── example applications as ground truth ─────────────────────────────────────

def test_expected_txt_header_and_hint_parse():
    header, body = example_apps.parse_expected(
        '# Generated: x\n# Type: console\n# Command: aro run ./Examples/A\n---\nhello\n')
    assert header == {'generated': 'x', 'type': 'console',
                      'command': 'aro run ./Examples/A'}
    assert body.strip() == 'hello'
    hint = example_apps.parse_hint('# comment\nmode: both\noccurrence-check: true\n')
    assert hint == {'mode': 'both', 'occurrence-check': 'true'}


def test_runnable_refuses_what_cannot_finish_alone(tmp_path):
    d = tmp_path / 'Srv'
    d.mkdir()
    (d / 'main.aro').write_text(app('Keepalive the <application> for the <events>.'))
    (d / 'expected.txt').write_text('# Type: console\n---\nx\n')
    ok, why = example_apps.runnable(example_apps.load(d))
    assert not ok and 'waits' in why
    (d / 'expected.txt').write_text('# Type: http\n---\nx\n')
    assert example_apps.runnable(example_apps.load(d)) == (False, 'type http')


# ── graded by execution ──────────────────────────────────────────────────────

@needs_binary
def test_a_pair_is_kept_only_when_check_passes_and_run_disagrees():
    program = prefs._program(
        'Log ten minus three.',
        {'main.aro': app('Create the <a> with 10.', 'Create the <b> with 3.',
                         'Compute the <d> from <a> - <b>.',
                         'Log <d> to the <console>.')},
        'test:minus')
    pairs, stats = prefs.grade_program(program)
    assert stats['programs'] == 1
    assert pairs, stats
    for pair in pairs:
        assert pair['oracle'] == 'run' and pair['kind'] == 'semantic'
        assert pair['reason_class'].startswith('semantic:')
        assert pair['chosen'] != pair['rejected']
        assert pair['chosen_output'] != pair['rejected_output'] or \
            pair['observed'] == 'runtime_error'
        ok, _out = example_apps.check_files({'main.aro': aro_oracle.aro_blocks(
            pair['rejected'])[0]})
        assert ok is True, 'the rejected side must pass aro check'
    assert {'semantic:operand_swap', 'semantic:wrong_operator'} <= \
        {p['reason_class'] for p in pairs}


@needs_binary
def test_a_mutant_that_behaves_the_same_is_dropped():
    # 0 * 5 and 0 / 5 agree: no observable mistake, no pair.
    program = prefs._program('Log zero.', {'main.aro': app(
        'Compute the <d> from 0 * 5.', 'Log <d> to the <console>.')}, 't')
    pairs, stats = prefs.grade_program(program)
    assert stats['same_behaviour'] >= 1
    assert all(p['reason_class'] != 'semantic:wrong_operator' for p in pairs)


# ── the benchmark strata ─────────────────────────────────────────────────────

def _tasks():
    return json.loads((paths.EVAL_DIR / 'functional' / 'tasks.json').read_text())['tasks']


def test_every_semantic_stratum_names_a_mutation_class():
    strata = {t['stratum'] for t in _tasks() if t.get('stratum', '').startswith('semantic:')}
    assert len(strata) >= 8
    assert {s.split(':', 1)[1] for s in strata} <= set(sm.CLASSES)


# Mutation classes whose failure depends on scheduling, and how many runs a
# mutant gets before "it never failed" counts as a real finding.
RACY_STRATA = {'emit_vs_deliver': 5}


@needs_binary
def test_each_stratum_task_fails_when_its_mistake_is_made():
    """A stratum only measures the mistake if making it fails the task."""
    for task in _tasks():
        stratum = task.get('stratum', '')
        if not stratum.startswith('semantic:'):
            continue
        cls = stratum.split(':', 1)[1]
        assert functional_eval.grade(task, task['reference'])['passed'] is True, task['id']
        mutants = [m for c, m, _d in sm.mutants(task['reference']) if c == cls]
        assert mutants, f'{task["id"]}: {cls} does not apply to its reference'
        # A mistake whose effect is an ordering race (emit_vs_deliver: `Emit`
        # does not wait for its handler, so whether `done` precedes `handled`
        # is up to the scheduler) is caught when ANY of a few runs fails. One
        # run let a fast runner print the right order by luck, which reported
        # a correct stratum as broken (MR !697, train:oracle).
        attempts = RACY_STRATA.get(cls, 1)
        assert any(functional_eval.grade(task, m)['passed'] is False
                   for m in mutants for _ in range(attempts)), \
            f'{task["id"]}: making the {cls} mistake still passes ({attempts} run(s) each)'


# ── wiring ───────────────────────────────────────────────────────────────────

def test_35_is_a_pipeline_stage_writing_the_documented_files():
    import stage_graph
    io = stage_graph.STAGES['35_preference_pairs']
    assert 'work:preference/semantic_pairs.jsonl' in io.outputs
    assert paths.SEMANTIC_PAIRS_FILE == paths.WORK_DIR / 'preference' / 'semantic_pairs.jsonl'
    meta = json.loads((TRAIN / 'notebooks' / '00_META_PIPELINE.ipynb').read_text())
    src = next(''.join(c['source']) for c in meta['cells'] if c.get('id') == 'meta-setup')
    assert "'35_preference_pairs'" in src
    assert src.index("'16_eval_derived_merge'") < src.index("'35_preference_pairs'") \
        < src.index("'17_dataset_assembly'")
