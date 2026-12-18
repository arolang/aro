#!/usr/bin/env python3
"""Mixture-share sweep for the student (GitLab #966).

The student's mixture puts the three former booster corpora at the shares in
config.STUDENT_MIXTURE — material 10 %, thinking 10 %, conversation 3 % — and
config.py says so plainly: none of those shares is measured, the reasons are
the priors. This is the A/B that measures them. Each variant below gets the
same short training on the same assembled base with nothing changed but its
shares, and is then scored on the functional benchmark (graded by running the
program) and on the held-out strata, and recorded in experiments.db (stage
`mixture_sweep`), so the choice is a query:

    # the decisive set, on the student's base
    python3 Train/scripts/mixture_sweep.py --data Train/output/work/05_dataset

    # a smoke run of the harness on a tiny model
    python3 Train/scripts/mixture_sweep.py --model mlx-community/Qwen3-0.6B-4bit \\
        --data /tmp/tiny --iters 4 --tasks 2 --variants baseline,material_heavy

`pick` prints the variant to ship: the best pass rate, but the prior when the
prior is indistinguishable from it — a change that measures the same is churn
— and you write it, with the reason, into config.STUDENT_MIXTURE and bump
STUDENT_MIXTURE_VERSION.

The execution weight is the other unmeasured prior, and this harness does not
sweep it: the weight is materialised as repetition during assembly
(17_dataset_assembly), so the committed base already carries it and re-applying
a different one here would double-count. `ARO_TRAIN_EXECUTION_WEIGHT`
(curriculum.py) lets assembly be re-run at 1, 2 or 3; this harness then scores
each re-run base the same way, and the comparison across those runs is the
weight measurement.
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR.parent / 'lib'))

import config  # noqa: E402
import curriculum  # noqa: E402
import eval_stats  # noqa: E402
import mixture  # noqa: E402
import student_training as st  # noqa: E402
from train_utils import run_lora  # noqa: E402

# Qwen3-8B's shape, for the trainable-parameter column.
QWEN3_8B_SHAPE = dict(n_layers=36, hidden=4096, intermediate=12288, kv_dim=1024)

# The share grid: the priors, and the one change to each lever that would
# decide whether the prior was right. A share is a fraction of the FINAL
# mixture and must leave room for the corpus (build_mixture raises otherwise).
VARIANTS = {
    'baseline':           (0.10, 0.10, 0.03),   # the priors (config.STUDENT_MIXTURE)
    'material_heavy':     (0.20, 0.10, 0.03),
    'material_light':     (0.05, 0.10, 0.03),
    'thinking_heavy':     (0.10, 0.20, 0.03),
    'thinking_light':     (0.10, 0.05, 0.03),
    'conversation_heavy': (0.10, 0.10, 0.10),
    'conversation_light': (0.10, 0.10, 0.01),
}
# The sweep varies shares, not the repeat caps; the caps stay at the priors'.
MAX_REPEAT = {'material': 2, 'thinking': 2, 'conversation': 3}


def spec_for(name):
    """The build_mixture spec for a variant: its shares at the priors' caps."""
    material, thinking, conversation = VARIANTS[name]
    return {'material': {'share': material, 'max_repeat': MAX_REPEAT['material']},
            'thinking': {'share': thinking, 'max_repeat': MAX_REPEAT['thinking']},
            'conversation': {'share': conversation,
                             'max_repeat': MAX_REPEAT['conversation']}}


def is_prior(name):
    """Is this variant the shipped prior?"""
    return spec_for(name) == {n: dict(v) for n, v in config.STUDENT_MIXTURE.items()}


# ── data ─────────────────────────────────────────────────────────────────────

def _read_jsonl(path):
    path = Path(path)
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def _write_jsonl(path, rows):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, 'w') as fh:
        for r in rows:
            fh.write(json.dumps(r) + '\n')


