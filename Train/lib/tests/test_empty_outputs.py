"""A pair writer that finishes with no rows is reported, not silently passed."""

import json
import tempfile
import unittest
from pathlib import Path

import stage_runner
from stage_graph import StageIO


class TestEmptyPairOutputs(unittest.TestCase):

    def test_required_tags_without_rows_are_listed(self):
        with tempfile.TemporaryDirectory() as tmp:
            pairs = Path(tmp) / 'knowledge_pairs.jsonl'
            pairs.write_text(json.dumps({'notebook': 'NB04', 'instruction': 'q',
                                         'output': 'a'}) + '\n')
            io = StageIO(inputs=(), outputs=('pairs:NB04', 'pairs:NB08', 'pairs:NB99?'))
            self.assertEqual(stage_runner.empty_pair_outputs(io, pairs), ['NB08'])

    def test_meta_reports_them_in_the_summary(self):
        nb = Path(__file__).resolve().parents[2] / 'notebooks' / '00_META_PIPELINE.ipynb'
        src = '\n'.join(''.join(c['source']) for c in json.loads(nb.read_text())['cells'])
        self.assertIn('stage_runner.empty_pair_outputs(io, config.PAIRS_FILE)', src)
        self.assertIn('Stages that finished without writing a single row', src)


if __name__ == '__main__':
    unittest.main()
