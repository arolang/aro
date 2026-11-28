"""Training rows render to the bytes `aro ask` serves (GitLab #919).

The served side is exported from the CLI: `data/served/ask_tools.json` comes
from `aro ask --dump-request` and `ToolScope.namedByRequest`
(`scripts/export_served_tools.py`). The byte-level contract is the one
`Tests/AROAskTests/ChatTemplateParityTests` holds the Swift renderer to:
`Fixtures/qwen3_parity_expected.txt`. The trainer must render the same
conversation to the same bytes.
"""

import json
import shutil
import importlib.util
import unittest
from pathlib import Path

import config
import export_served_tools as est
import paths
import served_format as sf

ROOT = Path(__file__).resolve().parents[3]
NB = ROOT / 'Train' / 'notebooks'
FIXTURES = ROOT / 'Tests' / 'AROAskTests' / 'Fixtures'
EXPORT = sf.load_export()
QWEN3_SNAPSHOT = Path(config.local_model_path('mlx-community/Qwen3-0.6B-4bit'))

# NB12's shapes: the inline call with no newlines, the "Tool result (x):" turn.
ROWS = [
    {'role': 'system', 'content': 'You are a test prompt.'},
    {'role': 'user', 'content': "Fix main.aro — it says “Expected '>'”."},
    {'role': 'assistant', 'content': 'Let me check it.\n<tool_call>{"name": "aro_check", '
                                     '"arguments": {"path": "./App/main.aro"}}</tool_call>'},
    {'role': 'user', 'content': "Tool result (aro_check):\nmain.aro:3:38: error: "
                                "Expected '>', but got +\nÄnderung nötig."},
]


def cells(name):
    nb = json.loads((NB / name).read_text())
    return '\n'.join(''.join(c['source']) for c in nb['cells'] if c['cell_type'] == 'code')


def _aro():
    return est.resolve_aro()


