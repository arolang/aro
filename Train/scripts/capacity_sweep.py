#!/usr/bin/env python3
"""Adapter-capacity sweep for the student (GitLab #924).

Every stage trained LoRA rank 8 on 8–16 blocks — a style-transfer budget —
and the 2026-08 rounds show what that buys on a new language: best_val_loss
~0.25 while the syntax pass rate stayed at 0.30–0.70. Validation loss cannot
decide this; the question is whether the model writes ARO that runs. So each
configuration below gets the same short proxy training on the same data, and
is then scored on the functional benchmark (`data/eval/functional`, graded by
execution) as well as on validation loss. Every run is recorded in
experiments.db (stage `capacity_sweep`), so the choice is a query.

    # the decisive set, on the student, 300 iterations each
    python3 Train/scripts/capacity_sweep.py --data Train/output/work/06_distill/mlx

    # a smoke run of the harness on a tiny model
    python3 Train/scripts/capacity_sweep.py --model mlx-community/Qwen3-0.6B-4bit \\
        --data /tmp/tiny --iters 4 --tasks 2 --max-seq-len 512 --configs r8_all_l16,full_lall

Pick the cheapest configuration (fewest trainable parameters) whose pass rate
is indistinguishable from the best one's (Wilson intervals overlap) —
`pick_cheapest` prints it — and write it, with the reason, into
HPARAMS['student'] in lib/config.py.
"""
from __future__ import annotations

import argparse
import json
import math
import sys
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR.parent / 'lib'))

import config  # noqa: E402
import student_training as st  # noqa: E402
from train_utils import run_lora  # noqa: E402

# Qwen3-8B's shape, for the trainable-parameter column.
QWEN3_8B_SHAPE = dict(n_layers=36, hidden=4096, intermediate=12288, kv_dim=1024)


def _rs_scale(rank, base_rank=8, base_scale=20.0):
    """rsLoRA scaling: keep scale*sqrt(rank) at the rank-8 value."""
    return round(base_scale * math.sqrt(base_rank / rank), 3)


# The issue's grid, cut to the runs that decide it: rank 8/32/64 at the old
# 16 blocks, attention-only vs every linear, 16 vs all blocks, one full FT.
CONFIGS = {
    'r8_all_l16':   dict(lora_rank=8,  lora_layers=16, lora_keys=None),   # the old default
    'r32_all_l16':  dict(lora_rank=32, lora_layers=16, lora_keys=None),
    'r64_all_l16':  dict(lora_rank=64, lora_layers=16, lora_keys=None),
    'r64_attn_l16': dict(lora_rank=64, lora_layers=16, lora_keys=list(st.ATTENTION_KEYS)),
    'r64_attn_lall': dict(lora_rank=64, lora_layers=-1, lora_keys=list(st.ATTENTION_KEYS)),
    'r32_all_lall': dict(lora_rank=32, lora_layers=-1, lora_keys=None),
    'r64_all_lall': dict(lora_rank=64, lora_layers=-1, lora_keys=None),   # the new default
    # Full fine-tune of every block. A full update needs a far smaller rate
    # than an adapter; 1e-6 is the conventional order for an 8B.
    'full_lall':    dict(fine_tune_type='full', lora_layers=-1, learning_rate=1e-6),
}
for _c in CONFIGS.values():
    if _c.get('fine_tune_type') != 'full':
        _c['lora_scale'] = _rs_scale(_c['lora_rank'])


def hp_for(name, base=None, **overrides):
    hp = dict(base or config.hparams('student'))
    hp.update(CONFIGS[name])
    hp.update({k: v for k, v in overrides.items() if v is not None})
    return hp


def pick_cheapest(results):
    """The cheapest result indistinguishable from the best by pass rate.

    results: [{'name', 'trainable_params', 'pass': {'rate', 'low', 'high'}}].
    Falls back to best validation loss when nothing was scored.
    """
    scored = [r for r in results if (r.get('pass') or {}).get('rate') is not None]
    if not scored:
        with_loss = [r for r in results if r.get('best_val_loss') is not None]
        return min(with_loss, key=lambda r: r['best_val_loss']) if with_loss else None
    best = max(scored, key=lambda r: r['pass']['rate'])
    tied = [r for r in scored if r['pass']['high'] >= best['pass']['low']]
    return min(tied, key=lambda r: (r['trainable_params'], -r['pass']['rate']))


def evaluate(model_id, adapter_dir, tasks, max_tokens):
    """Functional-benchmark score of base + adapter, the way aro ask asks."""
    import functional_eval
    from mlx_lm import generate, load
    from mlx_lm.sample_utils import make_sampler

    model, tok = load(str(model_id), adapter_path=str(adapter_dir))
    system = config.training_system_prompt({})
    sampler = make_sampler(temp=0.0)

    def gen(prompt):
        text = tok.apply_chat_template(
            [{'role': 'system', 'content': system}, {'role': 'user', 'content': prompt}],
            tokenize=False, add_generation_prompt=True)
        return generate(model, tok, prompt=text, max_tokens=max_tokens,
                        sampler=sampler, verbose=False)

    summary, _rows = functional_eval.run_benchmark(tasks, gen)
    del model
    config.release_mlx_memory('capacity_sweep')
    return summary


