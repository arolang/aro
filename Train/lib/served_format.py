"""Render training rows exactly the way `aro ask` serves a request (GitLab #919).

A fine-tune learns a distribution over token sequences. `aro ask` always
attaches its tool registry, so the Qwen3 chat template appends a `# Tools …
<tools>{json}</tools>` block (~3–4k tokens) to every system turn; tool calls
come back in the template's `<tool_call>` shape; tool results go in as
`role: tool`, which the template renders as `<tool_response>`. No training
row carried any of that: calls were trained inline with prose lead-ins,
results as prose in a user turn, and the prompt's hand-written tool list
named arguments the registry does not have.

Everything here is rendered from `data/served/ask_tools.json`, which Swift
writes from the live registry (`Tests/AROAskTests/ServedFormatExportTests`).
Nothing about the served shape is written by hand on this side.

**Why the tools block is pre-rendered into the system message.** The served
path renders the template with swift-jinja, whose `tojson` sorts keys, prints
compact JSON and escapes `/` as `\\/`. The trainer renders with transformers'
jinja, whose `tojson` keeps key order and prints `", "` / `": "`. Passing
`tools=` to the trainer would therefore train one byte sequence and serve
another. The template's tool section is plain text around one `tojson` line
per tool, so this module writes that text — with the exact lines Swift
printed, taken from the export — onto the end of the system message and
passes no `tools`. The template then emits the identical bytes; the golden
test (`golden_render.txt`, rendered by Swift) holds both sides to it.

**Tool-call arguments** are written as one canonical string, Python's
`json.dumps(args, sort_keys=True, ensure_ascii=False)` (Swift:
`ServedFormat.canonicalArguments`). The template inserts a string verbatim,
so the history round 2+ sends must use the same string (GitLab #921).
"""

from __future__ import annotations

import json
import re
from functools import lru_cache
from pathlib import Path

import paths

EXPORT_VERSION = 1

# The template's tool section, verbatim from qwen3_chat_template.jinja. The
# golden test fails if the committed template stops producing exactly these.
TOOLS_PREAMBLE = ('# Tools\n\nYou may call one or more functions to assist with the user '
                  'query.\n\nYou are provided with function signatures within '
                  '<tools></tools> XML tags:\n<tools>')
TOOLS_POSTAMBLE = ('\n</tools>\n\nFor each function call, return a json object with '
                   'function name and arguments within <tool_call></tool_call> XML tags:'
                   '\n<tool_call>\n{"name": <function-name>, "arguments": '
                   '<args-json-object>}\n</tool_call>')

# Header of the generated tool catalogue (ToolPromptCatalogue.sectionHeader).
SECTION_HEADER = 'AVAILABLE TOOLS'

# Prefix `aro ask --no-think` and the stall retries put on a user turn
# (AskCommand.swift, AskSession.swift). See thinking_mode below (#926).
NO_THINK_PREFIX = '/no_think '

_TOOL_CALL_RE = re.compile(r'<tool_call>\s*(\{.*?\})\s*</tool_call>', re.DOTALL)
# NB12's synthetic results: "Tool result (aro_check):\n<output>".
_LEGACY_RESULT_RE = re.compile(r'^Tool result \(([\w.-]+)\):\n?', re.DOTALL)


class ServedFormatError(RuntimeError):
    """The export is missing or is a shape this module does not understand."""


@lru_cache(maxsize=4)
def _load(path_str):
    path = Path(path_str)
    if not path.exists():
        raise ServedFormatError(
            f'{path} is missing — regenerate it with ARO_REGENERATE_SERVED_FORMAT=1 '
            f'swift test --build-system native --filter ServedFormatExportTests')
    doc = json.loads(path.read_text())
    if doc.get('export_version') != EXPORT_VERSION:
        raise ServedFormatError(
            f'{path}: export_version {doc.get("export_version")!r}, '
            f'this trainer reads {EXPORT_VERSION}')
    for key in ('tools', 'tools_json', 'available_tools_block'):
        if key not in doc:
            raise ServedFormatError(f'{path}: no {key!r}')
    return doc


def load_export(path=None):
    """The served-format export (a dict; do not mutate it)."""
    return _load(str(path or paths.SERVED_TOOLS_FILE))


def tool_names(export=None):
    export = export or load_export()
    return [t['function']['name'] for t in export['tools']]


def swift_tojson(obj):
    """`obj | tojson` as swift-jinja prints it (JSONEncoder, sortedKeys).

    Used to check the export's `tools_json` lines, which are what the
    renderer actually writes; Swift printed those itself.
    """
    def norm(v):
        if isinstance(v, float) and v.is_integer():
            return int(v)
        if isinstance(v, dict):
            return {k: norm(x) for k, x in v.items()}
        if isinstance(v, list):
            return [norm(x) for x in v]
        return v
    text = json.dumps(norm(obj), sort_keys=True, separators=(',', ':'), ensure_ascii=True)
    return text.replace('/', '\\/')


def template_tools_section(export=None):
    """The text the template appends to the system turn when tools are attached."""
    export = export or load_export()
    return TOOLS_PREAMBLE + ''.join('\n' + line for line in export['tools_json']) + TOOLS_POSTAMBLE


def substitute_tool_section(prompt, block):
    """Port of `ToolPromptCatalogue.substituted(into:tools:)`.

    Replaces the prompt's AVAILABLE TOOLS section (header line to the next
    unindented line) with `block`, or appends `block` when there is none.
    Idempotent, as the Swift side is.
    """
    lines = prompt.split('\n')
    start = next((i for i, l in enumerate(lines) if l.startswith(SECTION_HEADER)), None)
    if start is None:
        return prompt.strip('\n') + '\n\n' + block + '\n'
    end = start + 1
    while end < len(lines):
        line = lines[end]
        if line and not line.startswith(' ') and not line.startswith('\t'):
            break
        end += 1
    out = lines[:start] + block.split('\n') + [''] + lines[end:]
    return '\n'.join(out)