class TestExport(unittest.TestCase):

    def test_export_shape(self):
        names = sf.tool_names()
        self.assertEqual(len(names), len(set(names)))
        self.assertEqual(names, sorted(names), 'registry order is by name')
        self.assertLessEqual(set(EXPORT['core']), set(names))
        for core in ('aro_check', 'edit_file', 'read_file', 'write_file'):
            self.assertIn(core, EXPORT['core'])

    def test_relevance_table_is_the_swift_one(self):
        self.assertEqual(EXPORT['named_by_request'], est.named_by_request())

    def test_edit_file_arguments_are_the_registry_names(self):
        edit = next(t for t in EXPORT['tools'] if t['function']['name'] == 'edit_file')
        props = edit['function']['parameters']['properties']
        self.assertIn('old_string', props)
        self.assertIn('new_string', props)

    def test_a_wrong_version_is_refused(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / 'x.json'
            p.write_text(json.dumps(dict(EXPORT, export_version=1)))
            with self.assertRaises(sf.ServedFormatError):
                sf.load_export(p)

    @unittest.skipUnless(_aro(), 'no `aro` binary available')
    def test_export_matches_what_the_cli_serves(self):
        self.assertEqual(est.main(['--check']), 0)


class TestRelevance(unittest.TestCase):
    """ToolScope.relevant, applied to a row's user turns."""

    def names(self, turns):
        return [t['function']['name'] for t in sf.tools_for(turns)]

    def test_a_plain_request_gets_the_core(self):
        self.assertEqual(self.names(['Write a hello world app.']), EXPORT['core'])

    def test_naming_a_subject_attaches_its_tool_for_the_rest_of_the_conversation(self):
        self.assertIn('generate_docs', self.names(['Write the README.']))
        later = self.names(['Write the README.', 'Now fix main.aro.'])
        self.assertIn('generate_docs', later)
        self.assertEqual(later, sorted(later))


class TestParityWithTheSwiftRenderer(unittest.TestCase):

    def test_template_is_the_one_the_cli_is_tested_against(self):
        self.assertEqual(sf.template_source(),
                         (FIXTURES / 'qwen3_chat_template.jinja').read_text())

    @unittest.skipUnless(importlib.util.find_spec('transformers') is not None,

                         'transformers is not installed (train:unit installs only pytest and PyYAML)')

    def test_trainer_renders_the_parity_conversation_byte_for_byte(self):
        """The conversation of make_parity_fixture.py, through this module."""
        tools = [json.loads(json.dumps(t, sort_keys=True)) for t in [
            {'type': 'function', 'function': {
                'name': 'read_file',
                'description': 'Read a file — with line numbers.\nUse offset for long files.',
                'parameters': {'type': 'object', 'properties': {
                    'path': {'type': 'string', 'description': 'Workspace-relative path'},
                    'offset': {'type': 'integer', 'minimum': 1}},
                    'required': ['path']}}},
            {'type': 'function', 'function': {
                'name': 'aro_check', 'description': 'Check ARO code.',
                'parameters': {'type': 'object', 'properties': {'path': {'type': 'string'}},
                               'required': ['path']}}},
        ]]
        msgs = sf.render_served([
            {'role': 'system', 'content': 'You are a test assistant.'},
            {'role': 'user', 'content': 'Fix main.aro'},
            {'role': 'assistant', 'content': 'Let me read the file.', 'tool_calls': [
                {'id': 'call_0', 'type': 'function',
                 'function': {'name': 'read_file', 'arguments': '{"path": "main.aro"}'}}]},
            {'role': 'tool', 'tool_call_id': 'call_0', 'content': '1\t(Demo: Example) {'},
        ], tools=tools)
        expected = (FIXTURES / 'qwen3_parity_expected.txt').read_text()
        self.assertEqual(sf.render_text(msgs, add_generation_prompt=True), expected)

    @unittest.skipUnless(importlib.util.find_spec('transformers') is not None,

                         'transformers is not installed (train:unit installs only pytest and PyYAML)')

    def test_prebaked_equals_passing_sorted_tools_to_the_template(self):
        msgs = sf.render_served(ROWS)
        tools = sf.tools_for([m['content'] for m in msgs if m['role'] == 'user'])
        plain = [dict(msgs[0], content='You are a test prompt.')] + msgs[1:]
        sorted_tools = [json.loads(json.dumps(t, sort_keys=True)) for t in tools]
        self.assertEqual(sf.render_text(msgs, add_generation_prompt=True),
                         sf.render_text(plain, add_generation_prompt=True, tools=sorted_tools))


class TestRenderServed(unittest.TestCase):

    def test_inline_call_becomes_tool_calls_and_result_becomes_role_tool(self):
        msgs = sf.render_served(ROWS)
        self.assertEqual([m['role'] for m in msgs], ['system', 'user', 'assistant', 'tool'])
        self.assertEqual(msgs[2]['content'], 'Let me check it.')
        self.assertEqual(msgs[2]['tool_calls'][0]['function'],
                         {'name': 'aro_check', 'arguments': '{"path": "./App/main.aro"}'})
        self.assertTrue(msgs[3]['content'].startswith('main.aro:3:38'))
        self.assertTrue(sf.has_served_tools_section(msgs[0]['content']))

    def test_render_is_idempotent(self):
        once = sf.render_served(ROWS)
        self.assertEqual(sf.render_served(once), once)

    def test_malformed_call_is_left_in_the_text(self):
        prose, calls = sf.split_tool_calls('x <tool_call>{not json}</tool_call>')
        self.assertEqual(calls, [])
        self.assertIn('<tool_call>', prose)

    def test_expand_assistant_turns(self):
        msgs = sf.render_served(ROWS + [{'role': 'assistant', 'content': 'Fixed.'}])
        turns = sf.expand_assistant_turns(msgs)
        self.assertEqual(len(turns), 2)
        self.assertEqual(turns[-1], msgs)

    def test_has_tool_calls(self):
        self.assertTrue(sf.has_tool_calls({'messages': sf.render_served(ROWS)}))
        self.assertFalse(sf.has_tool_calls({'messages': [{'role': 'assistant', 'content': 'x'}]}))


class TestPromptContract(unittest.TestCase):

    def test_prompt_signatures_come_from_the_served_schemas(self):
        prompt = config.build_system_prompt({})
        self.assertIn(sf.tool_signatures()['edit_file'], prompt)
        self.assertIn('edit_file(new_string, old_string, path)', prompt)
        self.assertNotIn('edit_file(path, old, new)', prompt)

    def test_training_prompt_is_the_served_system_turn(self):
        self.assertEqual(config.training_system_prompt({}),
                         sf.served_system_content(config.build_system_prompt({})))

    def test_the_cli_serves_the_prompt_the_export_saw(self):
        import hashlib
        self.assertEqual(hashlib.sha256(config.build_system_prompt({}).encode()).hexdigest()[:16],
                         EXPORT['system_prompt_sha16'],
                         'build_system_prompt changed since the export: run '
                         'sync_served_prompt.py, rebuild aro, export_served_tools.py')


class TestWiring(unittest.TestCase):

    def test_every_student_path_stage_renders_served_rows(self):
        for name in ('17_dataset_assembly.ipynb', '22_distillation.ipynb',
                     '23_material_finetune.ipynb', '24_thinking_finetune.ipynb',
                     '25_conversation_finetune.ipynb'):
            with self.subTest(notebook=name):
                self.assertIn('render_served(', cells(name))

    def test_multi_turn_rows_are_expanded_per_assistant_turn(self):
        for name in ('17_dataset_assembly.ipynb', '25_conversation_finetune.ipynb'):
            with self.subTest(notebook=name):
                self.assertIn('expand_assistant_turns(', cells(name))


@unittest.skipUnless((QWEN3_SNAPSHOT / 'tokenizer_config.json').exists(),
                     'Qwen3 tokenizer not cached')
class TestRealTokenizer(unittest.TestCase):
    """The tokenizer mlx_lm trains with renders rows exactly like render_text."""

    def test_apply_chat_template_matches(self):
        from transformers import AutoTokenizer
        tok = AutoTokenizer.from_pretrained(str(QWEN3_SNAPSHOT))
        self.assertEqual(tok.chat_template, sf.template_source())
        msgs = sf.render_served(ROWS + [{'role': 'assistant', 'content': 'Fixed.'}])
        self.assertEqual(tok.apply_chat_template(msgs, tokenize=False), sf.render_text(msgs))


if __name__ == '__main__':
    unittest.main()