def run_one(name, args, tasks, record=True):
    hp = hp_for(name, max_seq_len=args.max_seq_len, batch_size=args.batch_size,
                grad_accum=args.grad_accum)
    out = Path(args.out) / name
    out.mkdir(parents=True, exist_ok=True)
    cfg_path = st.write_train_config(out / 'train_config.yaml', hp, args.iters,
                                     lr_warmup=max(0, args.iters // 10))
    cmd = st.lora_command(model=args.model, data=args.data, adapter_path=out / 'adapter',
                          hp=hp, iters=args.iters, config_path=cfg_path,
                          steps_per_report=max(1, args.iters // 10),
                          steps_per_eval=max(1, args.iters // 2),
                          save_every=max(1, args.iters), val_batches=args.val_batches)
    print(f'\n=== {name} ===\n' + ' '.join(cmd), flush=True)
    if args.dry_run:
        return {'name': name, 'cmd': cmd}
    started = time.time()
    run = run_lora(cmd)
    elapsed = time.time() - started
    val = [v for v in run.losses['val_losses'] if v == v]
    result = {
        'name': name, 'returncode': run.returncode, 'seconds': round(elapsed, 1),
        'trainable_params': st.trainable_parameters(hp, **QWEN3_8B_SHAPE),
        'best_val_loss': min(val) if val else None,
        'final_val_loss': val[-1] if val else None,
    }
    if run.ok and tasks:
        summary = evaluate(args.model, out / 'adapter', tasks, args.max_tokens)
        result['pass'] = summary.get('pass_rate')
        result['by_job'] = summary.get('by_job')
    if record:
        from experiment_db import record_run
        record_run('capacity_sweep', run_name=f'sweep-{name}',
                   config={**{k: hp.get(k) for k in (
                       'fine_tune_type', 'lora_rank', 'lora_layers', 'lora_scale',
                       'lora_keys', 'learning_rate', 'batch_size', 'grad_accum',
                       'max_seq_len')},
                       'config_name': name, 'model': str(args.model),
                       'data': str(args.data), 'iters': args.iters,
                       'tasks': len(tasks)},
                   metrics={k: result.get(k) for k in (
                       'best_val_loss', 'final_val_loss', 'pass', 'by_job',
                       'seconds', 'returncode', 'trainable_params')},
                   artifacts={'adapter': str(out / 'adapter')})
    return result


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--model', default=config.STUDENT_MODEL_ID)
    ap.add_argument('--data', type=Path, default=config.DATA_ROOT / '06_distill' / 'mlx',
                    help='a directory with train.jsonl and valid.jsonl in served format')
    ap.add_argument('--configs', default=','.join(CONFIGS),
                    help=f'comma-separated subset of: {", ".join(CONFIGS)}')
    ap.add_argument('--iters', type=int, default=300)
    ap.add_argument('--tasks', type=int, default=0,
                    help='functional-benchmark tasks to score (0 = all)')
    ap.add_argument('--no-eval', action='store_true')
    ap.add_argument('--max-tokens', type=int, default=1024)
    ap.add_argument('--max-seq-len', type=int)
    ap.add_argument('--batch-size', type=int)
    ap.add_argument('--grad-accum', type=int)
    ap.add_argument('--val-batches', type=int, default=10)
    ap.add_argument('--out', type=Path, default=config.DATA_ROOT / 'capacity_sweep')
    ap.add_argument('--dry-run', action='store_true')
    args = ap.parse_args(argv)

    names = [n.strip() for n in args.configs.split(',') if n.strip()]
    unknown = [n for n in names if n not in CONFIGS]
    if unknown:
        ap.error(f'unknown config(s) {unknown}; known: {list(CONFIGS)}')
    tasks = []
    if not args.no_eval and not args.dry_run:
        import functional_eval
        tasks = functional_eval.load_tasks()
        if args.tasks:
            tasks = tasks[:args.tasks]

    results = [run_one(n, args, tasks, record=not args.dry_run) for n in names]
    if args.dry_run:
        return 0
    print('\n{:<15} {:>12} {:>10} {:>10} {:>8}'.format(
        'config', 'params', 'best_val', 'pass', 'secs'))
    for r in results:
        rate = (r.get('pass') or {}).get('rate')
        print('{:<15} {:>12,} {:>10} {:>10} {:>8}'.format(
            r['name'], r['trainable_params'],
            f'{r["best_val_loss"]:.3f}' if r.get('best_val_loss') is not None else '—',
            f'{rate:.2f}' if rate is not None else '—', r['seconds']))
    choice = pick_cheapest(results)
    if choice:
        print(f'\nCheapest configuration indistinguishable from the best: {choice["name"]}')
    (Path(args.out) / 'results.json').write_text(json.dumps(results, indent=2, default=str))
    return 0 if all(r['returncode'] == 0 for r in results) else 1


if __name__ == '__main__':
    raise SystemExit(main())
