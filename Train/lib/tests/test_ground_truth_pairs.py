"""NL → application, ARO-0015 test and plugin-authoring pairs (GitLab #797),
and the script stages the meta pipeline now runs.

36's ground-truth sources need no model: the Examples are the answer key, the
toolchain is the judge. The teacher-written tests are tested with a fake
model and the real binary.
"""

import importlib.util
import json
from pathlib import Path

import pytest

import aro_oracle
import example_apps

TRAIN = Path(__file__).resolve().parents[2]
needs_binary = pytest.mark.skipif(aro_oracle.aro_bin() is None,
                                  reason='no `aro` binary available')


def _load(name, rel):
    spec = importlib.util.spec_from_file_location(name, TRAIN / 'scripts' / rel)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


fa = _load('full_app_gt', '36_full_application_pairs.py')

APP = ('(Application-Start: Shop) {\n'
       '    Create the <stock> with 10.\n'
       '    Create the <sold> with 3.\n'
       '    Compute the <left> from <stock> - <sold>.\n'
       '    Log <left> to the <console>.\n'
       '    Return an <OK: status> for the <startup>.\n}\n\n'
       '(remaining-stock: Shop) {\n'
       '    Compute the <left> from <stock> - <sold>.\n'
       '    Return an <OK: status> with <left>.\n}\n')
TESTS = ('(stock-test: Shop Test) {\n'
         '    Given the <stock> with 10.\n'
         '    Given the <sold> with 3.\n'
         '    When the <left> from the <remaining-stock>.\n'
         '    Then the <left> with 7.\n}\n')


def make_example(root, name='Shop', files=None, expected='7\n[OK] startup\n', plan='# Build a shop\n\nLog what is left.\n'):
    d = root / name
    d.mkdir(parents=True)
    for rel, text in (files or {'main.aro': APP}).items():
        (d / rel).parent.mkdir(parents=True, exist_ok=True)
        (d / rel).write_text(text)
    (d / 'expected.txt').write_text(
        f'# Type: console\n# Command: aro run ./Examples/{name}\n---\n{expected}')
    if plan:
        (d / 'plan.md').write_text(plan)
    return example_apps.load(d)


def test_render_files_puts_the_contract_and_entry_point_first():
    out = fa.render_files({'users.aro': 'u', 'openapi.yaml': 'o', 'main.aro': 'm'})
    assert out.index('## openapi.yaml') < out.index('## main.aro') < out.index('## users.aro')
    assert '```yaml\no\n```' in out
    import config
    assert config.looks_like_multi_file_application(out)


def test_an_example_without_a_plan_is_not_a_pair(tmp_path):
    app = make_example(tmp_path, plan=None)
    rows, stats = fa.example_application_pairs([app])
    assert rows == [] and stats['skipped'] == {'no plan.md': 1}


@needs_binary
def test_a_verified_example_becomes_a_full_application_pair(tmp_path):
    app = make_example(tmp_path)
    rows, stats = fa.example_application_pairs([app])
    assert stats['kept'] == 1, stats
    row = rows[0]
    assert row['task_type'] == 'full_application'
    assert row['instruction'].startswith('# Build a shop')
    assert '## main.aro\n```aro\n(Application-Start: Shop)' in row['output']
    assert row['verification_rung'] == 'run' and row['execution_verified'] is True


@needs_binary
def test_an_example_whose_run_disagrees_with_expected_is_dropped(tmp_path):
    app = make_example(tmp_path, expected='8\n[OK] startup\n')
    rows, stats = fa.example_application_pairs([app])
    assert rows == [] and 'run does not match expected.txt' in stats['skipped']


@needs_binary
def test_existing_tests_become_test_authoring_pairs(tmp_path):
    app = make_example(tmp_path, files={'main.aro': APP, 'tests.aro': TESTS})
    rows, stats = fa.existing_test_pairs([app])
    assert stats['kept'] == 1, stats
    assert rows[0]['task_type'] == 'test_authoring'
    assert 'Then the <left> with 7.' in rows[0]['output']
    assert 'stock-test' not in rows[0]['instruction'], 'the answer is not in the prompt'


@needs_binary
def test_teacher_tests_are_kept_only_when_they_catch_a_mutant(tmp_path):
    app = make_example(tmp_path)

    def good(_messages):
        return f'```aro\n{TESTS}```'

    def blind(_messages):        # passes on anything: asserts a constant
        return ('```aro\n(blind-test: Shop Test) {\n    Given the <x> with 1.\n'
                '    Then the <x> with 1.\n}\n```')

    rows, stats = fa.teacher_test_pairs(good, apps=[app])
    assert stats['kept'] == 1, stats
    assert rows[0]['_teacher_tests']['mutants_killed'] >= 1
    rows, stats = fa.teacher_test_pairs(blind, apps=[app])
    assert rows == [] and stats['blind_to_mutants'] == 1


@needs_binary
def test_plugin_scaffold_pairs_teach_the_current_manifest():
    rows, stats = fa.plugin_scaffold_pairs(langs=('python', 'aro'))
    assert stats['kept'] == 3, stats           # aro takes no qualifier variant
    for row in rows:
        assert row['task_type'] == 'plugin_authoring'
        assert row['output'].startswith('Scaffold it with:\n\n```bash\naro new plugin ')
        assert '\n  handler:' not in row['output'], 'the deprecated key is not taught'
        assert row['_plugin_scaffold']['load'] is True


def test_the_stage_run_is_the_ground_truth_sources():
    assert set(fa.STAGE_SOURCES) == {'examples', 'tests', 'plugins', 'teacher-tests'}
    assert fa.main(['--source', 'examples', '--dry-run']) == 0


def test_unknown_sources_are_refused():
    with pytest.raises(SystemExit):
        fa.main(['--source', 'nonsense'])


# ── the script stages in the meta pipeline ───────────────────────────────────

def test_data_script_stages_run_before_assembly():
    meta = json.loads((TRAIN / 'notebooks' / '00_META_PIPELINE.ipynb').read_text())
    src = next(''.join(c['source']) for c in meta['cells'] if c.get('id') == 'meta-setup')
    order = ['16_eval_derived_merge', '28_diagnostic_repairs', '30_fim_pairs',
             '36_full_application_pairs', '39_translation_pairs',
             '38_ask_feedback_pairs', '35_preference_pairs', '17_dataset_assembly']
    positions = [src.index(f"'{name}'") for name in order]
    assert positions == sorted(positions)
    for manual in ('29_multimodel_doc_qa', '31_failure_dpo', '33_git_diff_pairs',
                   '34_thinking_pairs', '37_best_of_n_rft'):
        assert f"'{manual}'" not in src, f'{manual} is documented as manual'
    readme = (TRAIN / 'README.md').read_text()
    for manual in ('29_multimodel_doc_qa', '31_failure_dpo', '33_git_diff_pairs',
                   '34_thinking_pairs', '37_best_of_n_rft'):
        assert f'`{manual}.py` —' in readme, f'README must say why {manual} is manual'


def test_script_stages_use_the_configured_binary():
    fim = (TRAIN / 'scripts' / '30_fim_pairs.py').read_text()
    assert "run_program_dir([ARO, 'check']" in fim
    assert "subprocess.run(['aro'" not in fim


@needs_binary
def test_28s_seed_cases_validate_against_todays_checker():
    repairs = _load('diagnostic_repairs', '28_diagnostic_repairs.py')
    pairs, failures = repairs.build_pairs()
    assert failures == [], failures
    assert pairs
