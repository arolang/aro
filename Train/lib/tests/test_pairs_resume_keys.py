"""06 and 10 must not "resume" from rows they are about to delete (audit B7).

Both stages preloaded `_done_keys` from knowledge_pairs.jsonl and skipped every
item found there, then called clean_notebook_pairs() — which deletes exactly
those rows. A rerun therefore lost every pair it believed it had already
saved. 10 read every tag's rows besides, so a Book section another stage had
mined was skipped as done. The stages now clean their own rows first and start
from an empty key set; a rerun's model calls are replayed by gen_cache.
"""
import json
import re
import unittest
from pathlib import Path

NOTEBOOKS = Path(__file__).resolve().parents[2] / 'notebooks'


def code_cells(name):
    nb = json.loads((NOTEBOOKS / name).read_text())
    return [''.join(c['source']) for c in nb['cells'] if c['cell_type'] == 'code']


class TestNoResumeFromPairs(unittest.TestCase):
    CASES = (('06_llm_knowledge_extraction.ipynb', 'NB04'),
             ('10_book_qa_pairs.ipynb', 'NB08'))

    def test_no_cell_preloads_keys_from_the_pairs_file(self):
        for name, _tag in self.CASES:
            for src in code_cells(name):
                self.assertIsNone(
                    re.search(r'open\(PAIRS_FILE\)[\s\S]{0,400}_done_keys\.add', src),
                    f'{name} still preloads _done_keys from PAIRS_FILE')

    def test_own_rows_are_cleaned_once_before_the_first_save(self):
        for name, tag in self.CASES:
            cells = code_cells(name)
            joined = '\n'.join(cells)
            self.assertEqual(joined.count(f"clean_notebook_pairs('{tag}')"), 1, name)
            first_save = min(i for i, s in enumerate(cells)
                             if re.search(r'save_notebook_pairs?\(', s))
            clean = next(i for i, s in enumerate(cells)
                         if f"clean_notebook_pairs('{tag}')" in s)
            self.assertLessEqual(clean, first_save, name)

    def test_book_sections_start_undone(self):
        joined = '\n'.join(code_cells('10_book_qa_pairs.ipynb'))
        self.assertIn('_done_sources = set()', joined)


if __name__ == '__main__':
    unittest.main()
