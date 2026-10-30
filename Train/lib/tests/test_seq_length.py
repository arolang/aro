"""The training window covers a served turn, and no row is cut silently (GitLab #925)."""

import json
import unittest
from pathlib import Path

import config
import seq_length as sl

NB = Path(__file__).resolve().parents[2] / 'notebooks'
STUDENT_STAGES = ('student', 'material', 'thinking', 'conversation')
QWEN3 = Path(config.local_model_path('mlx-community/Qwen3-0.6B-4bit'))


def cells(name):
    nb = json.loads((NB / name).read_text())
    return [''.join(c['source']) for c in nb['cells']]


class TestWindow(unittest.TestCase):

    def test_window_is_the_manifest_context_length(self):
        self.assertEqual(sl.manifest_context_length(), sl.SERVED_CONTEXT_WINDOW)

    def test_student_stages_train_at_the_served_window(self):
        for stage in STUDENT_STAGES:
            with self.subTest(stage=stage):
                hp = config.hparams(stage)
                self.assertEqual(hp['max_seq_len'], sl.SERVED_CONTEXT_WINDOW)
                self.assertIn(hp['length_policy'], sl.POLICIES)
                self.assertNotEqual(hp['length_policy'], 'keep',
                                    'keep means mlx_lm truncates')

    def test_a_served_first_turn_fits_with_room_for_an_answer(self):
        tok = None
        if (QWEN3 / 'tokenizer_config.json').exists():
            from transformers import AutoTokenizer
            tok = AutoTokenizer.from_pretrained(str(QWEN3))
        first = sl.served_first_turn_tokens(sl.token_counter(tok))
        self.assertGreater(first, 2048, 'a served first turn is not short')
        self.assertLessEqual(first + sl.MIN_ANSWER_TOKENS, sl.SERVED_CONTEXT_WINDOW)


class TestLengthReport(unittest.TestCase):

    ROWS = [{'messages': [{'role': 'user', 'content': 'x' * n}], 'task_type': t}
            for n, t in ((40, 'a'), (400, 'b'), (4000, 'b'))]

    def test_drop_counts_and_removes(self):
        kept, rep = sl.length_report(self.ROWS, sl.token_counter(None), 50)
        self.assertEqual(len(kept), 1)
        self.assertEqual(rep['dropped'], 2)
        self.assertEqual(rep['over_max_by_task'], {'b': 2})
        self.assertTrue(rep['estimated'])
        self.assertEqual(sum(rep['histogram'].values()), 3)

    def test_keep_is_counted_as_truncation(self):
        kept, rep = sl.length_report(self.ROWS, sl.token_counter(None), 50, 'keep')
        self.assertEqual(len(kept), 3)
        self.assertEqual(rep['truncated_by_trainer'], 2)

    def test_error_raises(self):
        with self.assertRaises(ValueError):
            sl.length_report(self.ROWS, sl.token_counter(None), 200, 'error')

    def test_unknown_policy(self):
        with self.assertRaises(ValueError):
            sl.length_report(self.ROWS, sl.token_counter(None), 200, 'truncate')

    def test_apply_policy_reads_the_hparams_row(self):
        kept, rep = sl.apply_policy(self.ROWS, {'max_seq_len': 500, 'length_policy': 'drop'},
                                    count=sl.token_counter(None), log=None)
        self.assertEqual(rep['max_seq_len'], 500)
        self.assertEqual(len(kept), 2)


class TestWiring(unittest.TestCase):

    def test_every_student_path_stage_applies_the_policy(self):
        for name in ('17_dataset_assembly.ipynb', '22_distillation.ipynb',
                     '23_material_finetune.ipynb', '24_thinking_finetune.ipynb',
                     '25_conversation_finetune.ipynb'):
            with self.subTest(notebook=name):
                self.assertIn('seq_length.apply_policy(', '\n'.join(cells(name)))

    def test_nb17_reports_lengths_in_stats(self):
        src = '\n'.join(cells('17_dataset_assembly.ipynb'))
        self.assertIn("_stats['length']", src)
        self.assertIn('served_first_turn_tokens', src)

    def test_training_commands_pass_the_window_and_checkpoint(self):
        # Every student-path command is built by student_training.lora_command
        # (GitLab #924), which carries both; the builder is tested itself.
        import student_training
        cmd = student_training.lora_command(
            model='m', data='d', adapter_path='a', hp=config.hparams('student'),
            iters=1, config_path='c')
        self.assertEqual(cmd[cmd.index('--max-seq-length') + 1], str(sl.SERVED_CONTEXT_WINDOW))
        self.assertIn('--grad-checkpoint', cmd)
        for name in ('22_distillation.ipynb', '23_material_finetune.ipynb',
                     '24_thinking_finetune.ipynb', '25_conversation_finetune.ipynb'):
            with self.subTest(notebook=name):
                self.assertIn('student_training.lora_command(', '\n'.join(cells(name)))

    def test_nb22_counts_with_the_student_not_the_teacher(self):
        src = '\n'.join(cells('22_distillation.ipynb'))
        self.assertNotIn('teacher_tok.apply_chat_template(messages, tokenize=False, '
                         'add_generation_prompt=False)', src)


if __name__ == '__main__':
    unittest.main()
