"""Training rows render to the bytes `aro ask` serves (GitLab #919).

The served side is exported by Swift: `data/served/ask_tools.json` (tool
schemas, each as swift-jinja's `tojson` prints it, and the generated
AVAILABLE TOOLS block) and `golden_render.txt` — a fixed round-2
conversation rendered by swift-jinja from the committed Qwen3 template
(`Tests/AROAskTests/ServedFormatExportTests.swift`). The test here renders
the same conversation the way mlx_lm's trainer renders a row and requires
the same bytes.
"""

import json
import unittest
from pathlib import Path

import config
import paths
import served_format as sf

NB = Path(__file__).resolve().parents[2] / 'notebooks'
EXPORT = sf.load_export()
# Any cached Qwen3 tokenizer will do: the family shares one template and one
# vocabulary, so the 0.6B stands in for the 8B student without a download.
QWEN3_SNAPSHOT = Path(config.local_model_path('mlx-community/Qwen3-0.6B-4bit'))

GOLDEN_PROMPT = """You are a test prompt.

AVAILABLE TOOLS (stale):
  read_file(path)

ANSWERING
- Be brief."""

# The conversation ServedFormatExportTests.goldenConversation renders, in the
# shapes the training data actually arrives in: NB12's inline call with no
# newlines and its "Tool result (x):" user turn.
GOLDEN_ROWS = [
    {'role': 'system', 'content': GOLDEN_PROMPT},
    {'role': 'user', 'content': "Fix main.aro — it says “Expected '>'”."},
    {'role': 'assistant', 'content': 'Let me check it.\n<tool_call>{"name": "aro_check", '
                                     '"arguments": {"path": "./App/main.aro"}}</tool_call>'},
    {'role': 'user', 'content': "Tool result (aro_check):\nmain.aro:3:38: error: "
                                "Expected '>', but got +\nÄnderung nötig."},
]


def cells(name):
    nb = json.loads((NB / name).read_text())
    return '\n'.join(''.join(c['source']) for c in nb['cells'] if c['cell_type'] == 'code')


