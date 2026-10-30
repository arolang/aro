"""The served-path evaluator: `aro ask` itself, sandboxed, graded (GitLab #931).

No model and no real binary: the `aro ask` invocation is replaced by a fake
runner that behaves the way the binary does — prints the `--json` payload,
writes files into its working directory — so what is tested is everything
around it: the command line, the sandbox, the install link, the parsing, the
grading of reply / workspace / trajectory, and the fallback that must never
pass for a served score.
"""

import json
import os
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import functional_eval as fe
import release_gate
import served_eval as se


def fake_aro_ask(reply='', trajectory=None, write=None, mode='json', code=0, seen=None):
    """A stand-in for `subprocess.run([aro, 'ask', …])`."""
    def run(cmd, cwd=None, env=None, **kw):
        if seen is not None:
            installed = Path(env['HF_HOME']) / se.sanitized_model_dir_name(se.DEFAULT_MODEL_ID)
            seen.append({'cmd': cmd, 'cwd': cwd, 'env': env,
                         'dir_is_link': installed.is_symlink(),
                         'file_is_link': (installed / 'config.json').is_symlink()})
        for name, content in (write or {}).items():
            Path(cwd, name).write_text(content)
        out = (json.dumps({'reply': reply, 'trajectory': trajectory or [],
                           'repairs': [{'attempt': 1}], 'telemetry': {'turns': 2}})
               if mode == 'json' else reply)
        return SimpleNamespace(stdout=out, stderr='turns 1', returncode=code)
    return run


class EvaluatorTestBase(unittest.TestCase):
    def setUp(self):
        import tempfile
        self.tmp = tempfile.TemporaryDirectory()
        self.model = Path(self.tmp.name) / 'model'
        self.model.mkdir()
        (self.model / 'config.json').write_text('{}')
        (self.model / 'model.safetensors').write_text('w')
        se.ask_help.cache_clear()
        patcher = mock.patch.object(se, 'ask_help', return_value='  --json  one-shot')
        patcher.start()
        self.addCleanup(patcher.stop)

    def tearDown(self):
        self.tmp.cleanup()

    def evaluator(self, runner, mode='json', **kw):
        return se.ServedPathEvaluator(self.model, aro='/fake/aro', mode=mode,
                                      _runner=runner, quiet=True, **kw)


class TestModeResolution(unittest.TestCase):
    def setUp(self):
        se.ask_help.cache_clear()

    def test_json_when_the_binary_has_it(self):
        with mock.patch.object(se, 'ask_help', return_value='  --json   one-shot'):
            self.assertEqual(se.resolve_mode('/aro'), ('json', ''))

    def test_fallback_is_mlx_and_says_so(self):
        with mock.patch.object(se, 'ask_help', return_value='--yes --stats'), \
                mock.patch.dict(os.environ, {se.MODE_ENV: ''}):
            mode, note = se.resolve_mode('/aro')
        self.assertEqual(mode, 'mlx')
        self.assertIn('NOT measured', note)

    def test_asking_for_json_from_a_binary_without_it_is_an_error(self):
        with mock.patch.object(se, 'ask_help', return_value=''):
            with self.assertRaises(RuntimeError):
                se.resolve_mode('/aro', 'json')

    def test_text_mode_is_opt_in(self):
        with mock.patch.object(se, 'ask_help', return_value=''):
            self.assertEqual(se.resolve_mode('/aro', 'text')[0], 'text')


class TestJSONParsing(unittest.TestCase):
    def test_canonical_payload(self):
        p = se.parse_json_reply(json.dumps({
            'reply': 'done', 'trajectory': [{'tool': 'aro_check', 'arguments': {'path': '.'},
                                             'ok': True, 'result': 'ok'}],
            'repairs': 2, 'telemetry': {'turns': 3}}))
        self.assertEqual(p['reply'], 'done')
        self.assertEqual(p['trajectory'][0]['tool'], 'aro_check')
        self.assertEqual(p['repairs'], 2)

    def test_openai_style_steps_and_a_log_line_before_the_object(self):
        out = 'loading model…\n' + json.dumps({
            'answer': 'x', 'tool_calls': [{'function': {'name': 'write_file',
                                                        'arguments': '{"path": "main.aro"}'},
                                           'error': None}]})
        p = se.parse_json_reply(out)
        self.assertEqual(p['reply'], 'x')
        self.assertEqual(p['trajectory'][0], {'tool': 'write_file',
                                              'arguments': {'path': 'main.aro'},
                                              'ok': True, 'result': ''})

    def test_no_object_raises(self):
        with self.assertRaises(ValueError):
            se.parse_json_reply('Error: model not found')


