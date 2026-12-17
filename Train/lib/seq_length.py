"""Training sequence length, set from what `aro ask` serves (GitLab #925).

A served first turn — the shipped prompt and the template's schemas for the
attached tools — is ~3.8k tokens before the user has typed anything
(measured with the student's tokenizer; `served_first_turn_tokens`), and
every tool round adds a call and its result on top, up to 25 rounds. At a
4096 window, a served agent row (GitLab #919) is cut after its first round,
and mlx_lm truncates silently: under `--mask-prompt` a truncated row keeps a
prefix of its answer or none of it.

The window is now the served context window — `context_length` in the model
manifest `aro ask` ships (`Sources/AROAsk/ModelManager.swift`, 8192). That is
the longest sequence the model is ever asked to continue, so a row longer
than it is a conversation no user can have. The honest policy is to recover
what it can and say what went: `split_over_length` (#964) splits an
over-length conversation at its assistant-turn boundaries into the prefixes
that fit — the longest rows are the hardest, so they are not lost whole — and
`length_report` counts every row, keeps a histogram and per-task drop rates,
and the stages write it to stats.json. `check_drop_rate` fails a stage when
too much of the corpus went after the recovery.
"""

from __future__ import annotations

import json
import math
import re
from collections import Counter

import paths

# `context_length` of ARO-Lang/aro-coder-6bit in the manifest `aro ask` embeds.
# test_seq_length reads ModelManager.swift and fails when the two disagree.
SERVED_CONTEXT_WINDOW = 8192

# The smallest answer `aro ask` will still ask for (TokenBudget.outputAllowance's
# floor) plus its safety margin. A window that leaves less than this after the
# served first turn could not hold the shortest served answer.
MIN_ANSWER_TOKENS = 512 + 256

# Rough characters per token for ARO + English with this tokenizer, used only
# when no tokenizer can be loaded. The report says when it was used.
CHARS_PER_TOKEN_ESTIMATE = 4.0   # measured 4.3 on the served first turn; rounded down so an estimate errs long

# How much of a split a stage may lose to the length policy before it fails
# (GitLab #964). Over-length rows are recovered by splitting at assistant-turn
# boundaries, so what is still dropped is a row whose single answer does not fit
# the window at all. Losing many of those means the window is too small for the
# corpus or the served prompt too long — the stage says so loudly instead of
# quietly training on the easy rows only and biasing the student toward simple
# examples. Tunable per call; this is the default.
MAX_DROP_RATE = 0.15

POLICIES = ('drop', 'error', 'keep')

HISTOGRAM_EDGES = (1024, 2048, 4096, 6144, 8192, 12288, 16384)


def manifest_context_length(swift_source=None):
    """`context_length` for the shipped student, read from ModelManager.swift."""
    path = swift_source or (paths.REPO_ROOT / 'Sources' / 'AROAsk' / 'ModelManager.swift')
    text = path.read_text()
    m = re.search(r'"model_id":\s*"ARO-Lang/aro-coder-6bit".*?"context_length":\s*(\d+)',
                  text, re.DOTALL)
    return int(m.group(1)) if m else None


def student_tokenizer(model_id=None):
    """A tokenizer for the student family, or None when none can be loaded.

    The local snapshot when the student is cached; otherwise the hub
    (tokenizer files only). Every Qwen3 size shares one vocabulary and one
    template, so the count is the student's either way.
    """
    import config
    model_id = model_id or config.STUDENT_MODEL_ID
    try:
        from transformers import AutoTokenizer
    except ImportError:
        return None
    for source in (config.complete_local_snapshot(model_id), model_id):
        if not source:
            continue
        try:
            return AutoTokenizer.from_pretrained(str(source))
        except Exception:
            continue
    return None


def token_counter(tokenizer=None):
    """`count(row) -> tokens`, the way mlx_lm's ChatDataset tokenises a row.

    Without a tokenizer the count is a character estimate; the returned
    function carries `.estimated = True` so the report can say so.
    """
    if tokenizer is None:
        def estimate(row):
            chars = sum(len(m.get('content') or '') for m in row.get('messages') or [])
            chars += sum(len(str(c)) for m in row.get('messages') or []
                         for c in m.get('tool_calls') or [])
            return int(math.ceil(chars / CHARS_PER_TOKEN_ESTIMATE))
        estimate.estimated = True
        return estimate

    def count(row):
        return len(tokenizer.apply_chat_template(
            row['messages'], tools=row.get('tools'), tokenize=True, return_dict=False))
    count.estimated = False
    return count


