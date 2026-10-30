"""Fail when a training notebook declares a hyper-parameter of its own.

GitLab #795. Hyper-parameters used to be declared in eight notebooks, which
then disagreed — gradient accumulation was 16 in one stage "to smooth
heterogeneous-task gradient noise" and 4 in another "for NaN robustness", on
the same model — and nothing made the disagreement visible. config.HPARAMS is
now the one table; this check is what keeps it the one table.

Four things are checked:

  * every constant the stage uses is read from `HP[...]`, not written as a
    literal;
  * the mlx-lm command line passes no quoted numeric literal for a flag that
    HPARAMS covers — `'--learning-rate', '1e-5'` bypasses the table just as
    effectively as an assignment does, and is easier to miss;
  * every `mlx_lm lora` call passes `--mask-prompt`, and every HPARAMS row
    says mask_prompt=True (GitLab #922) — the boosters that produced the
    shipped model trained on the system prompt for want of the flag;
  * every row's capacity knobs (rank, blocks, scale, target modules,
    fine-tune type) are well-formed, and the student-path stages build their
    command through student_training.lora_command, the one place those
    knobs reach mlx_lm (GitLab #924).

    python3 Train/scripts/check_hparams.py          # exit 1 on any finding
    python3 Train/scripts/check_hparams.py --list   # print the table instead
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))

import config  # noqa: E402

SCRIPT_DIR = Path(__file__).resolve().parent
NOTEBOOKS_DIR = SCRIPT_DIR.parent / 'notebooks'

# notebook -> (stage, {notebook constant name: HPARAMS key})
NOTEBOOK_STAGES = {
    '07_warmstart_finetune.ipynb': ('warm_start', {
        'batch_size': 'batch_size', 'grad_accum': 'grad_accum',
    }),
    '18_finetune.ipynb': ('sft', {
        'BATCH_SIZE': 'batch_size', 'GRAD_ACCUM': 'grad_accum',
        'LORA_LAYERS': 'lora_layers', 'LORA_RANK': 'lora_rank',
        'LEARNING_RATE': 'learning_rate', 'WEIGHT_DECAY': 'weight_decay',
        'ITERS': 'iters', 'MAX_SEQ_LEN': 'max_seq_len',
        'STEPS_PER_EVAL': 'steps_per_eval', 'VAL_BATCHES': 'val_batches',
        'LR_WARMUP': 'lr_warmup',
    }),
    '19_preference_sft.ipynb': ('preference', {
        'MAX_SEQ_LEN': 'max_seq_len', 'BATCH_SIZE': 'batch_size',
        'GRAD_ACCUM': 'grad_accum', 'LORA_LAYERS': 'lora_layers',
        'LORA_RANK': 'lora_rank', 'LEARNING_RATE': 'learning_rate',
        'DPO_ITERS': 'iters', 'PREF_BETA': 'beta',
    }),
    '21_iterative_loop.ipynb': ('iterative', {
        'ITERS_PER_ROUND': 'iters_per_round', 'BATCH_SIZE': 'batch_size',
        'GRAD_ACCUM': 'grad_accum', 'LORA_RANK': 'lora_rank',
        'LORA_LAYERS': 'lora_layers', 'LEARNING_RATE': 'learning_rate',
        'MAX_SEQ_LEN': 'max_seq_len', 'STEPS_PER_EVAL': 'steps_per_eval',
        'WEIGHT_DECAY': 'weight_decay',
    }),
    '22_distillation.ipynb': ('student', {
        'STUDENT_LR': 'learning_rate', 'STUDENT_MAX_SEQ_LEN': 'max_seq_len',
    }),
    '23_material_finetune.ipynb': ('material', {
        'LR': 'learning_rate', 'BATCH': 'batch_size', 'RANK': 'lora_rank',
        'LAYERS': 'lora_layers', 'MAX_SEQ': 'max_seq_len',
    }),
    '24_thinking_finetune.ipynb': ('thinking', {
        'ITERS': 'iters', 'LORA_LAYERS': 'lora_layers',
        'BATCH_SIZE': 'batch_size', 'LEARNING_RATE': 'learning_rate',
    }),
    '25_conversation_finetune.ipynb': ('conversation', {
        'ITERS': 'iters', 'LORA_LAYERS': 'lora_layers',
        'BATCH_SIZE': 'batch_size', 'GRAD_ACCUM': 'grad_accum',
        'LEARNING_RATE': 'learning_rate', 'MAX_SEQ': 'max_seq_len',
    }),
}

# mlx-lm flags HPARAMS covers. A quoted numeric literal after one of these
# bypasses the table.
COVERED_FLAGS = (
    '--learning-rate', '--num-layers', '--batch-size',
    '--grad-accumulation-steps', '--iters', '--max-seq-length',
)

_LITERAL_ASSIGN = re.compile(
    r'^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([-+0-9][-+0-9eE._]*)\s*(#.*)?$')
_LITERAL_FLAG = re.compile(
    r"""(--[a-z-]+)['"]\s*,\s*['"]([0-9][0-9eE.+-]*)['"]""")


def code_lines(nb_path: Path):
    """(cell index, line index, text) for every code line in a notebook."""
    nb = json.loads(nb_path.read_text())
    for ci, cell in enumerate(nb.get('cells', [])):
        if cell.get('cell_type') != 'code':
            continue
        for li, line in enumerate(cell.get('source', [])):
            yield ci, li, line.rstrip('\n')


def check_notebook(nb_path: Path, stage: str, mapping: dict):
    """Findings for one notebook, as human-readable strings."""
    findings = []
    lines = list(code_lines(nb_path))
    text = '\n'.join(line for _, _, line in lines)

    if 'hparams(' not in text:
        findings.append(f'{nb_path.name}: never calls hparams({stage!r}) — '
                        'its settings are not coming from config.HPARAMS')

    for ci, li, line in lines:
        m = _LITERAL_ASSIGN.match(line)
        if m and m.group(1) in mapping:
            findings.append(
                f'{nb_path.name}: cell {ci} line {li}: '
                f'{m.group(1)} = {m.group(2)} is a literal — '
                f"use HP[{mapping[m.group(1)]!r}] (config.HPARAMS[{stage!r}])")

        for flag, value in _LITERAL_FLAG.findall(line):
            if flag in COVERED_FLAGS:
                findings.append(
                    f'{nb_path.name}: cell {ci} line {li}: '
                    f"{flag} is passed the literal '{value}' — "
                    f'HPARAMS[{stage!r}] is meant to decide that')

    return findings


# An `mlx_lm lora` invocation in a cell, in either quoting style.
_LORA_CALL = re.compile(r"""['"]mlx_lm['"]\s*,\s*['"]lora['"]""")


def check_mask_prompt(nb_path: Path):
    """Every `mlx_lm lora` call trains on the answer only (GitLab #922).

    Checked per cell: the flag has to be in the cell that builds the command,
    which is where a reader looks for it. A cell that builds its command
    through `student_training.lora_command(...)` is covered by that helper.
    """
    nb = json.loads(nb_path.read_text())
    findings = []
    for ci, cell in enumerate(nb.get('cells', [])):
        if cell.get('cell_type') != 'code':
            continue
        src = ''.join(cell.get('source', []))
        if _LORA_CALL.search(src) and '--mask-prompt' not in src:
            findings.append(
                f'{nb_path.name}: cell {ci}: an mlx_lm lora call without '
                f'--mask-prompt — the loss would include the ~2k-token '
                f'system prompt on every row (GitLab #922)')
    return findings


FINE_TUNE_TYPES = ('lora', 'dora', 'full')

# The student-path stages build their command with
# student_training.lora_command, which is what carries rank, scale, target
# modules, block count and fine-tune type from the table (GitLab #924). A
# hand-built `mlx_lm lora` argv in one of them passes none of those and
# trains at mlx_lm's defaults, whatever HPARAMS says.
STUDENT_PATH_NOTEBOOKS = ('22_distillation.ipynb', '23_material_finetune.ipynb',
                          '24_thinking_finetune.ipynb', '25_conversation_finetune.ipynb')


def check_table(hparams=None):
    """Rows of the table itself that no notebook can be blamed for."""
    hparams = hparams if hparams is not None else config.HPARAMS
    findings = []
    for stage, row in sorted(hparams.items()):
        if row.get('mask_prompt') is not True:
            findings.append(f'HPARAMS[{stage!r}]: mask_prompt is '
                            f'{row.get("mask_prompt")!r}, not True (GitLab #922)')
        # Capacity (GitLab #924): every knob the builder reads, well-formed.
        if row.get('fine_tune_type', 'lora') not in FINE_TUNE_TYPES:
            findings.append(f'HPARAMS[{stage!r}]: fine_tune_type '
                            f'{row.get("fine_tune_type")!r} is not one of {FINE_TUNE_TYPES}')
        rank, layers, scale = row.get('lora_rank'), row.get('lora_layers'), row.get('lora_scale')
        if not (isinstance(rank, int) and rank > 0):
            findings.append(f'HPARAMS[{stage!r}]: lora_rank {rank!r} is not a positive int')
        if not (isinstance(layers, int) and (layers == -1 or layers > 0)):
            findings.append(f'HPARAMS[{stage!r}]: lora_layers {layers!r} is neither -1 (all) '
                            f'nor a positive int')
        if not (isinstance(scale, (int, float)) and scale > 0):
            findings.append(f'HPARAMS[{stage!r}]: lora_scale {scale!r} is not positive')
        keys = row.get('lora_keys')
        if keys is not None and not (isinstance(keys, (list, tuple))
                                     and all(isinstance(k, str) for k in keys)):
            findings.append(f'HPARAMS[{stage!r}]: lora_keys {keys!r} is neither None '
                            f'nor a list of module paths')
    return findings


def check_builder(nb_path: Path):
    """A student-path notebook builds its command with lora_command (#924)."""
    nb = json.loads(nb_path.read_text())
    src = '\n'.join(''.join(c.get('source', [])) for c in nb.get('cells', [])
                    if c.get('cell_type') == 'code')
    findings = []
    if 'student_training.lora_command(' not in src:
        findings.append(f'{nb_path.name}: does not build its training command with '
                        f'student_training.lora_command — rank, scale, modules and '
                        f'fine-tune type would not come from HPARAMS (GitLab #924)')
    if _LORA_CALL.search(src):
        findings.append(f'{nb_path.name}: builds an mlx_lm lora argv by hand (GitLab #924)')
    return findings


def check_all(script_dir: Path = NOTEBOOKS_DIR, stages=None, hparams=None):
    stages = stages if stages is not None else NOTEBOOK_STAGES
    findings = check_table(hparams)
    for name, (stage, mapping) in sorted(stages.items()):
        path = script_dir / name
        if not path.is_file():
            findings.append(f'{name}: notebook missing — '
                            'update NOTEBOOK_STAGES in check_hparams.py')
            continue
        findings.extend(check_notebook(path, stage, mapping))
    # Every notebook, not only the mapped ones: a lora call in a generation
    # stage trains a model too.
    for path in sorted(script_dir.glob('*.ipynb')):
        findings.extend(check_mask_prompt(path))
        if path.name in STUDENT_PATH_NOTEBOOKS:
            findings.extend(check_builder(path))
    return findings


def print_table():
    print(f'config.HPARAMS  ({config.HPARAMS_VERSION})\n')
    keys = sorted({k for row in config.HPARAMS.values() for k in row})
    width = max(len(s) for s in config.HPARAMS)
    print(' ' * (width + 2) + '  '.join(f'{k:>14}' for k in keys))
    for stage, row in config.HPARAMS.items():
        cells = '  '.join(f'{str(row.get(k, "—")):>14}' for k in keys)
        print(f'{stage:<{width}}  {cells}')


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--list', action='store_true',
                    help='print the HPARAMS table instead of checking')
    args = ap.parse_args(argv)

    if args.list:
        print_table()
        return 0

    findings = check_all()
    if findings:
        print('Hyper-parameters escaping config.HPARAMS (GitLab #795):\n')
        for f in findings:
            print(f'  - {f}')
        print(f'\n{len(findings)} finding(s).')
        return 1
    print(f'All {len(NOTEBOOK_STAGES)} training notebooks read config.HPARAMS '
          f'({config.HPARAMS_VERSION}).')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
