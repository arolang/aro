#!/usr/bin/env python3
"""A small ARO-tuned draft model for speculative decoding (GitLab #939). Optional.

ARO output is about as regular as text gets: a closed verb and preposition
set, repeated `<…>` noun phrases, a `Return an <OK: status> for the <…>.` at
the end of nearly every feature set. That is the best case for speculative
decoding, where a small model proposes a few tokens and the student verifies
them in one forward pass. The output is the student's, token for token: only
the speed can change.

Three steps, each skipped when its output is already there:

  1. `train`   LoRA-tune Qwen3-0.6B (config.DRAFT_BASE_MODEL_ID — the 8B
               student's tokenizer, which a draft must share) on the
               student's own mixture, with config.HPARAMS['draft'];
               fuse; quantize to 4-bit (a draft is read once per proposed
               token, so its size is its cost).
  2. `measure` generate the functional benchmark's prompts with the student
               alone and with the draft, through mlx_lm's speculative path,
               and record acceptance rate and decode tok/s for both to
               experiments.db. The outputs are compared too and the count
               of identical ones recorded: in exact arithmetic speculative
               decoding at temperature 0 reproduces them, but the verifier
               scores several tokens in one batched pass, and in bf16 that
               can flip a near-tie, so an occasional divergence is numerics.
               A low count is not.
  3. `publish` (only with --publish, and only when the measured speed-up is
               at least MIN_SPEEDUP) upload the draft to its own repo,
               ARO-Lang/aro-coder-draft, so nobody downloads it by default.

Serving: `aro ask --draft-model <dir>` (native MLX, mlx-swift-lm's
SpeculativeTokenIterator) or a `.gguf` draft for llama-server
(`--model-draft`). Off unless named.

    python3 Train/scripts/draft_model.py \\
        --target Train/output/release/aro-coder-6bit \\
        --data Train/output/work/05_dataset/mlx --limit 100
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

LIB = Path(__file__).resolve().parents[1] / 'lib'
sys.path.insert(0, str(LIB))

import paths  # noqa: E402
import quantization  # noqa: E402

DRAFT_REPO_ID = 'ARO-Lang/aro-coder-draft'
DEFAULT_OUT = paths.MODELS_DIR / 'draft'
DRAFT_QUANT = '4bit-gs64'
# The issue's bar: ship a draft only for at least 1.5x decode.
MIN_SPEEDUP = 1.5
NUM_DRAFT_TOKENS = 3


def _hparams():
    import config
    return config.hparams('draft'), config.DRAFT_BASE_MODEL_ID


def lora_command(base, data, adapter, hp, python=None):
    return [python or sys.executable, '-m', 'mlx_lm', 'lora', '--model', str(base),
            '--train', '--data', str(data), '--adapter-path', str(adapter),
            '--num-layers', str(hp['lora_layers']), '--batch-size', str(hp['batch_size']),
            '--grad-accumulation-steps', str(hp['grad_accum']),
            '--iters', str(hp['iters']), '--learning-rate', str(hp['learning_rate']),
            '--max-seq-length', str(hp['max_seq_len']), '--mask-prompt']


def fuse_command(base, adapter, fused, python=None):
    return [python or sys.executable, '-m', 'mlx_lm', 'fuse', '--model', str(base),
            '--adapter-path', str(adapter), '--save-path', str(fused)]


def train(out, data, base=None, iters=None, log=print, _run=subprocess.run):
    """LoRA → fuse → 4-bit. Returns the quantized draft directory."""
    hp, default_base = _hparams()
    base = base or default_base
    if iters:
        hp['iters'] = iters
    out = Path(out)
    adapter, fused, draft = out / 'adapter', out / 'fused', out / f'draft-{DRAFT_QUANT}'
    if not (adapter / 'adapters.safetensors').exists():
        cmd = lora_command(base, data, adapter, hp)
        log('[draft] $ ' + ' '.join(cmd))
        _run(cmd, check=True)
    if not (fused / 'config.json').exists():
        _run(fuse_command(base, adapter, fused), check=True)
    quantization.quantize(fused, draft, quantization.spec(DRAFT_QUANT), log=log)
    return draft


def acceptance(target_dir, draft_dir, prompts, max_tokens=256,
               num_draft_tokens=NUM_DRAFT_TOKENS, log=print):
    """Decode every prompt twice — student alone, student + draft — at
    temperature 0. Returns {'acceptance', 'tps_alone', 'tps_draft',
    'speedup', 'identical', 'n'}."""
    from mlx_lm import load, stream_generate

    model, tokenizer = load(str(target_dir))
    draft, _ = load(str(draft_dir))
    alone_tok = draft_tok = accepted = 0
    alone_s = draft_s = 0.0
    identical = 0
    for p in prompts:
        text = tokenizer.apply_chat_template([{'role': 'user', 'content': p}],
                                             tokenize=False, add_generation_prompt=True)
        t0 = time.time()
        out_a = [r for r in stream_generate(model, tokenizer, text, max_tokens=max_tokens)]
        alone_s += time.time() - t0
        t0 = time.time()
        out_d = [r for r in stream_generate(model, tokenizer, text, max_tokens=max_tokens,
                                            draft_model=draft,
                                            num_draft_tokens=num_draft_tokens)]
        draft_s += time.time() - t0
        alone_tok += len(out_a)
        draft_tok += len(out_d)
        accepted += sum(1 for r in out_d if getattr(r, 'from_draft', False))
        identical += ''.join(r.text for r in out_a) == ''.join(r.text for r in out_d)
    res = {'n': len(prompts),
           'acceptance': accepted / draft_tok if draft_tok else None,
           'tps_alone': alone_tok / alone_s if alone_s else None,
           'tps_draft': draft_tok / draft_s if draft_s else None,
           'identical': identical, 'num_draft_tokens': num_draft_tokens}
    res['speedup'] = (res['tps_draft'] / res['tps_alone']
                      if res['tps_alone'] and res['tps_draft'] else None)
    log(f'[draft] acceptance {res["acceptance"]}, speed-up {res["speedup"]}, '
        f'{identical}/{len(prompts)} outputs identical')
    return res


def publish(draft_dir, measurement, repo_id=DRAFT_REPO_ID, api=None, log=print):
    """Upload the draft to its own repo — never into the student's, so a
    default `aro ask` download stays the size it was."""
    if (measurement.get('speedup') or 0) < MIN_SPEEDUP:
        log(f'[draft] not published: speed-up {measurement.get("speedup")} < {MIN_SPEEDUP}x')
        return None
    if api is None:
        from huggingface_hub import HfApi
        api = HfApi()
    Path(draft_dir, 'draft_measurement.json').write_text(json.dumps(measurement, indent=2))
    api.create_repo(repo_id=repo_id, repo_type='model', exist_ok=True)
    return api.upload_folder(folder_path=str(draft_dir), repo_id=repo_id, repo_type='model',
                             ignore_patterns=['.source_model', '*.log'],
                             commit_message=f'ARO draft model ({measurement.get("speedup", 0):.2f}x)')


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--target', required=True, help='the student to accelerate (MLX dir)')
    ap.add_argument('--data', default=str(paths.WORK_DIR / '05_dataset' / 'mlx'),
                    help="mlx_lm data dir (train/valid.jsonl) — the student's mixture")
    ap.add_argument('--out', default=str(DEFAULT_OUT))
    ap.add_argument('--base', default=None, help='default: config.DRAFT_BASE_MODEL_ID')
    ap.add_argument('--draft', default=None, help='skip training; measure this draft')
    ap.add_argument('--iters', type=int, default=None)
    ap.add_argument('--limit', type=int, default=50, help='benchmark prompts to time')
    ap.add_argument('--max-tokens', type=int, default=256)
    ap.add_argument('--publish', action='store_true')
    ap.add_argument('--db', default=None)
    args = ap.parse_args(argv)

    import functional_eval
    draft = Path(args.draft) if args.draft else train(args.out, args.data, args.base, args.iters)
    prompts = [t['prompt'] for t in functional_eval.load_tasks()[:args.limit]]
    m = acceptance(args.target, draft, prompts, max_tokens=args.max_tokens)
    try:
        import experiment_db
        experiment_db.record_run('draft_model', config={'target': args.target,
                                                        'draft': str(draft)},
                                 metrics=m, db_path=args.db)
    except Exception as e:      # bookkeeping never fails the stage
        print(f'[draft] not recorded: {e}')
    if args.publish:
        publish(draft, m)
    print(json.dumps(m, indent=2))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
