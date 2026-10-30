"""The GGUF build of a release and its NB27 step (GitLab #940).

No tool runs: commands are faked and the notebook cell is read as text.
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


class TestGGUFExport(unittest.TestCase):
    def test_primary_file_is_what_aro_ask_resolves(self):
        # The Swift manifest and this module must name the same repo and
        # file, or Linux users download a file the repo does not have.
        swift = (REPO / 'Sources' / 'AROAsk' / 'ModelManager.swift').read_text()
        self.assertIn(f'"model_id": "{gguf_export.GGUF_REPO_ID}"', swift)
        self.assertIn(f'"file": "{gguf_export.gguf_name(gguf_export.PRIMARY_QUANT)}"', swift)
        self.assertIn(gguf_export.PRIMARY_QUANT, gguf_export.DEFAULT_QUANTS)

    def test_refuses_an_already_quantized_source(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, 'config.json').write_text(json.dumps({'quantization': {'bits': 6}}))
            with self.assertRaises(ValueError):
                gguf_export.convert(d, Path(d) / 'out', tools={'missing': []})

    def test_convert_runs_converter_then_quantizer_per_format(self):
        calls = []

        def fake_run(cmd, log, cwd=None):
            calls.append([str(c) for c in cmd])
            # converter: … --outfile <out>;  llama-quantize <in> <out> <type>
            target = cmd[2] if 'llama-quantize' in str(cmd[0]) else cmd[-1]
            Path(str(target)).write_bytes(gguf_export.GGUF_MAGIC + b'\0' * 8)

        with tempfile.TemporaryDirectory() as d:
            Path(d, 'config.json').write_text('{"model_type": "qwen3"}')
            tools = {'python': '/py', 'converter': '/c/convert_hf_to_gguf.py',
                     'quantize': '/b/llama-quantize', 'missing': []}
            with mock.patch.object(gguf_export, '_run', fake_run):
                files = gguf_export.convert(d, Path(d) / 'out', tools=tools, log=lambda *_: 0)
            self.assertEqual(set(files), {'Q6_K', 'Q4_K_M'})
            self.assertEqual(calls[0][:2], ['/py', '/c/convert_hf_to_gguf.py'])
            self.assertIn('bf16', calls[0])
            self.assertEqual([c[-1] for c in calls[1:]], ['Q6_K', 'Q4_K_M'])
            self.assertFalse((Path(d) / 'out' / 'aro-coder-BF16.gguf').exists(),
                             'the bf16 intermediate is not shipped')

    def test_missing_tools_are_named(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(os.environ, {
                gguf_export.CONVERTER_ENV: '', gguf_export.QUANTIZE_ENV: '',
                gguf_export.PYTHON_ENV: ''}), \
                mock.patch('shutil.which', return_value=None):
            found = gguf_export.find_tools(d)
        self.assertEqual(set(found['missing']), {'converter', 'quantize', 'python'})

    def test_manifest_is_the_mlx_release_repointed(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d, 'aro-coder-Q6_K.gguf')
            p.write_bytes(b'GGUF')
            m = gguf_export.gguf_manifest({'model_id': 'ARO-Lang/aro-coder-6bit',
                                           'version': '1.3.0', 'hub_commit': 'abc'},
                                          {'Q6_K': p})
        self.assertEqual(m['model_id'], gguf_export.GGUF_REPO_ID)
        self.assertEqual(m['version'], '1.3.0')
        self.assertEqual(m['primary_file'], 'aro-coder-Q6_K.gguf')
        self.assertNotIn('hub_commit', m, 'the MLX commit is not the GGUF repo\'s')

    def test_publish_uploads_only_the_release_files_and_tags(self):
        api = mock.MagicMock()
        with tempfile.TemporaryDirectory() as d:
            p = Path(d, 'aro-coder-Q6_K.gguf')
            p.write_bytes(b'GGUF' + b'\0' * 4)
            Path(d, 'aro-coder-BF16.gguf').write_bytes(b'GGUF')
            gguf_export.publish(d, {'Q6_K': p}, {'version': '1.3.0'}, 'PROMPT',
                                'ARO-Lang/aro-coder-6bit', version='1.3.0', api=api,
                                log=lambda *_: 0)
            self.assertEqual(Path(d, 'aro_system_prompt.txt').read_text(), 'PROMPT')
        kw = api.upload_folder.call_args.kwargs
        self.assertEqual(kw['repo_id'], gguf_export.GGUF_REPO_ID)
        self.assertNotIn('aro-coder-BF16.gguf', kw['allow_patterns'])
        api.create_tag.assert_called_once()


class TestGGUFStepWiring(unittest.TestCase):

    def setUp(self):
        self.nb27, self.order27 = cells('27_package.ipynb')
        self.nb26, self.order26 = cells('26_post_release_validation.ipynb')

    def test_gguf_step_follows_the_mlx_push_and_publishes_only_after_it(self):
        self.assertLess(self.order27.index('14_c07'), self.order27.index('gguf-export'))
        g = self.nb27['gguf-export']
        self.assertIn('if RELEASE_PUSHED:', g)
        self.assertIn('llama_server_smoke', g)
        self.assertIn("'ARO_ASK_FORMAT': 'gguf'", g)
        self.assertLess(g.index('llama_server_smoke'), g.index('gguf_export.publish('))


if __name__ == '__main__':
    unittest.main()
