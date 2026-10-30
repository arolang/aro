"""Release quantization formats, and the measurements that choose one (GitLab #938).

NB27 quantized with `q_bits=6, q_group_size=32` and nothing on record compared
it with anything but the 4-bit it replaced. Decode on Apple Silicon is
memory-bandwidth-bound, so bytes per token *is* decode speed, and a format
the gate cannot tell apart from 6-bit at two thirds of the size is a third
faster for every user.

A format is a named spec (`FORMATS`); `config.RELEASE_QUANT` names the one
NB27 ships and `ARO_RELEASE_QUANT` overrides it for a run. The default stays
`6bit-gs32` until `scripts/quant_study.py` has measured the student — a study
on a 0.6B toy says nothing about an 8B model's tolerance for 4-bit weights.

    6bit-gs32   affine 6-bit, groups of 32 (today's release)
    4bit-gs64   affine 4-bit, groups of 64 (mlx_lm's default)
    mixed_4_6   4-bit, with 6-bit v_proj/down_proj in the first and last
                eighth of the layers and every third between, and a 6-bit
                lm_head — mlx_lm's recipe after llama.cpp's Q4_K_M
    dwq4-gs64   4-bit, then distilled weight quantization: the scales and
                biases are trained to match the bf16 model's logits on ARO
                rows (`dwq()`), not on mlx_lm's default English chat mixture
    mxfp4       microscaling FP4, groups of 32

Every format is built from the fused bf16 model, never from another
quantization.
"""

from __future__ import annotations

import json
import math
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

FORMATS = {
    '6bit-gs32': {'bits': 6, 'group_size': 32, 'mode': 'affine'},
    '4bit-gs64': {'bits': 4, 'group_size': 64, 'mode': 'affine'},
    '4bit-gs32': {'bits': 4, 'group_size': 32, 'mode': 'affine'},
    '8bit-gs64': {'bits': 8, 'group_size': 64, 'mode': 'affine'},
    'mixed_4_6': {'bits': 4, 'group_size': 64, 'mode': 'affine', 'recipe': 'mixed_4_6'},
    'mixed_3_6': {'bits': 3, 'group_size': 64, 'mode': 'affine', 'recipe': 'mixed_3_6'},
    'dwq4-gs64': {'bits': 4, 'group_size': 64, 'mode': 'affine', 'dwq': True},
    'mxfp4':     {'bits': 4, 'group_size': 32, 'mode': 'mxfp4'},
}

# The four formats GitLab #938 asks to compare, in the order the study runs them.
STUDY_FORMATS = ('6bit-gs32', '4bit-gs64', 'mixed_4_6', 'dwq4-gs64')

# DWQ defaults: mlx_lm's learning rate and sequence length, a sample count
# that fits the ARO held-out split, and a seed so two runs train alike.
DWQ_DEFAULTS = {'num_samples': 1024, 'max_seq_length': 1025, 'batch_size': 4,
                'learning_rate': 1e-6, 'seed': 123}

SPEC_FILE = '.quant_spec.json'


def spec(name):
    """The spec for a format name. Raises naming the known formats."""
    try:
        s = dict(FORMATS[name])
    except KeyError:
        raise KeyError(f'unknown quantization format {name!r}; known: '
                       f'{", ".join(sorted(FORMATS))}') from None
    s['name'] = name
    return s


def release_spec(default=None):
    """The format NB27 ships: $ARO_RELEASE_QUANT, else config.RELEASE_QUANT."""
    if default is None:
        try:
            import config
            default = config.RELEASE_QUANT
        except Exception:     # config pulls in heavy optional modules
            default = '6bit-gs32'
    return spec(os.environ.get('ARO_RELEASE_QUANT') or default)


def describe(s):
    """'6-bit affine, group size 32' — for the model card and the manifest."""
    base = f'{s["bits"]}-bit {s["mode"]}, group size {s["group_size"]}'
    if s.get('recipe'):
        base += f', {s["recipe"]} mixed precision'
    if s.get('dwq'):
        base += ', DWQ-calibrated on ARO'
    return base


