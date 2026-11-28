"""preference_loss.py checkpoints gradients by default.

A pair is two full sequences; at the served window (8192 tokens) the 8B student
ran out of GPU memory on a 128 GB machine without checkpointing, and peaked at
34.6 GB with it (2026-10-31). Wiring only — no model is loaded here.
"""

import importlib.util
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / 'scripts' / 'preference_loss.py'


class TestGradCheckpointDefault(unittest.TestCase):

    def test_default_on_and_applied(self):
        src = SCRIPT.read_text()
        self.assertIn("action='store_true', default=True", src)
        self.assertIn('grad_checkpoint(model.layers[0])', src)
        self.assertIn("'--no-grad-checkpoint'", src)


if __name__ == '__main__':
    unittest.main()
