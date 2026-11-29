"""Proxy-model loop for data ablations: an answer in under an hour (GitLab #945).

Most changes to the pipeline are data changes — a gate, a cap, a dedup rule, a
new source — and each needs a yes or no, not a release. A full answer is
distillation, three boosters and the gate: GPU-days. This trains a small dense
model of the same tokenizer family on a fixed-size sample of a dataset variant,
with fixed hyper-parameters, scores it on the functional benchmark
(data/eval/functional/tasks.json, graded by running the program), and records
the result in experiments.db next to the dataset's hash:

    Train/training.sh --proxy --data Train/output/work/05_dataset --label baseline
    Train/training.sh --proxy --data /tmp/variant-no-dedup --label no-dedup

`--data` is a directory holding train.jsonl (and optionally valid.jsonl) in any
format mlx_lm trains on — chat `messages`, `text`, `prompt`/`completion` — or
the pipeline's own `instruction`/`output` pairs, which are converted. The
sample is drawn with a fixed seed, so two variants of the same corpus are
compared on the same draw wherever their rows coincide.

Everything that is not the data is fixed here, not taken from HPARAMS: the
point is that only the data varies between two proxy runs. Change PROXY_HP and
every earlier proxy number stops being comparable — its hash is recorded with
each run, so experiments.db says which numbers belong together.

What the proxy may answer is an empirical question. Before trusting it for a
kind of change, check that a few past changes of that kind rank the same way
on the proxy as they did on the 8B student (`--compare` lists the recorded
proxy runs side by side with their dataset hashes for exactly that).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))

import paths  # noqa: E402
from seq_length import SERVED_CONTEXT_WINDOW  # noqa: E402

DEFAULT_MODEL = 'mlx-community/Qwen3-0.6B-4bit'
PROXY_HP = {
    'sample': 2000,          # training rows drawn from the variant
    'valid': 100,            # held-out rows for the loss curve
    'iters': 400,
    'batch_size': 4,
    'learning_rate': 1e-4,
    'num_layers': 16,
    # The served window, not 2048: a served agent row is ~5-7k tokens, and
    # mlx_lm truncates silently, so a shorter proxy window trained on rows
    # the real stage keeps whole (GitLab #946, #925).
    'max_seq_length': SERVED_CONTEXT_WINDOW,
    'eval_max_tokens': 1024,
    'seed': 0,
}
PROXY_DIR = paths.WORK_DIR / 'proxy'


def hp_hash(hp):
    return hashlib.sha256(json.dumps(hp, sort_keys=True).encode()).hexdigest()[:12]


# ── data ─────────────────────────────────────────────────────────────────────

def _read_jsonl(path):
    rows = []
    with open(path) as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            rec = json.loads(line)
            if isinstance(rec, dict) and '_metadata' in rec \
                    and not ({'messages', 'text', 'instruction', 'prompt'} & set(rec)):
                continue          # the pipeline's metadata header line
            rows.append(rec)
    return rows


def to_mlx(row, system=None):
    """A row mlx_lm can train on, or None."""
    if 'messages' in row or 'text' in row or ('prompt' in row and 'completion' in row):
        keep = {k: row[k] for k in ('messages', 'text', 'prompt', 'completion', 'tools')
                if k in row}
        return keep
    if 'instruction' in row and 'output' in row:
        msgs = [{'role': 'system', 'content': system}] if system else []
        msgs += [{'role': 'user', 'content': row['instruction']},
                 {'role': 'assistant', 'content': row['output']}]
        return {'messages': msgs}
    return None


def system_prompt_of(rows):
    """The system prompt the variant trains with — the proxy is served the same
    one, because a model asked in a format it was not trained on measures the
    format, not the data."""
    for row in rows:
        for m in row.get('messages') or ():
            if m.get('role') == 'system' and m.get('content'):
                return m['content']
    return None


def sample_rows(data_dir, hp):
    data_dir = Path(data_dir)
    train = _read_jsonl(data_dir / 'train.jsonl')
    system = system_prompt_of(train)
    train = [r for r in (to_mlx(r, system) for r in train) if r]
    valid_file = data_dir / 'valid.jsonl'

    # Sample by content, not position: each row's rank is the digest of the
    # row and the seed, and the lowest ranks are taken. A variant that only
    # drops or adds rows therefore keeps every row the baseline drew that it
    # still has — the difference between two proxy runs is the data change,
    # not a different draw.
    def rank(row, salt=''):
        return hashlib.sha256(f"{hp['seed']}{salt}\0".encode()
                              + json.dumps(row, sort_keys=True).encode()).hexdigest()

    if valid_file.exists():
        valid = [r for r in (to_mlx(r, system) for r in _read_jsonl(valid_file)) if r]
    else:
        train = sorted(train, key=lambda r: rank(r, 'valid'))
        cut = min(hp['valid'], max(hp['batch_size'], len(train) // 20))
        valid, train = train[:cut], train[cut:]
    train = sorted(train, key=rank)[:hp['sample']]
    valid = sorted(valid, key=rank)[:hp['valid']]
    return train, valid, system


def dataset_hash(rows):
    h = hashlib.sha256()
    for r in rows:
        h.update(json.dumps(r, sort_keys=True).encode() + b'\n')
    return h.hexdigest()[:16]


def write_split(out_dir, train, valid):
    out_dir.mkdir(parents=True, exist_ok=True)
    for name, rows in (('train', train), ('valid', valid)):
        with open(out_dir / f'{name}.jsonl', 'w') as fh:
            for r in rows:
                fh.write(json.dumps(r) + '\n')


# ── train ────────────────────────────────────────────────────────────────────

def train_command(model, data_dir, adapter_dir, hp, python=sys.executable):
    return [python, '-m', 'mlx_lm', 'lora',
            '--model', model, '--train', '--mask-prompt',
            '--data', str(data_dir), '--adapter-path', str(adapter_dir),
            '--iters', str(hp['iters']), '--batch-size', str(hp['batch_size']),
            '--learning-rate', str(hp['learning_rate']),
            '--num-layers', str(hp['num_layers']),
            '--max-seq-length', str(hp['max_seq_length']),
            '--seed', str(hp['seed']),
            '--steps-per-report', '25', '--steps-per-eval', str(max(hp['iters'], 1)),
            '--val-batches', '4', '--save-every', str(max(hp['iters'], 1))]


def train(model, data_dir, adapter_dir, hp, run=subprocess.run):
    cmd = train_command(model, data_dir, adapter_dir, hp)
    print('  $', ' '.join(cmd), flush=True)
    result = run(cmd, text=True)
    if result.returncode != 0:
        raise RuntimeError(f'proxy training failed (exit {result.returncode})')


# ── score ────────────────────────────────────────────────────────────────────

def score(model_path, adapter_dir, system, hp, tasks, label='proxy'):
    """Functional-benchmark summary for base + adapter (adapter None = base)."""
    import functional_eval
    import gen_cache
    model, tokenizer = gen_cache.load(model_path, adapter_path=adapter_dir)

    def render(prompt):
        msgs = ([{'role': 'system', 'content': system}] if system else []) + \
               [{'role': 'user', 'content': prompt}]
        return tokenizer.apply_chat_template(msgs, tokenize=False,
                                             add_generation_prompt=True)

    prompts = [t['prompt'] for t in tasks]
    # Greedy and batched; the generation cache means re-scoring an adapter
    # that did not change costs nothing.
    replies = gen_cache.generate_many(model, tokenizer, [render(p) for p in prompts],
                                      max_tokens=hp['eval_max_tokens'],
                                      label=f'{label}-bench')
    answers = dict(zip(prompts, replies))
    summary, rows = functional_eval.run_benchmark(tasks, lambda p: answers[p])
    del model
    return summary, rows


def _rate(summary):
    pr = (summary or {}).get('pass_rate')
    if isinstance(pr, dict):
        return pr.get('rate', pr.get('p'))
    return pr


# ── main ─────────────────────────────────────────────────────────────────────

def run(args, hp=None, train_fn=train, score_fn=score, record=True, db_path=None):
    hp = dict(PROXY_HP if hp is None else hp)
    for key in ('sample', 'iters', 'seed'):
        if getattr(args, key, None) is not None:
            hp[key] = getattr(args, key)
    import config
    import functional_eval
    model_path = config.complete_local_snapshot(args.model) or args.model
    train_rows, valid_rows, system = sample_rows(args.data, hp)
    ds_hash = dataset_hash(train_rows)
    workdir = Path(args.workdir) / f'{args.label}-{ds_hash[:8]}-{hp_hash(hp)}'
    write_split(workdir / 'data', train_rows, valid_rows)
    tasks = functional_eval.load_tasks(args.tasks)
    if args.limit:
        tasks = tasks[:args.limit]
    plan = {'label': args.label, 'model': args.model, 'data': str(args.data),
            'dataset_hash': ds_hash, 'rows': len(train_rows),
            'valid_rows': len(valid_rows), 'hp': hp, 'hp_hash': hp_hash(hp),
            'tasks': len(tasks), 'workdir': str(workdir)}
    print(json.dumps(plan, indent=1), flush=True)
    if args.dry_run:
        return {'plan': plan}

    t0 = time.time()
    adapter = workdir / 'adapter'
    if not (adapter / 'adapters.safetensors').exists():
        train_fn(model_path, workdir / 'data', adapter, hp)
    train_s = time.time() - t0
    summary, _rows = score_fn(model_path, adapter, system, hp, tasks, label=args.label)
    metrics = {'pass_rate': _rate(summary), 'summary': summary,
               'train_seconds': round(train_s, 1),
               'total_seconds': round(time.time() - t0, 1)}
    if args.baseline:
        base_summary, _ = score_fn(model_path, None, system, hp, tasks,
                                   label=f'{args.label}-base')
        metrics['base_pass_rate'] = _rate(base_summary)
        if metrics['pass_rate'] is not None and metrics['base_pass_rate'] is not None:
            metrics['delta_vs_base'] = round(metrics['pass_rate'] - metrics['base_pass_rate'], 4)
    result = {'plan': plan, 'metrics': metrics}
    (workdir / 'result.json').write_text(json.dumps(result, indent=1, default=str))
    print(json.dumps({k: v for k, v in metrics.items() if k != 'summary'}, indent=1))
    if record:
        from experiment_db import record_run
        record_run('proxy', run_name=f'proxy-{args.label}',
                   config={k: plan[k] for k in ('label', 'model', 'data', 'hp',
                                                'hp_hash', 'rows', 'tasks')},
                   metrics=metrics,
                   artifacts={'dataset_hash': ds_hash, 'adapter': str(adapter),
                              'workdir': str(workdir)},
                   rows_in=len(train_rows), db_path=db_path)
    return result


def compare(db_path=None):
    """Recorded proxy runs, comparable groups (same hp_hash) together."""
    from experiment_db import query_runs
    runs = query_runs(notebook='proxy', limit=200, db_path=db_path)
    rows = []
    for r in runs:
        cfg = r.get('config') or {}
        met = r.get('metrics') or {}
        art = r.get('artifacts') or {}
        rows.append((cfg.get('hp_hash'), r.get('timestamp'), cfg.get('label'),
                     art.get('dataset_hash'), met.get('pass_rate'),
                     met.get('delta_vs_base')))
    for row in sorted(rows, key=lambda x: (str(x[0]), str(x[1]))):
        print('  hp={}  {}  {:<24} data={}  pass={}  Δbase={}'.format(*row))
    return rows


def main(argv=None):
    import stage_runner
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('--data', type=Path, default=paths.WORK_DIR / '05_dataset',
                    help='directory with train.jsonl [valid.jsonl]')
    ap.add_argument('--label', default='variant', help='name of this variant')
    ap.add_argument('--model', default=DEFAULT_MODEL)
    ap.add_argument('--tasks', type=Path, default=None,
                    help='functional benchmark (default data/eval/functional/tasks.json)')
    ap.add_argument('--sample', type=int, default=None)
    ap.add_argument('--iters', type=int, default=None)
    ap.add_argument('--seed', type=int, default=None)
    ap.add_argument('--baseline', action='store_true',
                    help='also score the untrained base model')
    ap.add_argument('--workdir', type=Path, default=PROXY_DIR)
    ap.add_argument('--compare', action='store_true',
                    help='list recorded proxy runs and exit')
    stage_runner.add_stage_arguments(ap)   # --dry-run, --limit (benchmark tasks)
    args = ap.parse_args(argv)
    if args.compare:
        compare()
        return 0
    run(args)
    return 0


if __name__ == '__main__':
    sys.exit(main())