def short_label(s):
    """'6-bit' style label (what the manifest's `quantization` always said)."""
    if s.get('recipe'):
        return s['recipe'].replace('_', '-')
    return f'{s["bits"]}-bit' + (' DWQ' if s.get('dwq') else '') + (
        f' {s["mode"]}' if s['mode'] != 'affine' else '')


def convert_command(source, dest, s, python=None):
    """The `mlx_lm convert` command line for a non-DWQ spec."""
    cmd = [python or sys.executable, '-m', 'mlx_lm', 'convert',
           '--hf-path', str(source), '--mlx-path', str(dest), '--quantize',
           '--q-bits', str(s['bits']), '--q-group-size', str(s['group_size'])]
    if s.get('mode', 'affine') != 'affine':
        cmd += ['--q-mode', s['mode']]
    if s.get('recipe'):
        cmd += ['--quant-predicate', s['recipe']]
    return cmd


def spec_matches(dest, s):
    """Was `dest` built with exactly this spec?"""
    p = Path(dest) / SPEC_FILE
    if not p.exists():
        # A pre-#938 build carries no spec file; it was 6-bit gs32.
        return s.get('name') == '6bit-gs32' and (Path(dest) / 'config.json').exists()
    try:
        return json.loads(p.read_text()) == s
    except ValueError:
        return False


def write_spec(dest, s):
    (Path(dest) / SPEC_FILE).write_text(json.dumps(s, indent=2, sort_keys=True))


# ── Calibration data ─────────────────────────────────────────────────────────

def chat_rows(path, limit=None):
    """Rows of a chat-format jsonl ({'messages': [...]}) — the shape the
    assembled dataset and the held-out split are written in."""
    out = []
    with open(path) as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except ValueError:
                continue
            msgs = rec.get('messages')
            if not msgs and rec.get('prompt') and rec.get('completion'):
                msgs = [{'role': 'user', 'content': rec['prompt']},
                        {'role': 'assistant', 'content': rec['completion']}]
            if msgs:
                out.append(msgs)
            if limit and len(out) >= limit:
                break
    return out


def tokenize_rows(tokenizer, rows, max_seq_length):
    """[(tokens, offset)] in the layout mlx_lm's trainers iterate: `offset`
    is where the assistant turn starts, so the prompt is not a target."""
    out = []
    for msgs in rows:
        try:
            full = tokenizer.apply_chat_template(msgs, tokenize=True)
            prompt = tokenizer.apply_chat_template(msgs[:-1], tokenize=True,
                                                   add_generation_prompt=True)
        except Exception:
            continue
        if len(full) < 2:
            continue
        out.append((list(full)[:max_seq_length], min(len(prompt), len(full) - 1)))
    return out


# ── Building a format ────────────────────────────────────────────────────────

def quantize(source, dest, s, calibration=None, log=print, dwq_overrides=None,
             _run=subprocess.run):
    """Build format `s` of `source` into `dest`. Returns dest.

    Reuses `dest` when it was built from the same source with the same spec.
    `calibration` (a chat jsonl) is required for DWQ.
    """
    source, dest = Path(source), Path(dest)
    marker = dest / '.source_model'
    if (dest / 'config.json').exists() and marker.exists() \
            and marker.read_text().strip() == str(source) and spec_matches(dest, s):
        newest = max((f.stat().st_mtime for f in source.glob('*.safetensors')), default=0)
        if newest <= marker.stat().st_mtime:
            log(f'[quant] {dest.name}: up to date ({s["name"]})')
            return dest
    if dest.exists():
        shutil.rmtree(dest)
    t0 = time.time()
    if s.get('dwq'):
        if calibration is None:
            raise ValueError('DWQ needs calibration rows (a chat jsonl)')
        dwq(source, dest, s, calibration, log=log, **(dwq_overrides or {}))
    else:
        cmd = convert_command(source, dest, s)
        log('[quant] $ ' + ' '.join(cmd))
        r = _run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            shutil.rmtree(dest, ignore_errors=True)
            tail = '\n'.join(((r.stdout or '') + (r.stderr or '')).splitlines()[-30:])
            raise RuntimeError(f'mlx_lm convert failed for {s["name"]}:\n{tail}')
    marker.write_text(str(source))
    write_spec(dest, s)
    log(f'[quant] {s["name"]}: {size_bytes(dest) / 1e9:.2f} GB in {time.time() - t0:.0f}s')
    return dest


