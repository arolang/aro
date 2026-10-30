"""The student-path stages leave the meta.json NB27 checks (stage-I/O audit B11).

NB27's selector asks the `meta.json` beside each fused model whether its run
is usable (#788). Only NB18 wrote one; distillation and the boosters — the
stages that produce the shipped model — wrote none, so the check passed every
one of them by default.
"""

import io
import json
import tempfile
import unittest
from pathlib import Path

import train_utils as tu

NB = Path(__file__).resolve().parents[2] / 'notebooks'

LOG = """Loading pretrained model
Iter 1: Val loss 2.500, Val took 1.2s
Iter 10: Train loss 2.100, Learning Rate 2.000e-05, It/sec 0.5
Iter 50: Val loss 1.200, Val took 1.1s
Iter 50: Train loss 1.300, Learning Rate 2.000e-05
Iter 100: Val loss 1.400, Val took 1.1s
Saved final weights to adapters.safetensors.
""".splitlines(keepends=True)


def cells(name):
    nb = json.loads((NB / name).read_text())
    return [''.join(c['source']) for c in nb['cells']]


class _FakeProc:
    def __init__(self, lines, code):
        self.stdout = io.StringIO(''.join(lines))
        self._code = code

    def wait(self):
        return self._code


class TestParseAndRecord(unittest.TestCase):

    def test_parse_lora_log(self):
        losses = tu.parse_lora_log(LOG)
        self.assertEqual(losses['val_iters'], [1, 50, 100])
        self.assertEqual(losses['val_losses'], [2.5, 1.2, 1.4])
        self.assertEqual(losses['train_iters'], [10, 50])

    def test_parse_the_rich_table_mlx_lm_0_32_prints(self):
        # Captured from the installed mlx_lm 0.32.2 on the #924 smoke run.
        ui = ['  \x1b[38;5;244m   1\x1b[0m    \x1b[1;35mval\x1b[0m \x1b[1m2.364\x1b[0m    '
              '\x1b[38;5;244m5.16s\x1b[0m\n',
              '  \x1b[38;5;244m   1\x1b[0m    \x1b[1;32m2.086 ▼\x1b[0m    \x1b[1m    4\x1b[0m'
              '    \x1b[38;5;244m  0.1k\x1b[0m\n',
              '  \x1b[38;5;244m   3\x1b[0m    \x1b[1;35mval\x1b[0m \x1b[1m1.792\x1b[0m    '
              '\x1b[38;5;244m5.79s\x1b[0m\n',
              '  \x1b[38;5;244m   3\x1b[0m    \x1b[1;33m2.211 ▲\x1b[0m    \x1b[1m    4\x1b[0m'
              '    \x1b[38;5;244m  0.2k\x1b[0m\n',
              '  \x1b[1;32msave\x1b[0m  \x1b[38;5;244m0000003_adapters.safetensors\x1b[0m\n']
        losses = tu.parse_lora_log(ui)
        self.assertEqual(losses['val_iters'], [1, 3])
        self.assertEqual(losses['val_losses'], [2.364, 1.792])
        self.assertEqual(losses['train_losses'], [2.086, 2.211])

    def test_run_lora_streams_and_parses(self):
        run = tu.run_lora(['mlx_lm'], echo=False,
                          runner=lambda *a, **k: _FakeProc(LOG, 0))
        self.assertTrue(run.ok)
        self.assertEqual(run.losses['val_losses'][-1], 1.4)

    def test_stage_meta_carries_nb18_schema_and_the_checked_fields(self):
        hp = {'batch_size': 1, 'grad_accum': 8, 'lora_layers': 16, 'lora_rank': 8,
              'learning_rate': 1e-5, 'weight_decay': 0.01, 'max_seq_len': 4096,
              'mask_prompt': True}
        meta = tu.stage_meta('thinking', hp, tu.parse_lora_log(LOG),
                             base_model='m', adapter_dir='a', fused_dir='f',
                             train_samples=100, iters=100)
        for key in ('base_model', 'adapter_dir', 'fused_dir', 'train_samples',
                    'iters', 'batch_size', 'grad_accum', 'effective_batch',
                    'lora_layers', 'lora_rank', 'learning_rate', 'weight_decay',
                    'max_seq_len', 'stopped_early'):
            self.assertIn(key, meta)
        self.assertEqual(meta['best_val_iter'], 50)
        self.assertEqual(meta['effective_batch'], 8)
        self.assertFalse(meta['training_failed'])
        self.assertIsNone(tu.degenerate_run_reason(meta, warmup=tu.meta_warmup(meta)))

    def test_failed_and_nan_and_flat_runs_are_rejected(self):
        hp = {'batch_size': 1}
        failed = tu.stage_meta('s', hp, tu.parse_lora_log(LOG), base_model='m',
                               adapter_dir='a', fused_dir='f', train_samples=1,
                               iters=1, returncode=1)
        self.assertIn('training_failed', tu.degenerate_run_reason(failed))
        nan = tu.stage_meta('s', hp, tu.parse_lora_log(
            ['Iter 1: Val loss 2.0\n', 'Iter 50: Val loss nan\n']), base_model='m',
            adapter_dir='a', fused_dir='f', train_samples=1, iters=1)
        self.assertIn('NaN', tu.degenerate_run_reason(nan, warmup=0))
        flat = tu.stage_meta('s', hp, tu.parse_lora_log(
            ['Iter 1: Val loss 1.0\n', 'Iter 50: Val loss 1.5\n']), base_model='m',
            adapter_dir='a', fused_dir='f', train_samples=1, iters=1)
        self.assertIn('never improved', tu.degenerate_run_reason(flat, warmup=0))

    def test_write_stage_meta_lands_where_nb27_reads(self):
        with tempfile.TemporaryDirectory() as tmp:
            fused = Path(tmp) / 'material' / 'fused'
            path = tu.write_stage_meta(fused, {'stage': 'material'})
            self.assertEqual(path, fused.parent / 'meta.json')
            self.assertFalse(fused.exists(), 'must not create fused/ early')

    def test_meta_warmup(self):
        self.assertEqual(tu.meta_warmup({'lr_warmup': 0}), 0)
        self.assertEqual(tu.meta_warmup({}), tu.DEFAULT_WARMUP_ITERS)


