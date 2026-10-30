"""The student trains on NB17's final training set (stage-I/O audit B6).

NB17's last data cell — quality filter, per-verb floor, execution weighting,
curriculum order — rewrote only `05_dataset/mlx/train.jsonl`, which only the
default-skipped teacher stages read. NB22 trains the student from
`05_dataset/train.jsonl`, written before that cell ran, and then
deduplicated the merged set by user prefix, which would have collapsed the
floor's and the weighting's copies even had it read them. stats.json
described the pre-filter split.
"""

import json
import unittest
from pathlib import Path

NB = Path(__file__).resolve().parents[2] / 'notebooks'


def cells(name):
    nb = json.loads((NB / name).read_text())
    return [''.join(c['source']) for c in nb['cells']]


class TestNB17WritesTheFinalSet(unittest.TestCase):

    def setUp(self):
        self.final = [c for c in cells('17_dataset_assembly.ipynb') if 'VERB_FLOOR = ' in c][0]

    def test_the_full_format_train_file_is_written_after_every_filter(self):
        write = self.final.index("save_jsonl(train, DATA_OUT / 'train.jsonl')")
        for step in ('clean_train.append', 'VERB_FLOOR', 'curriculum.order_by_curriculum',
                     'expand_assistant_turns', 'seq_length.apply_policy'):
            with self.subTest(step=step):
                self.assertLess(self.final.index(step), write)

    def test_stats_describe_the_written_set(self):
        for key in ("_stats['train'] = len(train)", "_stats['train_task_counts']",
                    "_stats['train_written_by']"):
            self.assertIn(key, self.final)


class TestNB22KeepsTheFinalSet(unittest.TestCase):

    def test_only_teacher_rows_are_deduplicated(self):
        merge = [c for c in cells('22_distillation.ipynb') if 'teacher_chatml' in c
                 and 'original_train' in c][0]
        self.assertNotIn('merged = original_train + teacher_chatml', merge)
        self.assertIn('for s in teacher_chatml:', merge)
        self.assertIn('deduped = original_train + _teacher_kept', merge)
        self.assertIn("'05_dataset' / 'train.jsonl'", merge)


if __name__ == '__main__':
    unittest.main()
