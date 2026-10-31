"""The forge prober: sources, selection, and the benchmark it never reads
(GitLab #946)."""

import json
import re
from pathlib import Path

import pytest

import aro_oracle
import paths
from forge import prober
from forge import tasks as T
from forge import taxonomy

needs_aro = pytest.mark.skipif(aro_oracle.aro_bin() is None,
                               reason='no `aro` binary available')

FORGE = Path(prober.__file__).resolve().parent


def _t(i, cls, **kw):
    return T.make('taxonomy', 'question', cls, f'question number {i} about {cls}?', 'doc_qa',
                  must_include=[f'answer{i}'], **kw)


# ── the benchmark is never an input ─────────────────────────────────────────

def test_prober_modules_name_no_benchmark_input():
    """The prober and the generators it uses must not open the benchmark.
    The curator reads it to exclude rows and the gate to grade; nothing that
    makes tasks may."""
    for name in ('prober.py', 'taxonomy.py', 'tasks.py'):
        src = (FORGE / name).read_text()
        code = re.sub(r'"""[\s\S]*?"""', '', src)
        for forbidden in ('BENCHMARK_DIR', 'EVAL_DIR', 'held_out_benchmark',
                          'load_tasks(', 'generated.benchmark', 'data/eval'):
            assert forbidden not in code, f'{name} references {forbidden}'


def test_guard_refuses_the_benchmark_and_the_functional_suite():
    with pytest.raises(ValueError, match='GitLab #785'):
        prober._guard([paths.BENCHMARK_DIR / 'prompts.benchmark.json'])
    with pytest.raises(ValueError):
        prober._guard([paths.EVAL_DIR / 'functional' / 'tasks.json'])
    assert prober._guard([paths.CURATED_FILE]) == [paths.CURATED_FILE]


def test_feedback_from_a_benchmark_directory_is_refused(tmp_path):
    with pytest.raises(ValueError):
        prober.feedback_tasks(paths.BENCHMARK_DIR)


# ── tasks ───────────────────────────────────────────────────────────────────

def test_task_ids_are_stable_and_content_addressed():
    a = T.make('mutation', 'fix', 'semantic:x', 'fix it', 'aro_check',
               seed_files={'main.aro': 'A'})
    b = T.make('mutation', 'fix', 'semantic:x', 'fix it', 'aro_check',
               seed_files={'main.aro': 'A'})
    c = T.make('mutation', 'fix', 'semantic:x', 'fix it', 'aro_check',
               seed_files={'main.aro': 'B'})
    assert a['id'] == b['id'] != c['id']
    assert a['id'].startswith('mutation:')


def test_validate_refuses_ungradeable_tasks():
    with pytest.raises(ValueError, match='expected_output'):
        T.make('taxonomy', 'write', 'x', 'p', 'execution_output')
    with pytest.raises(ValueError, match='rubric'):
        T.make('taxonomy', 'question', 'x', 'p', 'doc_qa')
    with pytest.raises(ValueError, match='in the question'):
        T.make('taxonomy', 'question', 'x', 'Which action stages files?', 'doc_qa',
               must_include=['stage'])


def test_single_turn_prompt_inlines_the_seed_project():
    task = {'prompt': 'Fix it.', 'seed_files': {'main.aro': '(A: B) {}\n'}}
    text = T.single_turn_prompt(task)
    assert text.startswith('Fix it.') and '```aro\n(A: B) {}\n```' in text


def test_taxonomy_tasks_are_valid_unique_and_cover_the_cookbook():
    tasks = taxonomy.generate(0)
    ids = [t['id'] for t in tasks]
    assert len(ids) == len(set(ids))
    for t in tasks:
        T.validate(t)
    cats = {t.get('category') for t in tasks}
    assert {'knowledge', 'data', 'domain', 'git', 'meta', 'tools'} <= cats
    assert {t['job'] for t in tasks} == {'write', 'question', 'tools'}
    assert taxonomy.generate(0) == tasks          # deterministic


# ── selection ───────────────────────────────────────────────────────────────

