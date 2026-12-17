"""Unit tests for config.HPARAMS and check_hparams.py (GitLab #795)."""
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent))

import check_hparams as ch  # noqa: E402
import config  # noqa: E402


class TestHparamsTable(unittest.TestCase):
    def test_every_notebook_stage_exists_in_the_table(self):
        for name, (stage, _mapping) in ch.NOTEBOOK_STAGES.items():
            with self.subTest(notebook=name):
                self.assertIn(stage, config.HPARAMS)

    def test_every_stage_declares_the_shared_keys(self):
        shared = ('lora_rank', 'lora_dropout', 'lora_scale',
                  'weight_decay', 'max_seq_len', 'learning_rate',
                  'lora_layers', 'batch_size')
        for stage, row in config.HPARAMS.items():
            for key in shared:
                with self.subTest(stage=stage, key=key):
                    self.assertIn(key, row)

    def test_rank_is_eight_except_the_students_stated_exception(self):
        """NB18's sweep measured rank 8 for the teacher; the student's capacity
        is GitLab #924's exception, with its reason on the row."""
        ranks = {s: row['lora_rank'] for s, row in config.HPARAMS.items()}
        self.assertEqual({r for s, r in ranks.items() if s != 'student'}, {8})
        student = config.HPARAMS['student']
        self.assertEqual((student['lora_rank'], student['lora_layers']), (64, -1))
        self.assertIsNone(student['lora_keys'], 'attention AND MLP')
        # rsLoRA: scale*sqrt(rank) held at the rank-8 value.
        self.assertAlmostEqual(student['lora_scale'] * 64 ** 0.5, 20.0 * 8 ** 0.5, delta=0.2)

    def test_teacher_stages_agree_on_lr_and_accumulation(self):
        """#795's central contradiction: two rows for one model."""
        sft, loop = config.HPARAMS['sft'], config.HPARAMS['iterative']
        self.assertEqual(sft['learning_rate'], loop['learning_rate'])
        self.assertEqual(sft['grad_accum'], loop['grad_accum'])

    def test_hparams_returns_a_copy(self):
        row = config.hparams('sft')
        row['learning_rate'] = 999
        self.assertNotEqual(config.HPARAMS['sft']['learning_rate'], 999)

    def test_unknown_stage_names_the_known_ones(self):
        with self.assertRaises(KeyError) as ctx:
            config.hparams('finetune')
        self.assertIn('conversation', str(ctx.exception))

    def test_hparams_record_carries_provenance(self):
        rec = config.hparams_record('sft', iters=7)
        self.assertEqual(rec['stage'], 'sft')
        self.assertEqual(rec['iters'], 7)
        self.assertEqual(rec['hparams_version'], config.HPARAMS_VERSION)
        self.assertEqual(rec['effective_batch'],
                         config.HPARAMS['sft']['batch_size']
                         * config.HPARAMS['sft']['grad_accum'])


