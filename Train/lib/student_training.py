"""The one place an `mlx_lm lora` command for the student path is built.

Every student-path stage (NB22, and NB23–25 when the booster chain runs)
used to assemble its own argv, and each passed a different subset of the
table: none passed a LoRA rank or scale at all — rank 8 and scale 20 were
mlx_lm's defaults that happened to match HPARAMS — and NB24 passed no
`--max-seq-length`. A capacity change in HPARAMS (GitLab #924) would have
reached none of them.

`lora_command` turns one HPARAMS row into the full command line and the YAML
mlx_lm reads for what its CLI does not expose (rank, scale, dropout, target
modules, weight decay, the LR schedule):

  * `fine_tune_type` — 'lora', 'dora' or 'full' (a full fine-tune of the
    last `lora_layers` blocks; -1 is every block);
  * `lora_rank`, `lora_scale`, `lora_dropout` — the adapter;
  * `lora_keys` — the modules inside each block to adapt, or None for
    mlx_lm's default of every linear layer (attention AND MLP);
  * `mask_prompt`, `max_seq_len`, `grad_checkpoint` — #922, #925;
  * `val_batches` — the train-time validation signal (#965), read from the row
    when the caller passes none, so the student validates like the teacher.
"""

from __future__ import annotations

import sys
from pathlib import Path

import paths

FINE_TUNE_TYPES = ('lora', 'dora', 'full')

# Target-module presets for the sweep (scripts/capacity_sweep.py). Paths are
# relative to a transformer block, as mlx_lm's `keys` expects; Qwen3 names.
ATTENTION_KEYS = ('self_attn.q_proj', 'self_attn.k_proj', 'self_attn.v_proj',
                  'self_attn.o_proj')
MLP_KEYS = ('mlp.gate_proj', 'mlp.up_proj', 'mlp.down_proj')


def lora_parameters(hp):
    params = {'rank': int(hp['lora_rank']),
              'scale': float(hp['lora_scale']),
              'dropout': float(hp.get('lora_dropout', 0.0))}
    if hp.get('lora_keys'):
        params['keys'] = list(hp['lora_keys'])
    return params


