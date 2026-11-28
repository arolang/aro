"""The booster stages read the committed corpus and refuse an empty one.

Stage-I/O audit B3: NB24 and NB25 read `output/work/corpus/eval_derived`,
which nothing writes — the data is committed at `data/corpus/eval_derived`
(config.EVAL_DERIVED_DIR). NB24 then took a 120-row holdout from zero pairs
and divided by it; NB25 skipped itself for want of conversations. NB24 also
created `thinking/fused/` before training, so an empty directory stood where
the completion signal (`fused/config.json`) belongs.
"""

import json
import unittest
from pathlib import Path

import train_utils

NB = Path(__file__).resolve().parents[2] / 'notebooks'


def cells(name):
    nb = json.loads((NB / name).read_text())
    return [''.join(c['source']) for c in nb['cells']]


class TestBoosterInputs(unittest.TestCase):

    def test_boosters_read_the_committed_eval_derived_corpus(self):
        for name in ('24_thinking_finetune.ipynb', '25_conversation_finetune.ipynb'):
            with self.subTest(notebook=name):
                setup = cells(name)[1]
                self.assertIn('config.EVAL_DERIVED_DIR', setup)
                self.assertNotIn('"work" / "corpus"', setup)

    def test_fused_dir_is_not_created_before_training(self):
        for name in ('24_thinking_finetune.ipynb', '25_conversation_finetune.ipynb'):
            with self.subTest(notebook=name):
                self.assertNotIn('FUSED_DIR.mkdir', cells(name)[1])

    def test_thinking_booster_refuses_an_empty_corpus(self):
        src = cells('24_thinking_finetune.ipynb')
        self.assertIn('booster_split_sizes(', src[3])
        self.assertIn('raise RuntimeError', src[3])
        self.assertIn("raise RuntimeError('thinking booster: the held-out slice is empty')",
                      src[5])


class TestMaterialBoosterBase(unittest.TestCase):
    """Audit B15: the material booster boosts the student, never the 30B."""

    def test_only_the_student_is_a_candidate_base(self):
        setup = cells('23_material_finetune.ipynb')[1]
        block = setup[setup.index('_candidates = ['):]
        block = block[:block.index(']') + 1]
        self.assertIn("'distill' / 'student' / 'fused'", block)
        self.assertNotIn("'dpo'", block)
        self.assertNotIn("'finetune'", block)


class TestBoosterSplitSizes(unittest.TestCase):

    def test_empty_corpus_is_a_problem(self):
        size, problem = train_utils.booster_split_sizes(0, holdout=120)
        self.assertEqual(size, 0)
        self.assertIn('no training pairs', problem)

    def test_small_corpus_shrinks_the_holdout(self):
        size, problem = train_utils.booster_split_sizes(100, holdout=120)
        self.assertEqual(size, 20)
        self.assertIsNone(problem)

    def test_large_corpus_keeps_the_requested_holdout(self):
        self.assertEqual(train_utils.booster_split_sizes(2591, holdout=120), (120, None))

    def test_too_few_rows_left_to_train_on(self):
        size, problem = train_utils.booster_split_sizes(10, holdout=120)
        self.assertEqual(size, 2)
        self.assertIn('at least 20', problem)


if __name__ == '__main__':
    unittest.main()