class TestChecker(unittest.TestCase):
    """The checker has to actually catch a literal coming back."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def _notebook(self, name, lines):
        nb = {'cells': [{'cell_type': 'code', 'source': [l + '\n' for l in lines],
                         'metadata': {}, 'outputs': [], 'execution_count': None}],
              'metadata': {}, 'nbformat': 4, 'nbformat_minor': 5}
        (self.dir / name).write_text(json.dumps(nb))
        return name

    def test_clean_notebook_passes(self):
        name = self._notebook('x.ipynb', [
            "HP = hparams('sft')",
            "LEARNING_RATE = HP['learning_rate']",
            "cmd = ['--learning-rate', str(LEARNING_RATE)]",
        ])
        findings = ch.check_all(self.dir, {name: ('sft', {'LEARNING_RATE': 'learning_rate'})})
        self.assertEqual(findings, [])

    def test_literal_assignment_is_caught(self):
        name = self._notebook('x.ipynb', [
            "HP = hparams('sft')",
            "LEARNING_RATE = 1e-5",
        ])
        findings = ch.check_all(self.dir, {name: ('sft', {'LEARNING_RATE': 'learning_rate'})})
        self.assertEqual(len(findings), 1)
        self.assertIn('LEARNING_RATE = 1e-5', findings[0])

    def test_literal_command_line_flag_is_caught(self):
        name = self._notebook('x.ipynb', [
            "HP = hparams('sft')",
            "cmd = ['--num-layers', '16']",
        ])
        findings = ch.check_all(self.dir, {name: ('sft', {})})
        self.assertEqual(len(findings), 1)
        self.assertIn('--num-layers', findings[0])

    def test_uncovered_flag_is_left_alone(self):
        name = self._notebook('x.ipynb', [
            "HP = hparams('sft')",
            "cmd = ['--save-every', '100']",
        ])
        self.assertEqual(ch.check_all(self.dir, {name: ('sft', {})}), [])

    def test_notebook_that_never_reads_the_table_is_caught(self):
        name = self._notebook('x.ipynb', ["BATCH_SIZE = HP['batch_size']"])
        findings = ch.check_all(self.dir, {name: ('sft', {})})
        self.assertEqual(len(findings), 1)
        self.assertIn('never calls hparams', findings[0])

    def test_missing_notebook_is_reported(self):
        findings = ch.check_all(self.dir, {'gone.ipynb': ('sft', {})})
        self.assertEqual(len(findings), 1)
        self.assertIn('notebook missing', findings[0])


class TestMaskPrompt(unittest.TestCase):
    """GitLab #922: no training call computes loss on the system prompt."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def _notebook(self, name, lines):
        nb = {'cells': [{'cell_type': 'code', 'source': [l + '\n' for l in lines],
                         'metadata': {}, 'outputs': [], 'execution_count': None}],
              'metadata': {}, 'nbformat': 4, 'nbformat_minor': 5}
        (self.dir / name).write_text(json.dumps(nb))
        return name

    def test_every_stage_masks_the_prompt(self):
        for stage, row in config.HPARAMS.items():
            with self.subTest(stage=stage):
                self.assertIs(row['mask_prompt'], True)

    def test_unmasked_lora_call_is_caught(self):
        name = self._notebook('x.ipynb', [
            "HP = hparams('sft')",
            'cmd = [sys.executable, "-m", "mlx_lm", "lora", "--train"]',
        ])
        findings = ch.check_all(self.dir, {name: ('sft', {})})
        self.assertEqual(len(findings), 1)
        self.assertIn('--mask-prompt', findings[0])

    def test_masked_lora_call_passes(self):
        name = self._notebook('x.ipynb', [
            "HP = hparams('sft')",
            "cmd = [sys.executable, '-m', 'mlx_lm', 'lora', '--mask-prompt']",
        ])
        self.assertEqual(ch.check_all(self.dir, {name: ('sft', {})}), [])

    def test_unmapped_notebooks_are_scanned_too(self):
        self._notebook('11_gen.ipynb', ["cmd = ['mlx_lm', 'lora', '--train']"])
        findings = ch.check_all(self.dir, {})
        self.assertEqual(len(findings), 1)
        self.assertIn('11_gen.ipynb', findings[0])

    def test_a_row_that_unmasks_is_caught(self):
        table = {'sft': dict(config.HPARAMS['sft'], mask_prompt=False)}
        findings = ch.check_table(table)
        self.assertEqual(len(findings), 1)
        self.assertIn('mask_prompt', findings[0])

    def test_the_boosters_that_ship_mask_the_prompt(self):
        """The two stages #922 found unmasked."""
        nb_dir = Path(__file__).resolve().parents[2] / 'notebooks'
        for name in ('23_material_finetune.ipynb', '24_thinking_finetune.ipynb'):
            with self.subTest(notebook=name):
                self.assertEqual(ch.check_mask_prompt(nb_dir / name), [])
                src = (nb_dir / name).read_text()
                self.assertIn('--mask-prompt', src)