def train_config(hp, iters, lr_warmup=0, end_factor=0.1, schedule=True):
    """The YAML body mlx_lm reads with `--config`."""
    if paths.REHEARSAL:
        iters = paths.rehearsal_iters(iters)
        lr_warmup = min(lr_warmup, max(0, int(iters) // 4))
    from train_utils import lr_schedule_config
    fine_tune_type = hp.get('fine_tune_type', 'lora')
    if fine_tune_type not in FINE_TUNE_TYPES:
        raise ValueError(f'fine_tune_type {fine_tune_type!r}; one of {FINE_TUNE_TYPES}')
    cfg = {
        'fine_tune_type': fine_tune_type,
        'num_layers': int(hp['lora_layers']),
        'optimizer': 'adamw',
        'optimizer_config': {'adamw': {'weight_decay': float(hp.get('weight_decay', 0.0))}},
    }
    if fine_tune_type != 'full':
        cfg['lora_parameters'] = lora_parameters(hp)
    if schedule:
        cfg['lr_schedule'] = lr_schedule_config(hp['learning_rate'], int(iters),
                                                warmup=int(lr_warmup), end_factor=end_factor)
    return cfg


def write_train_config(path, hp, iters, **kwargs):
    import yaml
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(yaml.safe_dump(train_config(hp, iters, **kwargs), sort_keys=True))
    return path


def lora_command(*, model, data, adapter_path, hp, iters, config_path,
                 steps_per_report=20, steps_per_eval=50, save_every=100,
                 val_batches=None, grad_checkpoint=True, python=None):
    """argv for one student-path training run, everything from `hp`."""
    cmd = [python or sys.executable, '-m', 'mlx_lm', 'lora',
           '--config', str(config_path),
           '--model', str(model),
           '--train',
           '--data', str(data),
           '--adapter-path', str(adapter_path),
           '--fine-tune-type', hp.get('fine_tune_type', 'lora'),
           '--num-layers', str(int(hp['lora_layers'])),
           '--batch-size', str(int(hp['batch_size'])),
           '--grad-accumulation-steps', str(int(hp.get('grad_accum', 1))),
           '--learning-rate', str(hp['learning_rate']),
           '--iters', str(int(paths.rehearsal_iters(iters))),
           '--max-seq-length', str(int(hp['max_seq_len'])),
           '--steps-per-report', str(int(steps_per_report)),
           '--steps-per-eval', str(int(steps_per_eval)),
           '--save-every', str(int(save_every))]
    if val_batches is None:
        val_batches = hp.get('val_batches')   # the row is the source (#965)
    if val_batches is not None:
        cmd += ['--val-batches', str(int(val_batches))]
    if hp.get('mask_prompt', True):
        cmd.append('--mask-prompt')    # GitLab #922
    if grad_checkpoint:
        cmd.append('--grad-checkpoint')
    return cmd


# ── Optional preference pass on the student ──────────────────────────────────
# §5 of docs/aro-llm-finetuning.md: SFT, then preference training on the
# verifier — pairs whose rejected side is the same program with one thing
# wrong, including check-passing semantic mistakes graded by execution
# (GitLab #927, produced by the data stages). NB22 runs this pass when such a
# file exists and is a no-op otherwise. scripts/preference_loss.py is the
# trainer (mlx_lm has no DPO); this turns a pairs file into its input format,
# rendered the way `aro ask` serves the prompt (GitLab #919).

def _as_messages(value, role):
    if isinstance(value, list):
        return [dict(m) for m in value if isinstance(m, dict)]
    return [{'role': role, 'content': str(value or '')}]


def _completion_text(value):
    """An answer as the template renders a final assistant turn: the think
    block (empty unless the answer reasons), then the answer — the shape SFT
    trained, so the preference pass does not teach a second one."""
    msgs = _as_messages(value, 'assistant')
    content = msgs[-1].get('content', '') if msgs else ''
    import thinking_control
    reasoning, answer = thinking_control.split_trace(content)
    return f'<think>\n{reasoning.strip()}\n</think>\n\n' + answer.lstrip('\n')


def load_preference_pairs(path, system_prompt, export=None):
    """Pairs for scripts/preference_loss.py from a JSONL of preference pairs.

    Accepts each row as {prompt, chosen, rejected} with the prompt either a
    string (the user turn) or a message list, and each answer either a string
    or a one-message list. Rows missing a side, or whose two sides are
    identical, are skipped. Other keys (reason, origin, grade) travel along.
    """
    import json
    import served_format
    pairs = []
    path = Path(path)
    if not path.exists():
        return pairs
    for line in path.read_text().splitlines():
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if not row.get('prompt') or row.get('chosen') is None or row.get('rejected') is None:
            continue
        chosen, rejected = _completion_text(row['chosen']), _completion_text(row['rejected'])
        if chosen == rejected:
            continue
        prompt = served_format.render_served(_as_messages(row['prompt'], 'user'),
                                             system_prompt=system_prompt, export=export)
        extra = {k: v for k, v in row.items() if k not in ('prompt', 'chosen', 'rejected')}
        pairs.append(dict(extra, prompt=prompt,
                          chosen=[{'role': 'assistant', 'content': chosen}],
                          rejected=[{'role': 'assistant', 'content': rejected}]))
    return pairs


def preference_command(*, model, data, adapter_path, hp, iters, python=None,
                       script=None):
    """argv for scripts/preference_loss.py on the student, from one HPARAMS row."""
    script = script or (Path(__file__).resolve().parents[1] / 'scripts' / 'preference_loss.py')
    return [python or sys.executable, str(script),
            '--model', str(model), '--data', str(data),
            '--adapter-path', str(adapter_path),
            '--iters', str(int(paths.rehearsal_iters(iters))),
            '--batch-size', str(int(hp['batch_size'])),
            '--grad-accumulation-steps', str(int(hp.get('grad_accum', 1))),
            '--num-layers', str(int(hp['lora_layers'])),
            '--lora-rank', str(int(hp['lora_rank'])),
            '--lora-scale', str(float(hp['lora_scale'])),
            '--lora-dropout', str(float(hp.get('lora_dropout', 0.0))),
            '--learning-rate', str(hp['learning_rate']),
            '--weight-decay', str(float(hp.get('weight_decay', 0.0))),
            '--beta', str(float(hp['beta'])),
            '--max-seq-length', str(int(hp['max_seq_len']))]


def trainable_parameters(hp, n_layers, hidden, intermediate, kv_dim):
    """Adapter parameter count for a Qwen3-style block stack — for the
    comment that justifies a rank, and for the sweep's records."""
    layers = n_layers if int(hp['lora_layers']) < 0 else min(n_layers, int(hp['lora_layers']))
    shapes = {'self_attn.q_proj': (hidden, hidden), 'self_attn.k_proj': (hidden, kv_dim),
              'self_attn.v_proj': (hidden, kv_dim), 'self_attn.o_proj': (hidden, hidden),
              'mlp.gate_proj': (hidden, intermediate), 'mlp.up_proj': (hidden, intermediate),
              'mlp.down_proj': (intermediate, hidden)}
    keys = hp.get('lora_keys') or list(shapes)
    if hp.get('fine_tune_type') == 'full':
        return layers * sum(i * o for k, (i, o) in shapes.items())
    r = int(hp['lora_rank'])
    return layers * sum(r * (shapes[k][0] + shapes[k][1]) for k in keys if k in shapes)