class TestEvaluator(EvaluatorTestBase):
    def test_command_line_and_sandbox(self):
        seen = []
        ev = self.evaluator(fake_aro_ask(reply='hi', seen=seen))
        ev({'id': 't', 'prompt': 'Write it', 'fixtures': {'data.txt': 'a\n'}})
        call = seen[0]
        self.assertEqual(call['cmd'][:4], ['/fake/aro', 'ask', '--yes', '--no-mcp'])
        self.assertIn('--json', call['cmd'])
        self.assertEqual(call['cmd'][-1], 'Write it')
        env = call['env']
        self.assertNotEqual(env['HOME'], str(Path.home()))
        self.assertTrue(env['HOME'].startswith(str(Path(call['cwd']).parent)))
        self.assertEqual(env['ARO_BIN'], '/fake/aro')
        self.assertNotIn('ARO_SYSTEM_PROMPT_FILE', env,
                         'the served path must resolve its own prompt')
        # Per-file links, never one link to the directory (the MLX loader
        # would not follow it and find no weights).
        self.assertFalse(call['dir_is_link'])
        self.assertTrue(call['file_is_link'])
        self.assertEqual(Path(call['cwd']).name, 'project')

    def test_sandbox_is_removed(self):
        seen = []
        self.evaluator(fake_aro_ask(seen=seen))({'prompt': 'x'})
        self.assertFalse(Path(seen[0]['cwd']).exists())

    def test_explicit_system_prompt_uses_the_cli_override(self):
        seen = []
        self.evaluator(fake_aro_ask(seen=seen), system_prompt='/p.txt')({'prompt': 'x'})
        self.assertEqual(seen[0]['env']['ARO_SYSTEM_PROMPT_FILE'], '/p.txt')

    def test_workspace_holds_what_the_agent_wrote_not_the_seed(self):
        prog = '(Application-Start: A) {\n    Log "hi" to the <console>.\n}\n'
        out = self.evaluator(fake_aro_ask(write={'main.aro': prog, '.context': 'x'}))(
            {'prompt': 'x', 'files': {'openapi.yaml': 'openapi: 3.0.3\n'}})
        self.assertEqual(out['workspace'], {'main.aro': prog})
        self.assertEqual(out['mode'], 'json')
        self.assertEqual(out['repairs'], [{'attempt': 1}])

    def test_a_failing_invocation_is_recorded(self):
        ev = self.evaluator(fake_aro_ask(code=1))
        out = ev({'prompt': 'x'})
        self.assertTrue(out['error'].startswith('exit 1'))
        self.assertEqual(ev.failures, 1)

    def test_text_mode_has_no_trajectory(self):
        out = self.evaluator(fake_aro_ask(reply='plain answer', mode='text'), mode='text')(
            {'prompt': 'x'})
        self.assertEqual(out['reply'], 'plain answer')
        self.assertIsNone(out['trajectory'])
        self.assertIn('--stats', self.evaluator(fake_aro_ask(), mode='text').command('p'))

    def test_mlx_fallback_uses_the_callers_generator(self):
        ev = self.evaluator(None, mode='mlx', fallback_generate=lambda p: f'echo {p}')
        self.assertFalse(ev.served)
        out = ev({'prompt': 'hi'})
        self.assertEqual((out['reply'], out['mode']), ('echo hi', 'mlx'))


class TestGradingThroughTheServedPath(EvaluatorTestBase):
    PROG = '(Application-Start: A) {\n    Log "Hello, ARO." to the <console>.\n    ' \
           'Return an <OK: status> for the <startup>.\n}\n'

    def _row(self, task, runner):
        with mock.patch.object(fe, 'run_program', return_value=('ok', 'Hello, ARO.\n')):
            _, rows = fe.run_benchmark([task], self.evaluator(runner))
        return rows[0]

    def test_program_written_to_disk_counts_as_the_answer(self):
        task = {'id': 'w', 'job': 'write', 'prompt': 'p', 'expected_output': 'Hello, ARO.'}
        row = self._row(task, fake_aro_ask(reply='I wrote main.aro.',
                                           write={'main.aro': self.PROG}))
        self.assertTrue(row['passed'], row['reason'])
        self.assertEqual(row['mode'], 'json')

    def test_tools_task_needs_a_check_after_the_last_edit(self):
        task = {'id': 't', 'job': 'tools', 'grade_by': 'tool_trajectory', 'prompt': 'p',
                'must_call': [['aro_check', 'aro_run']], 'expected_output': 'Hello, ARO.'}
        good = [{'tool': 'write_file', 'ok': True}, {'tool': 'aro_check', 'ok': True}]
        late = [{'tool': 'aro_check', 'ok': True}, {'tool': 'edit_file', 'ok': True}]
        self.assertTrue(self._row(task, fake_aro_ask(trajectory=good,
                                                     write={'main.aro': self.PROG}))['passed'])
        row = self._row(task, fake_aro_ask(trajectory=late, write={'main.aro': self.PROG}))
        self.assertFalse(row['passed'])
        self.assertIn('after its last check', row['reason'])
        row = self._row(task, fake_aro_ask(trajectory=[{'tool': 'write_file', 'ok': True}],
                                           write={'main.aro': self.PROG}))
        self.assertIn('never called', row['reason'])

    def test_tools_task_without_a_trajectory_is_unmeasured_not_failed(self):
        task = {'id': 't', 'job': 'tools', 'grade_by': 'tool_trajectory', 'prompt': 'p'}
        r = fe.grade(task, self.PROG)
        self.assertIsNone(r['passed'])

    def test_question_is_graded_on_the_prose(self):
        task = {'id': 'q', 'job': 'question', 'grade_by': 'doc_qa', 'prompt': 'p',
                'must_include': [['avg', 'average']], 'must_not_include': ['round']}
        _, rows = fe.run_benchmark([task], lambda p: 'Use the `average` qualifier.')
        self.assertTrue(rows[0]['passed'], rows[0]['reason'])