def served_first_turn_tokens(count, question='Write a hello world application.', kb=None):
    """Tokens in a served first turn: the served system turn and one question.

    `kb` defaults to {} — the prompt then reads the action and qualifier
    catalogues, which are tracked files, so this needs no pipeline output.
    """
    import config
    system = config.training_system_prompt({} if kb is None else kb)
    row = {'messages': [{'role': 'system', 'content': system},
                        {'role': 'user', 'content': question}]}
    return count(row)


def histogram(lengths, edges=HISTOGRAM_EDGES):
    bins = Counter()
    for n in lengths:
        label = next((f'<={e}' for e in edges if n <= e), f'>{edges[-1]}')
        bins[label] += 1
    order = [f'<={e}' for e in edges] + [f'>{edges[-1]}']
    return {k: bins[k] for k in order if bins[k]}


def _turn_prefixes(messages):
    """The conversation prefixes that end on each assistant turn.

    The same prefixes `served_format.expand_assistant_turns` produces
    (#919): each is the history the CLI sends at that round, so a prefix
    trains exactly one assistant decision conditioned on the rounds before
    it. Kept here rather than imported so this module stays importable
    without the served-format stack.
    """
    return [messages[:i + 1] for i, m in enumerate(messages)
            if m.get('role') == 'assistant']


def _row_key(messages):
    return json.dumps(messages, sort_keys=True, ensure_ascii=False)


def split_over_length(rows, count, max_seq_len):
    """Recover over-length rows by splitting them at assistant-turn boundaries.

    The rows the length policy drops are the corpus's longest — multi-file
    applications and long repair traces — and dropping them whole biases
    training toward the simple examples (GitLab #964). An over-length row is
    replaced by the prefixes of its conversation that end on an assistant turn
    and still fit the window, so every decision the conversation made that
    fits is trained. Prefixes already present among the rows are not repeated,
    so a set that was turn-expanded (#919) is not split into duplicates. A row
    with no prefix that fits — a single answer too long for the window — cannot
    be recovered; it is passed through for the policy to drop and count.

    Returns (kept rows, stats) counting over_length / recovered / prefixes /
    unrecoverable.
    """
    seen = {_row_key(r.get('messages') or []) for r in rows}
    kept = []
    over_length = recovered = prefixes = unrecoverable = 0
    for r in rows:
        if count(r) <= max_seq_len:
            kept.append(r)
            continue
        over_length += 1
        added = 0
        for prefix in _turn_prefixes(r.get('messages') or []):
            key = _row_key(prefix)
            if key in seen:
                continue
            probe = dict(r, messages=prefix)
            if count(probe) > max_seq_len:
                continue
            seen.add(key)
            kept.append(probe)
            added += 1
        if added:
            recovered += 1
            prefixes += added
        else:
            unrecoverable += 1
            kept.append(r)  # unrecoverable: let the policy drop and count it
    return kept, {'over_length': over_length, 'recovered': recovered,
                  'prefixes': prefixes, 'unrecoverable': unrecoverable}


def length_report(rows, count, max_seq_len, policy='drop'):
    """(kept rows, report). Never truncates: `drop` removes over-length rows,
    `error` raises on any, `keep` passes them on to mlx_lm (which truncates,
    and is counted as such)."""
    if policy not in POLICIES:
        raise ValueError(f'length policy {policy!r}; one of {POLICIES}')
    lengths = [count(r) for r in rows]
    over = [i for i, n in enumerate(lengths) if n > max_seq_len]
    if over and policy == 'error':
        raise ValueError(f'{len(over)} of {len(rows)} rows exceed max_seq_len '
                         f'{max_seq_len} (longest {max(lengths)} tokens)')
    kept = rows if policy == 'keep' else [r for i, r in enumerate(rows)
                                          if lengths[i] <= max_seq_len]
    srt = sorted(lengths)

    def pct(p):
        return srt[min(len(srt) - 1, int(len(srt) * p / 100))] if srt else 0

    over_by_task = Counter((rows[i].get('task_type') or 'unknown') for i in over)
    dropped_idx = over if policy == 'drop' else []
    dropped_by_task = Counter((rows[i].get('task_type') or 'unknown')
                              for i in dropped_idx)
    rows_by_task = Counter((r.get('task_type') or 'unknown') for r in rows)
    report = {
        'max_seq_len': int(max_seq_len),
        'policy': policy,
        'estimated': bool(getattr(count, 'estimated', False)),
        'rows': len(rows),
        'over_max': len(over),
        'dropped': len(dropped_idx),
        'truncated_by_trainer': len(over) if policy == 'keep' else 0,
        'over_max_by_task': dict(over_by_task),
        'rows_by_task': dict(rows_by_task),
        'dropped_by_task': dict(dropped_by_task),
        'drop_rate_by_task': {t: dropped_by_task.get(t, 0) / n
                              for t, n in rows_by_task.items() if n},
        'p50': pct(50), 'p95': pct(95), 'max': srt[-1] if srt else 0,
        'histogram': histogram(lengths),
    }
    return kept, report


