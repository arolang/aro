"""The first served turn as a release budget, and the catalogue switch (GitLab #937).

The first turn was ~6–7k tokens before the user said anything; the same prefix
is prepended to every training row. These pin the switch that takes the
catalogues out of the prompt (an experiment, off by default), the
`first_turn_tokens` budget in the release gate, and its wiring into NB27.
"""
import json
import os
import unittest
from pathlib import Path
from unittest import mock

import config
import release_gate
import served_prefix

TRAIN = Path(__file__).resolve().parents[2]


class TestCatalogueSwitch(unittest.TestCase):

    def test_default_keeps_the_catalogues(self):
        # The trained prompt is unchanged until the experiment says otherwise.
        self.assertTrue(config.PROMPT_INCLUDES_CATALOGUES)
        self.assertEqual(config.build_system_prompt({}),
                         config.build_system_prompt({}, include_catalogues=True))
        self.assertIn('COMPUTE QUALIFIERS — a CLOSED set', config.build_system_prompt({}))

    def test_without_catalogues_the_prompt_points_at_the_tools(self):
        lean = config.build_system_prompt({}, include_catalogues=False)
        full = config.build_system_prompt({}, include_catalogues=True)
        self.assertLess(len(lean), len(full) - 1500)
        self.assertIn('list_actions', lean)
        self.assertIn('CLOSED', lean)
        self.assertNotIn('Verb=aliases:prepositions', lean)
        # Everything else is the same prompt.
        self.assertIn('TOOLS\nA tool runs ONLY', lean)
        self.assertIn('ANSWERING', lean)


class _FakeTokenizer:
    """One token per whitespace-separated word; renders tools as a block."""

    def apply_chat_template(self, msgs, tools=None, tokenize=False,
                            add_generation_prompt=True, chat_template=None):
        text = ' '.join(m['content'] for m in msgs)
        if tools:
            text += ' ' + ' '.join(json.dumps(t) for t in tools)
        return text + ' <gen>'

    def __call__(self, text, add_special_tokens=False):
        return {'input_ids': text.split()}


class TestMeasurement(unittest.TestCase):

    def test_counts_split_into_prompt_and_tools(self):
        request = {'messages': [{'role': 'system', 'content': 'a b c'},
                                {'role': 'user', 'content': 'd', 'name': None}],
                   'tools': [{'type': 'function', 'function': {'name': 'x'}}]}
        counts = served_prefix.first_turn_tokens(_FakeTokenizer(), request)
        self.assertEqual(counts['system_prompt_tokens'], 3)
        self.assertEqual(counts['tools'], 1)
        self.assertEqual(counts['first_turn_tokens'],
                         counts['tool_schema_tokens'] + 5)   # a b c d <gen>


class TestBudget(unittest.TestCase):

    def _sweep(self, tokens):
        s = release_gate._synthetic_sweep(60, with_code=50, syntax_pass=45)
        if tokens is not None:
            s['first_turn_tokens'] = tokens
        return s

    def test_growth_is_refused(self):
        report = release_gate.evaluate(self._sweep(4600), self._sweep(4000),
                                       baseline_version='1.2.0')
        self.assertEqual(report.budgets['first_turn_tokens']['verdict'], 'GREW')
        self.assertTrue(any('first_turn_tokens grew' in b for b in report.breaches))

    def test_over_budget_is_reported_not_enforced_by_default(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop('ARO_ENFORCE_TOKEN_BUDGET', None)
            report = release_gate.evaluate(self._sweep(4000), self._sweep(4100),
                                           baseline_version='1.2.0')
        self.assertEqual(report.budgets['first_turn_tokens']['verdict'], 'over budget')
        self.assertFalse(any('first_turn' in b for b in report.breaches))

    def test_over_budget_refuses_when_enforced(self):
        with mock.patch.dict(os.environ, {'ARO_ENFORCE_TOKEN_BUDGET': '1'}):
            report = release_gate.evaluate(self._sweep(4000), None)
        self.assertTrue(any('over the budget' in b for b in report.breaches))

    def test_a_dropped_measurement_is_refused(self):
        report = release_gate.evaluate(self._sweep(None), self._sweep(4000),
                                       baseline_version='1.2.0')
        self.assertEqual(report.budgets['first_turn_tokens']['verdict'], 'missing')
        self.assertFalse(report.passed)

    def test_the_budget_is_in_the_report(self):
        report = release_gate.evaluate(self._sweep(2900), None)
        self.assertEqual(report.to_dict()['budgets']['first_turn_tokens']['verdict'],
                         'within budget')


class TestNotebookWiring(unittest.TestCase):

    def test_nb27_measures_the_served_prefix_before_the_gate(self):
        nb = json.loads((TRAIN / 'notebooks' / '27_package.ipynb').read_text())
        cell = next(c for c in nb['cells'] if c.get('id') == 'promotion-gate')
        src = ''.join(cell['source'])
        self.assertLess(src.index("_quant_metrics['first_turn_tokens']"),
                        src.index('_release_report = release_gate.evaluate('))
        self.assertIn('_served_prefix.measure(QUANT_DIR)', src)


if __name__ == '__main__':
    unittest.main()
