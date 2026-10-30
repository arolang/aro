"""Training sequence length, set from what `aro ask` serves (GitLab #925).

`max_seq_len` was 4096. A served first turn is longer than that on its own:
the shipped prompt, the generated tool catalogue and the template's tool
schemas come to ~5.7k tokens before the user has typed anything (measured
with the student's tokenizer; `served_first_turn_tokens`), and every tool
round adds a call and its result on top. So every row rendered the way it is
served (GitLab #919) was longer than the window, and mlx_lm truncates
silently: under `--mask-prompt` a truncated row keeps a prefix of its answer
or none of it.

The window is now the served context window — `context_length` in the model
manifest `aro ask` ships (`Sources/AROAsk/ModelManager.swift`, 8192). That is
the longest sequence the model is ever asked to continue, so a row longer
than it is a conversation no user can have, and the honest policy is to drop
it and say how many went. `length_report` counts every row, keeps a
histogram, and the stages write it to stats.json.
"""

from __future__ import annotations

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
    report = {
        'max_seq_len': int(max_seq_len),
        'policy': policy,
        'estimated': bool(getattr(count, 'estimated', False)),
        'rows': len(rows),
        'over_max': len(over),
        'dropped': len(over) if policy == 'drop' else 0,
        'truncated_by_trainer': len(over) if policy == 'keep' else 0,
        'over_max_by_task': dict(over_by_task),
        'p50': pct(50), 'p95': pct(95), 'max': srt[-1] if srt else 0,
        'histogram': histogram(lengths),
    }
    return kept, report


def describe(report, label='rows'):
    est = ' (estimated)' if report.get('estimated') else ''
    return (f'Length{est}: {report["rows"]} {label}, p50 {report["p50"]}, '
            f'p95 {report["p95"]}, max {report["max"]} tokens; '
            f'{report["over_max"]} over max_seq_len {report["max_seq_len"]} '
            f'-> policy {report["policy"]!r} (dropped {report["dropped"]}, '
            f'left to truncate {report["truncated_by_trainer"]})')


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
    """
    count = count or default_counter()
    kept, report = length_report(rows, count, hp['max_seq_len'],
                                 hp.get('length_policy', 'drop'))
    if log:
        log(describe(report, label))
    return kept, report
