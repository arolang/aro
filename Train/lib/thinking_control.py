"""Thinking mode, trained on purpose with the switch `aro ask` sends (GitLab #926).

At serve time the CLI never passes `enable_thinking` to the template (the MLX
bridge ignores the extra context), and it switches thinking off one way only:
`/no_think ` prepended to the user turn — by `aro ask --no-think`, and by the
stall retries in AskSession. No training row ever started with that prefix,
and which rows thought was an accident of where they came from, so whether
the model thinks was left to the base model's habits — and two of the three
retry paths exist only to recover from a think-stall.

Under the stock Qwen3 template (which mlx_lm trains with) a final assistant
turn renders as `<think>\\n{reasoning}\\n</think>\\n\\n{answer}`, the reasoning
being empty when the row has none. An empty block followed by the answer is
exactly Qwen3's no-think output, so the two modes are:

  * **think** — the row's answer carries a real trace (`<think>…</think>`
    with at least THINK_MIN_CHARS of reasoning that is not the old template);
  * **no-think** — it does not, and renders the empty block.

The policy, from the issue: no-think for REPL one-liners, completions and
questions (a trace there is stripped); for everything else the data decides —
a new application or a repair traced through a real `aro check` diagnostic
(`scripts/34_thinking_pairs.py`) thinks, a direct answer does not. Templated
traces are dropped, never trained.

The switch is taught explicitly, with the exact text the CLI sends:

  * `switch_rate` of the no-think rows carry the `/no_think ` prefix, so the
    prefix is never out of distribution and always means what it does;
  * `override_rate` of the think rows get a twin with the prefix and without
    the trace, so the switch wins even where the model would otherwise think.

Every row is tagged `thinking_mode` (`think`, `no_think`, `no_think_switched`)
and the tag makes the pass idempotent.
"""

from __future__ import annotations

import random
import re
import statistics

NO_THINK_PREFIX = '/no_think '

_THINK_BLOCK = re.compile(r'^\s*<think>(.*?)</think>\s*', re.DOTALL)

DEFAULT_POLICY = {
    'no_think_task_types': frozenset({
        'repl_one_liner', 'syntax_qa', 'code_explanation', 'knowledge', 'fim',
        'notebook_output', 'notebook_qa',
    }),
    'switch_rate': 0.25,
    'override_rate': 0.15,
}


def _final_assistant(messages):
    for i in range(len(messages) - 1, -1, -1):
        if messages[i].get('role') == 'assistant':
            return i
    return None


def _last_user(messages):
    for i in range(len(messages) - 1, -1, -1):
        if messages[i].get('role') == 'user':
            return i
    return None


def split_trace(content):
    """(reasoning, answer) for assistant content with a leading <think> block."""
    m = _THINK_BLOCK.match(content or '')
    if not m:
        return '', content or ''
    return m.group(1).strip(), (content or '')[m.end():]


def is_real_trace(reasoning):
    import config
    return (len(reasoning or '') >= config.THINK_MIN_CHARS
            and not config.thinking_trace_is_templated(reasoning))


def row_mode(row, policy=None):
    """'think' or 'no_think' — what this row should train."""
    policy = policy or DEFAULT_POLICY
    msgs = row.get('messages') or []
    i = _final_assistant(msgs)
    if i is None:
        return 'no_think'
    reasoning = msgs[i].get('reasoning_content')
    if reasoning is None:
        reasoning, _ = split_trace(msgs[i].get('content'))
    if row.get('task_type') in policy['no_think_task_types']:
        return 'no_think'
    return 'think' if is_real_trace(reasoning) else 'no_think'


def _with_messages(row, msgs, mode):
    return dict(row, messages=msgs, thinking_mode=mode)


def _strip_trace(msgs):
    msgs = [dict(m) for m in msgs]
    i = _final_assistant(msgs)
    if i is not None:
        _, answer = split_trace(msgs[i].get('content'))
        msgs[i]['content'] = answer.lstrip('\n')
        msgs[i].pop('reasoning_content', None)
    return msgs


def _prefix(msgs):
    msgs = [dict(m) for m in msgs]
    j = _last_user(msgs)
    if j is not None and not (msgs[j].get('content') or '').startswith(NO_THINK_PREFIX.strip()):
        msgs[j]['content'] = NO_THINK_PREFIX + (msgs[j].get('content') or '')
    return msgs


def apply(rows, policy=None, seed=926):
    """(rows, counts) with the policy and the switch applied; see the module doc."""
    policy = policy or DEFAULT_POLICY
    rng = random.Random(seed)
    out, counts = [], {'think': 0, 'no_think': 0, 'no_think_switched': 0,
                       'trace_stripped': 0, 'already_controlled': 0}
    for row in rows:
        if row.get('thinking_mode'):
            counts['already_controlled'] += 1
            out.append(row)
            continue
        msgs = row.get('messages') or []
        mode = row_mode(row, policy)
        if mode == 'think':
            out.append(_with_messages(row, msgs, 'think'))
            counts['think'] += 1
            if rng.random() < policy['override_rate']:
                out.append(_with_messages(row, _prefix(_strip_trace(msgs)), 'no_think_switched'))
                counts['no_think_switched'] += 1
            continue
        stripped = _strip_trace(msgs)
        if stripped != msgs:
            counts['trace_stripped'] += 1
        if rng.random() < policy['switch_rate']:
            out.append(_with_messages(row, _prefix(stripped), 'no_think_switched'))
            counts['no_think_switched'] += 1
        else:
            out.append(_with_messages(row, stripped, 'no_think'))
            counts['no_think'] += 1
    return out, counts


def drop_templated(rows):
    """(kept, n_dropped): rows whose answer's trace is the old template."""
    import config
    kept, dropped = [], 0
    for r in rows:
        msgs = r.get('messages') or []
        i = _final_assistant(msgs)
        text = msgs[i].get('content') if i is not None else r.get('output', '')
        if config.thinking_trace(text) is not None and config.thinking_trace_is_templated(text):
            dropped += 1
        else:
            kept.append(r)
    return kept, dropped


def reply_stats(replies, count_tokens=None):
    """Think-stall rate and median generated length, from raw model replies.

    A stall is what AskSession retries for: a `<think>` that never closes, or
    a closed one with nothing after it. Length is in tokens when
    `count_tokens` is given, characters otherwise.
    """
    replies = list(replies)
    count = count_tokens or len
    stalls = 0
    for r in replies:
        r = r or ''
        if '<think>' in r and '</think>' not in r:
            stalls += 1
        elif '</think>' in r and not r.split('</think>', 1)[1].strip():
            stalls += 1
    lengths = [count(r or '') for r in replies]
    return {'n': len(replies),
            'think_stall_rate': stalls / len(replies) if replies else None,
            'median_generated': statistics.median(lengths) if lengths else None,
            'thinking_rate': (sum(1 for r in replies if split_trace(r or '')[0])
                              / len(replies)) if replies else None}
