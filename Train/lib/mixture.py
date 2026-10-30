"""One supervised mixture for the student, instead of three boosters (GitLab #923).

The shipped model used to be built in four fine-tunes: distil to the 8B
student, then a LoRA on `material` fused on top, a LoRA on `thinking` fused on
that, a LoRA on `conversation` fused on that (NB22 → NB23 → NB24 → NB25). Each
booster saw one narrow slice; sequential fine-tunes on disjoint slices are the
textbook setting for forgetting, and the fuse gate could refuse a regression
but never attribute one. Whatever the final model knew about writing and
fixing code was what survived two later fine-tunes that did not contain it.

Now NB22 trains ONE adapter on ONE dataset and fuses once. The dataset is the
assembled corpus (`05_dataset/train.jsonl`: generated, curated, tool
trajectories, REPL pairs, repairs — already filtered, weighted by
verification rung and expanded per assistant turn by NB17), the teacher's
distillation outputs, and the three former booster slices at the shares in
`config.STUDENT_MIXTURE`. Every row is tagged with the source it came from,
the whole is ordered by `curriculum.order_by_curriculum`, and a held-out slice
of each former booster corpus is kept back as an evaluation stratum
(`split_strata`, `evaluate_strata`) so what the boosters were meant to improve
is still measured, per stratum, on the one model.

`ARO_TRAIN_BOOSTER_CHAIN=1` (config.BOOSTER_CHAIN) restores the old chain:
NB22 trains without the slices and the meta pipeline runs NB23–25 again. It
exists for the A/B the issue asks for, not as a second way to ship.
"""

from __future__ import annotations

import json
import random
import re
from collections import Counter
from pathlib import Path

import paths

SLICES = ('material', 'thinking', 'conversation')


# ── Collectors: the three former booster corpora, as chat rows ───────────────

def _jsonl(path):
    path = Path(path)
    if not path.exists():
        return []
    rows = []
    for line in path.read_text().splitlines():
        if line.strip():
            try:
                rows.append(json.loads(line))
            except ValueError:
                continue
    return rows


def _pair_row(instruction, output, source, task_type):
    return {'messages': [{'role': 'user', 'content': instruction},
                         {'role': 'assistant', 'content': output}],
            'source': source, 'task_type': task_type}


def load_material(material_dir=None):
    """NB23's corpus: curated pairs and run_prompts.py failures with a
    hand-written `expected` (or a canonical.json answer). Never a failure's
    own `actual`."""
    d = Path(material_dir or paths.MATERIAL_DIR)
    rows = [_pair_row(r['instruction'], r['output'], 'material/curated',
                      r.get('task_type', 'code_generation'))
            for r in _jsonl(d / 'curated.jsonl') if r.get('instruction') and r.get('output')]
    canonical = {}
    if (d / 'canonical.json').exists():
        canonical = {k: v for k, v in json.loads((d / 'canonical.json').read_text()).items()
                     if not k.startswith('_')}
    for p in sorted(d.glob('*.json')):
        if p.name == 'canonical.json':
            continue
        try:
            rec = json.loads(p.read_text())
        except ValueError:
            continue
        prompt = (rec.get('prompt') or '').strip()
        answer = rec.get('expected') or canonical.get(prompt)
        if prompt and answer:
            rows.append(_pair_row(prompt, answer, 'material/runner', 'code_generation'))
    return rows


def load_thinking(eval_derived_dir=None, repair_traces=None):
    """NB24's corpus: reasoning traces and the eval feedback pairs.

    Templated pseudo-reasoning is dropped (GitLab #926): nearly every trace in
    thinking.jsonl enumerates each verb's role from a template, and gets
    Log's role wrong. The real traces come from `scripts/34_thinking_pairs.py`,
    which reasons from an actual `aro check` diagnostic; its rows reach the
    corpus through knowledge_pairs (stage 14c), or are read from
    `repair_traces` when given.
    """
    import config
    d = Path(eval_derived_dir or paths.EVAL_DERIVED_DIR)
    rows = []
    for name, source in (('thinking.jsonl', 'thinking/trace'),
                         ('eval_feedback_pairs.jsonl', 'thinking/feedback')):
        for r in _jsonl(d / name):
            if not (r.get('instruction') and r.get('output')):
                continue
            if config.thinking_trace(r['output']) is not None \
                    and config.thinking_trace_is_templated(r['output']):
                continue
            rows.append(_pair_row(r['instruction'], r['output'], source,
                                  r.get('task_type', 'code_generation')))
    if repair_traces:
        rows += [dict(r, source=r.get('source', 'repair_loop'))
                 for r in _jsonl(repair_traces) if r.get('messages')]
    return rows


def load_conversations(eval_derived_dir=None):
    """NB25's corpus: validated multi-turn edit conversations."""
    d = Path(eval_derived_dir or paths.EVAL_DERIVED_DIR)
    return [{'messages': r['messages'], 'source': 'conversation',
             'task_type': r.get('task_type', 'conversation')}
            for r in _jsonl(d / 'conversations.jsonl')
            if isinstance(r.get('messages'), list) and len(r['messages']) >= 3]


