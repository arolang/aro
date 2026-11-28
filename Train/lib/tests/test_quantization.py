"""The release quantization table, NB27's use of it and the study script (GitLab #938).

No model is loaded: commands are built and inspected, results are synthetic.
"""

import json
import os
import re
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import gguf_export
import quantization

TRAIN = Path(__file__).resolve().parents[2]
REPO = TRAIN.parent
sys.path.insert(0, str(TRAIN / 'scripts'))


def cells(name):
    nb = json.loads((TRAIN / 'notebooks' / name).read_text())
    return {c.get('id'): ''.join(c['source']) for c in nb['cells']}, \
        [c.get('id') for c in nb['cells']]


class TestQuantization(unittest.TestCase):
    def test_study_formats_exist_and_default_is_unchanged(self):
        import config
        self.assertEqual(config.RELEASE_QUANT, '6bit-gs32')
        for f in quantization.STUDY_FORMATS:
            quantization.spec(f)
        with self.assertRaises(KeyError):
            quantization.spec('5bit')

    def test_env_override(self):
        with mock.patch.dict(os.environ, {'ARO_RELEASE_QUANT': 'mixed_4_6'}):
            self.assertEqual(quantization.release_spec('6bit-gs32')['name'], 'mixed_4_6')
        with mock.patch.dict(os.environ, {'ARO_RELEASE_QUANT': ''}):
            self.assertEqual(quantization.release_spec('6bit-gs32')['bits'], 6)

    def test_convert_command_flags(self):
        cmd = quantization.convert_command('/s', '/d', quantization.spec('6bit-gs32'), python='py')
        self.assertEqual(cmd[cmd.index('--q-bits') + 1], '6')
        self.assertEqual(cmd[cmd.index('--q-group-size') + 1], '32')
        self.assertNotIn('--quant-predicate', cmd)
        mixed = quantization.convert_command('/s', '/d', quantization.spec('mixed_4_6'))
        self.assertEqual(mixed[mixed.index('--quant-predicate') + 1], 'mixed_4_6')
        fp4 = quantization.convert_command('/s', '/d', quantization.spec('mxfp4'))
        self.assertEqual(fp4[fp4.index('--q-mode') + 1], 'mxfp4')

    def test_spec_marker_forces_a_rebuild_when_the_format_changes(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, 'config.json').write_text('{}')
            # A pre-#938 build has no spec file and was 6-bit gs32.
            self.assertTrue(quantization.spec_matches(d, quantization.spec('6bit-gs32')))
            self.assertFalse(quantization.spec_matches(d, quantization.spec('4bit-gs64')))
            quantization.write_spec(d, quantization.spec('4bit-gs64'))
            self.assertTrue(quantization.spec_matches(d, quantization.spec('4bit-gs64')))

    def test_dwq_requires_calibration(self):
        with tempfile.TemporaryDirectory() as d:
            src = Path(d, 'src')
            src.mkdir()
            with self.assertRaises(ValueError):
                quantization.quantize(src, Path(d, 'out'), quantization.spec('dwq4-gs64'),
                                      log=lambda *_: 0)

    def test_tokenize_rows_marks_where_the_answer_starts(self):
        class Tok:
            def apply_chat_template(self, msgs, tokenize=True, add_generation_prompt=False):
                n = sum(len(m['content']) for m in msgs) + (1 if add_generation_prompt else 0)
                return list(range(n))
        rows = [[{'role': 'user', 'content': 'abc'}, {'role': 'assistant', 'content': 'xy'}]]
        self.assertEqual(quantization.tokenize_rows(Tok(), rows, 100), [(list(range(5)), 4)])

    def test_describe(self):
        self.assertEqual(quantization.describe(quantization.spec('6bit-gs32')),
                         '6-bit affine, group size 32')
        self.assertEqual(quantization.short_label(quantization.spec('6bit-gs32')), '6-bit')


class TestQuantStudy(unittest.TestCase):
    def test_recommendation_is_the_smallest_indistinguishable_format(self):
        import quant_study as qs
        results = [
            {'format': 'bf16', 'size_bytes': 16e9, 'pass_rate': 0.7},
            {'format': '6bit-gs32', 'size_bytes': 7e9, 'indistinguishable': True},
            {'format': '4bit-gs64', 'size_bytes': 4.6e9, 'indistinguishable': False},
            {'format': 'mixed_4_6', 'size_bytes': 5e9, 'indistinguishable': True},
            {'format': 'mixed_4_6', 'size_bytes': 5e9, 'indistinguishable': True, 'kv_bits': 4},
        ]
        self.assertEqual(qs.recommend(results), 'mixed_4_6')
        self.assertIsNone(qs.recommend(results[:1]))
        # A reference that passes nothing makes every format "indistinguishable".
        toy = [dict(results[0], pass_rate=0.0)] + results[1:]
        self.assertIsNone(qs.recommend(toy))
        self.assertIn('mixed_4_6', qs.markdown(results, 'mixed_4_6'))

    def test_paired_per_job_comparison(self):
        import quant_study as qs
        ref = [{'id': f't{i}', 'job': 'write', 'study_pass': True} for i in range(40)]
        same = [dict(r) for r in ref]
        worse = [dict(r, study_pass=i >= 15) for i, r in enumerate(ref)]
        self.assertTrue(qs.compare(same, ref, 'bf16')[0])
        self.assertFalse(qs.compare(worse, ref, 'bf16')[0])

    def test_unknown_format_fails_before_any_work(self):
        import quant_study as qs
        with self.assertRaises(KeyError):
            qs.main(['--source', '/nowhere', '--formats', 'nonsense'])


class TestQuantizationWiring(unittest.TestCase):

    def setUp(self):
        self.nb27, self.order27 = cells('27_package.ipynb')
        self.nb26, self.order26 = cells('26_post_release_validation.ipynb')

    def test_quantization_comes_from_the_table(self):
        q = self.nb27['14_c03']
        self.assertIn('quantization.release_spec()', q)
        self.assertNotIn('q_bits=6, q_group_size=32', q)
        self.assertIn('quantization.short_label(QUANT_SPEC)', self.nb27['14_c07'])


if __name__ == '__main__':
    unittest.main()
