#!/usr/bin/env python3
"""Preference pairs whose preferred side is better, not longer (GitLab #799).

`data/dpo/dpo_pairs_raw.jsonl` holds 717 rows carrying exactly three fields —
prompt, chosen, rejected. No reason the rejected one was rejected, no record
of where either came from, so nothing downstream can audit the signal or
re-derive it when the language moves. In 68.6% of those rows the chosen answer
is the longer one; the anti-hallucination pairs are one verb swapped in an
otherwise identical program, a negative no model has to work for; and
31_failure_dpo yields five pairs out of 2 685 recorded failures because its
Jaccard threshold almost never matches a templated prompt.

Preference data should differ in the thing being preferred and in as little
else as possible. Every pair here is built from one program in two states:

  * **rejected** — the program with one thing wrong with it, and the oracle's
    own complaint recorded alongside,
  * **chosen** — the same program with that one thing right.

They differ by a preposition, a period, a verb, a qualifier. The length
difference is a handful of characters, so length cannot be the signal, and
`reason` and `origin` travel with every row.

**Two families.** The *repair* family above is graded by the checker: the
rejected side fails `aro check`. The *semantic* family (GitLab #927) is the
mistake the checker cannot see: lib/semantic_mutations.py applies one
recurring semantic error (`+` for `++`, swapped operands, a dropped guard,
`<xs: 0>` read as the first element, an exclusive range, `is null` after a
Retrieve, `Emit` for `Deliver`, …) to a program that RUNS, and the pair is
kept only when the mutant still passes `aro check` without a new warning and
`aro run` observably disagrees with the original. Its sources are the
Examples whose run matches their expected.txt (prompt: plan.md), the curated
material, and the pairs corpus, each program run twice to prove it
deterministic before it can be a reference.

**Where the pairs go.** Run as a pipeline stage (no arguments), both families
are written under output/work/preference/ (lib/paths.py):

    semantic_pairs.jsonl   kind=semantic, oracle=run    (GitLab #927)
    repair_pairs.jsonl     kind=repair,   oracle=check… (GitLab #799)

One JSON object per line, the schema every preference consumer reads:

    prompt          the user's request (plain text; no system prompt, no template)
    chosen          the correct answer: ```aro fenced program, or `### <file>`
                    sections for a multi-file application
    rejected        the same answer with the one mistake
    reason          what the oracle observed (the run's first differing line,
                    or the checker's diagnostic)
    reason_class    'semantic:<class>' | the repair category
    origin          'semantic_mutation:<class>' | 'repair_loop:<category>'
    oracle          'run' | 'check' | 'check_warning' | 'catalog' | 'style'
    kind            'semantic' | 'repair'
    source          where the correct program came from (example:<Name>, …)
    chosen_output / rejected_output   normalised `aro run` transcripts (semantic)
    observed        'output_differs' | 'runtime_error' (semantic)
    aro_version     the binary that graded it

    python3 Train/scripts/35_preference_pairs.py                 # stage: both families
    python3 Train/scripts/35_preference_pairs.py --dry-run --limit 20
    python3 Train/scripts/35_preference_pairs.py --kind repair --out data/dpo/repair_pairs.jsonl
    python3 Train/scripts/35_preference_pairs.py --audit data/dpo/dpo_pairs_raw.jsonl
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import statistics
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR.parent / 'lib'))

import aro_oracle  # noqa: E402
import config  # noqa: E402
import revalidate_corpus as rc  # noqa: E402


def _load_thinking_generator():
    """34_thinking_pairs holds the mutation table; both stages want the same
    "one thing wrong, and here is what the oracle said" construction."""
    spec = importlib.util.spec_from_file_location(
        'thinking_pairs', SCRIPT_DIR / '34_thinking_pairs.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


thinking = _load_thinking_generator()

DEFAULT_SOURCE = SCRIPT_DIR.parent / 'data' / 'corpus' / 'material' / 'curated.jsonl'

# How much longer the chosen side may be before the pair teaches length.
# A one-token repair moves a program by a few characters; anything beyond a
# quarter is a different answer, not a corrected one.
LENGTH_RATIO_LIMIT = 1.25


def length_bias(pairs):
    """How much of the preference is explained by length alone."""
    if not pairs:
        return {}
    deltas = [len(p['chosen']) - len(p['rejected']) for p in pairs]
    longer = sum(1 for d in deltas if d > 0)
    return {
        'pairs': len(pairs),
        'chosen_longer_pct': round(100.0 * longer / len(pairs), 1),
        'median_delta_chars': int(statistics.median(deltas)),
        'mean_chosen_chars': int(statistics.mean(len(p['chosen']) for p in pairs)),
        'mean_rejected_chars': int(statistics.mean(len(p['rejected']) for p in pairs)),
    }


def build_pairs(source: Path, limit=0, seed=0, ratio_limit=LENGTH_RATIO_LIMIT):
    stats = {'programs': 0, 'mutations_tried': 0, 'not_broken': 0,
             'length_mismatch': 0, 'pairs': 0}
    by_category = {}
    pairs = []
    verbs, _vp, _known = rc.load_catalogs()
    import random
    rng = random.Random(seed)

    for line in open(source):
        line = line.strip()
        if not line:
            continue
        record = json.loads(line)
        if config.is_jsonl_metadata_record(record):
            continue
        instruction = rc.prompt_text(record)
        blocks = aro_oracle.aro_blocks(rc.answer_text(record))
        if not instruction or len(blocks) != 1:
            continue
        code = blocks[0].strip()
        ok, _error = aro_oracle.check_block(code)
        if ok is not True:
            continue
        stats['programs'] += 1
        order = list(thinking.MUTATIONS)
        rng.shuffle(order)
        order.sort(key=lambda entry: by_category.get(entry[0], 0))
        for category, mutate, oracle in order:
            result = mutate(code)
            if not result:
                continue
            broken, explanation = result
            if broken.strip() == code:
                continue
            stats['mutations_tried'] += 1
            outcome = thinking.handle_oracle_outcome(
                category, oracle, broken, explanation, stats, verbs=verbs)
            if outcome is None:
                continue
            reason = outcome[1]
            chosen = f'```aro\n{code}\n```'
            rejected = f'```aro\n{broken.strip()}\n```'
            ratio = max(len(chosen), len(rejected)) / max(
                1, min(len(chosen), len(rejected)))
            if ratio > ratio_limit:
                stats['length_mismatch'] += 1
                continue
            pairs.append({
                'prompt': instruction,
                'chosen': chosen,
                'rejected': rejected,
                'reason': reason,
                'reason_class': category,
                'origin': f'repair_loop:{category}',
                'oracle': oracle,
                'kind': 'repair',
                'source': rc.pair_source(record) or str(source.name),
                'aro_version': aro_oracle.aro_version(),
            })
            by_category[category] = by_category.get(category, 0) + 1
            stats['pairs'] += 1
            break
        if limit and stats['pairs'] >= limit:
            break
    stats['by_category'] = by_category
    return pairs, stats


# ── The semantic family (GitLab #927) ────────────────────────────────────────

def render_answer(files: dict) -> str:
    """An application as the assistant would answer with it."""
    aro = {k: v for k, v in files.items() if k.endswith('.aro')}
    if len(files) == 1 and len(aro) == 1:
        return f'```aro\n{next(iter(aro.values())).strip()}\n```'
    parts = []
    for name in sorted(files, key=lambda n: (not n.endswith('.yaml'), n)):
        lang = 'aro' if name.endswith('.aro') else (
            'yaml' if name.endswith(('.yaml', '.yml', '.store')) else '')
        parts.append(f'### {name}\n```{lang}\n{files[name].strip()}\n```')
    return '\n\n'.join(parts)


def _program(prompt, files, source):
    return {'prompt': prompt, 'files': dict(files), 'source': source}


def example_programs():
    """Examples whose `aro run` matches their expected.txt; prompt = plan.md."""
    import example_apps
    out, skipped = [], {}
    for app in example_apps.discover():
        ok, why = example_apps.runnable(app)
        if ok and not app.plan.strip():
            ok, why = False, 'no plan.md'
        if ok:
            ok, _out, why = example_apps.verify(app)
            why = 'does not match expected.txt' if not ok else why
        if not ok:
            skipped[why] = skipped.get(why, 0) + 1
            continue
        out.append(_program(app.plan.strip(), app.files, f'example:{app.name}'))
    return out, skipped


def corpus_programs(path: Path, prefix: str, limit=0):
    """Single-block, terminating programs from a pairs-shaped JSONL file."""
    out = []
    if not path or not Path(path).exists():
        return out
    seen = set()
    for line in open(path):
        line = line.strip()
        if not line:
            continue
        try:
            record = json.loads(line)
        except json.JSONDecodeError:
            continue
        if config.is_jsonl_metadata_record(record):
            continue
        instruction = rc.prompt_text(record)
        blocks = aro_oracle.aro_blocks(rc.answer_text(record))
        if not instruction or len(blocks) != 1:
            continue
        code = blocks[0].strip()
        if ('Application-Start' not in code or aro_oracle.is_server_program(code)
                or code in seen):
            continue
        seen.add(code)
        source = rc.pair_source(record) or prefix
        out.append(_program(instruction, {'main.aro': code}, f'{prefix}:{source}'))
        if limit and len(out) >= limit:
            break
    return out


def _normalised_run(files, timeout):
    import example_apps
    import functional_eval
    rc_, out = example_apps.run_files(files, timeout=timeout)
    return rc_, functional_eval.normalise(out)


def grade_program(program, per_class=2, timeout=20):
    """Every semantic negative one program yields: (pairs, stats)."""
    import example_apps
    import semantic_mutations as sm
    stats = {'programs': 0, 'nondeterministic': 0, 'base_failed': 0,
             'mutants': 0, 'checker_saw_it': 0, 'same_behaviour': 0,
             'did_not_finish': 0, 'pairs': 0}
    files = program['files']
    ok, base_check = example_apps.check_files(files)
    if ok is not True:
        stats['base_failed'] += 1
        return [], stats
    rc1, out1 = _normalised_run(files, timeout)
    if rc1 != 0:
        stats['base_failed'] += 1
        return [], stats
    rc2, out2 = _normalised_run(files, timeout)
    if rc2 != 0 or out2 != out1:
        stats['nondeterministic'] += 1
        return [], stats
    stats['programs'] += 1
    base_warnings = example_apps.warnings_of(base_check)
    pairs = []
    for target in sorted(k for k in files if k.endswith('.aro')):
        for cls, mutant, desc in sm.mutants(files[target], per_class=per_class):
            stats['mutants'] += 1
            bad_files = dict(files, **{target: mutant})
            ok, out = example_apps.check_files(bad_files)
            if ok is not True or example_apps.warnings_of(out) != base_warnings:
                stats['checker_saw_it'] += 1
                continue
            rc_m, out_m = _normalised_run(bad_files, timeout)
            verdict = sm.observed_difference(out1, rc_m, out_m)
            if verdict is None:
                stats['did_not_finish' if rc_m is None else 'same_behaviour'] += 1
                continue
            observed, reason = verdict
            pairs.append({
                'prompt': program['prompt'],
                'chosen': render_answer(files),
                'rejected': render_answer(bad_files),
                'reason': f'{desc}; {reason}',
                'reason_class': f'semantic:{cls}',
                'origin': f'semantic_mutation:{cls}',
                'oracle': 'run',
                'kind': 'semantic',
                'observed': observed,
                'source': program['source'],
                'mutated_file': target,
                'chosen_output': out1[:2000],
                'rejected_output': out_m[:2000],
                'aro_version': aro_oracle.aro_version(),
            })
            stats['pairs'] += 1
    return pairs, stats


def build_semantic_pairs(programs, limit=0, per_class=2, workers=6, timeout=20,
                         per_program_cap=6):
    """Grade every program; at most `per_program_cap` pairs from one program,
    spread over its mistake classes, so one long example cannot dominate."""
    from concurrent.futures import ThreadPoolExecutor
    totals, pairs, by_class = {}, [], {}
    programs = list(programs)
    chunk = max(1, workers) * 2
    with ThreadPoolExecutor(max(1, workers)) as pool:
        # In chunks, so a --limit run stops grading once it has enough
        # instead of waiting for every program already handed to the pool.
        for start in range(0, len(programs), chunk):
            results = pool.map(lambda p: grade_program(p, per_class, timeout),
                               programs[start:start + chunk])
            for got, stats in results:
                for k, v in stats.items():
                    totals[k] = totals.get(k, 0) + v
                chosen, classes = [], set()
                # one per class first, then the rest
                for pair in sorted(got, key=lambda p: p['reason_class']):
                    if pair['reason_class'] not in classes:
                        classes.add(pair['reason_class'])
                        chosen.append(pair)
                for pair in got:
                    if len(chosen) >= per_program_cap:
                        break
                    if pair not in chosen:
                        chosen.append(pair)
                for pair in chosen[:per_program_cap]:
                    pairs.append(pair)
                    by_class[pair['reason_class']] = by_class.get(pair['reason_class'], 0) + 1
            print(f'  graded {min(start + chunk, len(programs))}/{len(programs)} '
                  f'programs, {len(pairs)} semantic pairs', flush=True)
            if limit and len(pairs) >= limit:
                break
    totals['kept'] = len(pairs[:limit] if limit else pairs)
    totals['by_class'] = by_class
    return (pairs[:limit] if limit else pairs), totals


def semantic_sources(curated: Path, pairs_file: Path, max_corpus=1500,
                     with_examples=True):
    programs, report = [], {}
    if with_examples:
        examples, skipped = example_programs()
        programs += examples
        report['examples'] = len(examples)
        report['examples_skipped'] = skipped
    cur = corpus_programs(curated, 'curated')
    programs += cur
    report['curated'] = len(cur)
    corpus = corpus_programs(pairs_file, 'pairs', limit=max_corpus)
    programs += corpus
    report['pairs_corpus'] = len(corpus)
    return programs, report


def _write_jsonl(path: Path, rows):
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, 'w') as handle:
        for row in rows:
            handle.write(json.dumps(row) + '\n')


def audit(path: Path):
    rows = []
    for line in open(path):
        line = line.strip()
        if not line:
            continue
        record = json.loads(line)
        chosen, rejected = record.get('chosen'), record.get('rejected')
        # Some rows carry a message list rather than a string; what is being
        # measured is how much text each side is, either way.
        if isinstance(chosen, list):
            chosen = '\n'.join(m.get('content') or '' for m in chosen
                               if isinstance(m, dict))
        if isinstance(rejected, list):
            rejected = '\n'.join(m.get('content') or '' for m in rejected
                                 if isinstance(m, dict))
        if isinstance(chosen, str) and isinstance(rejected, str):
            rows.append({'chosen': chosen, 'rejected': rejected})
    fields = set()
    for line in open(path):
        if line.strip():
            fields |= set(json.loads(line))
    print(f'{path}')
    print(f'  fields present : {sorted(fields)}')
    print(f'  reason logged  : {"reason" in fields}')
    print(f'  origin logged  : {"origin" in fields}')
    print(f'  length bias    : {length_bias(rows)}')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--source', type=Path, default=DEFAULT_SOURCE,
                        help='curated corpus (repair family, and a semantic source)')
    parser.add_argument('--pairs-source', type=Path, default=config.PAIRS_FILE,
                        help='pairs corpus mined for semantic sources')
    parser.add_argument('--kind', choices=('both', 'repair', 'semantic'),
                        default='both')
    parser.add_argument('--out', type=Path,
                        help='repair pairs destination (default: '
                             'output/work/preference/repair_pairs.jsonl)')
    parser.add_argument('--semantic-out', type=Path,
                        help='semantic pairs destination (default: '
                             'output/work/preference/semantic_pairs.jsonl)')
    parser.add_argument('--max-corpus-programs', type=int, default=1500)
    parser.add_argument('--no-examples', action='store_true')
    parser.add_argument('--workers', type=int, default=6)
    parser.add_argument('--audit', type=Path,
                        help='report the length bias of an existing file')
    parser.add_argument('--limit', type=int, default=0)
    parser.add_argument('--seed', type=int, default=0)
    parser.add_argument('--dry-run', action='store_true')
    args = parser.parse_args(argv)

    if args.audit:
        audit(args.audit)
        return 0
    if not aro_oracle.aro_bin():
        print('no `aro` binary — every rejected side is rejected by the '
              'oracle, so there is nothing to do.', file=sys.stderr)
        return 2

    import paths
    results = {}
    if args.kind in ('both', 'repair'):
        pairs, stats = build_pairs(args.source, args.limit, args.seed)
        print(f'repair family, {args.source}: {stats}')
        print(f'  length bias: {length_bias(pairs)}')
        print(f'  every pair carries a reason: '
              f'{all(p.get("reason") for p in pairs)}')
        results['repair'] = (pairs, args.out or paths.REPAIR_PAIRS_FILE)
    if args.kind in ('both', 'semantic'):
        programs, report = semantic_sources(
            args.source, args.pairs_source,
            max_corpus=args.max_corpus_programs,
            with_examples=not args.no_examples)
        print(f'semantic family sources: {report}')
        pairs, stats = build_semantic_pairs(programs, limit=args.limit,
                                            workers=args.workers)
        print(f'semantic family: {stats}')
        print(f'  length bias: {length_bias(pairs)}')
        results['semantic'] = (pairs, args.semantic_out or paths.SEMANTIC_PAIRS_FILE)

    if args.dry_run:
        for kind, (pairs, _dest) in results.items():
            for pair in pairs[:2]:
                print(f'\n--- {kind} sample ---')
                print(f'prompt  : {pair["prompt"][:100]}')
                print(f'reason  : {pair["reason"]}')
                print(f'origin  : {pair["origin"]}')
                print(f'lengths : chosen {len(pair["chosen"])} / '
                      f'rejected {len(pair["rejected"])}')
        print('dry run — nothing written')
        return 0
    for kind, (pairs, dest) in results.items():
        _write_jsonl(dest, pairs)
        print(f'wrote {len(pairs)} {kind} preference pairs -> {dest}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