def load_slices():
    return {'material': load_material(), 'thinking': load_thinking(),
            'conversation': load_conversations()}


# ── Identity, strata, mixing ─────────────────────────────────────────────────

_WS = re.compile(r'\s+')


def prompt_key(row):
    """The first user turn, normalised: what makes two rows the same request."""
    for m in row.get('messages') or []:
        if m.get('role') == 'user':
            return _WS.sub(' ', (m.get('content') or '').strip().lower())[:300]
    return ''


def split_strata(slices, sizes, seed=923):
    """({name: held-out rows}, {name: training rows}).

    `sizes[name]` is the requested holdout; it shrinks to a fifth of a small
    slice, so a corpus of 24 conversations still trains on 19 of them.
    """
    rng = random.Random(seed)
    held, train = {}, {}
    for name, rows in slices.items():
        rows = list(rows)
        rng.shuffle(rows)
        n = min(int(sizes.get(name, 0)), len(rows) // 5) if rows else 0
        held[name], train[name] = rows[:n], rows[n:]
    return held, train


def _take(rows, n, rng):
    """`n` rows from `rows`: a sample when n is smaller, whole repeats plus a
    sample otherwise. Copies are interleaved by the curriculum later."""
    if n <= 0 or not rows:
        return []
    if n <= len(rows):
        return rng.sample(rows, n)
    whole, rest = divmod(n, len(rows))
    return list(rows) * whole + rng.sample(rows, rest)


def build_mixture(base_rows, slices, spec, exclude_keys=(), seed=923):
    """(rows, report): `base_rows` whole, each slice at its share of the result.

    base_rows: the assembled corpus plus the teacher's rows, already deduped.
    slices:    {name: rows} — the former booster corpora, minus their strata.
    spec:      {name: {'share': fraction of the final mixture, 'max_repeat': n}}.
    exclude_keys: prompt keys that must not be trained on (the strata).

    A slice's rows are removed from the base wherever they also occur there
    (NB05 and NB16 already seeded material and thinking into the corpus), so
    each request is governed by exactly one share. Every row is tagged with
    its `mixture_source`.
    """
    rng = random.Random(seed)
    exclude = set(exclude_keys)
    owned = {prompt_key(r) for rows in slices.values() for r in rows} | exclude
    base = [dict(r, mixture_source=r.get('mixture_source', 'corpus'))
            for r in base_rows if prompt_key(r) not in owned]

    shares = {n: float(spec.get(n, {}).get('share', 0.0)) for n in slices}
    total_share = sum(shares.values())
    if total_share >= 1.0:
        raise ValueError(f'slice shares sum to {total_share:.2f}; they must leave room '
                         f'for the corpus')
    final_size = len(base) / (1.0 - total_share) if base else 0

    out = list(base)
    report = {'base_rows_in': len(base_rows), 'base_rows_kept': len(base),
              'base_rows_owned_by_a_slice_or_stratum': len(base_rows) - len(base),
              'slices': {}}
    for name, rows in slices.items():
        rows = [r for r in rows if prompt_key(r) not in exclude]
        cap = len(rows) * int(spec.get(name, {}).get('max_repeat', 1))
        want = int(round(shares[name] * final_size))
        n = min(want, cap)
        taken = [dict(r, mixture_source=name) for r in _take(rows, n, rng)]
        out.extend(taken)
        report['slices'][name] = {'rows_in': len(rows), 'target': want, 'taken': n,
                                  'capped_by_max_repeat': want > cap,
                                  'repeats': round(n / len(rows), 2) if rows else 0}
    counts = Counter(r['mixture_source'] for r in out)
    report['rows'] = len(out)
    report['by_source'] = dict(counts)
    report['achieved_share'] = {k: round(v / max(1, len(out)), 4) for k, v in counts.items()}
    report['by_task_type'] = dict(Counter(r.get('task_type', 'unknown') for r in out))
    return out, report


# ── Strata evaluation ────────────────────────────────────────────────────────

_ARO_FENCE = re.compile(r'```aro\n(.*?)(?:```|$)', re.DOTALL)


def evaluate_strata(strata, generate, check_code):
    """{stratum: {'n', 'pass', 'rate'}} on the fused model.

    A row whose reference answer contains ARO passes when the reply's ARO
    passes `check_code`; a prose row passes when the reply has 30+ characters
    of prose. The same measurement for every stratum, so the three can be
    compared with each other and with the chain they replace.
    """
    out = {}
    for name, rows in strata.items():
        passed = 0
        for row in rows:
            msgs = row['messages']
            last = max(i for i, m in enumerate(msgs) if m.get('role') == 'assistant')
            reply = generate(msgs[:last]) or ''
            if '```aro' in (msgs[last].get('content') or ''):
                code = '\n\n'.join(b.strip() for b in _ARO_FENCE.findall(reply) if b.strip())
                ok = bool(code) and bool(check_code(code))
            else:
                ok = len(re.sub(r'```.*?```', '', reply, flags=re.DOTALL).strip()) >= 30
            passed += int(ok)
        out[name] = {'n': len(rows), 'pass': passed,
                     'rate': passed / len(rows) if rows else None}
    return out