class TestStagesWriteTheRecord(unittest.TestCase):

    def test_every_student_path_stage_writes_meta(self):
        for name in ('22_distillation.ipynb', '23_material_finetune.ipynb',
                     '24_thinking_finetune.ipynb', '25_conversation_finetune.ipynb'):
            with self.subTest(notebook=name):
                train_cell = [c for c in cells(name) if 'student_training.lora_command(' in c]
                self.assertEqual(len(train_cell), 1)
                src = train_cell[0]
                self.assertIn('run_lora(cmd)', src)
                self.assertIn('write_stage_meta(', src)
                # The record is written before the exit code is acted on.
                self.assertLess(src.index('write_stage_meta('),
                                src.index('if result.returncode != 0'))

    def test_nb27_judges_the_student_too_and_uses_the_recorded_warmup(self):
        selector = [c for c in cells('27_package.ipynb')
                    if 'def _run_rejected_reason' in c][0]
        self.assertIn('warmup=meta_warmup(_meta)', selector)
        student = selector[selector.index("distill_fused = DISTILL_MODELS_DIR"):]
        self.assertIn('_run_rejected_reason(distill_fused)',
                      student[:student.index("return distill_fused")])


class TestNB27IterativeSelection(unittest.TestCase):
    """Audit B10: packaging takes the PROMOTED iterative round, not the newest."""

    def test_selector_asks_the_loop_policy(self):
        selector = [c for c in cells('27_package.ipynb')
                    if 'def find_best_fused_model' in c][0]
        self.assertIn('promoted_model_dir(', selector)
        self.assertIn("'rounds' / 'round_results.json'", selector)
        self.assertNotIn("_highest_fused(ITERATIVE_MODELS_DIR", selector)


if __name__ == '__main__':
    unittest.main()
