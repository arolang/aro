#!/usr/bin/env python3
"""Render the reference prompt for ChatTemplateParityTests (GitLab #921).

The expected text is what Python renders — the way transformers'
`apply_chat_template` does, and the way llama-server's template engine imitates
— for the conversation the Swift test builds. The Swift test renders the same
conversation through the native MLX backend's conversion and must produce these
bytes exactly.

Run from the repository root with any Python that has jinja2:

    python3 Tests/AROAskTests/Fixtures/make_parity_fixture.py

Keep the conversation here and in ChatTemplateParityTests.swift identical.
"""
import json
from pathlib import Path

import jinja2
import jinja2.ext
from jinja2.sandbox import ImmutableSandboxedEnvironment

HERE = Path(__file__).resolve().parent


def tojson(x, ensure_ascii=False, indent=None, separators=None, sort_keys=False):
    # transformers' chat-template `tojson`.
    return json.dumps(x, ensure_ascii=ensure_ascii, indent=indent,
                      separators=separators, sort_keys=sort_keys)


def sorted_tree(value):
    # The Swift side serialises with sorted keys; a schema dumped from it and
    # loaded here keeps that order.
    return json.loads(json.dumps(value, sort_keys=True))


TOOLS = [sorted_tree(t) for t in [
    {'type': 'function', 'function': {
        'name': 'read_file',
        'description': 'Read a file — with line numbers.\nUse offset for long files.',
        'parameters': {
            'type': 'object',
            'properties': {
                'path': {'type': 'string', 'description': 'Workspace-relative path'},
                'offset': {'type': 'integer', 'minimum': 1},
            },
            'required': ['path'],
        },
    }},
    {'type': 'function', 'function': {
        'name': 'aro_check',
        'description': 'Check ARO code.',
        'parameters': {
            'type': 'object',
            'properties': {'path': {'type': 'string'}},
            'required': ['path'],
        },
    }},
]]

MESSAGES = [
    {'role': 'system', 'content': 'You are a test assistant.'},
    {'role': 'user', 'content': 'Fix main.aro'},
    {'role': 'assistant', 'content': 'Let me read the file.', 'tool_calls': [
        {'id': 'call_0', 'type': 'function',
         'function': {'name': 'read_file', 'arguments': '{"path": "main.aro"}'}},
    ]},
    {'role': 'tool', 'tool_call_id': 'call_0', 'content': '1\t(Demo: Example) {'},
]


def main():
    env = ImmutableSandboxedEnvironment(trim_blocks=True, lstrip_blocks=True,
                                        extensions=[jinja2.ext.loopcontrols])
    env.filters['tojson'] = tojson
    template = env.from_string((HERE / 'qwen3_chat_template.jinja').read_text())
    text = template.render(messages=MESSAGES, tools=TOOLS, add_generation_prompt=True)
    (HERE / 'qwen3_parity_expected.txt').write_text(text)
    print(f'wrote {len(text)} chars')


if __name__ == '__main__':
    main()
