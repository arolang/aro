"""The curator: what the next round learns, and what it must not (GitLab #946).

Three kinds of material, every row of which passed the judge:

  sft.jsonl         verified answers to tasks the candidate failed — its own
                    self-repairs, teacher repairs, and the task's reference
                    (the toolchain-verified program a mutation was made from)
                    — rendered in the served format (`served_format`, #919)
  preference.jsonl  {prompt, chosen, rejected, reason, reason_class, origin,
                    oracle, kind, …} — the schema of scripts/35_preference_pairs.py,
                    which `student_training.load_preference_pairs` reads; the
                    failed attempt is rejected, a verified answer for the same
                    task chosen, the judge's reason attached
  rft.jsonl         the candidate's own passing samples, best of k per task
                    (highest rung, then shortest — `37_best_of_n_rft.py`'s rule)

`train.jsonl` / `valid.jsonl` beside them are the mixture the proxy trains on:
SFT + RFT + the anchor rows, in served chat format.

Guards against collapse, in the order they apply:

  * **no unverified row**: a row whose verdict did not pass is refused, and
    the counts say so (it cannot happen through this module's own paths; the
    check is the promise written as code);
  * **the benchmark**: any row whose prompt is a near-duplicate (char-3-gram
    Jaccard ≥ 0.85, GitLab #785) of a benchmark or functional-suite prompt is
    dropped — every kind, every source. This is the one place the forge reads
    the frozen benchmark, and it reads it only to exclude;
  * **the corpus**: an SFT or RFT row whose prompt the corpus already has is
    dropped (retraining what the corpus says adds nothing). Preference pairs
    are exempt: their rejected side is the candidate's own new mistake;
  * **length**: a pair whose sides differ by more than `length_ratio` is
    dropped (#799 — the preference must not be explained by length), and a
    row over the served window (8 192 tokens, #925, estimated at 4 chars per
    token) is dropped, never truncated;
  * **per-class caps**: at most `class_cap` rows of a kind per class;
  * **the anchor mix**: a fixed share of every round's mixture is human-curated
    (data/corpus/material/curated.jsonl) and execution-verified (Examples),
    drawn with a seed that does not change between rounds;
  * **a ceiling on model-generated rows**: rows whose answer a model wrote
    (actor or teacher) may be at most `generated_ceiling` of the mixture; the
    lowest-weighted are cut first.
"""

from __future__ import annotations

import hashlib
import json
import math
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import paths  # noqa: E402

from forge import state  # noqa: E402
from forge import tasks as T  # noqa: E402

DEFAULTS = {
    'class_cap': 40,
    'anchor_share': 0.3,
    'generated_ceiling': 0.5,
    'length_ratio': 1.5,
    'benchmark_threshold': 0.85,
    'corpus_threshold': 0.85,
    'max_tokens': 8192,
    'valid_share': 0.05,
    'anchor_seed': 946,
}
CHARS_PER_TOKEN = 4.0

TASK_TYPE = {'write': 'code_generation', 'fix': 'correction',
             'question': 'syntax_qa', 'tools': 'tool_calling'}


# ── the indices the guards read ─────────────────────────────────────────────

def benchmark_prompts():
    """Every frozen-benchmark and functional-suite prompt — read to exclude,
    never to mine."""
    out = []
    try:
        import held_out_benchmark
        out += [p.get('prompt', '') for p in held_out_benchmark.load_benchmark().get('prompts', [])]
    except Exception:  # noqa: BLE001 — no benchmark file: nothing to exclude
        pass
    try:
        import functional_eval
        try:
            out += [t.get('prompt', '') for t in functional_eval.load_tasks(suite='release')]
        except FileNotFoundError:
            out += [t.get('prompt', '') for t in functional_eval.load_tasks(suite='core')]
    except Exception:  # noqa: BLE001
        pass
    return [p for p in out if p]


def build_index(texts, threshold):
    import leakage
    index = leakage.NearDuplicateIndex(threshold=threshold)
    index.add_all(texts, label='x')
    return index


def corpus_index(threshold):
    import leakage
    return leakage.build_corpus_index(threshold=threshold)


