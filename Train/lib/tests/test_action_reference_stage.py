"""Stage 02 regenerates every catalog and fails when an extractor does (audit B17).

It used to run two of the three extractors — aro_action_verbs.json, the verb
set the hallucination gate trusts, was never regenerated — and printed a
failing extractor's output instead of stopping, so the stage went green with
stale catalogs. The code cell is executed here with a stand-in subprocess.
"""
import json
import subprocess
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

NB = Path(__file__).resolve().parents[2] / 'notebooks' / '02_action_reference.ipynb'


def code():
    nb = json.loads(NB.read_text())
    return '\n'.join(''.join(c['source']) for c in nb['cells']
                     if c['cell_type'] == 'code')


class TestCatalogCell(unittest.TestCase):
    def run_cell(self, returncodes):
        calls = []

        def fake_run(cmd, **_kw):
            calls.append(Path(cmd[-1]).name)
            return SimpleNamespace(returncode=returncodes.get(calls[-1], 0),
                                   stdout='out', stderr='err')

        with mock.patch.object(subprocess, 'run', fake_run):
            exec(code(), {'__name__': '__main__'})
        return calls

    def test_all_three_extractors_run(self):
        self.assertEqual(sorted(self.run_cell({})),
                         ['extract_action_catalog.py', 'extract_action_verbs.py',
                          'extract_qualifier_catalog.py'])

    def test_a_failing_extractor_fails_the_stage(self):
        with self.assertRaises(RuntimeError) as ctx:
            self.run_cell({'extract_qualifier_catalog.py': 1})
        self.assertIn('extract_qualifier_catalog.py', str(ctx.exception))


if __name__ == '__main__':
    unittest.main()
