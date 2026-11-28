"""The optional speculative-decoding draft model (GitLab #939).

No model is loaded: the commands and the publish rule are checked.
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


class TestDraftModel(unittest.TestCase):
    def test_hparams_row_and_commands(self):
        import config
        import draft_model as dm
        hp = config.hparams('draft')
        # The shared rank, not the student's: the student's rank-64/all-blocks
        # capacity (GitLab #924) is for learning a new language on an 8B; a
        # 0.6B draft only has to imitate the student's next tokens.
        self.assertEqual(hp['lora_rank'], config.HPARAMS['material']['lora_rank'])
        self.assertNotEqual(hp['lora_layers'], -1)
        cmd = dm.lora_command('base', 'data', 'ad', hp, python='py')
        self.assertEqual(cmd[cmd.index('--iters') + 1], str(hp['iters']))
        self.assertIn('--mask-prompt', cmd)
        self.assertIn('Qwen3-0.6B', config.DRAFT_BASE_MODEL_ID,
                      'a draft must share the student\'s tokenizer')

    def test_publish_needs_the_speedup(self):
        import draft_model as dm
        api = mock.MagicMock()
        self.assertIsNone(dm.publish('/d', {'speedup': 1.2}, api=api, log=lambda *_: 0))
        api.upload_folder.assert_not_called()


if __name__ == '__main__':
    unittest.main()
