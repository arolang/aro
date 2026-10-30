"""Median and p90 latency per job as release metrics (GitLab #942).

Every inference change filed with the audit — prefix cache, streaming,
residency, prompt size — needs a number before and after. The release gate
records per-job latency next to the pass rates and refuses a release whose p90
grew by more than the tolerance on enough prompts.
"""
import json
import unittest
from pathlib import Path

import release_gate

TRAIN = Path(__file__).resolve().parents[2]


def _sweep(times, job='write'):
    return {'total': len(times), 'results': [
        {'id': f'p{i}', 'cat': job, 'replied': True, 'elapsed_s': t}
        for i, t in enumerate(times)]}


class TestLatency(unittest.TestCase):

    def test_median_and_p90_per_job(self):
        sweep = _sweep([float(i) for i in range(1, 11)])
        sweep['results'].append({'id': 'q', 'job': 'answer', 'elapsed_s': 3.0})
        lat = release_gate.latency_by_job(sweep)
        self.assertEqual(lat['write'], {'n': 10, 'median_s': 5.5, 'p90_s': 9.0})
        self.assertEqual(lat['answer']['n'], 1)

    def test_rows_without_timing_are_skipped(self):
        self.assertEqual(release_gate.latency_by_job({'results': [{'cat': 'x'}]}), {})

    def test_a_slower_p90_refuses(self):
        report = release_gate.evaluate(_sweep([10.0] * 12), _sweep([5.0] * 12),
                                       baseline_version='1.2.0')
        self.assertEqual(report.budgets['latency']['write']['verdict'], 'SLOWER')
        self.assertTrue(any('p90 latency grew' in b for b in report.breaches))

    def test_within_tolerance_passes(self):
        report = release_gate.evaluate(_sweep([5.5] * 12), _sweep([5.0] * 12),
                                       baseline_version='1.2.0')
        self.assertEqual(report.budgets['latency']['write']['verdict'],
                         'slower, within tolerance')
        self.assertFalse(any('latency' in b for b in report.breaches))

    def test_too_few_prompts_is_not_a_verdict(self):
        report = release_gate.evaluate(_sweep([10.0] * 3), _sweep([1.0] * 3),
                                       baseline_version='1.2.0')
        self.assertFalse(any('latency' in b for b in report.breaches))

    def test_history_keeps_what_the_next_release_compares(self):
        sweep = _sweep([1.0, 2.0])
        sweep['first_turn_tokens'] = 3832
        entry = release_gate.history_entry('1.3.0', sweep)
        _, stored = release_gate.previous_release([entry])
        self.assertEqual(stored['first_turn_tokens'], 3832)
        self.assertEqual(release_gate.latency_by_job(stored)['write']['n'], 2)

    def test_nb27_times_every_prompt(self):
        nb = json.loads((TRAIN / 'notebooks' / '27_package.ipynb').read_text())
        cell = next(c for c in nb['cells'] if c.get('id') == 'promotion-gate')
        src = ''.join(cell['source'])
        self.assertIn("'elapsed_s': round(_elapsed, 3)", src)
        self.assertLess(src.index('_t_start = _time.monotonic()'), src.index('_raw = generate_fn('))


if __name__ == '__main__':
    unittest.main()