def describe(report, label='rows'):
    est = ' (estimated)' if report.get('estimated') else ''
    line = (f'Length{est}: {report["rows"]} {label}, p50 {report["p50"]}, '
            f'p95 {report["p95"]}, max {report["max"]} tokens; '
            f'{report["over_max"]} over max_seq_len {report["max_seq_len"]} '
            f'-> policy {report["policy"]!r} (dropped {report["dropped"]}, '
            f'left to truncate {report["truncated_by_trainer"]})')
    split = report.get('split')
    if split and split.get('over_length'):
        line += (f'; split recovered {split["recovered"]} of '
                 f'{split["over_length"]} into {split["prefixes"]} fitting '
                 f'prefixes, {split["unrecoverable"]} unrecoverable')
    rates = {t: r for t, r in (report.get('drop_rate_by_task') or {}).items() if r}
    if rates:
        worst = sorted(rates.items(), key=lambda kv: -kv[1])
        line += ('; drop rate by task: '
                 + ', '.join(f'{t} {r:.0%}' for t, r in worst))
    return line


def check_drop_rate(report, max_rate=None, label='rows'):
    """Fail when the length policy dropped more than `max_rate` of the rows.

    GitLab #964: the rows the policy drops are the corpus's longest and
    hardest, so a high drop rate means the student is trained on the easy half
    of the language while the complex examples — multi-file applications, long
    repair traces — never reach it. The split recovery salvages what it can;
    what is still dropped is a row no prefix of which fits the window. Raise
    loudly instead of writing a biased corpus in silence. Returns the rate.
    """
    limit = MAX_DROP_RATE if max_rate is None else max_rate
    rows = report.get('rows') or 0
    dropped = report.get('dropped') or 0
    rate = (dropped / rows) if rows else 0.0
    if rate > limit:
        rates = {t: r for t, r in (report.get('drop_rate_by_task') or {}).items() if r}
        worst = sorted(rates.items(), key=lambda kv: -kv[1])[:5]
        detail = ('; worst by task: '
                  + ', '.join(f'{t} {r:.0%}' for t, r in worst)) if worst else ''
        raise ValueError(
            f'{dropped} of {rows} {label} ({rate:.1%}) were dropped by the '
            f'length policy — over max_seq_len {report.get("max_seq_len")} and '
            f'not recoverable by splitting (limit {limit:.0%}){detail}. The '
            f'dropped rows are the corpus\'s longest and hardest; a corpus this '
            f'skewed under-trains the student on complex ARO. Raise max_seq_len, '
            f'shrink the served prompt (#937), or split the longest sources at '
            f'the generation stage.')
    return rate


_COUNTER = None


def default_counter():
    """The student-tokenizer counter, built once per process."""
    global _COUNTER
    if _COUNTER is None:
        _COUNTER = token_counter(student_tokenizer())
    return _COUNTER


def apply_policy(rows, hp, count=None, label='rows', log=print):
    """Apply a stage's HPARAMS length policy to `rows`; (kept, report).

    `hp` is the stage's HPARAMS row (max_seq_len, length_policy).

    Under `drop`, over-length rows are first offered to `split_over_length`
    (GitLab #964): a conversation too long for the window is recovered as the
    assistant-turn prefixes that fit, so the longest — hardest — rows are not
    lost whole. Whatever no prefix of fits is then dropped and counted, and
    `check_drop_rate` lets a stage fail loudly when too much went.
    """
    count = count or default_counter()
    policy = hp.get('length_policy', 'drop')
    split_stats = None
    if policy == 'drop':
        rows, split_stats = split_over_length(rows, count, hp['max_seq_len'])
    kept, report = length_report(rows, count, hp['max_seq_len'], policy)
    if split_stats is not None:
        report['split'] = split_stats
    if log:
        log(describe(report, label))
    return kept, report
