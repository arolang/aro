"""The student's optional preference pass consumes a pairs file if present
(GitLab #927's execution-graded semantic pairs) and is a no-op otherwise."""

import json
import tempfile
import unittest
from pathlib import Path

import config
import served_format as sf
import student_training as st

NB = Path(__file__).resolve().parents[2] / 'notebooks'


class TestLoadPairs(unittest.TestCase):

    def _write(self, rows):
        self._tmp = tempfile.TemporaryDirectory()
        p = Path(self._tmp.name) / 'pairs.jsonl'
        p.write_text(''.join(json.dumps(r) + '\n' for r in rows))
        return p

    def tearDown(self):
        if hasattr(self, '_tmp'):
            self._tmp.cleanup()

    def test_absent_file_is_no_pairs(self):
        self.assertEqual(st.load_preference_pairs('/nonexistent/x.jsonl', 'P'), [])

    def test_string_and_message_shapes_render_served(self):
        p = self._write([
            {'prompt': 'Join two strings.', 'chosen': 'Compute the <s> from <a> ++ <b>.',
             'rejected': 'Compute the <s> from <a> + <b>.', 'reason': 'execution'},
            {'prompt': [{'role': 'user', 'content': 'x'}],
             'chosen': [{'role': 'assistant', 'content': 'a'}],
             'rejected': [{'role': 'assistant', 'content': 'b'}]},
            {'prompt': 'same', 'chosen': 'a', 'rejected': 'a'},     # identical: skipped
            {'prompt': 'missing', 'chosen': 'a'},                   # one side: skipped
        ])
        pairs = st.load_preference_pairs(p, 'P')
        self.assertEqual(len(pairs), 2)
        first = pairs[0]
        self.assertEqual(first['reason'], 'execution')
        self.assertEqual(first['prompt'][0]['role'], 'system')
        self.assertTrue(sf.has_served_tools_section(first['prompt'][0]['content']))
        # The completion is shaped as the template renders a no-think answer.
        self.assertEqual(first['chosen'][0]['content'],
                         '<think>\n\n</think>\n\nCompute the <s> from <a> ++ <b>.')

    def test_command_comes_from_the_hparams_row(self):
        hp = config.hparams('student_preference')
        cmd = st.preference_command(model='m', data='d', adapter_path='a', hp=hp, iters=7)
        self.assertTrue(cmd[1].endswith('preference_loss.py'))
        for flag, value in (('--iters', '7'), ('--beta', str(float(hp['beta']))),
                            ('--max-seq-length', str(hp['max_seq_len'])),
                            ('--lora-rank', str(hp['lora_rank']))):
            self.assertEqual(cmd[cmd.index(flag) + 1], value)

    def test_default_location_is_under_work(self):
        self.assertEqual(config.STUDENT_PREFERENCE_FILE.parent.name, 'preference')


class TestWiring(unittest.TestCase):

    def test_nb22_runs_it_after_the_fuse_and_before_the_evaluation(self):
        nb = json.loads((NB / '22_distillation.ipynb').read_text())
        src = [''.join(c['source']) for c in nb['cells']]
        pref = next(i for i, c in enumerate(src) if 'load_preference_pairs(' in c)
        fuse = next(i for i, c in enumerate(src) if 'fuse_adapter(local_model_path(STUDENT_MODEL_ID)' in c)
        evalc = next(i for i, c in enumerate(src) if 'evaluate_strata(' in c)
        self.assertLess(fuse, pref)
        self.assertLess(pref, evalc)
        cell = src[pref]
        self.assertIn('if not _pref_pairs:', cell)
        self.assertIn("hparams('student_preference')", cell)
        self.assertLess(cell.index('degenerate_run_reason('), cell.index('fuse_adapter('))


if __name__ == '__main__':
    unittest.main()
