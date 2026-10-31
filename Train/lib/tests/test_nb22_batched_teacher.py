"""NB22 batches its teacher sweep (GitLab #944).

Every prompt is sampled at every TEACHER_TEMPS temperature — about four times
NUM_PROMPTS calls, days one at a time on the 30B. The loop prefetches each
window through gen_cache with exactly the arguments generate_teacher() uses,
so its own calls are cache hits. Wiring only; gen_cache's prefetch/hit
behaviour is covered by test_gen_cache.
"""

import json
import unittest
from pathlib import Path

NB = Path(__file__).resolve().parents[2] / 'notebooks' / '22_distillation.ipynb'


class TestBatchedTeacher(unittest.TestCase):

    def setUp(self):
        cells = [''.join(c['source']) for c in json.loads(NB.read_text())['cells']]
        self.src = next(c for c in cells if 'def generate_teacher(' in c)

    def test_prefetch_runs_before_each_window(self):
        loop = self.src.index('for i, (task_type, prompt) in enumerate(unique_prompts):')
        self.assertLess(self.src.index('def _prefetch_teacher('), loop)
        self.assertIn('_prefetch_teacher(i)', self.src[loop:loop + 200])

    def test_prefetch_keys_match_generate_teacher(self):
        gen = self.src[self.src.index('def generate_teacher('):]
        pre = self.src[self.src.index('def _prefetch_teacher('):]
        for same in ('max_tokens=TEACHER_MAX_TOKENS', 'top_p=TEACHER_TOP_P'):
            self.assertIn(same.split('=')[1], gen[:900])
            self.assertIn(same, pre[:900])
        self.assertIn("{'role': 'system', 'content': TEACHER_SYSTEM_PROMPT}",
                      self.src[self.src.index('def _teacher_tokens('):][:400])

    def test_resumed_pairs_are_not_regenerated(self):
        pre = self.src[self.src.index('def _prefetch_teacher('):][:900]
        self.assertIn('not in existing_keys', pre)


if __name__ == '__main__':
    unittest.main()


class TestBatchedBookQA(unittest.TestCase):
    """NB10 prefetches each chapter's and every proposal's Q&A request."""

    def setUp(self):
        nb = Path(__file__).resolve().parents[2] / 'notebooks' / '10_book_qa_pairs.ipynb'
        self.cells = [''.join(c['source']) for c in json.loads(nb.read_text())['cells']]
        self.all = '\n'.join(self.cells)

    def test_one_prompt_builder_for_the_call_and_the_prefetch(self):
        self.assertIn('messages, code_blocks = qa_messages(', self.all)
        self.assertIn('[qa_messages(book, chapter_name, h, b)[0]', self.all)
        self.assertIn('messages, code_blocks = proposal_qa_messages(', self.all)
        self.assertIn('proposal_qa_messages(_pid, _title, _h, _b)[0]', self.all)

    def test_prefetch_samples_like_chat(self):
        chat = next(c for c in self.cells if 'def chat(' in c)
        self.assertIn('make_sampler(temp=0.5)', chat)
        # the chapter prefetch (wrapped line) and the proposal prefetch
        self.assertEqual(self.all.count('sampler=make_sampler(temp=0.5)') - chat.count('sampler=make_sampler(temp=0.5)'), 2)
