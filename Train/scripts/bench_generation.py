"""Tokens/s of batched vs one-at-a-time generation on one model (GitLab #944).

Decode is memory-bandwidth-bound: a single stream reads every weight for every
token and leaves most of the GPU idle, so gen_cache.generate_many() batches
independent prompts through mlx_lm's continuous batching. This measures what
that buys on a given model and machine, with the generation cache bypassed so
every call really generates:

    python3 Train/scripts/bench_generation.py --model mlx-community/Qwen3-0.6B-4bit
    python3 Train/scripts/bench_generation.py --model mlx-community/Qwen3-Coder-30B-A3B-Instruct-bf16 \\
        --prompts 8 --max-tokens 128 --batches 1 4 8 --record

`--record` adds the result to experiments.db (notebook 'gen-batch-bench').
Measured 2026-10-30, M-series, sampling temp 0.7 / top_p 0.9:

    Qwen3-0.6B-4bit, 16 prompts x 256 tok   b1 396 tok/s  b4 865 (2.2x)  b8 1169 (3.0x)  b16 1471 (3.7x)
    Qwen3-Coder-30B-A3B bf16, 8 x 128 tok   b1 8.7 tok/s  b4 18.6 (2.1x) b8 25.4 (2.9x)

The 30B single-stream figure was taken while other builds shared the machine;
the ratios, not the absolute numbers, are the result.
"""

import argparse
import json
import os
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
os.environ['ARO_TRAIN_GEN_CACHE'] = 'off'           # every call generates
os.environ.setdefault('ARO_TRAIN_HEARTBEAT_SECONDS', '0')

TASKS = ('Write an ARO feature set that logs the sum of {} and {}.',
         'Explain in two sentences what the ARO action Retrieve does, case {}/{}.',
         'Write an ARO HTTP handler that returns item {} of list {}.')


def build_prompts(tokenizer, n):
    out = []
    for i in range(n):
        msgs = [{'role': 'system', 'content': 'You are an expert ARO programmer.'},
                {'role': 'user', 'content': TASKS[i % len(TASKS)].format(i, i + 7)}]
        out.append(tokenizer.apply_chat_template(msgs, tokenize=False,
                                                 add_generation_prompt=True))
    return out


def measure(model, tokenizer, prompts, max_tokens, batches, sampler, gen_cache):
    results = {}
    gen_cache.generate_many(model, tokenizer, prompts[:2], max_tokens=16,
                            sampler=sampler, batch=1)            # warm-up
    for b in batches:
        t = time.time()
        texts = gen_cache.generate_many(model, tokenizer, prompts,
                                        max_tokens=max_tokens, sampler=sampler,
                                        batch=b)
        seconds = time.time() - t
        tokens = sum(len(tokenizer.encode(x)) for x in texts)
        results[b] = {'seconds': round(seconds, 1), 'tokens': tokens,
                      'tok_per_s': round(tokens / seconds, 1)}
        print(json.dumps({f'batch{b}': results[b]}), flush=True)
    base = results[batches[0]]['tok_per_s']
    for b in batches[1:]:
        results[b]['speedup'] = round(results[b]['tok_per_s'] / base, 2)
    return results


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('--model', default='mlx-community/Qwen3-0.6B-4bit')
    ap.add_argument('--prompts', type=int, default=16)
    ap.add_argument('--max-tokens', type=int, default=256)
    ap.add_argument('--batches', type=int, nargs='+', default=[1, 4, 8, 16])
    ap.add_argument('--record', action='store_true',
                    help='add the result to experiments.db')
    args = ap.parse_args(argv)

    import config
    import gen_cache
    gen_cache.set_cache(gen_cache.GenCache(Path(tempfile.mkdtemp()) / 'bench.sqlite'))
    src = config.complete_local_snapshot(args.model) or args.model
    t = time.time()
    model, tokenizer = gen_cache.load(src)
    print(f'loaded {args.model} in {time.time() - t:.1f}s', flush=True)
    sampler = gen_cache.make_sampler(temp=0.7, top_p=0.9)
    prompts = build_prompts(tokenizer, args.prompts)
    results = measure(model, tokenizer, prompts, args.max_tokens, args.batches,
                      sampler, gen_cache)
    summary = {'model': args.model, 'prompts': args.prompts,
               'max_tokens': args.max_tokens,
               'results': {f'batch{b}': r for b, r in results.items()}}
    print(json.dumps(summary))
    if args.record:
        from experiment_db import record_run
        record_run('gen-batch-bench', config={k: v for k, v in summary.items()
                                              if k != 'results'},
                   metrics=summary['results'])
    return 0


if __name__ == '__main__':
    sys.exit(main())
