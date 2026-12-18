"""The mixture-share sweep harness (GitLab #966). No model: the variants, the
selection rule, the mixture build and the command lines. The harness is the A/B
that measures the shares config.py says are priors, and the env var that lets
the execution weight be re-run rather than assumed."""

import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import config
import mixture
import paths
import mixture_sweep as ms


def _row(prompt, source='corpus'):
    return {'messages': [{'role': 'user', 'content': prompt},
                         {'role': 'assistant', 'content': 'a'}],
            'source': source, 'task_type': 'code_generation'}


def _synth_slices():
    """Small deterministic slices, so a build test needs no committed corpus."""
    return {'material': [_row(f'm{i}') for i in range(50)],
            'thinking': [_row(f't{i}') for i in range(50)],
            'conversation': [_row(f'c{i}') for i in range(10)]}


class TestVariants(unittest.TestCase):

    def test_the_baseline_is_the_shipped_prior(self):
        self.assertTrue(ms.is_prior('baseline'))
        self.assertEqual(ms.spec_for('baseline'),
                         {n: dict(v) for n, v in config.STUDENT_MIXTURE.items()})

    def test_every_lever_has_a_heavy_and_a_light(self):
        for lever in mixture.SLICES:
            self.assertIn(f'{lever}_heavy', ms.VARIANTS)
            self.assertIn(f'{lever}_light', ms.VARIANTS)

    def test_only_the_baseline_is_the_prior(self):
        self.assertEqual([n for n in ms.VARIANTS if ms.is_prior(n)], ['baseline'])

    def test_every_variant_leaves_room_for_the_corpus(self):
        for name in ms.VARIANTS:
            self.assertLess(sum(v['share'] for v in ms.spec_for(name).values()), 1.0)


class TestPick(unittest.TestCase):

    def test_the_prior_stands_when_indistinguishable(self):
        results = [
            {'name': 'material_heavy', 'pass': {'rate': .62, 'low': .50, 'high': .72}},
            {'name': 'baseline', 'pass': {'rate': .60, 'low': .48, 'high': .70}},
        ]
        self.assertEqual(ms.pick(results)['name'], 'baseline')

    def test_the_best_ships_when_the_prior_is_worse(self):
        results = [
            {'name': 'material_heavy', 'pass': {'rate': .80, 'low': .72, 'high': .88}},
            {'name': 'baseline', 'pass': {'rate': .50, 'low': .40, 'high': .60}},
        ]
        self.assertEqual(ms.pick(results)['name'], 'material_heavy')

    def test_none_when_nothing_was_scored(self):
        self.assertIsNone(ms.pick([{'name': 'baseline'}]))


class TestBuild(unittest.TestCase):

    def test_build_writes_the_variants_mixture(self):
        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp) / 'data'
            data.mkdir()
            (data / 'train.jsonl').write_text(
                '\n'.join(json.dumps(_row(f'q{i}')) for i in range(80)) + '\n')
            out = Path(tmp) / 'out'
            with mock.patch.object(mixture, 'load_slices', _synth_slices):
                report, strata = ms.build('baseline', data, out)
            self.assertEqual(report['variant'], 'baseline')
            self.assertEqual(report['spec'], ms.spec_for('baseline'))
            self.assertEqual(report['by_source']['corpus'], 80)
            train = ms._read_jsonl(out / 'baseline' / 'train.jsonl')
            self.assertTrue(train and all('mixture_source' in r for r in train))
            # the held-out strata are kept back for scoring, sized by the config
            self.assertEqual({k: len(v) for k, v in strata.items()},
                             {'material': 10, 'thinking': 10, 'conversation': 2})


class TestDryRun(unittest.TestCase):

    def test_dry_run_builds_one_command_per_variant(self):
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(mixture, 'load_slices', _synth_slices):
                rc = ms.main(['--dry-run', '--data', tmp, '--out', tmp,
                              '--iters', '4', '--variants',
                              'baseline,material_heavy'])
            self.assertEqual(rc, 0)
            self.assertTrue((Path(tmp) / 'material_heavy' / 'train_config.yaml').exists())

    def test_unknown_variant_is_an_error(self):
        with self.assertRaises(SystemExit):
            ms.main(['--dry-run', '--variants', 'nope'])


class TestExecutionWeight(unittest.TestCase):

    def test_the_weight_is_configurable_and_defaults_to_two(self):
        import os
        import subprocess
        import sys
        code = 'import curriculum; print(curriculum.EXECUTION_WEIGHT)'
        env = {**os.environ, 'PYTHONPATH': str(paths.LIB_DIR)}
        env['ARO_TRAIN_EXECUTION_WEIGHT'] = '3'
        r = subprocess.run([sys.executable, '-c', code], capture_output=True,
                           text=True, env=env, timeout=60)
        self.assertEqual(r.stdout.strip(), '3', r.stderr)
        env.pop('ARO_TRAIN_EXECUTION_WEIGHT')
        r2 = subprocess.run([sys.executable, '-c', code], capture_output=True,
                            text=True, env=env, timeout=60)
        self.assertEqual(r2.stdout.strip(), '2', r2.stderr)


if __name__ == '__main__':
    unittest.main()