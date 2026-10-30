"""The adapter-capacity sweep harness (GitLab #924). No model: the configs,
the selection rule and the command lines; the harness itself was smoke-run on
Qwen3-0.6B (bf16, 3 iterations, 2 functional tasks, LoRA and full FT)."""

import tempfile
import unittest
from pathlib import Path

import capacity_sweep as cs
import check_hparams as ch


class TestConfigs(unittest.TestCase):

    def test_the_grid_covers_the_issue(self):
        hps = {n: cs.hp_for(n) for n in cs.CONFIGS}
        self.assertEqual({h['lora_rank'] for h in hps.values()
                          if h['fine_tune_type'] != 'full'}, {8, 32, 64})
        self.assertTrue(any(h['lora_keys'] for h in hps.values()), 'attention-only')
        self.assertTrue(any(h['lora_keys'] is None for h in hps.values()), 'every linear')
        self.assertEqual({h['lora_layers'] for h in hps.values()}, {16, -1})
        self.assertEqual(sum(h['fine_tune_type'] == 'full' for h in hps.values()), 1)

    def test_every_config_is_a_valid_hparams_row(self):
        self.assertEqual(ch.check_table({n: cs.hp_for(n) for n in cs.CONFIGS}), [])

    def test_rs_lora_scale(self):
        self.assertEqual(cs.hp_for('r8_all_l16')['lora_scale'], 20.0)
        self.assertAlmostEqual(cs.hp_for('r64_all_lall')['lora_scale'], 7.071, places=3)

    def test_the_new_default_is_in_the_grid(self):
        import config
        student = config.hparams('student')
        new = cs.hp_for('r64_all_lall')
        for key in ('lora_rank', 'lora_layers', 'lora_keys', 'fine_tune_type'):
            self.assertEqual(new[key], student[key], key)


class TestPick(unittest.TestCase):

    def test_cheapest_indistinguishable_from_best(self):
        results = [
            {'name': 'big', 'trainable_params': 100, 'pass': {'rate': .62, 'low': .5, 'high': .72}},
            {'name': 'mid', 'trainable_params': 50, 'pass': {'rate': .58, 'low': .46, 'high': .69}},
            {'name': 'small', 'trainable_params': 10, 'pass': {'rate': .30, 'low': .2, 'high': .41}},
        ]
        self.assertEqual(cs.pick_cheapest(results)['name'], 'mid')

    def test_falls_back_to_val_loss(self):
        results = [{'name': 'a', 'trainable_params': 1, 'best_val_loss': 1.0},
                   {'name': 'b', 'trainable_params': 2, 'best_val_loss': 0.5}]
        self.assertEqual(cs.pick_cheapest(results)['name'], 'b')


class TestDryRun(unittest.TestCase):

    def test_dry_run_builds_one_command_per_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            rc = cs.main(['--dry-run', '--data', tmp, '--out', tmp, '--iters', '4',
                          '--configs', 'r8_all_l16,full_lall'])
            self.assertEqual(rc, 0)
            self.assertTrue((Path(tmp) / 'full_lall' / 'train_config.yaml').exists())
            text = (Path(tmp) / 'full_lall' / 'train_config.yaml').read_text()
            self.assertIn('fine_tune_type: full', text)

    def test_unknown_config_is_an_error(self):
        with self.assertRaises(SystemExit):
            cs.main(['--dry-run', '--configs', 'r128'])


if __name__ == '__main__':
    unittest.main()
