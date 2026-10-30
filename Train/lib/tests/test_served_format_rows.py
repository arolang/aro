"""NB17 keeps every message-list pair, not only tool-calling ones.

01_init writes its fix and git pairs as `messages` rows with a task_type such
as `debugging`. build_messages() used to return a message list only for
tool_calling and repair_loop:* rows, so those fell through to the
instruction/output path, found neither, and ~1.8k curated pairs were dropped
as empty. The cell is executed in isolation here.
"""

import json
import unittest
from pathlib import Path

NB = Path(__file__).resolve().parents[2] / 'notebooks' / '17_dataset_assembly.ipynb'


def _build_messages():
    """build_messages() and to_chatml() from NB17, without the cell's top level."""
    import ast
    cells = [''.join(c['source']) for c in json.loads(NB.read_text())['cells']]
    src = next(c for c in cells if c.startswith('def build_messages('))
    tree = ast.parse(src)
    keep = [n for n in tree.body
            if isinstance(n, ast.FunctionDef) and n.name in ('build_messages', 'to_chatml')
            or isinstance(n, ast.Import)]
    ns = {'ARO_SYSTEM_PROMPT': 'SERVED PROMPT'}
    exec(compile(ast.Module(body=keep, type_ignores=[]), str(NB), 'exec'), ns)
    return ns


class TestMessageRows(unittest.TestCase):

    def setUp(self):
        self.ns = _build_messages()

    def fix_row(self):
        return {'task_type': 'debugging', 'source': 'NB00_fix', 'messages': [
            {'role': 'system', 'content': 'You are an expert ARO programmer.'},
            {'role': 'user', 'content': 'Fix this ARO code:\n\n```aro\nEmit the <user> to the <x>.\n```'},
            {'role': 'assistant', 'content': '```aro\nEmit a <UserCreated: event> with <user>.\n```'},
        ]}

    def test_a_debugging_message_row_is_kept(self):
        self.assertIsInstance(self.ns['build_messages'](self.fix_row()), list)

    def test_its_system_turn_becomes_the_served_prompt(self):
        row = self.ns['to_chatml'](self.fix_row())
        self.assertIsNotNone(row)
        self.assertEqual(row['messages'][0]['role'], 'system')
        self.assertTrue(row['messages'][0]['content'].startswith('SERVED PROMPT'))
        self.assertNotIn('You are an expert ARO programmer.', row['messages'][0]['content'])

    def test_a_message_row_without_an_answer_is_still_dropped(self):
        row = self.fix_row()
        row['messages'] = row['messages'][:2]
        self.assertIsNone(self.ns['build_messages'](row))


if __name__ == '__main__':
    unittest.main()