# ── rendering ───────────────────────────────────────────────────────────────

_SYSTEM = None


def system_prompt():
    """The served system prompt (config.build_system_prompt, the text the CLI
    compiles in, GitLab #920)."""
    global _SYSTEM
    if _SYSTEM is None:
        import config
        try:
            _SYSTEM = config.build_system_prompt()
        except FileNotFoundError:
            # No knowledge base on this checkout. The prompt is built from
            # the catalogs when they exist, so an empty one yields the same
            # text — the export's system_prompt_sha16 matches it.
            _SYSTEM = config.build_system_prompt(kb={})
    return _SYSTEM or None


def _render(messages):
    import served_format
    return served_format.render_served(messages, system_prompt=system_prompt())


def _trajectory_messages(sample):
    """The served turn as aro ask recorded it, up to the final answer."""
    msgs = [m for m in (sample.get('messages') or []) if isinstance(m, dict)]
    out = []
    for m in msgs:
        role = m.get('role')
        if role not in ('user', 'assistant', 'tool'):
            continue
        entry = {'role': role, 'content': m.get('content') or ''}
        calls = m.get('tool_calls')
        if isinstance(calls, str):
            # `aro ask --json` records the calls as the JSON text the model's
            # history carried, not as a list.
            try:
                calls = json.loads(calls)
            except ValueError:
                calls = None
        if role == 'assistant' and calls:
            m = dict(m, tool_calls=calls)
            entry['tool_calls'] = [
                {'function': {'name': (c.get('function') or c).get('name'),
                              'arguments': _args((c.get('function') or c).get('arguments'))}}
                for c in m['tool_calls']]
        out.append(entry)
    if not out or out[-1]['role'] != 'assistant' or not out[-1]['content'].strip():
        return None
    return out


def _args(raw):
    if isinstance(raw, str):
        try:
            return json.loads(raw)
        except ValueError:
            return {'raw': raw}
    return raw or {}


def _tokens(row):
    return sum(len(m.get('content') or '') + len(json.dumps(m.get('tool_calls') or []))
               for m in row['messages']) / CHARS_PER_TOKEN


def _meta(rid, task, origin, verdict, generated):
    return {'round': rid, 'task_id': task['id'], 'cls': task['cls'], 'job': task['job'],
            'origin': origin, 'rung': (verdict or {}).get('highest_rung'),
            'generated': generated}


def sft_row(rid, task, answer, verdict, origin, generated):
    msgs = _render([{'role': 'user', 'content': T.single_turn_prompt(task)},
                    {'role': 'assistant', 'content': answer}])
    return {'messages': msgs, 'task_type': TASK_TYPE.get(task['job'], 'code_generation'),
            'source': f'forge_{origin}', 'weight': (verdict or {}).get('weight', 0.5),
            '_forge': _meta(rid, task, origin, verdict, generated)}


def trajectory_row(rid, task, sample, verdict, origin='actor'):
    msgs = _trajectory_messages(sample)
    if msgs is None:
        return None
    return {'messages': _render(msgs),
            'task_type': TASK_TYPE.get(task['job'], 'code_generation'),
            'source': f'forge_{origin}', 'weight': verdict.get('weight', 0.5),
            '_forge': _meta(rid, task, origin, verdict, True)}


def pair_row(rid, task, chosen, rejected, rejected_verdict, origin, generated):
    return {'prompt': T.single_turn_prompt(task), 'chosen': chosen, 'rejected': rejected,
            'reason': rejected_verdict.get('reason') or '',
            'reason_class': rejected_verdict.get('failure_class') or 'unknown',
            'origin': f'forge:{origin}', 'oracle': _oracle(rejected_verdict),
            'kind': 'forge', 'source': task.get('origin') or task['source'],
            'round': rid, 'task_id': task['id'], 'cls': task['cls'], 'job': task['job'],
            'generated': generated}


def _oracle(verdict):
    fc = (verdict.get('failure_class') or '').split(':')[0]
    return fc if fc in ('lint', 'catalog', 'check', 'run', 'test', 'rubric',
                        'trajectory') else 'judge'