class TestCapacity(unittest.TestCase):
    """GitLab #924: capacity is configurable, checked, and reaches mlx_lm."""

    def test_bad_capacity_rows_are_caught(self):
        base = config.HPARAMS['student']
        for bad in ({'fine_tune_type': 'qlora'}, {'lora_rank': 0}, {'lora_layers': 0},
                    {'lora_scale': -1}, {'lora_keys': 'q_proj'}):
            with self.subTest(bad=bad):
                self.assertTrue(ch.check_table({'student': dict(base, **bad)}))
        self.assertEqual(ch.check_table({'student': dict(base, fine_tune_type='full')}), [])

    def test_student_path_must_use_the_builder(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            nb = {'cells': [{'cell_type': 'code', 'metadata': {}, 'outputs': [],
                             'execution_count': None,
                             'source': ["HP = hparams('student')\n",
                                        "cmd = ['mlx_lm', 'lora', '--mask-prompt']\n"]}],
                  'metadata': {}, 'nbformat': 4, 'nbformat_minor': 5}
            (d / '22_distillation.ipynb').write_text(json.dumps(nb))
            findings = ch.check_builder(d / '22_distillation.ipynb')
            self.assertEqual(len(findings), 2)

    def test_the_builder_carries_every_knob(self):
        import student_training as st
        hp = dict(config.HPARAMS['student'], lora_keys=list(st.ATTENTION_KEYS))
        cfg = st.train_config(hp, iters=100, lr_warmup=10)
        self.assertEqual(cfg['num_layers'], -1)
        self.assertEqual(cfg['lora_parameters'],
                         {'rank': 64, 'scale': 7.07, 'dropout': 0.0,
                          'keys': list(st.ATTENTION_KEYS)})
        self.assertEqual(cfg['optimizer_config']['adamw']['weight_decay'], 0.01)
        full = st.train_config(dict(hp, fine_tune_type='full'), iters=10, schedule=False)
        self.assertNotIn('lora_parameters', full)
        self.assertEqual(full['fine_tune_type'], 'full')
        cmd = st.lora_command(model='m', data='d', adapter_path='a', hp=hp, iters=5,
                              config_path='c.yaml')
        for flag, value in (('--fine-tune-type', 'lora'), ('--num-layers', '-1'),
                            ('--grad-accumulation-steps', '16'), ('--config', 'c.yaml')):
            self.assertEqual(cmd[cmd.index(flag) + 1], value)
        self.assertIn('--mask-prompt', cmd)

    def test_trainable_parameters(self):
        import student_training as st
        shape = dict(n_layers=36, hidden=4096, intermediate=12288, kv_dim=1024)
        old = st.trainable_parameters({'lora_rank': 8, 'lora_layers': 16}, **shape)
        new = st.trainable_parameters(config.HPARAMS['student'], **shape)
        self.assertAlmostEqual(new / 1e6, 174.6, delta=0.5)
        self.assertGreater(new / old, 17)


class TestValidationSignal(unittest.TestCase):
    """GitLab #965: the student's train-time validation is configured like the
    teacher's, so its run records a best_val_iter for NB27's selector instead
    of recording none and training on overfitting unseen."""

    def test_the_students_row_declares_val_batches(self):
        student = config.HPARAMS['student']
        self.assertIn('val_batches', student)
        self.assertEqual(student['val_batches'],
                         config.HPARAMS['sft']['val_batches'])

    def test_lora_command_reads_val_batches_from_the_row(self):
        import student_training as st
        hp = config.HPARAMS['student']
        cmd = st.lora_command(model='m', data='d', adapter_path='a', hp=hp,
                              iters=5, config_path='c.yaml')
        self.assertEqual(cmd[cmd.index('--val-batches') + 1],
                         str(hp['val_batches']))

    def test_an_explicit_argument_overrides_the_row(self):
        import student_training as st
        hp = config.HPARAMS['student']
        cmd = st.lora_command(model='m', data='d', adapter_path='a', hp=hp,
                              iters=5, config_path='c.yaml', val_batches=5)
        self.assertEqual(cmd[cmd.index('--val-batches') + 1], '5')

    def test_a_row_without_val_batches_passes_no_flag(self):
        import student_training as st
        bare = {'lora_layers': 16, 'batch_size': 1,
                'learning_rate': 1e-5, 'max_seq_len': 8192}
        cmd = st.lora_command(model='m', data='d', adapter_path='a', hp=bare,
                              iters=5, config_path='c.yaml')
        self.assertNotIn('--val-batches', cmd)


class TestRealNotebooks(unittest.TestCase):
    def test_the_shipped_notebooks_are_clean(self):
        """This is the CI gate, asserted here too so it fails locally first."""
        self.assertEqual(ch.check_all(), [])


if __name__ == '__main__':
    unittest.main()