def build(name, data, out, *, seed=923):
    """Write the variant's mixture to `out/<name>/{train,valid}.jsonl`.

    The base is `data`'s assembled corpus — already execution-weighted and
    curriculum-ordered by NB17 — and the slices are the former booster corpora.
    Only the shares vary, so two variants differ by nothing but their shares.
    The held-out strata are excluded from training and returned for scoring.
    Returns (report, strata).
    """
    base = _read_jsonl(Path(data) / 'train.jsonl')
    slices = mixture.load_slices()
    held, slice_train = mixture.split_strata(slices, config.STUDENT_STRATA_SIZES,
                                             seed=seed)
    strata_keys = {mixture.prompt_key(r) for rows in held.values() for r in rows}
    mixed, report = mixture.build_mixture(base, slice_train, spec_for(name),
                                          exclude_keys=strata_keys, seed=seed)
    train = curriculum.order_by_curriculum(mixed)
    out = Path(out) / name
    _write_jsonl(out / 'train.jsonl', train)
    _write_jsonl(out / 'valid.jsonl', _read_jsonl(Path(data) / 'valid.jsonl'))
    return {'variant': name, 'spec': spec_for(name), **report}, held


# ── score ────────────────────────────────────────────────────────────────────

def evaluate(model_id, adapter_dir, tasks, strata, max_tokens):
    """Functional-benchmark and strata score of base + adapter.

    The functional benchmark is graded by running the program, the way
    `aro ask` asks; the strata are the held-out slices of the three former
    boosters, scored with the one measurement NB22 uses for all three.
    """
    import functional_eval
    from mlx_lm import generate, load
    from mlx_lm.sample_utils import make_sampler

    model, tok = load(str(model_id), adapter_path=str(adapter_dir))
    system = config.training_system_prompt({})

    def gen(prompt):
        text = tok.apply_chat_template(
            [{'role': 'system', 'content': system}, {'role': 'user', 'content': prompt}],
            tokenize=False, add_generation_prompt=True)
        return generate(model, tok, prompt=text, max_tokens=max_tokens,
                        sampler=make_sampler(temp=0.0), verbose=False)

    summary, _rows = functional_eval.run_benchmark(tasks, gen)

    def gen_msgs(msgs):
        text = tok.apply_chat_template(msgs, tokenize=False, add_generation_prompt=True)
        return generate(model, tok, prompt=text, max_tokens=max_tokens,
                        sampler=make_sampler(temp=0.1), verbose=False)

    import aro_oracle
    strata_metrics = (mixture.evaluate_strata(
        strata, gen_msgs, lambda code: bool(aro_oracle.check_block(code)[0]))
        if strata else {})
    del model
    config.release_mlx_memory('mixture_sweep')
    return summary, strata_metrics


def pick(results):
    """The variant to ship: the best pass rate, but the prior when the prior
    is indistinguishable from it — a change that measures the same is churn.

    results: [{'name', 'pass': {'rate', 'low', 'high'}}]. None when nothing
    was scored.
    """
    scored = [r for r in results if (r.get('pass') or {}).get('rate') is not None]
    if not scored:
        return None
    best = max(scored, key=lambda r: r['pass']['rate'])
    tied = [r for r in scored if eval_stats.intervals_overlap(
        (r['pass']['low'], r['pass']['high']),
        (best['pass']['low'], best['pass']['high']))]
    return next((r for r in tied if is_prior(r['name'])), None) or best


# ── run ──────────────────────────────────────────────────────────────────────