# ── anchors ─────────────────────────────────────────────────────────────────

def anchor_rows(n, seed=DEFAULTS['anchor_seed']):
    """`n` human-curated and execution-verified rows, the same draw every
    round (the seed does not move), half from each where both have enough."""
    import leakage
    if n <= 0:
        return []
    leakage.assert_mineable([paths.CURATED_FILE])
    rng = random.Random(seed)
    curated = []
    if paths.CURATED_FILE.exists():
        for line in paths.CURATED_FILE.read_text().splitlines():
            if not line.strip():
                continue
            try:
                rec = json.loads(line)
            except ValueError:
                continue
            prompt = rec.get('instruction') or rec.get('prompt')
            answer = rec.get('output') or rec.get('response') or rec.get('completion')
            if isinstance(prompt, str) and isinstance(answer, str) and prompt and answer:
                curated.append(('curated', prompt, answer))
    examples = []
    try:
        import example_apps
        for app in example_apps.discover():
            if app.plan.strip() and example_apps.runnable(app)[0]:
                examples.append(('example', app.plan.strip(),
                                 T.reference_answer({'reference': app.aro_files})))
    except Exception:  # noqa: BLE001 — no Examples checkout: curated only
        pass
    rng.shuffle(curated)
    rng.shuffle(examples)
    half = n // 2
    picked = examples[:half]
    picked += curated[:n - len(picked)]
    if len(picked) < n:
        picked += examples[half:half + (n - len(picked))]
    rows = []
    for origin, prompt, answer in picked:
        rows.append({'messages': _render([{'role': 'user', 'content': prompt},
                                          {'role': 'assistant', 'content': answer}]),
                     'task_type': 'code_generation', 'source': f'forge_anchor_{origin}',
                     'weight': 1.0, '_forge': {'origin': f'anchor:{origin}',
                                               'generated': False}})
    return rows


# ── curation ────────────────────────────────────────────────────────────────

def _final(verdicts):
    return [v for v in verdicts if v.get('variant', 'final') == 'final']


def _length_ok(a, b, ratio):
    la, lb = len(a or ''), len(b or '')
    return min(la, lb) > 0 and max(la, lb) / min(la, lb) <= ratio


def _key(*parts):
    return hashlib.sha256('\x00'.join(p or '' for p in parts).encode()).hexdigest()