def served_system_content(prompt, export=None):
    """The system message content as the served template sees it, with the
    template's tool section already appended (see the module docstring)."""
    export = export or load_export()
    substituted = substitute_tool_section(prompt, export['available_tools_block'])
    return substituted + '\n\n' + template_tools_section(export)


def has_served_tools_section(content):
    return isinstance(content, str) and content.endswith(TOOLS_POSTAMBLE)


def canonical_arguments(args):
    """The one serialisation of tool-call arguments (Swift: canonicalArguments)."""
    if isinstance(args, str):
        try:
            args = json.loads(args)
        except ValueError:
            return args
    return json.dumps(args, sort_keys=True, ensure_ascii=False)


def _call(name, arguments):
    return {'type': 'function',
            'function': {'name': name, 'arguments': canonical_arguments(arguments)}}


def split_tool_calls(text):
    """(prose, calls) from assistant text with inline `<tool_call>{…}</tool_call>`.

    The prose stays as the message content — the template prints content,
    then each call on its own line, which is what a model that says "Let me
    check" and then calls a tool produces. A malformed call is left in the
    text rather than guessed at.
    """
    calls = []

    def take(m):
        try:
            payload = json.loads(m.group(1))
        except ValueError:
            return m.group(0)
        if not isinstance(payload, dict) or 'name' not in payload:
            return m.group(0)
        calls.append(_call(payload['name'], payload.get('arguments') or {}))
        return ''

    prose = _TOOL_CALL_RE.sub(take, text or '')
    return prose.strip(), calls


def _normalise_message(msg):
    role = msg.get('role')
    content = msg.get('content') or ''
    if role == 'assistant':
        if msg.get('tool_calls'):
            calls = []
            for c in msg['tool_calls']:
                fn = c.get('function', c)
                calls.append(_call(fn['name'], fn.get('arguments') or {}))
            out = {'role': 'assistant', 'content': content.strip(), 'tool_calls': calls}
        else:
            prose, calls = split_tool_calls(content)
            out = {'role': 'assistant', 'content': prose if calls else content}
            if calls:
                out['tool_calls'] = calls
        if msg.get('reasoning_content'):
            out['reasoning_content'] = msg['reasoning_content']
        return out
    if role == 'user':
        m = _LEGACY_RESULT_RE.match(content)
        if m:
            return {'role': 'tool', 'content': content[m.end():]}
        return {'role': 'user', 'content': content}
    if role == 'tool':
        return {'role': 'tool', 'content': content}
    return {'role': role, 'content': content}


def render_served(messages, system_prompt=None, export=None):
    """A message list in the shape `aro ask` serves.

    * the system turn is `system_prompt` (or the row's own) with the tool
      catalogue substituted and the template's tool section appended;
    * assistant `<tool_call>` text becomes `tool_calls` with canonical
      arguments;
    * NB12's "Tool result (name):" user turns become `role: tool`.

    Idempotent: a row already rendered comes back unchanged.
    """
    export = export or load_export()
    msgs = [dict(m) for m in messages if isinstance(m, dict)]
    if msgs and msgs[0].get('role') == 'system':
        prompt = system_prompt if system_prompt is not None else msgs[0].get('content') or ''
        msgs = msgs[1:]
    else:
        prompt = system_prompt
    out = []
    if prompt is not None:
        system = prompt if has_served_tools_section(prompt) else served_system_content(prompt, export)
        out.append({'role': 'system', 'content': system})
    out.extend(_normalise_message(m) for m in msgs)
    return out


def served_row(row, system_prompt=None, export=None):
    """`row` with its `messages` rendered by render_served; other keys kept."""
    new = dict(row)
    new['messages'] = render_served(row['messages'], system_prompt=system_prompt, export=export)
    new.pop('tools', None)    # the section is in the system turn; see the docstring
    return new


def expand_assistant_turns(messages):
    """One prefix per assistant turn, each ending on that turn.

    mlx_lm's `--mask-prompt` trains only the LAST message of a row. A
    trajectory with five assistant turns written as one row teaches the
    final answer and none of the four tool calls before it; written as five
    rows, every decision the agent makes is a target, each conditioned on
    exactly the history the CLI would send at that round.
    """
    return [messages[:i + 1] for i, m in enumerate(messages) if m.get('role') == 'assistant']


def has_tool_calls(row):
    """Does any assistant turn of `row` call a tool?

    Such a turn's content is the prose lead-in only — often empty — so a
    filter that judges assistant text by length must not judge it.
    """
    return any(m.get('role') == 'assistant' and m.get('tool_calls')
               for m in (row.get('messages') or []))


def is_served_row(row):
    msgs = row.get('messages') or []
    return bool(msgs) and msgs[0].get('role') == 'system' and \
        has_served_tools_section(msgs[0].get('content'))


# ── Rendering for tests and length accounting ────────────────────────────────

def template_source(path=None):
    return Path(path or paths.SERVED_TEMPLATE).read_text()


def render_text(messages, add_generation_prompt=False, template=None, **context):
    """The template's text for `messages`, rendered the way mlx_lm's trainer
    renders a row (transformers' jinja environment)."""
    from transformers.utils.chat_template_utils import render_jinja_template
    rendered, _ = render_jinja_template(
        conversations=[messages], chat_template=template or template_source(),
        add_generation_prompt=add_generation_prompt, **context)
    return rendered[0]