def run_one(name, args, tasks, record=True):
    report, strata = build(name, args.data, args.out, seed=args.seed)
    hp = dict(config.hparams('student'))
    hp.update({k: v for k, v in (('max_seq_len', args.max_seq_len),
                                 ('batch_size', args.batch_size),
                                 ('grad_accum', args.grad_accum)) if v is not None})
    out = Path(args.out) / name
    cfg_path = st.write_train_config(out / 'train_config.yaml', hp, args.iters,
                                     lr_warmup=max(0, args.iters // 10))
    cmd = st.lora_command(model=args.model, data=out, adapter_path=out / 'adapter',
                          hp=hp, iters=args.iters, config_path=cfg_path,
                          steps_per_report=max(1, args.iters // 10),
                          steps_per_eval=max(1, args.iters // 2),
                          save_every=max(1, args.iters), val_batches=args.val_batches)
    print(f'\n=== {name} ===\n' + ' '.join(cmd), flush=True)
    if args.dry_run:
        return {'name': name, 'cmd': cmd, 'mixture': report}
    started = time.time()
    run = run_lora(cmd)
    elapsed = time.time() - started
    val = [v for v in run.losses['val_losses'] if v == v]
    result = {'name': name, 'returncode': run.returncode,
              'seconds': round(elapsed, 1),
              'best_val_loss': min(val) if val else None,
              'trainable_params': st.trainable_parameters(hp, **QWEN3_8B_SHAPE),
              'mixture': report}
    if run.ok and tasks:
        summary, strata_metrics = evaluate(args.model, out / 'adapter', tasks,
                                           strata, args.max_tokens)
        result['pass'] = summary.get('pass_rate')
        result['by_job'] = summary.get('by_job')
        result['strata'] = strata_metrics
    if record:
        from experiment_db import record_run
        record_run('mixture_sweep', run_name=f'sweep-{name}',
                   config={'variant': name, 'spec': spec_for(name),
                           **{k: hp.get(k) for k in (
                               'lora_rank', 'lora_layers', 'lora_scale',
                               'learning_rate', 'batch_size', 'grad_accum',
                               'max_seq_len')},
                           'model': str(args.model), 'data': str(args.data),
                           'iters': args.iters, 'tasks': len(tasks)},
                   metrics={k: result.get(k) for k in (
                       'best_val_loss', 'pass', 'by_job', 'strata', 'seconds',
                       'returncode', 'trainable_params')},
                   artifacts={'adapter': str(out / 'adapter')})
    return result


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--model', default=config.STUDENT_MODEL_ID)
    ap.add_argument('--data', type=Path, default=config.DATA_ROOT / '05_dataset',
                    help='a directory with train.jsonl [valid.jsonl] — the assembled base')
    ap.add_argument('--variants', default=','.join(VARIANTS),
                    help=f'comma-separated subset of: {", ".join(VARIANTS)}')
    ap.add_argument('--iters', type=int, default=300)
    ap.add_argument('--tasks', type=int, default=0,
                    help='functional-benchmark tasks to score (0 = all)')
    ap.add_argument('--no-eval', action='store_true')
    ap.add_argument('--max-tokens', type=int, default=1024)
    ap.add_argument('--max-seq-len', type=int)
    ap.add_argument('--batch-size', type=int)
    ap.add_argument('--grad-accum', type=int)
    ap.add_argument('--val-batches', type=int, default=None)
    ap.add_argument('--seed', type=int, default=923)
    ap.add_argument('--out', type=Path, default=config.DATA_ROOT / 'mixture_sweep')
    ap.add_argument('--dry-run', action='store_true')
    args = ap.parse_args(argv)

    names = [n.strip() for n in args.variants.split(',') if n.strip()]
    unknown = [n for n in names if n not in VARIANTS]
    if unknown:
        ap.error(f'unknown variant(s) {unknown}; known: {list(VARIANTS)}')
    tasks = []
    if not args.no_eval and not args.dry_run:
        import functional_eval
        tasks = functional_eval.load_tasks()
        if args.tasks:
            tasks = tasks[:args.tasks]

    results = [run_one(n, args, tasks, record=not args.dry_run) for n in names]
    if args.dry_run:
        return 0
    print('\n{:<20} {:>12} {:>10} {:>8}'.format(
        'variant', 'params', 'best_val', 'pass'))
    for r in results:
        rate = (r.get('pass') or {}).get('rate')
        print('{:<20} {:>12,} {:>10} {:>8}'.format(
            r['name'], r.get('trainable_params', 0),
            f'{r["best_val_loss"]:.3f}' if r.get('best_val_loss') is not None else '—',
            f'{rate:.2f}' if rate is not None else '—'))
    choice = pick(results)
    if choice:
        print(f'\nShip: {choice["name"]}'
              + (' — the prior stands' if is_prior(choice['name']) else ''))
    (Path(args.out) / 'results.json').write_text(
        json.dumps(results, indent=2, default=str))
    return 0 if all(r.get('returncode', 0) == 0 for r in results) else 1


if __name__ == '__main__':
    raise SystemExit(main())