def curate(rid, tasks, verdicts, samples, repairs, *, opts=None,
           bench_index=None, corpus_idx=None, anchors=None, log=None):
    """Write `<round>/data/`; returns the curation report."""
    from forge import repairer as R
    opts = {**DEFAULTS, **(opts or {})}
    log = log or (lambda m: state.log(rid, m))
    tasks_by_id = {t['id']: t for t in tasks}
    samples_by_key = {(s['task_id'], s['sample']): s for s in samples}
    finals = _final(verdicts)
    by_task = {}
    for v in finals:
        by_task.setdefault(v['task_id'], []).append(v)
    drops = {}

    def drop(why):
        drops[why] = drops.get(why, 0) + 1

    sft, rft, pairs = [], [], []
    for tid, vs in by_task.items():
        task = tasks_by_id.get(tid)
        if task is None:
            continue
        passing = [v for v in vs if v.get('passed') is True]
        failing = [v for v in vs if v.get('passed') is False]
        # RFT: the candidate's own best passing sample.
        if passing:
            best = sorted(passing, key=lambda v: (-v.get('weight', 0),
                                                  len(samples_by_key.get((tid, v['sample']), {})
                                                      .get('reply') or '')))[0]
            row = trajectory_row(rid, task, samples_by_key.get((tid, best['sample'])) or {},
                                 best, origin='rft')
            if row is None:
                drop('rft: no final answer in the trajectory')
            else:
                rft.append(row)
        # A verified answer to pair against the failures: a passing sample, a
        # repair, or the reference.
        chosen = None
        if passing:
            v = passing[0]
            chosen = (R.answer_text(task, v, samples_by_key.get((tid, v['sample']))),
                      v, 'actor', True)
        for rep in repairs:
            if rep['task_id'] == tid and rep['verdict'].get('passed'):
                sft.append(sft_row(rid, task, rep['chosen'], rep['verdict'],
                                   rep['kind'], True))
                chosen = chosen or (rep['chosen'], rep['verdict'], rep['kind'], True)
                if rep['kind'] == 'self':
                    pairs.append(pair_row(rid, task, rep['chosen'], rep['rejected'],
                                          rep['rejected_verdict'], 'self_repair', True))
        ref = T.reference_answer(task)
        # A `tools` task is answered by calling tools; its reference is the
        # program the calls should leave behind, and as a printed answer it
        # would teach the model not to use them.
        if failing and ref and task.get('job') != 'tools':
            if task.get('grade_by') == 'doc_qa':
                ref_verdict = {'passed': True, 'weight': 0.6, 'highest_rung': 'rubric'}
            else:
                ref_verdict = {'passed': True, 'weight': 0.8 if task.get('expected_output')
                               else 0.5,
                               'highest_rung': 'run' if task['grade_by'] != 'aro_check'
                               else 'check'}
            sft.append(sft_row(rid, task, ref, ref_verdict, 'reference', False))
            chosen = chosen or (ref, ref_verdict, 'reference', False)
        if chosen is None:
            continue
        text, _cv, origin, generated = chosen
        for v in failing:
            rejected = R.answer_text(task, v, samples_by_key.get((tid, v['sample'])))
            if not rejected.strip():
                drop('pair: empty rejected side')
                continue
            if rejected.strip() == (text or '').strip():
                drop('pair: identical sides')
                continue
            pairs.append(pair_row(rid, task, text, rejected, v, origin, generated))

    # ── guards ──────────────────────────────────────────────────────────────
    report = {'round': rid, 'opts': opts}
    unverified = [r for r in sft + rft if not (r.get('weight') or 0) > 0]
    if unverified:
        raise AssertionError(f'{len(unverified)} unverified rows reached the curator')

    if bench_index is None:
        bench_index = build_index(benchmark_prompts(), opts['benchmark_threshold'])
    if corpus_idx is None:
        corpus_idx = corpus_index(opts['corpus_threshold'])

    def user_text(row):
        if 'prompt' in row:
            return row['prompt']
        return next((m['content'] for m in row['messages'] if m['role'] == 'user'), '')

    def keep(row, kind):
        prompt = user_text(row)
        if bench_index.matches(prompt):
            drop(f'{kind}: near-duplicate of a benchmark prompt')
            return False
        if kind in ('sft', 'rft') and corpus_idx.matches(prompt):
            drop(f'{kind}: the corpus already has this prompt')
            return False
        if kind == 'preference' and not _length_ok(row['chosen'], row['rejected'],
                                                     opts['length_ratio']):
            drop('preference: length mismatch')
            return False
        if kind != 'preference' and _tokens(row) > opts['max_tokens']:
            drop(f'{kind}: longer than the served window')
            return False
        return True

    seen = set()

    def dedup(rows, kind):
        out = []
        for r in rows:
            k = _key(kind, user_text(r), json.dumps(r.get('messages') or
                                                    [r.get('chosen'), r.get('rejected')]))
            if k in seen:
                drop(f'{kind}: duplicate')
                continue
            seen.add(k)
            out.append(r)
        return out

    sft = [r for r in dedup(sft, 'sft') if keep(r, 'sft')]
    rft = [r for r in dedup(rft, 'rft') if keep(r, 'rft')]
    pairs = [r for r in dedup(pairs, 'preference') if keep(r, 'preference')]

    def cap(rows, kind, cls_of):
        counts, out = {}, []
        for r in sorted(rows, key=lambda r: -(r.get('weight') or 0)):
            c = cls_of(r)
            if counts.get(c, 0) >= opts['class_cap']:
                drop(f'{kind}: class cap')
                continue
            counts[c] = counts.get(c, 0) + 1
            out.append(r)
        return out

    sft = cap(sft, 'sft', lambda r: r['_forge']['cls'])
    rft = cap(rft, 'rft', lambda r: r['_forge']['cls'])
    pairs = cap(pairs, 'preference', lambda r: r['cls'])

    # Ceiling on model-generated rows, anchors included in the denominator.
    learned = sft + rft
    n_anchor = 0
    if learned and opts['anchor_share'] > 0:
        n_anchor = math.ceil(len(learned) * opts['anchor_share'] / (1 - opts['anchor_share']))
    anchors = (anchors if anchors is not None else anchor_rows(n_anchor, opts['anchor_seed']))
    anchors = anchors[:n_anchor]
    generated = sorted([r for r in learned if r['_forge']['generated']],
                       key=lambda r: -(r.get('weight') or 0))
    verified = [r for r in learned if not r['_forge']['generated']]
    total = len(learned) + len(anchors)
    allowed = int(opts['generated_ceiling'] * total) if total else 0
    if len(generated) > allowed:
        # Removing a generated row shrinks the total too: solve
        # g <= c * (v + a + g) for g.
        c = opts['generated_ceiling']
        allowed = int(c * (len(verified) + len(anchors)) / (1 - c)) if c < 1 else len(generated)
        for _ in generated[allowed:]:
            drop('generated-share ceiling')
        generated = generated[:allowed]
    kept_ids = {id(r) for r in generated} | {id(r) for r in verified}
    sft = [r for r in sft if id(r) in kept_ids]
    rft = [r for r in rft if id(r) in kept_ids]
    mixture = sft + rft + anchors

    out_dir = state.round_dir(rid) / 'data'
    state.write_jsonl(out_dir / 'sft.jsonl', sft)
    state.write_jsonl(out_dir / 'rft.jsonl', rft)
    state.write_jsonl(out_dir / 'preference.jsonl', pairs)
    state.write_jsonl(out_dir / 'anchors.jsonl', anchors)
    rng = random.Random(opts['anchor_seed'])
    shuffled = list(mixture)
    rng.shuffle(shuffled)
    n_valid = max(1, int(len(shuffled) * opts['valid_share'])) if len(shuffled) > 10 else 0
    state.write_jsonl(out_dir / 'valid.jsonl', shuffled[:n_valid])
    state.write_jsonl(out_dir / 'train.jsonl', shuffled[n_valid:])

    rows_added = {}
    for kind, rows, cls_of in (('sft', sft, lambda r: r['_forge']['cls']),
                               ('rft', rft, lambda r: r['_forge']['cls']),
                               ('preference', pairs, lambda r: r['cls'])):
        for r in rows:
            entry = rows_added.setdefault(cls_of(r), {})
            entry[kind] = entry.get(kind, 0) + 1
    gen_share = (len(generated) / len(mixture)) if mixture else 0.0
    report.update({
        'sft': len(sft), 'rft': len(rft), 'preference': len(pairs),
        'anchors': len(anchors), 'mixture': len(mixture),
        'generated_share': round(gen_share, 3), 'drops': dict(sorted(drops.items())),
        'rows_added': rows_added, 'length_bias': _length_bias(pairs),
        'by_origin': _count([r['_forge']['origin'] for r in mixture])
        | {f'pair:{k}': v for k, v in _count([p['origin'] for p in pairs]).items()},
    })
    (state.round_dir(rid) / 'curation.json').write_text(json.dumps(report, indent=1) + '\n')
    state.record('curator', rid, config={k: v for k, v in opts.items()},
                 metrics={k: report[k] for k in ('sft', 'rft', 'preference', 'anchors',
                                                 'mixture', 'generated_share')},
                 drop_reasons=drops, rows_in=len(finals), rows_out=len(mixture) + len(pairs),
                 artifacts={'data': str(out_dir)})
    log(f'curate: sft={len(sft)} rft={len(rft)} pairs={len(pairs)} anchors={len(anchors)} '
        f'generated={gen_share:.0%} drops={drops}')
    return report


def _count(items):
    out = {}
    for i in items:
        out[i] = out.get(i, 0) + 1
    return out


def _length_bias(pairs):
    if not pairs:
        return {}
    longer = sum(1 for p in pairs if len(p['chosen']) > len(p['rejected']))
    return {'pairs': len(pairs), 'chosen_longer_pct': round(100.0 * longer / len(pairs), 1)}
