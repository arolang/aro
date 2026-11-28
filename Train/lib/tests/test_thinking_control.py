"""Thinking mode is trained on purpose, with the switch aro ask sends (GitLab #926)."""

import json
import re
import importlib.util
import unittest
from pathlib import Path

import served_format as sf
import thinking_control as tc

ROOT = Path(__file__).resolve().parents[3]
NB = ROOT / 'Train' / 'notebooks'

REAL_TRACE = ('<think>\nThe user asked for a handler. I wrote `Log "x" to <console>` and '
              'aro check said: main.aro:2:5: error: expected `the`. Articles are optional '
              'but the object needs angle brackets, so the fix is the edit below.\n</think>\n\n'
              '```aro\nLog "x" to the <console>.\n```')
TEMPLATED = ('<think>\nLet me work out the ARO.\n  - `Log` — a EXPORT action. It takes the '
             'preposition `to`.\n  - more\n' + 'x' * 200 + '\n</think>\n\nanswer')


def row(answer, task='code_generation'):
    return {'messages': [{'role': 'system', 'content': 'S'},
                         {'role': 'user', 'content': 'Fix main.aro'},
                         {'role': 'assistant', 'content': answer}],
            'task_type': task}


class TestServeTimeSwitch(unittest.TestCase):

    def test_prefix_is_exactly_what_the_cli_sends(self):
        cli = (ROOT / 'Sources' / 'AROAsk' / 'AskCommand.swift').read_text()
        self.assertIn('"/no_think \\(promptText)"', cli)
        session = (ROOT / 'Sources' / 'AROAsk' / 'AskSession.swift').read_text()
        self.assertIn('content: "/no_think " + orig', session)
        self.assertEqual(tc.NO_THINK_PREFIX, '/no_think ')
        self.assertEqual(sf.NO_THINK_PREFIX, tc.NO_THINK_PREFIX)

    def test_the_bridge_still_ignores_enable_thinking(self):
        # If the backend starts passing enable_thinking, the switch to train
        # changes with it; this test is the reminder.
        backend = (ROOT / 'Sources' / 'AROAsk' / 'Backend' / 'NativeMLXBackend.swift').read_text()
        self.assertNotIn('enable_thinking', backend)


class TestModes(unittest.TestCase):

    def test_real_trace_thinks(self):
        self.assertEqual(tc.row_mode(row(REAL_TRACE)), 'think')

    def test_no_trace_and_templated_trace_do_not(self):
        self.assertEqual(tc.row_mode(row('just the answer')), 'no_think')
        self.assertEqual(tc.row_mode(row(TEMPLATED)), 'no_think')

    def test_policy_strips_a_trace_from_a_one_liner(self):
        r = row(REAL_TRACE, task='repl_one_liner')
        self.assertEqual(tc.row_mode(r), 'no_think')
        out, counts = tc.apply([r], dict(tc.DEFAULT_POLICY, switch_rate=0.0))
        self.assertEqual(counts['trace_stripped'], 1)
        self.assertNotIn('<think>', out[0]['messages'][-1]['content'])

    def test_switch_and_override_rates(self):
        rows = [row('answer %d' % i) for i in range(400)] + [row(REAL_TRACE) for _ in range(400)]
        out, counts = tc.apply(rows)
        self.assertEqual(counts['think'], 400)
        self.assertTrue(40 <= counts['no_think_switched'] - 0 <= 200)
        switched = [r for r in out if r['thinking_mode'] == 'no_think_switched']
        for r in switched:
            user = [m for m in r['messages'] if m['role'] == 'user'][-1]['content']
            self.assertTrue(user.startswith('/no_think '))
            self.assertNotIn('<think>', r['messages'][-1]['content'])
        thinking = [r for r in out if r['thinking_mode'] == 'think']
        self.assertTrue(all('<think>' in r['messages'][-1]['content'] for r in thinking))

    def test_apply_is_idempotent(self):
        once, _ = tc.apply([row(REAL_TRACE), row('a')])
        twice, counts = tc.apply(once)
        self.assertEqual(once, twice)
        self.assertEqual(counts['already_controlled'], len(once))

    def test_drop_templated(self):
        kept, dropped = tc.drop_templated([row(TEMPLATED), row(REAL_TRACE), row('a')])
        self.assertEqual(dropped, 1)
        self.assertEqual(len(kept), 2)


class TestRendering(unittest.TestCase):
    """What the trainer renders for each mode, under the stock template."""

    @unittest.skipUnless(importlib.util.find_spec('transformers') is not None,

                         'transformers is not installed (train:unit installs only pytest and PyYAML)')

    def test_think_and_no_think_render_as_qwen3_does(self):
        think = sf.render_text(row(REAL_TRACE)['messages'])
        self.assertRegex(think, r'<\|im_start\|>assistant\n<think>\nThe user asked')
        no_think = sf.render_text(tc._prefix(tc._strip_trace(row(REAL_TRACE)['messages'])))
        self.assertIn('<|im_start|>user\n/no_think Fix main.aro', no_think)
        self.assertIn('<|im_start|>assistant\n<think>\n\n</think>\n\n```aro', no_think)


class TestReplyStats(unittest.TestCase):

    def test_stall_rate_and_median(self):
        stats = tc.reply_stats(['<think>\nforever', '<think>x</think>\n', 'answer', 'longer answer'])
        self.assertEqual(stats['think_stall_rate'], 0.5)
        self.assertEqual(stats['n'], 4)
        self.assertIsNotNone(stats['median_generated'])


class TestWiring(unittest.TestCase):

    def _src(self, name):
        nb = json.loads((NB / name).read_text())
        return '\n'.join(''.join(c['source']) for c in nb['cells'])

    def test_student_path_applies_the_policy(self):
        for name in ('17_dataset_assembly.ipynb', '22_distillation.ipynb'):
            with self.subTest(notebook=name):
                src = self._src(name)
                self.assertIn('thinking_control.apply(', src)
                self.assertIn('thinking_control.drop_templated(', src)

    def test_nb22_gates_on_stall_rate_and_length(self):
        self.assertIn('thinking_control.reply_stats(', self._src('22_distillation.ipynb'))

    def test_repair_traces_are_a_stage_before_assembly(self):
        meta = self._src('00_META_PIPELINE.ipynb')
        self.assertIn("('14c', '34_thinking_pairs'", meta)
        self.assertLess(meta.index("'34_thinking_pairs'"), meta.index("'17_dataset_assembly'"))
        # NB17 keeps every message-list row with an answer, repair traces
        # included (test_served_format_rows exercises it).
        self.assertIn("m.get('role') == 'assistant'", self._src('17_dataset_assembly.ipynb'))


if __name__ == '__main__':
    unittest.main()
