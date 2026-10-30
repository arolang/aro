"""Render training rows exactly the way `aro ask` serves a request (GitLab #919).

A fine-tune learns a distribution over token sequences. `aro ask` attaches
tool schemas to every request, so the Qwen3 chat template appends a `# Tools
… <tools>{json}</tools>` block to the system turn; tool calls come back in the
template's `<tool_call>` shape; tool results go in as `role: tool`, rendered
as `<tool_response>`. No training row carried any of that: calls were trained
inline with prose lead-ins, results as prose in a user turn, and the prompt's
hand-written tool list named arguments the registry does not have.

What is served is taken from the CLI, never written down here:

  * the system prompt is `config.build_system_prompt()` byte for byte — the
    CLI compiles that text in (`TrainedSystemPrompt.swift`, GitLab #920);
  * the tool schemas are `data/served/ask_tools.json`, exported from
    `aro ask --dump-request` by `scripts/export_served_tools.py`;
  * which tools a request gets follows `ToolScope.relevant` (GitLab #937):
    the always-attached core, plus each optional tool whose subject one of
    the conversation's user turns names (`named_by_request` in the export);
  * each schema is printed the way the served template prints it — the
    tree with sorted keys, through `json.dumps` with the default separators
    and `ensure_ascii=False` (`ChatTemplateParityTests`, whose expected text
    this module reproduces: `lib/tests/test_served_format.py`);
  * an assistant's earlier calls are replayed as `tool_calls` with their
    arguments verbatim (GitLab #921), results as `role: tool`.

**The tools section is pre-rendered into the system message**, from the same
`json.dumps` lines, and no `tools=` is passed to the trainer: the template
then emits identical bytes, and so does every other consumer of a row — an
evaluation that calls `apply_chat_template(messages)` without tools still sees
the served prompt.

**Tool-call arguments** in training targets are one canonical string,
`json.dumps(args, sort_keys=True, ensure_ascii=False)`; history replays what
the model emitted, so the target is the form the model then sees again.
"""

from __future__ import annotations

import json
import re
from functools import lru_cache
from pathlib import Path

import paths

EXPORT_VERSION = 2

# The template's tool section, verbatim from qwen3_chat_template.jinja. The
# parity test fails if the committed template stops producing exactly these.
TOOLS_PREAMBLE = ('# Tools\n\nYou may call one or more functions to assist with the user '
                  'query.\n\nYou are provided with function signatures within '
                  '<tools></tools> XML tags:\n<tools>')
TOOLS_POSTAMBLE = ('\n</tools>\n\nFor each function call, return a json object with '
                   'function name and arguments within <tool_call></tool_call> XML tags:'
                   '\n<tool_call>\n{"name": <function-name>, "arguments": '
                   '<args-json-object>}\n</tool_call>')

# Prefix `aro ask --no-think` and the stall retries put on a user turn
# (AskCommand.swift, AskSession.swift). See thinking_control (#926).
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
            f'{path} is missing — regenerate it with '
            f'python3 Train/scripts/export_served_tools.py')
    doc = json.loads(path.read_text())
    if doc.get('export_version') != EXPORT_VERSION:
        raise ServedFormatError(
            f'{path}: export_version {doc.get("export_version")!r}, '
            f'this trainer reads {EXPORT_VERSION}')
    for key in ('tools', 'core', 'named_by_request'):
        if key not in doc:
            raise ServedFormatError(f'{path}: no {key!r}')
    return doc


def load_export(path=None):
    """The served-tools export (a dict; do not mutate it)."""
    return _load(str(path or paths.SERVED_TOOLS_FILE))


def tool_names(export=None):
    export = export or load_export()
    return [t['function']['name'] for t in export['tools']]


def tools_for(user_turns, export=None):
    """The schemas `aro ask` attaches to a conversation with these user turns.

    `ToolScope.relevant`: every core tool, and each optional tool one of the
    turns names — judged on all user turns so far, lower-cased, by substring,
    in registry order.
    """
    export = export or load_export()
    text = '\n'.join(user_turns).lower()
    named = export['named_by_request']
    core = set(export['core'])
    out = []
    for tool in export['tools']:
        name = tool['function']['name']
        if name in core or name not in named or any(w in text for w in named[name]):
            out.append(tool)
    return out


def tool_json(tool):
    """One tool as the served template prints it (sorted tree, json.dumps)."""
    return json.dumps(tool, sort_keys=True, ensure_ascii=False)


def template_tools_section(tools):
    """The text the template appends to the system turn for these tools."""
    return TOOLS_PREAMBLE + ''.join('\n' + tool_json(t) for t in tools) + TOOLS_POSTAMBLE


def served_system_content(prompt, tools=None, export=None):
    """The system message content with the template's tool section appended.

    `tools` defaults to the core set — what a request naming no optional
    tool's subject gets.
    """
    if tools is None:
        tools = tools_for([], export)
    if not tools:
        return prompt
    return prompt + '\n\n' + template_tools_section(tools)


def has_served_tools_section(content):
    return isinstance(content, str) and content.endswith(TOOLS_POSTAMBLE)


def strip_served_tools_section(content):
    """The prompt without a pre-rendered tools section (idempotent re-render)."""
    if not has_served_tools_section(content):
        return content
    i = content.rfind('\n\n' + TOOLS_PREAMBLE)
    return content[:i] if i >= 0 else content


def tool_signatures(export=None):
    """{name: 'name(required, optional?)'} — ToolPromptCatalogue's signature
    form (required first, then optional, each alphabetical)."""
    export = export or load_export()
    out = {}
    for tool in export['tools']:
        fn = tool['function']
        params = fn.get('parameters') or {}
        props = sorted((params.get('properties') or {}).keys())
        required = set(params.get('required') or [])
        args = [p for p in props if p in required] + [p + '?' for p in props
                                                       if p not in required]
        out[fn['name']] = f'{fn["name"]}({", ".join(args)})'
    return out


def canonical_arguments(args):
    """The one serialisation of tool-call arguments in a training target."""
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
    then each call on its own line. A malformed call is left in the text
    rather than guessed at.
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


def render_served(messages, system_prompt=None, export=None, tools=None):
    """A message list in the shape `aro ask` serves.

    * the system turn is `system_prompt` (or the row's own), with the
      template's tool section for the tools this conversation gets;
    * assistant `<tool_call>` text becomes `tool_calls`;
    * NB12's "Tool result (name):" user turns become `role: tool`.

    `tools` overrides the relevance rule. Idempotent: a rendered row comes
    back unchanged.
    """
    msgs = [dict(m) for m in messages if isinstance(m, dict)]
    if msgs and msgs[0].get('role') == 'system':
        prompt = system_prompt if system_prompt is not None else msgs[0].get('content') or ''
        msgs = msgs[1:]
    else:
        prompt = system_prompt
    body = [_normalise_message(m) for m in msgs]
    out = []
    if prompt is not None:
        if tools is None:
            tools = tools_for([m['content'] for m in body if m['role'] == 'user'], export)
        out.append({'role': 'system',
                    'content': served_system_content(strip_served_tools_section(prompt),
                                                     tools, export)})
    out.extend(body)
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