class TestExport(unittest.TestCase):

    def test_export_is_the_served_registry(self):
        names = sf.tool_names()
        self.assertEqual(len(names), len(set(names)))
        self.assertEqual(names, sorted(names), 'registry order is by name')
        for builtin in ('aro_check', 'edit_file', 'read_file', 'write_file', 'aro_knowledge'):
            self.assertIn(builtin, names)

    def test_tojson_lines_are_what_swift_prints(self):
        self.assertEqual(len(EXPORT['tools_json']), len(EXPORT['tools']))
        for tool, line in zip(EXPORT['tools'], EXPORT['tools_json']):
            with self.subTest(tool=tool['function']['name']):
                self.assertEqual(sf.swift_tojson(tool), line)

    def test_edit_file_arguments_are_the_registry_names(self):
        edit = next(t for t in EXPORT['tools'] if t['function']['name'] == 'edit_file')
        props = edit['function']['parameters']['properties']
        self.assertIn('old_string', props)
        self.assertIn('new_string', props)

    def test_a_wrong_version_is_refused(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / 'x.json'
            p.write_text(json.dumps(dict(EXPORT, export_version=99)))
            with self.assertRaises(sf.ServedFormatError):
                sf.load_export(p)


class TestGolden(unittest.TestCase):
    """Python renders the conversation Swift rendered: same bytes."""

    def test_training_render_equals_the_swift_golden(self):
        golden = (paths.SERVED_DIR / 'golden_render.txt').read_text()
        rendered = sf.render_text(sf.render_served(GOLDEN_ROWS), add_generation_prompt=True)
        self.assertEqual(rendered, golden)

    def test_passing_tools_to_the_trainer_would_not_match(self):
        """Why the section is pre-rendered: transformers' tojson is not swift-jinja's."""
        msgs = sf.render_served(GOLDEN_ROWS)
        plain = dict(msgs[0], content=sf.substitute_tool_section(
            GOLDEN_PROMPT, EXPORT['available_tools_block']))
        via_tools = sf.render_text([plain] + msgs[1:], add_generation_prompt=True,
                                   tools=EXPORT['tools'])
        golden = (paths.SERVED_DIR / 'golden_render.txt').read_text()
        self.assertNotEqual(via_tools, golden)
        # ... and the ONLY difference is the per-tool JSON lines.
        for tool, line in zip(EXPORT['tools'], EXPORT['tools_json']):
            via_tools = via_tools.replace(json.dumps(tool, ensure_ascii=False), line, 1)
        self.assertEqual(via_tools, golden)

    def test_first_turn_is_a_prefix_of_round_two(self):
        msgs = sf.render_served(GOLDEN_ROWS)
        first = sf.render_text(msgs[:2], add_generation_prompt=True)
        golden = (paths.SERVED_DIR / 'golden_render.txt').read_text()
        self.assertTrue(golden.startswith(first))


class TestRenderServed(unittest.TestCase):

    def test_inline_call_becomes_tool_calls_and_result_becomes_role_tool(self):
        msgs = sf.render_served(GOLDEN_ROWS)
        self.assertEqual([m['role'] for m in msgs], ['system', 'user', 'assistant', 'tool'])
        self.assertEqual(msgs[2]['content'], 'Let me check it.')
        self.assertEqual(msgs[2]['tool_calls'][0]['function'],
                         {'name': 'aro_check', 'arguments': '{"path": "./App/main.aro"}'})
        self.assertTrue(msgs[3]['content'].startswith('main.aro:3:38'))

    def test_render_is_idempotent(self):
        once = sf.render_served(GOLDEN_ROWS)
        self.assertEqual(sf.render_served(once), once)

    def test_system_prompt_override_and_insertion(self):
        rows = [{'role': 'user', 'content': 'hi'}, {'role': 'assistant', 'content': 'yo'}]
        msgs = sf.render_served(rows, system_prompt='P')
        self.assertEqual(msgs[0]['role'], 'system')
        self.assertTrue(msgs[0]['content'].startswith('P\n\nAVAILABLE TOOLS'))
        self.assertTrue(sf.has_served_tools_section(msgs[0]['content']))

    def test_malformed_call_is_left_in_the_text(self):
        prose, calls = sf.split_tool_calls('x <tool_call>{not json}</tool_call>')
        self.assertEqual(calls, [])
        self.assertIn('<tool_call>', prose)

    def test_openai_shaped_calls_get_canonical_arguments(self):
        msgs = sf.render_served([{'role': 'assistant', 'content': '', 'tool_calls': [
            {'function': {'name': 'grep', 'arguments': '{"pattern":"x","path":"/a"}'}}]}],
            system_prompt='P')
        self.assertEqual(msgs[1]['tool_calls'][0]['function']['arguments'],
                         '{"path": "/a", "pattern": "x"}')

    def test_substitution_matches_swift_semantics(self):
        block = EXPORT['available_tools_block']
        appended = sf.substitute_tool_section('No section.', block)
        self.assertEqual(appended, 'No section.\n\n' + block + '\n')
        replaced = sf.substitute_tool_section(GOLDEN_PROMPT, block)
        self.assertNotIn('(stale)', replaced)
        self.assertIn('\n\nANSWERING', replaced)
        self.assertEqual(sf.substitute_tool_section(replaced, block), replaced)

    def test_expand_assistant_turns(self):
        msgs = sf.render_served(GOLDEN_ROWS + [{'role': 'assistant', 'content': 'Fixed.'}])
        turns = sf.expand_assistant_turns(msgs)
        self.assertEqual(len(turns), 2)
        self.assertTrue(all(t[-1]['role'] == 'assistant' for t in turns))
        self.assertEqual(turns[-1], msgs)

    def test_has_tool_calls(self):
        self.assertTrue(sf.has_tool_calls({'messages': sf.render_served(GOLDEN_ROWS)}))
        self.assertFalse(sf.has_tool_calls({'messages': [{'role': 'assistant', 'content': 'x'}]}))


class TestPromptContract(unittest.TestCase):

    def test_the_shipped_prompt_carries_the_generated_catalogue(self):
        prompt = config.build_system_prompt({})
        self.assertIn(EXPORT['available_tools_block'], prompt)
        self.assertNotIn('edit_file(path, old, new)', prompt)
        # aro ask's substitution leaves it unchanged: one list, never two.
        self.assertEqual(sf.substitute_tool_section(prompt, EXPORT['available_tools_block']),
                         prompt)

    def test_training_prompt_is_the_served_system_turn(self):
        self.assertEqual(config.training_system_prompt({}),
                         sf.served_system_content(config.build_system_prompt({})))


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
        self.assertEqual(tok.chat_template, sf.template_source(),
                         'the committed template is the student family\'s template')
        msgs = sf.render_served(GOLDEN_ROWS + [{'role': 'assistant', 'content': 'Fixed.'}])
        self.assertEqual(tok.apply_chat_template(msgs, tokenize=False), sf.render_text(msgs))


if __name__ == '__main__':
    unittest.main()