def dwq(source, dest, s, calibration, log=print, **overrides):
    """Distilled weight quantization, calibrated on ARO.

    mlx_lm's own `mlx_lm.quant.dwq` CLI only reads Hugging Face datasets, and
    its default is an English chat mixture; the point of DWQ here is to keep
    the logits the model produces *on ARO*. This drives the same functions
    with our rows: quantize a copy, then train its scales and biases against
    the bf16 model's logits (KL at temperature 2).
    """
    import copy
    import mlx.core as mx
    import mlx.optimizers as optimizers
    from mlx_lm.quant.dwq import dwq_quantize
    from mlx_lm.utils import load, quantize_model, save

    opts = dict(DWQ_DEFAULTS, **overrides)
    model, tokenizer, config = load(str(source), return_config=True, lazy=True)
    rows = chat_rows(calibration)
    data = tokenize_rows(tokenizer, rows, opts['max_seq_length'])
    if len(data) < 2 * opts['batch_size']:
        raise ValueError(f'{calibration}: {len(data)} usable rows; DWQ needs at '
                         f'least {2 * opts["batch_size"]}')
    import random
    random.Random(opts['seed']).shuffle(data)
    n_valid = max(opts['batch_size'], min(32, len(data) // 10))
    valid, train = data[:n_valid], data[n_valid:n_valid + opts['num_samples']]
    log(f'[quant] DWQ on {len(train)} ARO rows ({len(valid)} validation)')

    q_model = copy.deepcopy(model)
    _, q_config = quantize_model(q_model, config, group_size=s['group_size'],
                                 bits=s['bits'])
    opt = optimizers.Adam(learning_rate=opts['learning_rate'], bias_correction=True)
    mx.random.seed(opts['seed'])
    dwq_quantize(q_model, lambda batch, idx, split: model(batch), opt, train, valid,
                 batch_size=opts['batch_size'], max_seq_length=opts['max_seq_length'],
                 seed=opts['seed'])
    save(str(dest), str(source), q_model, tokenizer, q_config)
    return dest


def size_bytes(model_dir):
    return sum(f.stat().st_size for f in Path(model_dir).glob('*.safetensors'))


# ── Measurements ─────────────────────────────────────────────────────────────

def perplexity(model, tokenizer, rows, max_seq_length=2048):
    """exp(mean NLL) over the assistant tokens of held-out chat rows.

    Only the answer is scored: the prompt is the same for every format and
    would dilute the difference into the system prompt's easy tokens.
    """
    import mlx.core as mx
    import mlx.nn as nn

    total_nll, total_tokens = 0.0, 0
    for tokens, offset in tokenize_rows(tokenizer, rows, max_seq_length):
        x = mx.array(tokens)[None]
        logits = model(x[:, :-1]).astype(mx.float32)
        targets = x[:, 1:]
        nll = nn.losses.cross_entropy(logits, targets, reduction='none')[0]
        answer = nll[max(offset - 1, 0):]
        mx.eval(answer)
        total_nll += float(answer.sum())
        total_tokens += int(answer.size)
    if not total_tokens:
        return None
    return math.exp(total_nll / total_tokens)


def speed(model, tokenizer, prompt, max_tokens=128, **gen_kwargs):
    """(prefill tok/s, decode tok/s, peak GB) for one generation, from mlx_lm's
    own counters. `gen_kwargs` reaches generate_step — `kv_bits`,
    `kv_group_size`, `max_kv_size` for the KV-cache arm of the study."""
    from mlx_lm import stream_generate
    last = None
    for last in stream_generate(model, tokenizer, prompt, max_tokens=max_tokens,
                                **gen_kwargs):
        pass
    if last is None:
        return None, None, None
    return (getattr(last, 'prompt_tps', None), getattr(last, 'generation_tps', None),
            getattr(last, 'peak_memory', None))