class TestRowsForTheGate(unittest.TestCase):
    FN = [{'id': 'a', 'job': 'write', 'passed': True},
          {'id': 'b', 'job': 'fix', 'passed': False},
          {'id': 'c', 'job': 'tools', 'passed': None}]

    def test_served_rows_and_model_rows_never_share_an_id_or_a_flag(self):
        served = se.served_rows(self.FN, 'json')
        model = se.served_rows(self.FN, 'mlx')
        self.assertEqual([r['id'] for r in served], ['served:a', 'served:b'])
        self.assertTrue(all('served_pass' in r and 'model_pass' not in r for r in served))
        self.assertEqual([r['id'] for r in model], ['model:a', 'model:b'])
        self.assertTrue(all('model_pass' in r and 'served_pass' not in r for r in model))

    def test_per_job_served_metrics(self):
        sweep = {'results': se.served_rows(self.FN, 'json')}
        m = release_gate.METRICS_BY_NAME
        self.assertEqual(release_gate.rate(sweep, m['served_pass_rate']), 0.5)
        self.assertEqual(release_gate.rate(sweep, m['served_write_pass_rate']), 1.0)
        self.assertEqual(release_gate.rate(sweep, m['served_fix_pass_rate']), 0.0)
        self.assertIsNone(release_gate.rate(sweep, m['served_tools_pass_rate']))

    def test_served_regression_refuses_and_model_regression_only_notes(self):
        n = 60
        base = {'results': [{'id': f'served:{i}', 'job': 'write', 'served_pass': True}
                            for i in range(n)]
                + [{'id': f'model:{i}', 'job': 'write', 'model_pass': True} for i in range(n)]}
        cand = {'results': [{'id': f'served:{i}', 'job': 'write', 'served_pass': i >= 20}
                            for i in range(n)]
                + [{'id': f'model:{i}', 'job': 'write', 'model_pass': i >= 20}
                   for i in range(n)]}
        rep = release_gate.evaluate(cand, base, baseline_version='1')
        self.assertTrue(any(b.startswith('served_pass_rate regressed') for b in rep.breaches))
        self.assertFalse(any(b.startswith('model_pass_rate') for b in rep.breaches))
        self.assertTrue(rep.metrics['model_pass_rate']['notes'])

    def test_skew_report(self):
        s = se.skew_report({'pass_rate': {'rate': 0.5}, 'by_job': {'write': {'rate': 0.6}}},
                           {'pass_rate': {'rate': 0.7}, 'by_job': {'write': {'rate': 0.8}}})
        self.assertAlmostEqual(s['overall']['gap'], -0.2)
        self.assertAlmostEqual(s['by_job']['write']['gap'], -0.2)
        self.assertIn('write', se.format_skew(s))


class TestMcNemarSizing(unittest.TestCase):
    def test_release_suite_size_is_what_the_paired_test_needs(self):
        import eval_stats
        n = fe.RELEASE_TASKS_PER_JOB
        self.assertLessEqual(eval_stats.mcnemar_required_n(0.05, 0.08), n)
        self.assertLessEqual(eval_stats.mcnemar_required_n(0.07, 0.15), n)
        self.assertGreater(eval_stats.mcnemar_required_n(0.05, 0.10), n)
        self.assertEqual(eval_stats.mcnemar_required_n(0.1, 0.05), float('inf'))


if __name__ == '__main__':
    unittest.main()
