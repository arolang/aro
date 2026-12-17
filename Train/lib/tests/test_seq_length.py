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

    def test_drop_rate_by_task_is_reported(self):
        rows = [{'task_type': t, 'messages': [{'role': 'user', 'content': 'x' * n}]}
                for n, t in ((4, 'a'), (400, 'b'), (40, 'b'))]
        _kept, rep = sl.length_report(rows, sl.token_counter(None), 50)
        self.assertEqual(rep['rows_by_task'], {'a': 1, 'b': 2})
        self.assertEqual(rep['dropped_by_task'], {'b': 1})
        self.assertAlmostEqual(rep['drop_rate_by_task']['b'], 0.5)
        self.assertEqual(rep['drop_rate_by_task']['a'], 0.0)

    def test_keep_policy_reports_no_drops(self):
        _kept, rep = sl.length_report(self.ROWS, sl.token_counter(None), 50, 'keep')
        self.assertEqual(rep['dropped'], 0)
        self.assertEqual(rep['dropped_by_task'], {})


class TestSplitRecovery(unittest.TestCase):
    """GitLab #964: the longest rows are the hardest, so an over-length
    conversation is recovered as the assistant-turn prefixes that fit rather
    than dropped whole."""

    # char/4 estimate: full row is 18 tokens, the prefix ending at the first
    # assistant turn is 6 — a window of 10 splits one off and drops the rest.
    CONV = [{'role': 'system', 'content': 'S' * 8},
            {'role': 'user', 'content': 'u' * 8},
            {'role': 'assistant', 'content': 'a' * 8},
            {'role': 'user', 'content': 't' * 40},
            {'role': 'assistant', 'content': 'a' * 8}]

    def test_over_length_conversation_is_split_into_fitting_prefixes(self):
        row = {'task_type': 'debugging', 'messages': self.CONV}
        kept, stats = sl.split_over_length([row], sl.token_counter(None), 10)
        self.assertEqual(stats['over_length'], 1)
        self.assertEqual(stats['recovered'], 1)
        self.assertEqual(stats['prefixes'], 1)
        self.assertEqual(stats['unrecoverable'], 0)
        self.assertEqual(len(kept), 1)
        self.assertEqual(len(kept[0]['messages']), 3)       # the prefix that fits
        self.assertEqual(kept[0]['task_type'], 'debugging')  # other keys kept

    def test_split_does_not_duplicate_prefixes_that_are_already_rows(self):
        # Turn expansion (#919) already produced the short prefix as its own
        # row, so splitting the long one must not add a duplicate.
        short = {'task_type': 'debugging', 'messages': self.CONV[:3]}
        long = {'task_type': 'debugging', 'messages': self.CONV}
        kept, stats = sl.split_over_length([short, long], sl.token_counter(None), 10)
        self.assertEqual(stats['over_length'], 1)
        self.assertEqual(stats['recovered'], 0)
        self.assertEqual(stats['unrecoverable'], 1)
        self.assertEqual(len(kept), 2)   # short (fits) + long (passed through)

    def test_single_huge_answer_is_unrecoverable_and_passed_through(self):
        row = {'task_type': 'multi_file_application',
               'messages': [{'role': 'system', 'content': 'S' * 8},
                            {'role': 'user', 'content': 'u' * 8},
                            {'role': 'assistant', 'content': 'a' * 200}]}
        kept, stats = sl.split_over_length([row], sl.token_counter(None), 10)
        self.assertEqual(stats['over_length'], 1)
        self.assertEqual(stats['recovered'], 0)
        self.assertEqual(stats['unrecoverable'], 1)
        self.assertEqual(len(kept), 1)   # passed through for the policy to drop

    def test_fitting_rows_are_untouched(self):
        rows = [{'task_type': 'a', 'messages': [{'role': 'user', 'content': 'x' * 4}]},
                {'task_type': 'a', 'messages': [{'role': 'user', 'content': 'x' * 8}]}]
        kept, stats = sl.split_over_length(rows, sl.token_counter(None), 10)
        self.assertEqual(stats['over_length'], 0)
        self.assertEqual(len(kept), 2)


class TestDropRateGate(unittest.TestCase):

    def test_raises_over_the_limit(self):
        rep = {'rows': 10, 'dropped': 5, 'max_seq_len': 8192,
               'drop_rate_by_task': {'b': 0.5}}
        with self.assertRaises(ValueError):
            sl.check_drop_rate(rep, max_rate=0.15)

    def test_returns_rate_under_the_limit(self):
        rep = {'rows': 10, 'dropped': 1, 'max_seq_len': 8192,
               'drop_rate_by_task': {'b': 0.1}}
        self.assertAlmostEqual(sl.check_drop_rate(rep, max_rate=0.15), 0.1)

    def test_empty_corpus_does_not_raise(self):
        self.assertAlmostEqual(sl.check_drop_rate({'rows': 0, 'dropped': 0}), 0.0)

    def test_default_limit_is_a_fraction(self):
        self.assertGreater(sl.MAX_DROP_RATE, 0.0)
        self.assertLessEqual(sl.MAX_DROP_RATE, 1.0)

    def test_describe_mentions_split_and_drop_rates(self):
        rep = {'rows': 10, 'dropped': 2, 'over_max': 3, 'max_seq_len': 8192,
               'policy': 'drop', 'estimated': False, 'p50': 100, 'p95': 200,
               'max': 300, 'truncated_by_trainer': 0, 'histogram': {},
               'split': {'over_length': 3, 'recovered': 1, 'prefixes': 2,
                         'unrecoverable': 2},
               'drop_rate_by_task': {'b': 0.2}}
        line = sl.describe(rep)
        self.assertIn('split recovered 1 of 3', line)
        self.assertIn('drop rate by task: b 20%', line)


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

    def test_nb17_gates_the_drop_rate(self):
        # GitLab #964: assembly fails loudly when the length policy still loses
        # too much of the corpus after the split recovery.
        src = '\n'.join(cells('17_dataset_assembly.ipynb'))
        self.assertIn('seq_length.check_drop_rate(_len_train', src)
        # the gate runs after the policy and before the set is written
        final = [c for c in cells('17_dataset_assembly.ipynb')
                 if 'VERB_FLOOR = ' in c][0]
        self.assertLess(final.index('seq_length.check_drop_rate'),
                        final.index("save_jsonl(train, DATA_OUT / 'train.jsonl')"))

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
