"""NB26/NB27 wiring of the served path (GitLab #931), read as text.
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


class TestServedPathWiring(unittest.TestCase):

    def setUp(self):
        self.nb27, self.order27 = cells('27_package.ipynb')
        self.nb26, self.order26 = cells('26_post_release_validation.ipynb')

    def test_promotion_gate_runs_the_served_path_on_the_release_suite(self):
        gate = self.nb27['promotion-gate']
        self.assertIn("load_tasks(suite=GATE_SUITE)", gate)
        self.assertIn('ServedPathEvaluator(QUANT_DIR', gate)
        self.assertIn('served_rows(_sv_rows, SERVED_MODE)', gate)
        self.assertIn('skew_report', gate)
        # the served rows land in the sweep the gate and the history read
        self.assertLess(gate.index("_quant_metrics['results'] +="),
                        gate.index('release_gate.evaluate(\n        _quant_metrics'))

    def test_post_release_validation_runs_the_served_path_and_compares(self):
        self.assertLess(self.order26.index('3e19cf8c'), self.order26.index('served-path'))
        self.assertLess(self.order26.index('served-path'), self.order26.index('b1266061'))
        sp = self.nb26['served-path']
        self.assertIn('ServedPathEvaluator(SNAPSHOT_PATH', sp)
        self.assertIn("startswith('served:')", sp)
        self.assertIn("SERVED_BREACHES", self.nb26['b1266061'])
        self.assertIn("'served_path': globals().get('SERVED')", self.nb26['b1266061'])


if __name__ == '__main__':
    unittest.main()