def test_selection_weights_weak_classes_and_never_redraws_a_solved_task():
    pool = [_t(i, 'weak') for i in range(40)] + [_t(100 + i, 'strong') for i in range(40)]
    rates = {'weak': 0.2, 'strong': 0.95}
    chosen, weights = prober.select(pool, 40, seed=1, ledger_rates=rates, target=0.9)
    assert weights == {'weak': prober.WEAK_WEIGHT, 'strong': prober.STRONG_WEIGHT}
    by = {c: sum(1 for t in chosen if t['cls'] == c) for c in ('weak', 'strong')}
    assert by['weak'] > 2 * by['strong']
    solved = {pool[0]['id']: True}
    chosen, _ = prober.select(pool, 80, seed=1, seen=solved)
    assert pool[0]['id'] not in {t['id'] for t in chosen}
    assert len(chosen) == 79


def test_fresh_tasks_come_before_reprobed_failures():
    pool = [_t(i, 'c') for i in range(6)]
    seen = {t['id']: False for t in pool[:3]}            # probed, failed
    chosen, _ = prober.select(pool, 6, seed=3, seen=seen)
    assert {t['id'] for t in chosen[:3]} == {t['id'] for t in pool[3:]}
    assert {t['id'] for t in chosen[3:]} == set(seen)


def test_selection_is_deterministic():
    pool = [_t(i, f'c{i % 3}') for i in range(30)]
    assert prober.select(pool, 10, seed=7)[0] == prober.select(pool, 10, seed=7)[0]


# ── sources against the toolchain ───────────────────────────────────────────

PROGRAM = {'prompt': 'sum', 'source': 'test:sum', 'files': {'main.aro': '''(Application-Start: Sum) {
    Create the <a> with 3.
    Create the <b> with 4.
    Compute the <total> from <a> + <b>.
    Log <total> to the <console>.
    Log "done" to the <console> when <total> > 5.
    Return an <OK: status> for the <startup>.
}
'''}}


@needs_aro
def test_semantic_fix_tasks_carry_the_original_as_reference():
    tasks = prober.semantic_fix_tasks(PROGRAM)
    assert tasks, 'a program with + and a guard has check-passing semantic mutants'
    for t in tasks:
        assert t['job'] == 'fix' and t['cls'].startswith('semantic:')
        assert t['seed_files']['main.aro'] != PROGRAM['files']['main.aro']
        assert t['reference'] == PROGRAM['files']
        assert '7' in t['expected_output']
        kept, why = prober.verify_reference(t)
        assert kept is not None, why


@needs_aro
def test_reference_that_fails_drops_the_task():
    bad = T.make('taxonomy', 'write', 'domain:x', 'print 42', 'execution_output',
                 reference={'main.aro': PROGRAM['files']['main.aro']}, expected_output='42')
    kept, why = prober.verify_reference(bad)
    assert kept is None and 'fails the judge' in why


@needs_aro
def test_template_reference_fills_its_expected_output():
    task = next(t for t in taxonomy.generate(0) if t['cls'] == 'domain:arithmetic')
    kept, why = prober.verify_reference(task)
    assert kept is not None, why
    assert kept['expected_output'].strip().isdigit()


@needs_aro
def test_feedback_seeds_are_revalidated_and_user_paths_refused(tmp_path):
    good = {'prompt': 'log hi', 'diagnostic_class': 'missing_period',
            'rejected': '```aro\n(Application-Start: A) {\n    Log "hi" to the <console>\n'
                        '    Return an <OK: status> for the <startup>.\n}\n```',
            'chosen': '```aro\n(Application-Start: A) {\n    Log "hi" to the <console>.\n'
                      '    Return an <OK: status> for the <startup>.\n}\n```'}
    leaked = dict(good, prompt='open /Users/alice/app/main.aro')
    stale = dict(good, rejected=good['chosen'])
    (tmp_path / 'seeds.jsonl').write_text('\n'.join(json.dumps(r) for r in
                                                    (good, leaked, stale)) + '\n')
    tasks, dropped = prober.feedback_tasks(tmp_path)
    assert len(tasks) == 1
    assert tasks[0]['cls'] == 'feedback:missing_period'
    assert tasks[0]['grade_by'] == 'execution_output' and 'hi' in tasks[0]['expected_output']
    assert dropped == {'names a user path': 1, 'claim no longer true': 1}
