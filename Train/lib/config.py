"""
ARO Training Pipeline — shared configuration.

Import in any notebook setup cell (notebooks run with notebooks/ as cwd):

    import sys, importlib
    from pathlib import Path
    sys.path.insert(0, str(Path('.').resolve().parent / 'lib'))
    import config; importlib.reload(config); from config import *

Scripts under scripts/ call `paths.bootstrap()` first, after putting lib/ on
sys.path. Every location is defined once, in lib/paths.py.
"""

import json
import os
import shutil
import subprocess
import sys
import time
from collections import Counter as _Counter
from typing import NamedTuple as _NamedTuple
import uuid
from datetime import datetime, timezone
from pathlib import Path

# ── Root paths ────────────────────────────────────────────────────────────────

sys.path.insert(0, str(Path(__file__).resolve().parent))
import paths  # noqa: E402 — the one table of locations (lib/paths.py)

LIB_DIR              = paths.LIB_DIR                  # .../Train/lib
SCRIPTS_DIR          = paths.SCRIPTS_DIR              # .../Train/scripts
NOTEBOOKS_DIR        = paths.NOTEBOOKS_DIR            # .../Train/notebooks
# Before the 2026-10 restructure everything lived in one Train/scripts/; the
# name survives for the notebooks that run `SCRIPT_DIR / '<tool>.py'`.
SCRIPT_DIR           = SCRIPTS_DIR
TRAIN_ROOT           = paths.TRAIN_ROOT               # .../Train
ARO_ROOT             = paths.REPO_ROOT                # .../ARO-Lang
EXAMPLES_DIR         = ARO_ROOT / 'Examples'
BOOK_ROOT            = ARO_ROOT / 'Book'
PROPOSALS_ROOT       = ARO_ROOT / 'Proposals'
LEARNING_DIR         = ARO_ROOT / 'Learning'   # the .repl notebook course


def _resolve_aro_application_root() -> Path:
    """Resolve the ARO-Application corpus root.

    Priority (issue #385 — portable, no silent data loss):
      1. `ARO_APPLICATION_PATH` environment variable
      2. `../ARO-Application` next to the ARO-Lang checkout
      3. Legacy hardcoded developer path

    When nothing exists, the first candidate is returned unresolved so
    `corpus_preflight()` can report it as missing and fail loudly.
    """
    env = os.environ.get('ARO_APPLICATION_PATH')
    if env:
        return Path(env).expanduser().resolve()
    candidates = [
        ARO_ROOT.parent / 'ARO-Application',
        Path('/Users/kris/Projects/ARO/ARO-Application'),
    ]
    for cand in candidates:
        if cand.exists():
            return cand.resolve()
    return candidates[0].resolve()


ARO_APPLICATION_ROOT = _resolve_aro_application_root()

# ── Committed inputs ──────────────────────────────────────────────────────────
MATERIAL_DIR      = paths.MATERIAL_DIR       # data/corpus/material
SEEDS_DIR         = paths.SEEDS_DIR          # data/corpus/seeds
EVAL_DERIVED_DIR  = paths.EVAL_DERIVED_DIR   # data/corpus/eval_derived
EVAL_DIR          = paths.EVAL_DIR           # data/eval — never mined
EVAL_PROMPTS_FILE = paths.EVAL_PROMPTS_FILE
LOGS_DIR          = paths.LOGS_DIR
REPORTS_DIR       = paths.REPORTS_DIR

# ── Data directories ──────────────────────────────────────────────────────────
# All regenerated pipeline artifacts live under output/. Individual notebooks
# write to stage-specific subdirectories of DATA_ROOT (output/work).

DATA_ROOT    = paths.WORK_DIR
DATA_IN      = DATA_ROOT / '02_knowledge'   # primary knowledge base
DATA_DIR     = DATA_IN                       # alias used by some notebooks

KB_FILE      = DATA_IN / 'knowledge.json'
PAIRS_FILE   = DATA_IN / 'knowledge_pairs.jsonl'
# Summarized knowledge (topic/tags/paragraph) mined from the books — the
# prose-knowledge training signal, distinct from the Q&A pairs above.
SUMMARIES_FILE = DATA_IN / 'knowledge_summaries.jsonl'

ADAPTER_DIR  = DATA_ROOT / 'adapters'
ADAPTER_DIR.mkdir(parents=True, exist_ok=True)

WARM_ADAPTER = ADAPTER_DIR / 'warm_start'

WIKI_DIR     = DATA_ROOT / 'wiki'

# ── Notebook restart behavior ────────────────────────────────────────────────
# When True, each notebook removes its own pairs from knowledge_pairs.jsonl
# on startup, so re-running a notebook replaces its data instead of appending
# duplicates.  Set to False to keep accumulating across runs.
CLEAN_ON_RESTART = True

MODELS_DIR   = paths.MODELS_DIR
RELEASE_DIR  = paths.RELEASE_DIR

# Timestamped backups of knowledge_pairs.jsonl (issue #384) — written by
# clean_notebook_pairs() before it deletes rows.
BACKUP_DIR        = DATA_ROOT / 'backups'
PAIRS_BACKUP_KEEP = 10

# Per-run provenance metadata (issue #408) — one JSON per session under
# data/runs/, written lazily the first time a pair is saved.
RUNS_DIR = DATA_ROOT / 'runs'

# ── Pipeline identity / provenance ────────────────────────────────────────────
# PIPELINE_VERSION is a manual marker for the *shape* of the pipeline; bump it
# when notebooks change what/how they emit. SESSION_ID identifies one notebook
# (or full-pipeline) execution — the META pipeline can pin a single session
# across all notebooks by exporting ARO_TRAIN_SESSION.
#
# Changelog:
#   2026.07 — renumbered notebooks; provenance stamping on every pair.
#   2026.09 — NB28–NB32 script stages; eval-derived merge; TYPE_CAPS v4.
#             The version sat at 2026.07 through all of that, so nothing
#             written in September recorded the shape it was written by
#             (GitLab #792). Bump it when the emitted shape changes, and the
#             run archive under Train/logs/runs/ records which shape produced it.
PIPELINE_VERSION = '2026.09'

RUN_TIMESTAMP = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
SESSION_ID    = (os.environ.get('ARO_TRAIN_SESSION')
                 or f"{datetime.now().strftime('%Y%m%dT%H%M%S')}-{uuid.uuid4().hex[:8]}")

# ── Committed run archive (GitLab #792) ──────────────────────────────────────
# output/ (work data, models, release) is gitignored and regenerated, which is right —
# but it left nothing behind describing a finished run. RUN_ARCHIVE_ROOT is
# tracked: `run_archive.py` copies the small, text-shaped summaries of a run
# (stats.json, dataset_report.md, drop_reasons.csv, promotion_gate.json,
# loop_metrics.json, model_manifest.json, the experiments CSV) into
# Train/logs/runs/<release>/ so a finished run is describable from the repository
# alone. Weights stay out; nothing here is larger than a few hundred KB.
RUN_ARCHIVE_ROOT = paths.RUN_ARCHIVE_ROOT   # logs/runs


def run_archive_dir(release=None):
    """Directory holding the committed summary of one release's run."""
    release = release or os.environ.get('ARO_TRAIN_RELEASE') or PIPELINE_VERSION
    return RUN_ARCHIVE_ROOT / str(release)


# ── Fresh-run guard (GitLab #792) ────────────────────────────────────────────
# 01_init wipes every stage directory unconditionally. That is what it is for —
# but it also wipes the outputs of the expensive later stages, and a mis-started
# meta run (or a re-run of 01 to regenerate the fix pairs) silently destroyed a
# validated dataset and a set of adapters that cost GPU-days. Nothing recorded
# that it had happened, which is one reason the last run cannot be reproduced.
#
# assert_fresh_allowed() refuses when a directory produced by a LATER stage
# still holds files, unless the caller opts in. From a notebook the opt-in is
# the ARO_TRAIN_FRESH=1 environment variable; `training.sh --fresh` sets it.

class NotAFreshRun(RuntimeError):
    """Raised when a wipe would destroy outputs a later stage produced."""


def fresh_requested():
    """True when the operator asked for a destructive fresh run."""
    return os.environ.get('ARO_TRAIN_FRESH', '').strip().lower() in {'1', 'true', 'yes'}


def _files_in(path):
    p = Path(path)
    if not p.exists():
        return 0
    if p.is_file():
        return 1          # 01 also clears single resume files (comment_pairs.jsonl)
    return sum(1 for f in p.rglob('*') if f.is_file())


def assert_fresh_allowed(protected_dirs, fresh=None):
    """Refuse to wipe when `protected_dirs` still hold later-stage output.

    `protected_dirs` is an iterable of (path, label). Returns the list of
    (path, label, file_count) that would be destroyed; raises NotAFreshRun
    when that list is non-empty and the operator has not opted in.
    """
    if fresh is None:
        fresh = fresh_requested()
    at_risk = [(Path(d), label, _files_in(d)) for d, label in protected_dirs]
    at_risk = [row for row in at_risk if row[2] > 0]
    if at_risk and not fresh:
        listing = '\n'.join(f'    {p}  ({n} files)  — {label}'
                            for p, label, n in at_risk)
        raise NotAFreshRun(
            'Refusing to wipe: these directories hold output produced by a '
            'later pipeline stage.\n\n'
            f'{listing}\n\n'
            'Re-running 01_init would destroy work that cost GPU time and is '
            'not reproducible from the repository.\n'
            'If that is genuinely what you want, run Train/training.sh --fresh '
            '(or set ARO_TRAIN_FRESH=1 for a notebook) and run again.\n'
            'To keep them, skip 01_init: Train/training.sh --from 02'
        )
    return at_risk

# ── Dataset assembly type caps (used by 17_dataset_assembly) ─────────────────
# Versioned so stats.json records which caps produced a given dataset
# (issue #406). Changelog:
#   v1 (initial): hard caps on every category (code_generation=600,
#       syntax_qa=450, minority categories capped). A 2026-04-22 pipeline
#       review found these caps dropped 84% of the assembled data
#       (7,580 → 1,202 samples).
#   v2 (2026-04-22): majority caps doubled (code_generation=1200,
#       syntax_qa=900); minority categories uncapped (None) so every
#       sample we have is kept.
#   v3 (2026-07-24): eval-derived generation (Train/data/corpus/eval_derived) added
#       ~8k validated pairs weighted to error→fix. Raise code_generation
#       (1200→3000) and syntax_qa (900→2500) so the distinct new examples
#       aren't dropped, and bound correction at 4000 so the heavy error→fix
#       set stays the dominant category without overwhelming the mix.
#   v4 (2026-09-07): NB32 mines the Learning/ .repl notebook course. Its four
#       task types are declared explicitly (rather than inheriting
#       DEFAULT_TYPE_CAP) so the caps file stays the readable inventory of
#       what the model is trained to do. All uncapped: the whole course is a
#       few hundred pairs, and notebook skills have no other source.
#   v5 (2026-09-21, issue #806): correction 4000 → 3000. eval_derived supplies
#       6,084 correction pairs (5,440 from ask_eval_pairs.jsonl, 642 from
#       antihallucination.jsonl, two more elsewhere), so error→fix was the
#       single largest task type reaching training — more of it than of
#       writing a program correctly in the first place. A model that has seen
#       more broken ARO than working ARO learns the shape of the repair, not
#       the shape of the language. Correction is now capped at, not above,
#       code_generation. Note the cap is applied first-N-wins in insertion
#       order by 17_dataset_assembly, so which rows survive is decided by
#       append order rather than by quality — worth fixing separately.
# Bump TYPE_CAPS_VERSION whenever the caps change.
TYPE_CAPS_VERSION = 'v5-2026-09-21'

TYPE_CAPS = {
    'code_generation':     3000,   # raised — keep distinct eval-derived code
    'syntax_qa':           2500,   # raised — keep distinct knowledge Q&A
    'code_explanation':    None,   # uncapped (minority)
    'fim':                 None,   # uncapped (minority)
    'code_transformation': None,   # uncapped (minority)
    'tool_calling':        None,   # uncapped — critical for aro ask
    'debugging':           None,   # uncapped — always useful
    'correction':          3000,   # at, not above, code_generation (#806)
    'full_application':    None,   # uncapped — plan → complete multi-file app
    # ── Notebook skills (NB32, mined from Learning/*.repl) ──────────────────
    'notebook_output':     None,   # uncapped — predict a cell's real output
    'notebook_cell':       None,   # uncapped — write the next cell of a session
    'notebook_qa':         None,   # uncapped — questions about the course
    'notebook_authoring':  None,   # uncapped — emit .repl JSON (ARO-0091)
}
DEFAULT_TYPE_CAP = None   # uncapped by default for any new task types


# ── Cap selection by quality, not by insertion order (#806's second half) ────
# The changelog above says it: the cap is applied first-N-wins in insertion
# order, so *which* rows survive is decided by which notebook happened to save
# its data first. Once the recovery stages (NB36/NB37) append execution-graded
# applications at the end of the corpus, first-N-wins would drop them first —
# precisely the pairs that cost the most to make and teach the most. Selection
# within a cap is now by recorded quality.

def cap_rank(sample) -> tuple:
    """The key a capped task type's samples sort by, best first.

    Two signals, in the order data provenance puts them: the sample's own
    validated score (the `score` NB15 and the generation gates record), then
    the source's quality-table entry. Both rounded so a float-ish 0.9000001
    does not outrank 0.9 and shuffle the dataset between runs.
    """
    try:
        score = float(sample.get('score', 1.0))
    except (TypeError, ValueError):
        score = 1.0
    quality = source_quality_score(sample.get('source') or '',
                                   sample.get('notebook'))
    return (round(score, 4), round(quality, 4))


def select_within_caps(samples, caps=None, default_cap=None):
    """(kept, drops) — the caps applied by `cap_rank`, not by arrival order.

    Everything except the selection is unchanged: the counts per task type and
    the drop accounting shapes are the same as before, so the funnel report
    and the share checks read the same. Within one capped type the top `cap`
    samples by (score, source quality) survive; ties fall back to input order,
    so equal titles keep the dataset deterministic across runs.
    """
    caps = TYPE_CAPS if caps is None else caps
    default_cap = DEFAULT_TYPE_CAP if default_cap is None else default_cap
    order = list(enumerate(samples))
    by_type = {}
    for idx, s in order:
        t = s.get('task_type', 'unknown')
        by_type.setdefault(t, []).append((idx, s))

    kept_index = set()
    for t, items in by_type.items():
        cap = caps.get(t, default_cap)
        if cap is None:
            kept_index.update(i for i, _ in items)
            continue
        best = sorted(items, key=lambda it: (
            tuple(-x for x in cap_rank(it[1])), it[0]))[:cap]
        kept_index.update(i for i, _ in best)

    kept = [s for i, s in order if i in kept_index]
    drops = _Counter()
    for i, s in order:
        if i not in kept_index:
            drops[f'cap_exceeded:{s.get("task_type", "unknown")}'] += 1
    return kept, drops

# ── Hyper-parameters (GitLab #795) ───────────────────────────────────────────
# Every training stage used to declare its own constants in its own notebook.
# Eight notebooks then disagreed with each other, and — worse — disagreed about
# WHY. The SFT stage raised gradient accumulation to 16 "to smooth
# heterogeneous-task gradient noise"; the iterative loop, training the same
# model on an overlapping mixture, lowered it to 4 "for NaN robustness". Two
# stages appeared to use LoRA rank 16 and two rank 8, and a reader had no way
# to tell a deliberate difference from a copy-paste.
#
# HPARAMS is now the single table. A stage reads its own row; nothing declares
# a training constant in a notebook cell any more, and check_hparams.py fails
# CI if one starts again. HPARAMS_VERSION is bumped whenever a value changes,
# and every training run records the row it used to experiments.db, so a later
# comparison is a query rather than archaeology.
#
# The rules the table follows:
#
#   * A stage differing from another needs a reason on the line. "It was like
#     that" is not one.
#   * A value nobody has measured is recorded as unmeasured rather than
#     dressed up. The sweep in NB18 is the only stage that measures anything,
#     and its results now land in experiments.db.
#   * lora_rank is 8 for the teacher stages and the boosters. NB18's
#     150-iteration sweep spans rank 4, 8 and 16 and picks 8 — for the 30B
#     teacher's style tuning. The student's row is the exception, with its
#     reason (GitLab #924). The two stages that looked like rank 16 (warm start,
#     distillation) never set a rank at all — they pass only --num-layers and
#     inherit mlx-lm's default, which is 8. The "rank 16" in the warm-start
#     chart title was a label, never a setting.
#
HPARAMS_VERSION = 'v4-2026-10-30'   # v2 mask_prompt (#922); v3 window 8192 (#925); v4 student capacity (#924)

_SHARED = {
    'lora_rank':     8,       # see note above — measured, not inherited
    'lora_dropout':  0.0,     # unchanged from every stage; no stage has varied it
    'lora_scale':    20.0,    # ditto — mlx_lm's multiplier on the update
                              # (alpha/rank in PEFT terms)
    'lora_keys':     None,    # modules adapted inside a block; None = every
                              # linear (attention + MLP), mlx_lm's default
    'fine_tune_type': 'lora', # 'lora' | 'dora' | 'full' (GitLab #924)
    'weight_decay':  0.01,    # AdamW; added in #416 against memorisation
    # The served context window (GitLab #925): `context_length` in the model
    # manifest aro ask ships, which seq_length.SERVED_CONTEXT_WINDOW mirrors
    # and test_seq_length checks against ModelManager.swift. A served first
    # turn is ~3.8k tokens before the user types anything (prompt + the
    # template's schemas for the 16 core tools, GitLab #919/#937), and every
    # tool round adds a call and a result: at 4096 a served agent row was cut
    # after its first round. Nothing longer than 8192 is ever served, so
    # nothing longer is trained. The student is 8B, so every student stage passes
    # --grad-checkpoint at this length. The teacher stages inherit the window
    # because they read the same rows (at 4096 every one would be cut before
    # its answer); they are default-off (TEACHER_IS_INFERENCE_ONLY) and their
    # memory at 8192 on the 30B MoE is unmeasured.
    'max_seq_len':   8192,
    # What happens to a row longer than max_seq_len: 'drop' it and count it
    # (seq_length.length_report). Never truncate — under --mask-prompt a cut
    # row trains on part of an answer, or on none of it. Before dropping, a
    # over-length row is offered to the split recovery (seq_length.
    # split_over_length, GitLab #964): the longest rows are the hardest, so a
    # conversation too long for the window is recovered as the assistant-turn
    # prefixes that fit rather than lost whole.
    'length_policy': 'drop',
    # Loss on the assistant tokens only (GitLab #922). Every row carries the
    # ~2k-token system prompt; without the mask that prompt, repeated on every
    # row, is most of the gradient, and the stage learns to recite its own
    # instructions. check_hparams.py fails CI on an `mlx_lm lora` call that
    # does not pass `--mask-prompt`, and on a row that sets this False.
    'mask_prompt':   True,
}

HPARAMS = {
    # Warm start on the action/syntax reference (07). Short, cheap, and its job
    # is to teach the DSL before generation stages depend on it.
    'warm_start': dict(_SHARED, **{
        'lora_layers':   16,
        'learning_rate': 1e-5,
        'batch_size':    2,     # measured: at 4 the 30B bf16 MoE overran
                                # physical RAM and the run lived in swap —
                                # 23M swapouts, ~3% CPU, no progress. The SFT
                                # stage trains this same base at 2 and peaks
                                # near 79 GB, so 2 is the proven size.
        'grad_accum':    2,     # keeps the effective batch at 4, so the
                                # iteration count and epoch maths are
                                # unchanged by the batch_size drop above.
        'val_batches':   25,
        'max_seq_len':   2048,  # the only stage below the shared window, and
                                # deliberately: it trains on the action/syntax
                                # reference, whose pairs are short, so a longer
                                # window buys padding and nothing else.
    }),

    # Full SFT on the 30B MoE teacher (18). The best-tuned row in the table:
    # #440 moved LR 1e-5→8e-6, accumulation 8→16, warmup 40→100, iters 800→1000
    # against a reported train-loss spike and a val plateau.
    'sft': dict(_SHARED, **{
        'lora_layers':   16,
        'learning_rate': 8e-6,
        'batch_size':    2,
        'grad_accum':    16,    # effective batch 32
        'iters':         1000,
        'lr_warmup':     100,
        'steps_per_eval': 50,
        'val_batches':   25,
    }),

    # Preference pass (19). Lower LR because the data is curated and small;
    # fewer layers and no accumulation headroom because DPO holds a reference
    # model resident beside the policy.
    'preference': dict(_SHARED, **{
        'lora_layers':   8,
        'learning_rate': 5e-6,
        'batch_size':    1,
        'grad_accum':    8,
        'iters':         200,
        'beta':          0.3,
    }),

    # Iterative self-improvement rounds (21), on the same teacher as 'sft'.
    # Both values here were changed to match 'sft': see the commit for #795.
    'iterative': dict(_SHARED, **{
        'lora_layers':   16,
        'learning_rate': 8e-6,  # was 1e-5. Same model, overlapping mixture, and
                                # #440 measured 8e-6 as the rate that stops the
                                # spikes. Two rates for one model was the
                                # contradiction, not a finding.
        'batch_size':    2,
        'grad_accum':    16,    # was 4, "smaller window reduces NaN risk on MoE".
                                # Accumulation averages gradients: a smaller
                                # window makes each optimiser step noisier, not
                                # safer. The notebook's own NaN advice says to
                                # lower the LR, which is the real lever.
        'iters_per_round': 400,
        'steps_per_eval': 50,
    }),

    # Distillation into the 8B student (22). Higher LR than the teacher stages
    # because the student is smaller, dense, and starts from base.
    #
    # Capacity (GitLab #924). Rank 8 on 16 of 36 blocks is a style-transfer
    # budget (~9.7M parameters); ARO is a new language — new syntax, a closed
    # vocabulary of 75 actions and 47 qualifiers, semantics that contradict
    # the base model's priors — and the 2026-08 rounds show the signature of
    # too little: best_val_loss ~0.25 while syntax_pass_rate stayed 0.30-0.70,
    # an adapter that fits the text without generalising the rules. So:
    #   * every block (-1) and every linear in it (lora_keys None = attention
    #     AND MLP): new vocabulary and new rules are learned in the MLPs at
    #     least as much as in attention, and LoRA on attention alone is the
    #     setting where it trails full fine-tuning most on new-domain code
    #     (Biderman et al., "LoRA Learns Less and Forgets Less", 2024);
    #   * rank 64: ~175M trainable parameters (~2% of 8B), still a LoRA's
    #     memory footprint on a 128 GB machine, 18x the old budget;
    #   * scale 7.07 = 20 * sqrt(8/64): mlx_lm's `scale` multiplies the
    #     update, and at a fixed scale a higher rank takes larger steps
    #     (rsLoRA, Kalajdzievski 2023, scale ∝ 1/sqrt(rank)). Holding
    #     scale*sqrt(rank) at the rank-8 value keeps the learning rate below,
    #     which was tuned at rank 8, meaningful.
    # scripts/capacity_sweep.py measures rank 8/32/64, attention-only vs all
    # modules, 16 vs all blocks and a full fine-tune on the functional
    # benchmark; replace these with the cheapest setting it cannot tell from
    # the best.
    'student': dict(_SHARED, **{
        'lora_layers':   -1,
        'lora_rank':     64,
        'lora_scale':    7.07,
        'learning_rate': 2e-5,
        'batch_size':    1,
        'grad_accum':    16,
        # The train-time validation signal (GitLab #965). The teacher stages
        # ('sft', 'warm_start') validate at 25 batches; the student row had no
        # val_batches, so lora_command passed mlx_lm none and the run recorded
        # no best_val_iter for NB27's selector to read — overfitting went
        # unseen. Matching the teacher keeps the two signals comparable.
        'val_batches':   25,
    }),

    # Optional preference pass on the fused student (22), run only when an
    # execution-graded pairs file exists (STUDENT_PREFERENCE_FILE; GitLab
    # #927). The same small-data settings as the teacher's 'preference' row —
    # its pairs are curated and few, and scripts/preference_loss.py keeps an
    # SFT anchor beside the ranking term. Unmeasured on the student.
    'student_preference': dict(_SHARED, **{
        'lora_layers':   16,
        'learning_rate': 5e-6,
        'batch_size':    1,
        'grad_accum':    8,
        'iters':         200,
        'beta':          0.3,
    }),

    # Booster 1 — curated Material/ on top of the student (23).
    'material': dict(_SHARED, **{
        'lora_layers':   8,     # a few hundred curated pairs; 16 layers on that
                                # much data is capacity looking for something to
                                # memorise.
        'learning_rate': 2e-5,  # was 1e-4 — 5× the student's own rate, on less
                                # and better data, with no rationale recorded
                                # anywhere. This is the first booster fused onto
                                # the model that ships.
        'batch_size':    1,
        'grad_accum':    8,
    }),

    # Booster 2 — reasoning traces (24).
    'thinking': dict(_SHARED, **{
        'lora_layers':   16,
        'learning_rate': 1e-5,
        'batch_size':    2,
        'grad_accum':    8,
        'iters':         400,
    }),

    # Booster 3 — multi-turn conversation (25). The final model.
    'conversation': dict(_SHARED, **{
        'lora_layers':   16,
        'learning_rate': 1e-5,
        'batch_size':    1,
        'grad_accum':    8,
        'iters':         300,
    }),

    # Speculative-decoding draft (GitLab #939, scripts/draft_model.py, optional
    # and off by default): Qwen3-0.6B LoRA-tuned on the student's own mixture.
    # The student's values, except the rate: a 0.6B base moves further per
    # step than an 8B, so it takes the boosters' 1e-5, not the student's 2e-5.
    # And the capacity: the shared rank 8 on 16 blocks, not the student's
    # rank-64/all-blocks budget (GitLab #924) — a draft imitates the student's
    # next tokens, it does not learn a language.
    'draft': dict(_SHARED, **{
        'lora_layers':   16,
        'learning_rate': 1e-5,
        'batch_size':    4,     # 0.6B: four rows fit where the 8B fits one
        'grad_accum':    4,     # effective 16, the student's
        'iters':         1000,
    }),
}


def hparams(stage):
    """The hyper-parameter row for one training stage.

    Raises KeyError naming the known stages rather than returning a default:
    a typo that silently trains on someone else's settings is the failure this
    table exists to prevent.
    """
    try:
        return dict(HPARAMS[stage])
    except KeyError:
        known = ', '.join(sorted(HPARAMS))
        raise KeyError(f'unknown training stage {stage!r}; known stages: {known}') from None


def hparams_record(stage, **overrides):
    """The row plus its provenance, shaped for experiment_db.record_run()."""
    row = hparams(stage)
    row.update(overrides)
    row['stage'] = stage
    row['hparams_version'] = HPARAMS_VERSION
    row['effective_batch'] = row.get('batch_size', 1) * row.get('grad_accum', 1)
    return row


# The base of the speculative-decoding draft (HPARAMS['draft'], GitLab #939):
# Qwen3-0.6B, because a draft must share the 8B student's tokenizer.
DRAFT_BASE_MODEL_ID = 'mlx-community/Qwen3-0.6B-bf16'

# How NB27 quantizes the release (GitLab #938). A name from
# quantization.FORMATS; `ARO_RELEASE_QUANT` overrides it for one run. Stays
# 6-bit gs32 until scripts/quant_study.py has measured the 8B student — the
# study on a 0.6B toy is evidence about the harness, not about the student.
RELEASE_QUANT = '6bit-gs32'

FINETUNE_MODELS_DIR = MODELS_DIR / 'finetune'
ITERATIVE_MODELS_DIR = MODELS_DIR / 'iterative'
DISTILL_MODELS_DIR = MODELS_DIR / 'distill'

# ── Distillation ─────────────────────────────────────────────────────────────
# The teacher is the best 30B MoE model produced by the pipeline (NB19/17/16).
# The student is a smaller 8B dense Qwen3 model that learns from the teacher.
#
# Use a non-quantized base. LoRA-on-4bit-base + fuse is fragile in MLX-LM and
# has produced collapsed students (output of only `!`). BF16 is fully reliable;
# fall back to `mlx-community/Qwen3-8B-8bit` (8.7 GB) if training OOMs.
#
# The id resolves from the run's environment (ARO_TRAIN_STUDENT_MODEL_ID): the
# OOM fallback and the #794 A/B winners are run decisions, not source edits —
# switching should not mean dirtying this file mid-pipeline. The flag travels
# with the id so a notebook can print where its student came from.
STUDENT_MODEL_ID_DEFAULT = 'mlx-community/Qwen3-8B-bf16'
# Rehearsal (paths.REHEARSAL): tiny stand-ins. The student keeps its family
# (Qwen3, so the served template and thinking control are exercised); the
# teacher is a small coder that, like Qwen3-Coder, does not think — a thinking
# 0.6B spends the rehearsal's token cap inside <think> and every generation
# stage then produces nothing for the later stages to train on.
REHEARSAL_MODEL_ID = 'mlx-community/Qwen3-0.6B-bf16'
REHEARSAL_TEACHER_ID = 'mlx-community/Qwen2.5-Coder-0.5B-Instruct-bf16'
if paths.REHEARSAL:
    STUDENT_MODEL_ID_DEFAULT = REHEARSAL_MODEL_ID
STUDENT_MODEL_OVERRIDDEN = bool(
    os.environ.get('ARO_TRAIN_STUDENT_MODEL_ID', '').strip())
if not STUDENT_MODEL_OVERRIDDEN:
    STUDENT_MODEL_ID = STUDENT_MODEL_ID_DEFAULT
else:
    STUDENT_MODEL_ID = os.environ['ARO_TRAIN_STUDENT_MODEL_ID'].strip()

# ── Model ─────────────────────────────────────────────────────────────────────
# TRAIN_ON_BASE controls whether to train from the base Qwen model (True) or
# from the previously-uploaded fine-tuned teacher on HuggingFace (False).
#   True  → always use BASE_MODEL_ID (fresh training / new base model)
#   False → use TEACHER_MODEL_ID if available on HF, else fall back to BASE_MODEL_ID
# After the first complete pipeline run, set to False for iterative improvement.
TRAIN_ON_BASE = True

PREFERRED_MODEL_ID = 'ARO-Lang/aro-coder-6bit'       # distilled 8B student (for inference)
# Teacher is kept at BF16 (not 4-bit): a 4-bit teacher base is lossy and, per the
# note above, LoRA-on-4bit-base + fuse is fragile in MLX-LM. The bf16 base loads
# heavier (~60 GB) but trains/distills reliably. (Was: ...-4bit.)
TEACHER_MODEL_ID   = 'ARO-Lang/aro-teacher-30b-bf16'  # fine-tuned 30B teacher (for retraining)
BASE_MODEL_ID      = 'mlx-community/Qwen3-Coder-30B-A3B-Instruct-bf16'
if paths.REHEARSAL:
    BASE_MODEL_ID = REHEARSAL_TEACHER_ID
# A rehearsal never publishes: NB26/NB27 consult this before any Hub write.
PUBLISH_ALLOWED = not paths.REHEARSAL


class StageSkipped(Exception):
    """Raise from a notebook cell to end the stage cleanly, with a reason.

    nb_exec reports it as a skip (exit 0), not a failure — for a stage that
    has nothing to do in this run, such as NB26 when NB27 published nothing.
    """


# ── Base-model A/B (GitLab #794) ─────────────────────────────────────────────
# The candidates `Scripts`-side tooling sweeps when choosing what to train on.
# Nothing here changes a run on its own: `base_model_candidates()` is what the
# A/B iterates, and the winner is promoted by editing STUDENT_MODEL_ID above.
#
# Why these, and why dense:
#
#   * A sparse model transfers *worse* to a new domain than a dense one of
#     comparable size, and worse on reasoning tasks specifically (ST-MoE,
#     arXiv 2202.08906). ARO is a new domain and the task — write a correct
#     program — is reasoning. Every failure recorded in these notebooks is a
#     training-time MoE problem: NaN at round 2, the router `stop_gradient`
#     patch in Train/scripts/patch_mlx_lm.py, students that collapsed to `!`.
#   * Qwen2.5-Coder-14B scores higher on coding than the 30B-A3B we train on
#     today, at half the memory and without any of that.
#   * Qwen3.5/3.6 do not ship dense models at 14B/32B — the newer generations
#     went MoE — so the newest *dense* Qwen at a trainable size is Qwen3.
#
# Seed-Coder-8B is here because it ships a true *base* model, which is the
# right starting point when the adaptation is this heavy.
BASE_MODEL_CANDIDATES = [
    ('qwen3-14b',        'mlx-community/Qwen3-14B-bf16'),
    ('qwen2.5-coder-14b', 'mlx-community/Qwen2.5-Coder-14B-Instruct-bf16'),
    ('seed-coder-8b',    'mlx-community/Seed-Coder-8B-Base-bf16'),
    ('qwen3-8b',         STUDENT_MODEL_ID),   # today's student, the control
]

# Whether the teacher is itself fine-tuned, or used only to generate data.
#
# Fine-tuning a model and sampling from it are different jobs. Every MoE
# failure above is training-time; inference on a sparse model is stable and
# cheap (3B active). Keeping the teacher but not training it drops ~60 GB of
# memory pressure and both failure modes without giving up distillation.
#
# Training the teacher (stages 18/19 — the full fine-tune and the preference
# SFT) is opt-in: ARO_TRAIN_TRAIN_TEACHER=1 puts the flag down, which also
# releases the meta pipeline's default skips for those stages and passes the
# stage guards. Default stays inference-only — there is nothing to guard
# against when the training job is never asked for.
TEACHER_IS_INFERENCE_ONLY = (
    os.environ.get('ARO_TRAIN_TRAIN_TEACHER', '').strip().lower()
    not in ('1', 'true', 'yes'))

# Stages that train the teacher while it is inference-only (GitLab #933). The
# meta pipeline default-skips them and each refuses a direct run with
# refuse_teacher_training(). 07 is the warm-start adapter and 21 the iterative
# LoRA rounds: their only readers are other teacher stages, NB11/NB22's
# generator (which uses the base teacher when the flag holds) and packaging's
# fallbacks, so under the flag they cost hours and feed nothing. 20 trains
# nothing but evaluates 18's adapter, which under the flag does not exist.
TEACHER_TRAINING_STAGES = ('07', '18', '19', '20', '21')

# ── One mixture SFT on the student (GitLab #923) ─────────────────────────────
# NB22 trains one adapter on one dataset and fuses once; that model ships. The
# three boosters it replaces (NB23 material → NB24 thinking → NB25
# conversation, each a LoRA fused on the previous) are kept only for the A/B
# against the chain: ARO_TRAIN_BOOSTER_CHAIN=1 runs them again and makes NB22
# train without their slices. See lib/mixture.py.
BOOSTER_CHAIN = os.environ.get('ARO_TRAIN_BOOSTER_CHAIN', '').strip().lower() in (
    '1', 'true', 'yes')
BOOSTER_STAGES = ('23', '24', '25')

# The former booster corpora as shares of the student's mixture. The rest is
# the assembled corpus (05_dataset, already weighted by verification rung in
# NB17) plus the teacher's distillation outputs, taken whole. A share is a
# fraction of the FINAL mixture; `max_repeat` bounds how often a small slice
# may be repeated to reach it, because repeating 24 conversations forty times
# teaches those 24 conversations. None of these shares is measured yet — the
# A/B in `scripts/mixture_sweep.py` (GitLab #966) is what will measure them;
# the reasons are the priors.
STUDENT_MIXTURE_VERSION = 'v1-2026-10-30'
STUDENT_MIXTURE = {
    # Hand-curated, check-validated: the highest-trust pairs we have (§3.2 of
    # docs/aro-llm-finetuning.md), and the slice the material booster existed
    # to emphasise. ~1k rows; at 10% of a ~10k-row mixture it is seen about
    # once — the emphasis comes from it no longer being diluted, not from
    # repetition.
    'material':     {'share': 0.10, 'max_repeat': 2},
    # Reasoning traces. Trained in think mode (GitLab #926), so they are also
    # what keeps the switch meaningful; 10% is enough to keep the mode alive
    # without making every answer a long one.
    'thinking':     {'share': 0.10, 'max_repeat': 2},
    # Multi-turn edits. The corpus is tiny (24 conversations, ~100 turns once
    # expanded); 3% at no more than 3 repeats is what it can carry without
    # being memorised (#790's 140-epoch booster is the counter-example).
    'conversation': {'share': 0.03, 'max_repeat': 3},
}

# Held out of every slice before mixing and scored on the fused student: the
# former boosters become evaluation strata instead of training stages.
STUDENT_STRATA_SIZES = {'material': 40, 'thinking': 120, 'conversation': 6}

# Preference pairs for the student's optional preference pass (NB22): the
# execution-graded semantic pairs the data stages write (GitLab #927), or any
# file in the same {prompt, chosen, rejected} shape. Absent → the pass is a
# no-op and the SFT student ships.
STUDENT_PREFERENCE_FILE = Path(os.environ.get(
    'ARO_TRAIN_STUDENT_PREFERENCES',
    str(paths.WORK_DIR / 'preference' / 'semantic_pairs.jsonl')))


def refuse_teacher_training(stage):
    """Stop a stage that would LoRA-train the teacher while it is inference-only.

    Raises SystemExit naming the opt-in, the same refusal NB18/NB19 make.
    """
    if TEACHER_IS_INFERENCE_ONLY:
        raise SystemExit(
            f'TEACHER_IS_INFERENCE_ONLY is true — stage {stage} trains the '
            'teacher, which this run does not do, so the meta pipeline '
            'default-skips it. To train the teacher anyway: '
            'ARO_TRAIN_TRAIN_TEACHER=1, then re-run.')


def base_model_candidates():
    """(label, model id) for each base the A/B should score.

    A list rather than a single BASE_MODEL_ID because the question this issue
    asks — is a dense base as good? — cannot be answered by one run.
    """
    return list(BASE_MODEL_CANDIDATES)

# Legacy alias — notebooks that reference FALLBACK_MODEL_ID still work.
FALLBACK_MODEL_ID  = BASE_MODEL_ID


def hf_model_exists(repo_id: str, timeout: int = 6) -> bool:
    """Return True if repo_id exists on HuggingFace Hub AND contains config.json.
    A repo page existing is not enough — it may be an empty placeholder.

    Public name (no leading underscore) so `from config import *` exports it —
    notebooks call it bare. `_hf_model_exists` is kept as a backward-compat
    alias for existing references."""
    try:
        import urllib.request
        # Check for config.json specifically — required by mlx-lm to load the model.
        url = f'https://huggingface.co/{repo_id}/resolve/main/config.json'
        urllib.request.urlopen(urllib.request.Request(url), timeout=timeout)
        return True
    except Exception:
        return False


# Backward-compat alias (leading-underscore names are NOT exported by
# `from config import *`, so notebooks must use the public `hf_model_exists`).
_hf_model_exists = hf_model_exists


def resolve_model_id() -> tuple[str, bool]:
    """
    Resolve which model to use for training / generation.
    Returns (model_id, is_finetuned) so callers know whether to skip the warm adapter.

    When TRAIN_ON_BASE is True, always returns the base model — useful for
    initial training or switching to a new base architecture.

    When False, checks for the previously-uploaded teacher model on HuggingFace
    so each training cycle builds on the last one.
    """
    if TRAIN_ON_BASE:
        print(f'TRAIN_ON_BASE=True → using base model: {BASE_MODEL_ID}')
        return BASE_MODEL_ID, False
    if hf_model_exists(TEACHER_MODEL_ID):
        print(f'Fine-tuned teacher found on HF: {TEACHER_MODEL_ID}')
        return TEACHER_MODEL_ID, True
    print(f'Teacher not found on HuggingFace, using base: {BASE_MODEL_ID}')
    return BASE_MODEL_ID, False


# Resolved once at import time — used by all notebooks via `MODEL_ID`.
MODEL_ID, _MODEL_IS_FINETUNED = resolve_model_id()


def local_model_path(model_id):
    """Resolve a HF repo id to its local cached snapshot directory, WITHOUT the
    strict completeness check that `snapshot_download(local_files_only=True)` runs.

    Why this exists: `mlx_lm fuse --model <repo-id>` fails at its SAVE step with

        IncompleteSnapshotError: ... 1 file(s) are missing (.gitattributes).
        Outgoing traffic is disabled ('local_files_only=True').

    when the cached snapshot lacks a trivial NON-weight file, even though every
    weight is present and training + loading already succeeded (the original
    download simply filtered `.gitattributes` out). mlx_lm.utils.save() only runs
    that snapshot check when the `--model` arg is NOT an existing local path, so
    handing it the resolved snapshot directory sidesteps the check entirely — and
    needs no network. Pass every `mlx_lm fuse --model` value through this.

    Returns `model_id` unchanged when it is already a local path or is not found
    in the HF cache, so callers keep their existing behaviour (incl. an online
    fuse that downloads the model fresh).
    """
    from pathlib import Path as _P
    if _P(str(model_id)).exists():
        return str(model_id)                     # already a local directory
    try:
        from huggingface_hub.constants import HF_HUB_CACHE
    except Exception:
        return str(model_id)
    repo_dir = _P(HF_HUB_CACHE) / ('models--' + str(model_id).replace('/', '--'))
    snaps = repo_dir / 'snapshots'
    candidates = []
    ref_main = repo_dir / 'refs' / 'main'
    if ref_main.exists():
        try:
            candidates.append(snaps / ref_main.read_text().strip())
        except OSError:
            pass
    if snaps.is_dir():
        candidates += sorted(
            (d for d in snaps.iterdir() if d.is_dir()),
            key=lambda p: p.stat().st_mtime, reverse=True,
        )
    for c in candidates:
        if (c / 'config.json').exists():
            return str(c)                        # cached snapshot dir
    return str(model_id)                         # not cached — let the caller fetch


def complete_local_snapshot(model_id):
    """The cached snapshot directory if every weight shard is on disk, else None.

    `mlx_lm.load(<repo-id>)` asks the Hub about the snapshot on every load, even
    when it is fully cached, and a download that stalls there sits silent inside
    a stage until the stall watchdog kills it (NB14, after the HF cache was
    wiped). Loading from the directory skips the Hub entirely; a partial snapshot
    returns None so the caller still fetches the rest.
    """
    path = Path(local_model_path(model_id))
    if not (path / 'config.json').exists():
        return None
    index = path / 'model.safetensors.index.json'
    if index.exists():
        try:
            shards = set(json.loads(index.read_text())['weight_map'].values())
        except (OSError, ValueError, KeyError):
            return None
    else:
        shards = {p.name for p in path.glob('*.safetensors')}
    if not shards or not all((path / s).is_file() for s in shards):
        return None
    return str(path)

# ── Remote URLs ───────────────────────────────────────────────────────────────

GITLAB_WIKI  = 'git@git.ausdertechnik.de:arolang/aro.wiki.git'
GITHUB_WIKI  = 'git@github.com:arolang/aro.wiki.git'

# ── mlx-lm loader ────────────────────────────────────────────────────────────

def ensure_mlx_lm():
    """Import mlx_lm, installing it if missing. Returns (load, generate, make_sampler).

    The three are gen_cache's drop-in versions (GitLab #943): same signatures
    as mlx_lm's, but `load` records which model and adapter it loaded,
    `make_sampler` remembers its parameters, and `generate` answers a call it
    has answered before from output/work/gen_cache instead of the GPU.
    """
    try:
        import mlx_lm  # noqa: F401
    except ModuleNotFoundError:
        subprocess.run([sys.executable, '-m', 'pip', 'install', '-q', 'mlx-lm'], check=True)
    import gen_cache
    return gen_cache.load, gen_cache.generate, gen_cache.make_sampler


# ── Generation heartbeat ─────────────────────────────────────────────────────
#
# The pipeline kills a stage that writes nothing for STALL_TIMEOUT. The data
# notebooks (06-14, 21, ...) spend hours in loops of one LLM call per item and
# print every N items, so a slow stretch of items looks exactly like a hang
# and a working stage is killed (NB13, then NB14 after 58 min).
#
# Every notebook reaches the model through mlx_lm's `generate`, which looks up
# `stream_generate` in its module on each call, so wrapping it here covers all
# of them. The line is printed only while tokens are arriving: a generation
# that really stalls still goes silent and the watchdog still fires.

GENERATION_HEARTBEAT_SECONDS = int(os.environ.get('ARO_TRAIN_HEARTBEAT_SECONDS', '120'))


def _install_generation_heartbeat():
    if GENERATION_HEARTBEAT_SECONDS <= 0:
        return
    try:
        import importlib
        import time as _time
        gen_mod = importlib.import_module('mlx_lm.generate')
    except ImportError:
        return
    original = gen_mod.stream_generate
    if getattr(original, '_aro_heartbeat', False):
        return   # importlib.reload(config) in every notebook — install once
    state = {'last': _time.monotonic(), 'calls': 0, 'tokens': 0}

    def stream_generate(*args, **kwargs):
        state['calls'] += 1
        for response in original(*args, **kwargs):
            state['tokens'] += 1
            now = _time.monotonic()
            if now - state['last'] >= GENERATION_HEARTBEAT_SECONDS:
                print(f'    [llm] generating — {state["calls"]} calls, '
                      f'{state["tokens"]} tokens since last report', flush=True)
                state.update(last=now, calls=0, tokens=0)
            yield response

    stream_generate._aro_heartbeat = True
    gen_mod.stream_generate = stream_generate


_install_generation_heartbeat()


# ── Releasing the in-kernel model before a training subprocess ───────────────
#
# `del model` drops the name, not the memory: MLX keeps freed buffers in its
# own cache pool, so a kernel that generated with the 60 GB model still holds
# it when it shells out to `mlx_lm lora`. The subprocess then loads a second
# copy plus gradients and optimizer state, and Metal runs out of memory a few
# dozen iterations in (NB21 round 0, after 15 hours of generation).

def release_mlx_memory(label=''):
    """Collect garbage and empty MLX's buffer cache. Returns GB still active.

    Call after deleting every reference to a loaded model and before starting
    a process that loads one. Anything still active afterwards is a reference
    somebody kept, and it is printed so it shows up in the stage log.
    """
    import gc
    gc.collect()
    try:
        import mlx.core as mx
    except ImportError:
        return 0.0
    mx.clear_cache()
    active_gb = mx.get_active_memory() / 1e9
    print(f'  [mlx] released memory{" before " + label if label else ""}: '
          f'{active_gb:.1f} GB still active', flush=True)
    if active_gb > 10:
        print(f'  [mlx] WARNING: {active_gb:.1f} GB is still referenced — a model '
              f'object is being kept alive, and the next load may run out of '
              f'GPU memory.', flush=True)
    return active_gb


# ── Knowledge base loader ─────────────────────────────────────────────────────

def load_knowledge():
    """Load and return the knowledge base dict from KB_FILE."""
    with open(KB_FILE) as f:
        return json.load(f)


# ── Corpus source registry ────────────────────────────────────────────────────
# Every root the pipeline mines, declared once. This used to be a literal list
# inside corpus_preflight(), which meant a corpus could be added to a notebook
# without ever being preflighted — Learning/ (the .repl notebook course) sat
# unmined and unchecked for exactly that reason. Declaring the sources makes
# "what do we train on, and who consumes it" answerable from one place, and
# `aro_corpus_summary()` prints it.

class CorpusSource(_NamedTuple):
    label: str
    path: Path
    required: bool
    kind: str           # 'repo' | 'code' | 'docs' | 'notebooks' | 'apps'
    glob: str           # counted in the preflight report ('' = don't count)
    consumers: tuple    # notebook tags that mine it


def _corpus_sources() -> tuple:
    """Built as a function so ARO_APPLICATION_ROOT's `required` flag can follow
    the environment at call time rather than import time."""
    return (
        CorpusSource('ARO-Lang repository', ARO_ROOT, True, 'repo', '',
                     ('NB03',)),
        CorpusSource('Examples/', EXAMPLES_DIR, True, 'code', '*.aro',
                     ('NB03', 'NB09', 'NB30')),
        CorpusSource('Book/', BOOK_ROOT, True, 'docs', '*.md',
                     ('NB03', 'NB10', 'NB29')),
        CorpusSource('Proposals/', PROPOSALS_ROOT, True, 'docs', '*.md',
                     ('NB03', 'NB29')),
        CorpusSource('Sources/ARORuntime/Actions',
                     ARO_ROOT / 'Sources' / 'ARORuntime' / 'Actions', True,
                     'code', '*.swift', ('NB02', 'NB04')),
        CorpusSource('Learning/', LEARNING_DIR, True, 'notebooks', '*.repl',
                     ('NB32',)),
        CorpusSource('ARO-Application', ARO_APPLICATION_ROOT, None, 'apps',
                     '*.aro', ('NB03', 'NB13')),
    )


CORPUS_SOURCES = _corpus_sources()


def corpus_source(label: str) -> CorpusSource:
    """Look one source up by label; raises KeyError when it is not declared."""
    for source in _corpus_sources():
        if source.label == label:
            return source
    raise KeyError(f'no corpus source labelled {label!r} — '
                   f'declared: {[s.label for s in CORPUS_SOURCES]}')


def corpus_summary() -> str:
    """One line per declared corpus source: what it is and who mines it."""
    lines = []
    for s in _corpus_sources():
        n = f' ({sum(1 for _ in s.path.rglob(s.glob))} {s.glob})' if (
            s.glob and s.path.exists()) else ''
        lines.append(f'{s.label:<30} {s.kind:<10} '
                     f'{",".join(s.consumers):<20} {s.path}{n}')
    return '\n'.join(lines)


# ── Corpus preflight (issue #385) ─────────────────────────────────────────────

def corpus_preflight(require_application=None, raise_on_missing=True):
    """Verify that all expected corpus roots exist BEFORE mining starts.

    A missing root (most commonly ARO-Application on a fresh machine) used to
    print a one-line "not found" and continue with an incomplete corpus — the
    resulting model silently never saw real-world application code. This check
    fails loudly with an actionable report instead.

    `require_application` defaults to True unless ARO_APPLICATION_OPTIONAL=1
    is set in the environment. Returns a {label: {path, exists, required}}
    report dict.
    """
    if require_application is None:
        require_application = os.environ.get('ARO_APPLICATION_OPTIONAL', '') != '1'

    print('Corpus preflight check:')
    report = {}
    missing_required = []
    for source in _corpus_sources():
        # `required=None` means "ask the environment" — only ARO-Application does.
        required = require_application if source.required is None else source.required
        exists = source.path.exists()
        detail = ''
        if exists and source.path.is_dir() and source.glob:
            detail = (f'  ({sum(1 for _ in source.path.rglob(source.glob))} '
                      f'{source.glob} files)')
        mark = '✓' if exists else ('✗' if required else '–')
        print(f'  {mark}  {source.label:<30} {source.path}{detail}')
        report[source.label] = {
            'path': str(source.path), 'exists': exists,
            'required': bool(required), 'kind': source.kind,
            'consumers': list(source.consumers),
        }
        if required and not exists:
            missing_required.append((source.label, source.path))

    if missing_required:
        details = '\n'.join(f'  - {label}: {path}' for label, path in missing_required)
        message = (
            'Corpus preflight FAILED — missing corpus roots:\n' + details + '\n\n'
            'Fixes:\n'
            '  - Set ARO_APPLICATION_PATH=/path/to/ARO-Application to point at the applications corpus.\n'
            '  - Or clone ARO-Application next to the ARO-Lang checkout (../ARO-Application).\n'
            '  - Or set ARO_APPLICATION_OPTIONAL=1 to knowingly continue with an incomplete corpus.'
        )
        if raise_on_missing:
            raise FileNotFoundError(message)
        print(message)
    else:
        print('  All corpus roots present.')
    return report


# ── Artifact metadata (issue #382) ────────────────────────────────────────────

def _git_commit(path):
    """Return the HEAD commit hash of the git repo at `path`, or None.
    None (rather than raising) is deliberate: metadata should degrade
    gracefully when a corpus root is not a git checkout."""
    try:
        r = subprocess.run(
            ['git', '-C', str(path), 'rev-parse', 'HEAD'],
            capture_output=True, text=True, timeout=10,
        )
        return r.stdout.strip() if r.returncode == 0 else None
    except Exception:
        return None


def build_artifact_metadata(num_source_files=None, extra=None):
    """Build the standard `_metadata` block stamped on every corpus artifact
    (manifest.json, knowledge.json, knowledge_pairs.jsonl, stats.json).

    Correlates model-quality changes with corpus changes: timestamp, the git
    commits of ARO-Lang and ARO-Application, source-file counts, and the
    pipeline version. For JSONL artifacts, write it as a flagged first line:
    `{"_metadata": {...}}`.
    """
    meta = {
        'generated_at':     datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        'session_id':       SESSION_ID,
        'pipeline_version': PIPELINE_VERSION,
        'aro_lang_commit':  _git_commit(ARO_ROOT),
        'aro_app_commit':   _git_commit(ARO_APPLICATION_ROOT) if ARO_APPLICATION_ROOT.exists() else None,
    }
    if num_source_files is not None:
        meta['num_source_files'] = int(num_source_files)
    if extra:
        meta.update(extra)
    return meta


def _pairs_metadata_line(num_pairs=None):
    """The flagged JSONL first line for knowledge_pairs.jsonl."""
    extra = {'artifact': 'knowledge_pairs.jsonl'}
    if num_pairs is not None:
        extra['num_pairs'] = int(num_pairs)
    return json.dumps({'_metadata': build_artifact_metadata(extra=extra)})


def is_jsonl_metadata_record(rec) -> bool:
    """True when a parsed JSONL record is the flagged metadata header,
    not a training pair."""
    return isinstance(rec, dict) and '_metadata' in rec and 'instruction' not in rec and 'messages' not in rec


# ── Run provenance (issue #408) ───────────────────────────────────────────────

_RUN_RECORDED = False


def record_run_metadata(extra=None):
    """Write per-run config to data/runs/<SESSION_ID>.json.

    Called lazily by the pair-saving path so every session that emitted pairs
    has a config snapshot; safe to call explicitly (idempotent overwrite).
    """
    RUNS_DIR.mkdir(parents=True, exist_ok=True)
    path = RUNS_DIR / f'{SESSION_ID}.json'
    info = {
        'session_id':         SESSION_ID,
        'run_timestamp':      RUN_TIMESTAMP,
        'pipeline_version':   PIPELINE_VERSION,
        'model_id':           MODEL_ID,
        'model_is_finetuned': _MODEL_IS_FINETUNED,
        'base_model_id':      BASE_MODEL_ID,
        'teacher_model_id':   TEACHER_MODEL_ID,
        'student_model_id':   STUDENT_MODEL_ID,
        'train_on_base':      TRAIN_ON_BASE,
        'clean_on_restart':   CLEAN_ON_RESTART,
        'type_caps_version':  TYPE_CAPS_VERSION,
        'type_caps':          TYPE_CAPS,
        'aro_lang_commit':    _git_commit(ARO_ROOT),
        'aro_app_commit':     _git_commit(ARO_APPLICATION_ROOT) if ARO_APPLICATION_ROOT.exists() else None,
        'aro_application_root': str(ARO_APPLICATION_ROOT),
        'python':             sys.version.split()[0],
        'argv':               list(sys.argv),
    }
    if extra:
        info.update(extra)
    with open(path, 'w') as f:
        json.dump(info, f, indent=2)
    return path


def _ensure_run_recorded():
    global _RUN_RECORDED
    if not _RUN_RECORDED:
        record_run_metadata()
        _RUN_RECORDED = True


def stamp_provenance(pair: dict, notebook_tag: str, generation_strategy=None, lineage=None) -> dict:
    """Stamp lineage metadata onto a training pair (issue #408).

    Adds a `provenance` object with session_id, run_timestamp, model_version,
    notebook and generation_strategy (defaults to the pair's `source` tag).
    For distilled/derived pairs, pass `lineage` (e.g. {'variant_of': ...}).
    Existing provenance fields are preserved so re-saving never rewrites
    history.
    """
    prov = dict(pair.get('provenance') or {})
    prov.setdefault('session_id', SESSION_ID)
    prov.setdefault('run_timestamp', RUN_TIMESTAMP)
    prov.setdefault('model_version', MODEL_ID)
    prov.setdefault('notebook', notebook_tag)
    strategy = generation_strategy or pair.get('source') or pair.get('task_type')
    if strategy and 'generation_strategy' not in prov:
        prov['generation_strategy'] = str(strategy)
    if lineage and 'lineage' not in prov:
        prov['lineage'] = lineage
    pair['provenance'] = prov
    return pair


# ── Funnel accounting (issue #409) ────────────────────────────────────────────

class FunnelCounter:
    """Per-stage retention/drop accounting for dataset pipelines.

    Usage:
        funnel = FunnelCounter('dataset_assembly')
        funnel.record_stage('dedup', before=1000, after=940,
                            reasons={'duplicate_instruction': 60})
        print(funnel.render_markdown())
        funnel.write_drop_csv(path)
    """

    def __init__(self, name: str):
        self.name = name
        self.stages = []

    def record_stage(self, stage: str, before: int, after: int, reasons=None):
        """Record one filter/transform stage. `after` may exceed `before`
        for merge stages. `reasons` maps drop-reason → count."""
        reasons = {str(k): int(v) for k, v in dict(reasons or {}).items()}
        self.stages.append({
            'stage':   stage,
            'before':  int(before),
            'after':   int(after),
            'dropped': max(0, int(before) - int(after)),
            'reasons': reasons,
        })

    def to_dict(self):
        return {'name': self.name, 'stages': self.stages}

    def render_markdown(self):
        lines = [
            f'## Retention funnel — {self.name}',
            '',
            '| Stage | In | Out | Δ | Retention | Top drop reasons |',
            '|-------|---:|----:|--:|----------:|------------------|',
        ]
        for s in self.stages:
            delta = s['after'] - s['before']
            ret = f"{100 * s['after'] / s['before']:.1f}%" if s['before'] else '—'
            top = ', '.join(
                f'{k}={v}' for k, v in
                sorted(s['reasons'].items(), key=lambda kv: -kv[1])[:4]
            ) or '—'
            lines.append(
                f"| {s['stage']} | {s['before']:,} | {s['after']:,} "
                f"| {delta:+,} | {ret} | {top} |"
            )
        return '\n'.join(lines)

    def write_drop_csv(self, path):
        """Export every (stage, reason, count) triple for post-hoc analysis."""
        import csv
        path = Path(path)
        with open(path, 'w', newline='') as f:
            w = csv.writer(f)
            w.writerow(['stage', 'reason', 'count'])
            for s in self.stages:
                if s['reasons']:
                    for reason, count in sorted(s['reasons'].items(), key=lambda kv: -kv[1]):
                        w.writerow([s['stage'], reason, count])
                elif s['dropped']:
                    w.writerow([s['stage'], 'unspecified', s['dropped']])
        return path


# ── Near-duplicate detection (issue #387) ─────────────────────────────────────

class NearDuplicateIndex:
    """Token-Jaccard near-duplicate detector for instruction texts.

    Exact-hash dedup misses lightly reworded instructions; this catches them
    without any embedding dependency. O(n²) worst case — fine for the few
    hundred instructions a generation notebook produces.
    """

    def __init__(self, threshold: float = 0.9):
        self.threshold = threshold
        self._token_sets = []

    @staticmethod
    def _tokens(text: str):
        return set(_re.findall(r'\w+', (text or '').lower()))

    def seen(self, text: str) -> bool:
        """True when `text` is a near-duplicate of an already-added text."""
        t = self._tokens(text)
        if not t:
            return False
        for s in self._token_sets:
            inter = len(t & s)
            union = len(t) + len(s) - inter
            if union and inter / union >= self.threshold:
                return True
        return False

    def add(self, text: str):
        t = self._tokens(text)
        if t:
            self._token_sets.append(t)

    def check_and_add(self, text: str) -> bool:
        """Returns True (and does NOT add) when text is a near-duplicate;
        otherwise adds it and returns False."""
        if self.seen(text):
            return True
        self.add(text)
        return False


# Regex matching a feature-set header `(name: activity) {`. Used by training
# notebooks AND the runtime CLI gate so the same definition of "complete
# program" is applied everywhere. A reply containing only ARO statements
# without this wrapper is a fragment — fragments fail `aro check` and must
# not be used as code-generation training samples.
import re as _re

_FEATURESET_HEADER_RE = _re.compile(r"\(\s*[\w\- ]+\s*:\s*[^)]+\)\s*\{")


# ── Semantic alignment gate ────────────────────────────────────────────────
# Mirrors the gate added inside NB10. Any notebook that synthesises code via
# the base model should pipe each (instruction, code) pair through this
# helper before saving — otherwise hallucinated pairs (code is valid ARO
# but doesn't address the instruction) silently poison the training set.
#
# The judge is the same base model already loaded by the calling notebook
# — pass in its `chat` function (the one that takes a messages list and
# returns a string). Conservative behaviour: any answer that doesn't start
# with NO keeps the pair, so a single uncertain judgment never drops a
# genuine success.

_ALIGNMENT_JUDGE_SYSTEM_PROMPT = (
    'You are a strict code review judge. Compare a natural-language '
    "instruction to an ARO code snippet and decide whether the code "
    "carries out the instruction's main purpose. Be lenient on style "
    'and naming; strict on whether the requested behaviour is actually '
    'performed. If the instruction asks to add two numbers, the code '
    'must contain the addition. If the instruction asks to log a value, '
    'the code must contain a Log. Respond on a single line in the form '
    '`YES: <reason>` or `NO: <reason>`. If genuinely unsure, answer YES.'
)


def _extract_aro_blocks(text):
    return [b.strip() for b in _re.findall(r'```aro\n(.*?)```', text or '', _re.DOTALL) if b.strip()]


def semantic_alignment_check(instruction, output, chat_fn, max_tokens=160):
    """Ask the base model whether `output`'s ARO code carries out
    `instruction`'s main purpose. `output` may be a raw code block or a
    response containing ```aro``` fences.

    `chat_fn` is the calling notebook's already-loaded chat helper —
    something with signature `chat(messages, max_tokens=..., temp=...) -> str`.

    Returns (aligned: bool, judge_reason: str). Returns (True, 'skipped:
    empty') when there's no code to judge, so callers can pipe everything
    through this without special-casing prose-only outputs.
    """
    blocks = _extract_aro_blocks(output)
    code = '\n\n'.join(blocks) if blocks else (output or '').strip()
    if not code:
        return True, 'skipped: empty code'
    try:
        response = chat_fn(
            [
                {'role': 'system', 'content': _ALIGNMENT_JUDGE_SYSTEM_PROMPT},
                {'role': 'user', 'content':
                    f'Instruction:\n{instruction}\n\n'
                    f'Generated ARO code:\n```aro\n{code}\n```\n\n'
                    "Does the code carry out the instruction's main purpose?"},
            ],
            max_tokens=max_tokens,
            temp=0.0,
        )
    except TypeError:
        # Older chat_fn signatures don't accept `temp=`; fall back.
        response = chat_fn(
            [
                {'role': 'system', 'content': _ALIGNMENT_JUDGE_SYSTEM_PROMPT},
                {'role': 'user', 'content':
                    f'Instruction:\n{instruction}\n\n'
                    f'Generated ARO code:\n```aro\n{code}\n```\n\n'
                    "Does the code carry out the instruction's main purpose?"},
            ],
            max_tokens=max_tokens,
        )
    head = (response or '').strip().lstrip('`').split('\n', 1)[0].strip().lower()
    aligned = not head.startswith('no')
    return aligned, (response or '').strip()[:240]


def semantic_alignment_filter(pairs, model, tokenizer, mlx_generate, make_sampler,
                              max_tokens=120, label=''):
    """Run every pair in `pairs` through the base model as a judge, dropping
    pairs where the model says the code doesn't address the instruction.

    Designed for notebooks that have already loaded the model (NB05, NB11,
    etc.) — pass in the live handles instead of re-loading.

    Returns (kept_pairs, n_dropped). Prose-only pairs (no ARO code in the
    `output` field) pass through unchanged — judge skips them.
    """
    kept = []
    dropped = 0
    n = len(pairs)
    for idx, p in enumerate(pairs):
        instr = (p.get('instruction') or '').strip()
        out   = (p.get('output') or '').strip()
        if not instr or not out:
            kept.append(p)
            continue
        code = '\n\n'.join(_extract_aro_blocks(out)) or out
        if not code.strip():
            kept.append(p)
            continue
        msgs = [
            {'role': 'system', 'content': _ALIGNMENT_JUDGE_SYSTEM_PROMPT},
            {'role': 'user', 'content':
                f'Instruction:\n{instr}\n\n'
                f'Generated ARO code:\n```aro\n{code}\n```\n\n'
                "Does the code carry out the instruction's main purpose?"},
        ]
        text = tokenizer.apply_chat_template(msgs, tokenize=False, add_generation_prompt=True)
        prompt_tokens = tokenizer.encode(text)
        response = mlx_generate(
            model, tokenizer,
            prompt=prompt_tokens,
            max_tokens=max_tokens,
            sampler=make_sampler(temp=0.0),
            verbose=False,
        ).strip()
        head = response.lstrip('`').split('\n', 1)[0].strip().lower()
        if head.startswith('no'):
            dropped += 1
            if dropped <= 5:
                tag = f' [{label}]' if label else ''
                print(f'  semantic-gate drop{tag}: {response[:100]}', flush=True)
        else:
            kept.append(p)
        if (idx + 1) % 25 == 0:
            print(f'  semantic-gate: judged {idx + 1}/{n} '
                  f'(kept {len(kept)}, dropped {dropped})', flush=True)
    return kept, dropped


def is_complete_program(text_or_blocks):
    """True when the input contains valid ARO — either a complete feature
    set (any kind: `Application-Start`, user-defined `Action`, event
    handler, repository observer, HTTP operationId, etc.) or one or more
    bare REPL-style statements (each non-comment line ends with a period).

    Both forms pass `aro check`; the model needs to learn both. The bare-
    statement form is what `aro repl` and `echo '...' | aro` consume, and
    a model that can ONLY produce wrapped feature sets is worse at the
    interactive use case."""
    if isinstance(text_or_blocks, str):
        blocks = [m.group(1) for m in _re.finditer(r"```aro\n([\s\S]*?)```", text_or_blocks)]
    else:
        blocks = list(text_or_blocks)

    for body in blocks:
        if _FEATURESET_HEADER_RE.search(body):
            return True
        # Bare REPL: every non-empty, non-comment line ends with `.`
        nontrivial = [
            l.strip() for l in body.split('\n')
            if l.strip() and not l.strip().startswith('(*')
        ]
        if nontrivial and all(l.endswith('.') for l in nontrivial):
            return True
    return False


def filter_complete_program_samples(samples, code_task_types=None):
    """Drop code-generation/debugging samples whose assistant message has
    no complete ARO program. Q&A and explanation samples pass through —
    those expect fragments. Returns (kept, dropped_count)."""
    if code_task_types is None:
        code_task_types = {"code_generation", "debugging", "completion", "fim", "translation"}
    kept = []
    dropped = 0
    for s in samples:
        tt = s.get("task_type", "")
        if tt not in code_task_types:
            kept.append(s)
            continue
        msgs = s.get("messages") or []
        asst = msgs[-1].get("content", "") if msgs and msgs[-1].get("role") == "assistant" else s.get("output", "")
        if is_complete_program(asst):
            kept.append(s)
        else:
            dropped += 1
    return kept, dropped


def valid_action_verbs(kb=None):
    """Return the set of all valid ARO action verbs (lowercased) from knowledge.json."""
    kb = kb or load_knowledge()
    verbs = set()
    for a in kb.get('actions', []):
        for v in a.get('verbs', []):
            verbs.add(v.lower())
    return verbs


# ── Warm-start adapter resolver ───────────────────────────────────────────────

def resolve_warm_adapter(kb=None):
    """
    Return path string to the warm-start adapter if it exists, else None.
    Reads the path from knowledge.json (written by notebook 04).
    """
    # An inference-only teacher generates from its base weights. A warm-start
    # adapter left by an earlier run that trained it must not quietly change
    # the generator (GitLab #933).
    if TEACHER_IS_INFERENCE_ONLY:
        return None
    try:
        kb = kb or load_knowledge()
        path = Path(kb.get('warm_start_adapter', ''))
        if path.exists() and (path / 'adapters.safetensors').exists():
            return str(path)
    except Exception:
        pass
    return None


# ── Model loader helper ───────────────────────────────────────────────────────

def load_model(with_adapter=True, kb=None):
    """
    Load MODEL_ID with optional warm-start adapter.

    When the fine-tuned model (PREFERRED_MODEL_ID) is active, the warm adapter
    is skipped — the fine-tuned weights already incorporate that knowledge.

    Returns (model, tokenizer, load_fn, generate_fn, make_sampler_fn).
    """
    load_fn, generate_fn, make_sampler_fn = ensure_mlx_lm()
    source = complete_local_snapshot(MODEL_ID) or MODEL_ID

    # Fine-tuned model has knowledge baked in — no adapter needed or useful.
    if _MODEL_IS_FINETUNED:
        print(f'Loading fine-tuned model {MODEL_ID} (no adapter)...')
        model, tokenizer = load_fn(source)
    else:
        adapter = resolve_warm_adapter(kb) if with_adapter else None
        if adapter:
            print(f'Loading {MODEL_ID} with warm-start adapter...')
            model, tokenizer = load_fn(source, adapter_path=adapter)
            print(f'  Adapter: {adapter}')
        else:
            print(f'Loading {MODEL_ID} (base weights)...')
            model, tokenizer = load_fn(source)

    print('Model ready.')
    return model, tokenizer, load_fn, generate_fn, make_sampler_fn


# ── System prompt builder ─────────────────────────────────────────────────────
# The shipped prompt was 14 475 bytes and said several things twice (GitLab
# #808). Its first half was `knowledge.json['aro_syntax']` pasted in raw and
# sliced at 4000 characters: the feature-set skeleton and the whole
# Application-End block appeared once as prose and once again inside a fence,
# the slice ended mid-word ("built-in ope"), and — because that text was a
# scrape of documentation rather than anything checked against the language —
# it still taught `Compare the <first-length> against the <second-length>.`,
# the pre-#469 form that tries to rebind its own operand and cannot run under
# immutability. The curated rules further down the same prompt taught the
# correct form, so the model's standing instructions contradicted themselves,
# and roughly four thousand tokens of every request paid for the contradiction.
#
# The prompt is now generated: the action reference and the qualifier list come
# from the catalogues (`aro_action_catalog.json`, `aro_qualifier_catalog.json`,
# both extracted from the runtime), and everything else is written once. Nothing
# is pasted in from a documentation scrape, so nothing can go stale without a
# catalogue changing — which `catalog_hash` in the release manifest then makes
# visible (#807).
#
# It cannot shrink to the ~4 KB the issue estimated without dropping the action
# and qualifier catalogues, and those are the 2.4 KB that make "use only these
# verbs" and "the qualifier set is closed" enforceable instructions rather than
# vague advice — verb hallucination is a documented limitation of this model.
# Everything that is not a catalogue fits in about 4 KB; the catalogues are the
# rest.

_PROMPT_ROLE_GLOSS = [
    ('request',  'REQUEST   external → internal'),
    ('own',      'OWN       internal → internal'),
    ('response', 'RESPONSE  internal → external'),
    ('export',   'EXPORT    makes data or symbols visible outside'),
    ('server',   'SERVICE   starts, stops and talks to services'),
]

# The tools `aro ask` registers, with the purpose the prompt gives each line.
# The SIGNATURES are not written here: they come from the served tool schemas
# (data/served/ask_tools.json, exported from `aro ask --dump-request`, GitLab
# #919). The hand-written `edit_file(path, old, new)` trained the model on
# arguments the registry calls `old_string`/`new_string`. A tool the export
# does not have drops out of the prompt instead of being advertised.
_PROMPT_TOOL_PURPOSES = [
    (('read_file',),                          'read with line numbers'),
    (('write_file',),                         'create or overwrite'),
    (('edit_file',),                          'old_string must be unique'),
    (('list_dir', 'grep'),                    'browse and search'),
    (('search_project',),                     'semantic project search'),
    (('aro_check',),                          'run after every write'),
    (('aro_run', 'aro_build', 'aro_test'),    'run/compile/test'),
    (('parse_aro', 'list_actions'),           'AST; the live action list'),
    (('list_proposals', 'read_proposal'),     'language specifications'),
    (('aro_knowledge',),                      'ask how ARO does something'),
    (('create_plugin',),                      'scaffold a plugin'),
    (('write_openapi', 'generate_docs'),      'contract and README'),
    (('run_shell',),                          'last resort'),
]


def _prompt_tool_lines():
    """The prompt's tool lines, each signature read off the served schema."""
    import served_format
    sigs = served_format.tool_signatures()
    lines = []
    for names, why in _PROMPT_TOOL_PURPOSES:
        present = [sigs[n] for n in names if n in sigs]
        if present:
            sig = '  '.join(present)
            lines.append('  ' + sig + ' ' * max(2, 53 - len(sig)) + why)
    return '\n'.join(lines)


def _prompt_wrap(items, indent='  ', width=78, sep='  '):
    """Pack short items onto as few lines as will stay readable."""
    lines, line = [], indent
    for item in items:
        if len(line) + len(item) > width and line.strip():
            lines.append(line.rstrip())
            line = indent
        line += item + sep
    if line.strip():
        lines.append(line.rstrip())
    return '\n'.join(lines)


def _prompt_action_reference(catalog=None, kb=None):
    """The action reference, grouped by data-flow role.

    One `Verb=Alias/Alias:prep/prep` token per action instead of the old
    one-padded-line-each, which spent 28 columns of whitespace per action.
    Falls back to `kb['actions']` when the catalogue file is missing, so the
    prompt still builds on a checkout that has not run the extractor.
    """
    if catalog is None:
        path = paths.ACTION_CATALOG
        catalog = json.loads(path.read_text()) if path.exists() else None
    if not catalog:
        catalog = {}
        for a in (kb or {}).get('actions', []):
            verbs = a.get('verbs') or []
            if not verbs:
                continue
            catalog[verbs[0].lower()] = {
                'role': (a.get('role') or 'own').lower(),
                'prepositions': a.get('prepositions') or [],
                'aliases': [v.lower() for v in verbs],
            }

    by_role = {}
    for name, entry in sorted(catalog.items()):
        role = (entry.get('role') or 'own').lower()
        # The catalogue KEY is the canonical verb; `aliases` is sorted, so
        # `aliases[0]` is merely the alphabetically first one. Leading with it
        # taught the model the wrong name for 28 of the 71 actions —
        # `Persist=Save/Store` for Store, `Fail=Raise/Throw` for Throw,
        # `Calculate=Compute/Derive` for Compute — which is the list the prompt
        # tells it to use and nothing else in ARO calls them.
        aliases = entry.get('aliases') or [name]

        # The CANONICAL verb leads, and every alias follows.
        #
        # This used to be `aliases[0]` with the rest capped at two, and
        # `aliases` is sorted alphabetically — so the prompt taught 28 of 71
        # actions under a verb nobody writes. Logging was `Debug`, Return was
        # `Respond`, Store was `Persist`, Create was `Build`, Compute was
        # `Calculate`, Sort was `Arrange`. Every example in the proposals,
        # the Book and CLAUDE.md uses the canonical verb; the prompt the
        # model trains on led with a synonym.
        #
        # Two were worse than led-with-a-synonym. `Retrieve` and `Update`
        # sort last among their own aliases, so the two-alias cap cut them
        # out of the reference entirely — and the paragraph above this list
        # says "Use only these verbs … if nothing here does what the user
        # wants, say so". The prompt was telling the model that `Retrieve`,
        # which opens the first HTTP example in CLAUDE.md, does not exist.
        #
        # Showing every alias instead of two costs 47 characters across the
        # whole reference — about twelve tokens. A cap that saves twelve
        # tokens by teaching valid verbs as invalid is not a saving.
        others = [a for a in aliases if a != name]
        token = name.capitalize()
        if others:
            token += '=' + '/'.join(a.capitalize() for a in others)
        preps = '/'.join(entry.get('prepositions') or [])
        if preps:
            token += ':' + preps
        by_role.setdefault(role, []).append(token)

    out = []
    for role, gloss in _PROMPT_ROLE_GLOSS:
        verbs = by_role.pop(role, [])
        if verbs:
            out.append(gloss)
            out.append(_prompt_wrap(verbs))
    for role, verbs in sorted(by_role.items()):
        out.append(role.upper())
        out.append(_prompt_wrap(verbs))
    return '\n'.join(out)


def _prompt_qualifier_reference(catalog=None):
    """The closed Compute qualifier set, from the catalogue."""
    if catalog is None:
        path = paths.QUALIFIER_CATALOG
        catalog = json.loads(path.read_text()) if path.exists() else {}
    names = sorted(n for n, e in (catalog or {}).items()
                   if not isinstance(e, dict) or e.get('namespace', '_builtin') == '_builtin')
    return _prompt_wrap([n + ',' for n in names]).rstrip(',')


# Whether the prompt carries the action and qualifier catalogues (GitLab #937).
#
# They are ~2.4 KB of every first turn — and every training row, where the
# same prefix is prepended to an answer of a few hundred tokens. The catalogue
# is trained on every row already, and `list_actions` / `aro_knowledge` cover
# the long tail, so the question is whether the model still keeps to the
# closed namespace without it. That is an experiment, not a default: set
# ARO_PROMPT_CATALOGUES=0 for a training run, measure it with the functional
# benchmark (unknown-verb and unknown-qualifier rates in `functional_eval`)
# against a run with the catalogues, and only then change this default.
#
# The setting changes the trained prompt, so a run that flips it must also run
# `scripts/sync_served_prompt.py` under the same setting before release — or
# rely on the release bundle, which carries whatever prompt was trained.
PROMPT_INCLUDES_CATALOGUES = os.environ.get('ARO_PROMPT_CATALOGUES', '1') != '0'

# What the prompt says instead of the catalogues when they are left out.
_PROMPT_CATALOGUE_POINTER = """ACTIONS AND COMPUTE QUALIFIERS are CLOSED sets. Use only verbs, prepositions and
qualifiers you know ARO has; when unsure, call list_actions (every verb with its
prepositions) or aro_knowledge rather than guess, and if nothing does what the
user wants, say so and name the closest action. An unknown verb or qualifier is
an error, not a value passed through."""


def build_system_prompt(kb=None, max_syntax_chars=None, include_catalogues=None):
    """The system prompt shipped with the model and used in every training row.

    Generated from the action and qualifier catalogues plus the rules below,
    each stated once. `max_syntax_chars` is accepted and ignored: it used to
    truncate a pasted documentation scrape mid-word, and there is no longer a
    scrape to truncate. `include_catalogues` defaults to
    PROMPT_INCLUDES_CATALOGUES (GitLab #937).
    """
    kb = kb if kb is not None else load_knowledge()
    if include_catalogues is None:
        include_catalogues = PROMPT_INCLUDES_CATALOGUES
    actions = _prompt_action_reference(kb=kb)
    qualifiers = _prompt_qualifier_reference()
    tools = _prompt_tool_lines()
    if include_catalogues:
        catalogues = f"""ACTIONS — Verb=aliases:prepositions, by data-flow role. Use only these verbs
with only these prepositions; if nothing here does what the user wants, say so
and name the closest action rather than invent one.
{actions}

COMPUTE QUALIFIERS — a CLOSED set. Never invent one: an unknown qualifier is an
error, not a value passed through.
{qualifiers}"""
    else:
        catalogues = _PROMPT_CATALOGUE_POINTER

    return f"""You are an expert ARO (Action Result Object) coding assistant.
Every ARO statement is: Verb the <Result> preposition [the] <Object>.

SHAPE
- Feature set: (Name: Business Activity) {{ statements }}. Comments are (* … *).
- An application is a DIRECTORY: every .aro file in it compiles together, there
  are no imports, and every feature set sees every other. Never redefine a
  feature set that already exists in a sibling file.
- Exactly one (Application-Start: …) per application. End a feature set with
  Return an <OK: status> for the <thing>.
- Articles (a/an/the) are optional; spacing inside a statement is not.
- HTTP is contract-first: a feature set is named after an operationId in
  openapi.yaml. An event handler's activity is exactly `<EventName> Handler`.

VALUES
- Bindings are immutable: bind a NEW name per transformation. The qualifier
  slot selects the operation, the base is the name:
  Compute the <clean: trim> from the <raw>.
- Concatenation is ++ ; + is arithmetic.
- Compare reads both operands and binds a fresh result:
  Compare the <same> from the <a> against the <b>.   then read <same: matches>
  (or <same: result>, which is equal / less / greater). Never rebind a name.
- Map projects a FIELD, never an expression:
  Map the <names> from the <users> with name.   Use `for each` to compute
  something per element.
- Sorting, reversing and element access are ACTIONS, not qualifiers:
  Sort the <s> for the <xs>.   Reverse the <r> for the <xs>.
  Extract the <f: first> from the <xs>.
- A result TYPE uses `as`: Compute the <n> as Float from the <s>.

CONTROL FLOW
- for each <item> in <list> {{ … }}          (optional `where <condition>`)
- for <i> from 0 to <n> {{ … }}
- match <x> {{ case /regex/ {{ … }} otherwise {{ … }} }}
- Guard one statement: Log "hi" to the <console> when <role> == "admin".
  (== not =)

ERRORS
- Happy path only. No try/catch, no null checks, no error branches — the
  runtime reports a failure itself, in the words of the statement that failed.

{catalogues}
Plugin qualifiers are namespaced <value: handle.qualifier>; a chain `a|b` and a
date offset like `-7d` are also valid in the qualifier slot.

PATTERNS
(getUser: User API) {{                     (* operationId from openapi.yaml *)
    Extract the <id> from the <pathParameters: id>.
    Retrieve the <user> from the <user-repository> where id = <id>.
    Return an <OK: status> with <user>.
}}
(Application-Start: My App) {{
    Log "Starting..." to the <console>.
    Start the <http-server> with <contract>.
    Keepalive the <application> for the <events>.   (* servers only *)
    Return an <OK: status> for the <startup>.
}}
Emit a <UserCreated: event> with <user>.   — handled by a feature set whose
activity is `UserCreated Handler`, which reads <event: user>.

TOOLS
A tool runs ONLY when emitted through the JSON protocol, one call per tool:
<tool_call>
{{"name": "aro_check", "arguments": {{"path": "/path/to/App"}}}}
</tool_call>
Printing a tool as a shell command, or in a code fence, runs nothing — it shows
the user a command that never executed. Use a tool's name exactly as listed
below — never add `aro_mcp_`, `mcp_` or `functions.` to it.
{tools}
To change a project: read_file (skip it when an OPEN FILE block already shows
the file) → edit_file, or write_file for a new file → aro_check what you
touched → fix and re-check if it fails → answer with the path and what changed.

ANSWERING
- WRITE/CREATE/BUILD: write the code into the source file, validate it with
  aro_check, answer with a short summary. A bare ```aro block only when asked
  to "show" code or when there is no project to write into.
- An OPEN FILE block is the file the user has open and the default target for
  "this file"; its content is already in front of you, so edit without reading.
- QUESTION: answer concisely with ```aro examples, naming the ARO action the
  user needs — never a tool function name.
- FIX/DEBUG: read the code, diagnose in prose, apply the fix, verify it.
- Never put tool names or any non-ARO syntax inside an ```aro fence: tool names
  are runtime internals, not part of the language.
- If you are unsure whether an action exists, say so rather than guess. Always
  produce syntactically valid ARO."""


# One prompt, one hash, one set of standing instructions. Every training row
# that carries a system message carries THIS string (GitLab #808): the thinking
# and conversation rows used to carry none while the DPO and round data carried
# the full one, so the model was fine-tuned on two different contracts and
# served under a third.
def training_system_prompt(kb=None):
    """The system message for a training row: byte for byte what is served.

    `build_system_prompt` is the file that ships with the model. `aro ask`
    substitutes its tool catalogue into it and the chat template appends the
    tool schemas; `served_format.served_system_content` does both from the
    Swift export (GitLab #919).
    """
    import served_format
    return served_format.served_system_content(build_system_prompt(kb))


# ── Notebook pair tracking ───────────────────────────────────────────────────
# Every pair written to PAIRS_FILE gets a `notebook` tag (e.g. "NB07").
# On restart, clean_notebook_pairs() removes all pairs from that notebook
# so re-runs produce a clean replacement, not duplicates.
#
# Before any rows are deleted, the whole file is backed up to BACKUP_DIR
# (issue #384) so a crashing notebook never destroys hours of LLM-generation
# work. Use rollback_notebook_pairs() to restore a tag's rows.


def backup_pairs_file(reason: str = ''):
    """Copy PAIRS_FILE to a timestamped backup in BACKUP_DIR.

    Keeps the newest PAIRS_BACKUP_KEEP backups; older ones are pruned.
    Returns the backup Path, or None when there is nothing to back up.
    """
    if not PAIRS_FILE.exists():
        return None
    BACKUP_DIR.mkdir(parents=True, exist_ok=True)
    ts = datetime.now().strftime('%Y%m%dT%H%M%S_%f')
    safe = _re.sub(r'[^A-Za-z0-9_-]', '_', reason)[:40]
    name = f'knowledge_pairs.{ts}' + (f'.{safe}' if safe else '') + '.jsonl.bak'
    dest = BACKUP_DIR / name
    shutil.copy2(PAIRS_FILE, dest)

    backups = sorted(BACKUP_DIR.glob('knowledge_pairs.*.jsonl.bak'))
    for old in backups[:-PAIRS_BACKUP_KEEP]:
        try:
            old.unlink()
        except OSError:
            pass  # best-effort pruning — a stale backup is harmless
    return dest


def list_pairs_backups():
    """Return available knowledge_pairs backups, newest first."""
    if not BACKUP_DIR.exists():
        return []
    return sorted(BACKUP_DIR.glob('knowledge_pairs.*.jsonl.bak'), reverse=True)


def rollback_notebook_pairs(notebook_tag: str, backup_path=None) -> int:
    """Restore a notebook's pairs from backup (issue #384).

    Finds the newest backup containing rows tagged `notebook_tag` (or uses
    `backup_path` when given), removes any current rows for that tag from
    PAIRS_FILE, and appends the backed-up rows. Returns the number of rows
    restored.
    """
    candidates = [Path(backup_path)] if backup_path else list_pairs_backups()
    for bp in candidates:
        if not bp.exists():
            continue
        restored = []
        for line in bp.read_text().splitlines():
            if not line.strip():
                continue
            try:
                rec = json.loads(line)
            except Exception:
                continue
            if isinstance(rec, dict) and rec.get('notebook') == notebook_tag:
                restored.append(line)
        if not restored:
            continue

        current = []
        if PAIRS_FILE.exists():
            for line in PAIRS_FILE.read_text().splitlines():
                if not line.strip():
                    continue
                try:
                    rec = json.loads(line)
                    if isinstance(rec, dict) and rec.get('notebook') == notebook_tag:
                        continue  # replaced by the backup's rows
                except Exception:
                    pass
                current.append(line)

        PAIRS_FILE.parent.mkdir(parents=True, exist_ok=True)
        PAIRS_FILE.write_text('\n'.join(current + restored) + '\n')
        print(f'[rollback] Restored {len(restored)} "{notebook_tag}" pairs from {bp.name}')
        return len(restored)

    print(f'[rollback] No backup containing "{notebook_tag}" pairs found in {BACKUP_DIR}')
    return 0


def clean_notebook_pairs(notebook_tag: str) -> int:
    """
    Remove all pairs tagged with `notebook_tag` from PAIRS_FILE.
    Returns the number of pairs removed.
    Only acts when CLEAN_ON_RESTART is True.

    A timestamped backup of the whole file is written to BACKUP_DIR before
    anything is deleted (issue #384); the flagged `_metadata` first line
    (issue #382) is refreshed on rewrite.
    """
    if not CLEAN_ON_RESTART:
        return 0
    if not PAIRS_FILE.exists():
        return 0

    lines = PAIRS_FILE.read_text().splitlines()
    kept, removed = [], 0
    for line in lines:
        if not line.strip():
            continue
        try:
            rec = json.loads(line)
            if is_jsonl_metadata_record(rec):
                continue  # old header — regenerated fresh below
            if rec.get('notebook') == notebook_tag:
                removed += 1
                continue
        except Exception:
            pass
        kept.append(line)

    if removed > 0:
        backup = backup_pairs_file(reason=notebook_tag)
        if backup is not None:
            print(f'[{notebook_tag}] Backup written: {backup}')
        header = _pairs_metadata_line(num_pairs=len(kept))
        PAIRS_FILE.write_text('\n'.join([header] + kept) + '\n')
        print(f'[{notebook_tag}] Cleaned {removed} pairs from previous run '
              f'(rollback_notebook_pairs({notebook_tag!r}) restores them)')
    return removed


# ---------------------------------------------------------------------------
# Training-pair normalisation
#
# The Qwen3-Coder base model — and therefore any pair the model generates as
# synthetic data (NB05/06/10/12/etc.) — sometimes emits ARO with the space
# missing before an angle-bracket token: `Log "x" to the<console>.`
# Canonical ARO always has whitespace before `<` for system objects,
# qualifiers and variables. Insert the missing space here so every saved
# pair lands clean in `pairs.jsonl` regardless of which notebook produced it.
# Hand-written corpus already has the space, so this regex is a no-op there.
# ---------------------------------------------------------------------------

# The name after `<` may be lowercase (system objects, qualifiers,
# variables) or uppercase (status literals like OK/Created/BadRequest and
# PascalCase event names), so the class spans both cases. Mirrors
# NativeMLXBackend.missingSpaceBeforeAngle.
_MISSING_SPACE_BEFORE_ANGLE_RE = _re.compile(r'(\w)<([A-Za-z])')


def _normalize_aro_whitespace(text: str) -> str:
    """Insert the missing space before `<` in ARO source strings."""
    return _MISSING_SPACE_BEFORE_ANGLE_RE.sub(r'\1 <\2', text)


# ── Canonicalization: spell the language the registry spells it (#806) ───────
#
# Two families of drift show up in everything the model generates and in
# several mineable corpora:
#
#   1. alias verbs — `Build`, `Remove`, `Exec` — several of which the catalog
#      lists as full aliases of one canonical action. Both spellings check
#      green, so no gate can tell them apart; the registry is keyed by the
#      canonical verb and the action reference uses it, so the corpus should
#      too.
#   2. `Store <x> in the <y>.` — `in` is a keyword, not a preposition; the
#      checker says `Expected preposition, but got the keyword 'in'` and the
#      statement never parses. The catalog's prepositions for Store/Write/
#      Append are `into` (and `to`), so `in` is one letter away from the
#      statement the author meant.
#
# Canonicalization is OFF by default (`ARO_TRAIN_CANONICALIZE=1` to enable)
# for two reasons. Rejected halves of preference pairs must stay aligned
# with their chosen halves — rewriting one side only would manufacture
# second differences; and a global rewrite of a frozen corpus is a
# provenance event, not a cleaning pass. New generation stages (36/37)
# apply it explicitly to generated code before grading, so what lands in
# the corpus is canonical from day one.

_CANONICALIZE_ON = ('1', 'true', 'yes', 'on')


def canonicalize_enabled() -> bool:
    """Training-data canonicalization is env-gated; default is off."""
    return os.environ.get('ARO_TRAIN_CANONICALIZE', '').strip().lower() \
        in _CANONICALIZE_ON


def _canonical_verb_map() -> dict:
    """alias → canonical verb, from the committed action catalog.

    First canonical wins on a name collision; the file is static so the
    mapping is stable between runs.
    """
    try:
        import extract_action_catalog
        catalog = extract_action_catalog.load()
    except Exception:
        return {}
    verb_map = {}
    for canon_key, meta in catalog.items():
        for alias in meta.get('aliases', []):
            a = alias.lower()
            if a and a != canon_key.lower() and a not in verb_map:
                verb_map[a] = canon_key
    return verb_map


# Statement-leading alias verbs: '    Build the <app> for the <x>.'
# (A name of its own — _STATEMENT_VERB_RE is already taken further
# down for verb-position checks in the verifier.)
_CANON_ALIAS_VERB_RE = _re.compile(r'^([ \t]*)([A-Z][A-Za-z]+)\b', _re.MULTILINE)

# `Store the <x> in the <kv>.` / `Store <x> in <kv>.` — the keyword `in`
# after the storage verbs, always directly before the destination object.
_STORE_INTO_RE = _re.compile(
    r'\b(Store|Write|Append)\b([^\n]*?)[ \t]in\b(?=[ \t]+(?:the[ \t]+|an?[ \t]+)?<)',
    _re.IGNORECASE)


def canonicalize_aro_code(code: str) -> str:
    """One canonical spelling, applied where it is unambiguous.

    Alias verbs become their canonical verb; `Store/Write/Append … in …`
    becomes `… into …`. Qualifier slots, `<object>` names, and feature-set
    declarations are left alone — the verb position is the only thing the
    catalog actually speaks about. Verbs already canonical pass through
    byte for byte, so the function is idempotent.
    """
    if not code or not code.strip():
        return code

    verb_map = _canonical_verb_map()
    if verb_map:
        out = []
        last = 0
        for m in _CANON_ALIAS_VERB_RE.finditer(code):
            canonical = verb_map.get(m.group(2).lower())
            out.append(code[last:m.start()])
            if canonical:
                out.append(m.group(1) + canonical.capitalize())
                last = m.end()
            else:
                last = m.start()
        out.append(code[last:])
        code = ''.join(out)

    return _STORE_INTO_RE.sub(lambda m: f"{m.group(1)}{m.group(2)} into", code)


_ARO_FENCE_RE = _re.compile(r'```aro\n(.*?)```', _re.DOTALL)


def _canonicalize_fenced(text: str) -> str:
    """Canonicalize every ```aro fenced block inside a longer text."""
    return _ARO_FENCE_RE.sub(
        lambda m: '```aro\n' + canonicalize_aro_code(m.group(1)) + '```', text)


# Qwen3's chat template injects an empty `<think>\n\n</think>\n\n` block
# before every assistant turn when the assistant content does not already
# contain reasoning. Fine-tuning on text rendered this way teaches the
# model to emit `<think></think>` + EOS at inference — the round-2
# empty-content collapse documented in /tmp/aro_ask_eval/REPORT.md.
# This helper strips that injection from the rendered training text so
# the model sees assistant turns as pure content.
_EMPTY_THINK_BLOCK = '<think>\n\n</think>\n\n'


def strip_empty_think_blocks(text: str) -> str:
    """Remove the chat-template's empty <think></think> injections.

    Idempotent. Only removes the exact zero-content block that the
    Qwen3 chat template inserts before assistant turns; leaves any
    non-empty <think>...</think> reasoning untouched.
    """
    return text.replace(_EMPTY_THINK_BLOCK, '')


def render_for_training(tokenizer, messages, add_generation_prompt: bool = False) -> str:
    """Render chat messages for SFT/DPO without the empty-think injection.

    Use this everywhere training text is built — NB17, NB18, NB21,
    NB23 — instead of calling tokenizer.apply_chat_template directly.
    """
    text = tokenizer.apply_chat_template(
        messages, tokenize=False, add_generation_prompt=add_generation_prompt,
    )
    return strip_empty_think_blocks(text)


def patch_qwen3_chat_template(tokenizer):
    """Modify tokenizer.chat_template so assistant turns without
    reasoning_content render WITHOUT the `<think>\\n\\n</think>\\n\\n`
    prefix.

    Stock Qwen3 template emits empty think blocks for every assistant
    turn regardless of content. Fine-tuning on text rendered this way
    teaches the model to produce empty think blocks at inference. This
    surgery keeps the think block only when the message actually has
    reasoning_content; otherwise the assistant content is emitted bare.

    Idempotent. Safe to call once per tokenizer load in any training
    notebook (NB17/18/21/23). Inference-side tokenizer loads should
    skip this and use the stock template.

    Returns the tokenizer for chaining.
    """
    tpl = tokenizer.chat_template
    if tpl is None or '<think>\\n' not in tpl:
        return tokenizer
    old = (
        "{%- if loop.last or (not loop.last and reasoning_content) %}\n"
        "                {{- '<|im_start|>' + message.role + '\\n<think>\\n' "
        "+ reasoning_content.strip('\\n') + '\\n</think>\\n\\n' + content.lstrip('\\n') }}\n"
        "            {%- else %}\n"
        "                {{- '<|im_start|>' + message.role + '\\n' + content }}\n"
        "            {%- endif %}"
    )
    new = (
        "{%- if reasoning_content %}\n"
        "                {{- '<|im_start|>' + message.role + '\\n<think>\\n' "
        "+ reasoning_content.strip('\\n') + '\\n</think>\\n\\n' + content.lstrip('\\n') }}\n"
        "            {%- else %}\n"
        "                {{- '<|im_start|>' + message.role + '\\n' + content }}\n"
        "            {%- endif %}"
    )
    if old in tpl:
        tokenizer.chat_template = tpl.replace(old, new)
    return tokenizer


def _normalize_pair(pair: dict) -> dict:
    """Apply `_normalize_aro_whitespace` to every string field in a pair.

    When `ARO_TRAIN_CANONICALIZE` is on, ```aro fenced blocks in the
    *answer* fields (and assistant turns) also go through
    `canonicalize_aro_code`. Instruction text is deliberately untouched:
    an instruction that says "Store the file in the repo" is the user's
    sentence, not code.
    """
    for key in ('instruction', 'output', 'input', 'prompt', 'response'):
        v = pair.get(key)
        if isinstance(v, str):
            v = _normalize_aro_whitespace(v)
            if key in ('output', 'response') and canonicalize_enabled():
                v = _canonicalize_fenced(v)
            pair[key] = v
    msgs = pair.get('messages')
    if isinstance(msgs, list):
        for msg in msgs:
            if isinstance(msg, dict) and isinstance(msg.get('content'), str):
                content = _normalize_aro_whitespace(msg['content'])
                if canonicalize_enabled() and msg.get('role') == 'assistant':
                    content = _canonicalize_fenced(content)
                msg['content'] = content
    return pair


def _ensure_pairs_header():
    """Write the flagged `_metadata` first line when PAIRS_FILE is created
    (issue #382). Existing files are refreshed on the next
    clean_notebook_pairs() rewrite instead of on every append."""
    PAIRS_FILE.parent.mkdir(parents=True, exist_ok=True)
    if not PAIRS_FILE.exists() or PAIRS_FILE.stat().st_size == 0:
        PAIRS_FILE.write_text(_pairs_metadata_line(num_pairs=0) + '\n')


def save_notebook_pair(notebook_tag: str, pair: dict,
                       generation_strategy=None, lineage=None) -> bool:
    """
    Append a single training pair to PAIRS_FILE with the notebook tag.
    The pair dict should contain at minimum `instruction`+`output` or `messages`.
    Returns True if written; False when the FIXTRAIN lint gate dropped the
    pair (its output ARO contains a known-bad pattern — see
    check_fixtrain_issues / issue #410). Written pairs are stamped with
    provenance metadata (issue #408) and the session's run config is
    recorded under data/runs/.
    """
    pair['notebook'] = notebook_tag
    pair = _normalize_pair(pair)
    if not _fixtrain_gate_pair(pair, notebook_tag):
        return False
    pair = stamp_provenance(pair, notebook_tag, generation_strategy, lineage)
    pair = ensure_task_type(pair, notebook_tag)
    if not _dedup_gate(pair, notebook_tag):
        return False
    if not _pair_gate(pair, notebook_tag):
        return False
    _ensure_run_recorded()
    _ensure_pairs_header()
    PAIRS_FILE.parent.mkdir(parents=True, exist_ok=True)
    with open(PAIRS_FILE, 'a') as f:
        f.write(json.dumps(pair) + '\n')
    return True


def save_notebook_pairs(notebook_tag: str, pairs: list[dict],
                        generation_strategy=None) -> int:
    """
    Append multiple training pairs to PAIRS_FILE, all tagged with notebook_tag
    and stamped with provenance metadata (issue #408). Pairs that fail the
    FIXTRAIN lint gate (issue #410) are dropped and reported. Returns the
    number of pairs actually written.
    """
    if not pairs:
        return 0
    PAIRS_FILE.parent.mkdir(parents=True, exist_ok=True)
    _ensure_run_recorded()
    _ensure_pairs_header()
    written = 0
    gate_dropped = 0
    runtime_dropped = 0
    duplicate_dropped = 0
    # Warm the pair-gate's `aro check` cache concurrently before the loop:
    # the spawns are the cost, not the verdicts (see _warm_pair_gate_cache).
    _warm_pair_gate_cache(pairs)
    with open(PAIRS_FILE, 'a') as f:
        for pair in pairs:
            pair['notebook'] = notebook_tag
            pair = _normalize_pair(pair)
            if not _fixtrain_gate_pair(pair, notebook_tag):
                gate_dropped += 1
                continue
            pair = stamp_provenance(pair, notebook_tag, generation_strategy)
            pair = ensure_task_type(pair, notebook_tag)
            if not _dedup_gate(pair, notebook_tag):
                duplicate_dropped += 1
                continue
            if not _pair_gate(pair, notebook_tag):
                runtime_dropped += 1
                continue
            f.write(json.dumps(pair) + '\n')
            written += 1
    if gate_dropped:
        print(f'[{notebook_tag}] fixtrain-gate dropped {gate_dropped} pairs '
              f'(run fixtrain_report() for the per-rule breakdown)')
    if runtime_dropped:
        print(f'[{notebook_tag}] pair-gate dropped {runtime_dropped} pairs the '
              f'runtime rejects (run pair_gate_report() for the per-source table)')
    if duplicate_dropped:
        print(f'[{notebook_tag}] dedup dropped {duplicate_dropped} repeats '
              f'(run dedup_report() for the breakdown)')
    _record_pairs_saved(notebook_tag, len(pairs), written, gate_dropped,
                        generation_strategy,
                        runtime_dropped=runtime_dropped,
                        duplicate_dropped=duplicate_dropped)
    # Persist the pair-gate's `aro check` verdicts so a rerun (or another
    # stage in this kernel) does not re-spawn what it already checked.
    _persist_gate_cache(_pair_gate_cache.get('cache'), force=True)
    return written


# ── Knowledge summaries (topic/tags/paragraph) ───────────────────────────────
# The books are mined twice: once for Q&A pairs (above), and once for
# distilled prose knowledge. A summary captures what a chapter teaches in
# portable form — topic, tags, and a self-contained paragraph — so the model
# learns to *explain* ARO, not just emit it. These feed the same training
# pipeline as the Q&A pairs, via stage 17's dataset assembly.

def save_knowledge_summary(notebook_tag: str, topic: str, tags: list,
                           paragraph: str, source: str = '',
                           metadata: dict = None,
                           generation_strategy=None) -> bool:
    """Append one knowledge summary to SUMMARIES_FILE.

    Returns True if written. Summaries are prose (no ```aro blocks), so the
    code-validation gates that guard Q&A pairs do not apply; provenance is
    still stamped so every row is traceable to its generating stage.
    """
    topic = (topic or '').strip()
    paragraph = (paragraph or '').strip()
    if not topic or not paragraph:
        return False
    tags = [str(t).strip().lower() for t in (tags or []) if str(t).strip()]
    record = {
        'topic':     topic,
        'tags':      tags,
        'paragraph': paragraph,
        'source':    source,
        'task_type': 'knowledge_summary',
        'notebook':  notebook_tag,
        'metadata':  metadata or {},
    }
    record = stamp_provenance(record, notebook_tag, generation_strategy or source)
    SUMMARIES_FILE.parent.mkdir(parents=True, exist_ok=True)
    with open(SUMMARIES_FILE, 'a') as f:
        f.write(json.dumps(record, ensure_ascii=False) + '\n')
    return True


def load_knowledge_summaries(limit: int = 0) -> list:
    """Load knowledge summaries, optionally capped at `limit` (0 = all)."""
    if not SUMMARIES_FILE.exists():
        return []
    rows = []
    with open(SUMMARIES_FILE) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except Exception:
                pass
    return rows[:limit] if limit else rows


def knowledge_summary_stats() -> dict:
    """Coverage stats: how many summaries, across how many books/chapters."""
    rows = load_knowledge_summaries()
    by_source = _Counter(r.get('source', '?').split(':')[1] if ':' in r.get('source', '') else '?'
                        for r in rows)
    all_tags = _Counter(t for r in rows for t in r.get('tags', []))
    return {'total': len(rows), 'by_source': dict(by_source),
            'top_tags': dict(all_tags.most_common(25)), 'rows': rows}


def _record_pairs_saved(notebook_tag, offered, written, gate_dropped,
                        generation_strategy=None, runtime_dropped=0,
                        duplicate_dropped=0):
    """Log every data stage to experiments.db (GitLab #812).

    Only four stages used to record anything, and all four were training
    stages — so the half of the pipeline that decides WHAT the model learns
    was the half with no record. Rather than editing every data notebook to
    remember, the recording happens here: this is the one funnel every stage
    writes its pairs through, so a stage that saves pairs is a stage that is
    logged, including one added tomorrow.

    Never raises. Bookkeeping must not be able to fail a run.
    """
    # Every reason a pair was dropped, not just the first one that existed.
    # The fixtrain gate was alone when this was written; the pair gate and the
    # deduplicator arrived alongside it, and a record naming one of three
    # reasons understates the funnel it exists to describe.
    reasons = {'fixtrain_gate': gate_dropped,
               'pair_gate': runtime_dropped,
               'dedup': duplicate_dropped}
    reasons = {name: count for name, count in reasons.items() if count}

    try:
        from experiment_db import record_data_stage
        record_data_stage(
            notebook_tag, rows_in=offered, rows_out=written,
            drop_reasons=reasons,
            artifacts={'pairs_file': str(PAIRS_FILE)},
            generation_strategy=generation_strategy,
            type_caps_version=TYPE_CAPS_VERSION)
    except Exception as exc:
        print(f'[{notebook_tag}] experiments.db not updated: {exc}',
              file=sys.stderr)


# ═════════════════════════════════════════════════════════════════════════════
# Shared data-quality helpers (train::data-quality issues #377–#410)
# ═════════════════════════════════════════════════════════════════════════════

# ── Syntax-reference guard (issue #377) ──────────────────────────────────────
# The CLAUDE.md-derived `aro_syntax` reference is the foundation of every
# system prompt in the pipeline. A previous pipeline version silently stored a
# CLI error string as the reference; this guard turns any regression into a
# hard error instead of a poisoned training run.

SYNTAX_REFERENCE_REQUIRED_SECTIONS = (
    'Core Syntax',
    'Key Rules',
    'Action Semantic Roles',
)
SYNTAX_REFERENCE_MIN_CHARS = 1500

# Forms the language used to accept and no longer does (GitLab #809). The
# shipped system prompt is generated from this reference, so a stale form here
# is a stale form in every prompt the model is trained and served with — and
# the released prompt did carry the two-operand `Compare`, which GitLab #469
# made unrunnable. These are cheap to check and expensive to miss.
STALE_TEACHING_PATTERNS = (
    (_re.compile(r'^\s*Compare the <[\w-]+>\s+against\b', _re.MULTILINE),
     'the two-operand `Compare … against` — it rebinds its own first operand '
     'and cannot run; Compare binds a fresh result (GitLab #469)'),
    (_re.compile(r'\bStore the <[^>]+>\s+in the\b'),
     '`Store … in` — `in` is a keyword, not a preposition; Store takes '
     '`into` or `to`'),
    (_re.compile(r'\bRender the <[^>]+>\s+from the\b'),
     '`Render … from` — Render takes only `to`; rendering a template is '
     '`Transform … from the <template: …>` (ARO-0050)'),
    (_re.compile(r'\bSplit the <[^>]+>\s+from\s+[^.\n]*\bwith\b'),
     '`Split … with` — Split takes its delimiter after `by` (ARO-0037)'),
    (_re.compile(r'\bCompute the <[\w-]+:\s*(?:first|last)>'),
     'element access as a Compute qualifier — it is an Extract qualifier '
     '(ARO-0038)'),
)


def stale_teaching(text):
    """Forms in `text` the runtime no longer accepts. Empty means clean."""
    return [why for pattern, why in STALE_TEACHING_PATTERNS
            if pattern.search(text or '')]


def validate_syntax_reference(text,
                              min_chars=SYNTAX_REFERENCE_MIN_CHARS,
                              required_sections=SYNTAX_REFERENCE_REQUIRED_SECTIONS):
    """Assert the extracted `aro_syntax` reference looks like the real thing.

    Raises ValueError listing every problem found; returns True when valid.
    Called by NB01 right after extraction and by NB02 before the knowledge
    base is written, so a reorganised CLAUDE.md can never silently produce
    an empty or truncated syntax reference again.
    """
    text = text or ''
    problems = []
    if len(text) < min_chars:
        problems.append(f'too short: {len(text)} chars (minimum {min_chars})')
    for section in required_sections:
        if section.lower() not in text.lower():
            problems.append(f'missing required section: {section!r}')
    # The historic failure mode: a CLI error string stored as the reference.
    for marker in ('command not found', 'unknown subcommand', 'traceback (most recent call last)'):
        if marker in text[:400].lower():
            problems.append(f'looks like an error message (contains {marker!r})')
    # A form the runtime has stopped accepting poisons every prompt generated
    # from this reference (GitLab #809).
    problems += [f'teaches {why}' for why in stale_teaching(text)]
    if problems:
        raise ValueError(
            'aro_syntax reference failed validation:\n  - ' + '\n  - '.join(problems)
        )
    return True


# ── Canonical ARO snippet helpers ────────────────────────────────────────────

def extract_aro_blocks(text):
    """Public alias for the ```aro fence extractor used across notebooks."""
    return _extract_aro_blocks(text)


def aro_check_snippet(code, timeout=10, extra_files=None):
    """Run `aro check` on a code string in a sandboxed temp dir.

    Returns (passed: bool | None, error: str). None means the aro binary is
    not available (caller decides whether that is fatal).

    Sandboxed via sandbox.run_program_dir (GitLab #804): `aro check` does not
    execute the program, but it does parse a directory of model output, and the
    same call shape is used for `aro run` — keeping both on one path means the
    containment cannot be forgotten in the one that matters.
    """
    import sandbox
    try:
        r = sandbox.run_program_dir(['aro', 'check'], code,
                                    extra_files=extra_files, timeout=timeout)
        return r.returncode == 0, (r.stderr or r.stdout).strip()[:500]
    except FileNotFoundError:
        return None, 'aro_not_found'
    except subprocess.TimeoutExpired:
        return False, 'timeout'


# Leading `(* … *)` comment banners, as many as a block opens with.
_LEADING_COMMENTS_RE = _re.compile(r'^(?:\s*\(\*.*?\*\)\s*)+', _re.DOTALL)


def auto_wrap_aro(code):
    """Wrap bare ARO statements in a feature set if they don't already have one.

    Canonical version of the helper previously duplicated in NB04/NB06.
    Returns (wrapped_code, was_wrapped) or (None, False) if the block is
    template/meta-syntax/negative-example content that should be skipped.
    """
    stripped = code.strip()

    # Already has a feature set wrapper — use as-is. Look *past* leading
    # comments before deciding: docs and notebook prose habitually open a
    # block with a `(* main.aro *)` banner, and a banner starting with `(`
    # used to be mistaken for a fragment. Those blocks were then wrapped in a
    # feature set they already had, producing nested headers that fail
    # `aro check` — so valid documented code was being dropped by the gate
    # that exists to keep invalid code out.
    body = _LEADING_COMMENTS_RE.sub('', stripped).lstrip()
    if body.startswith('(') and '{' in body.split('\n')[0]:
        return code, False
    # Template placeholders
    if '<statements>' in stripped or '<statement' in stripped.lower():
        return None, False
    # Annotation/diagram markers
    if '^^^^' in stripped or '───' in stripped:
        return None, False
    # Negative examples showing deliberate errors
    if '❌' in stripped:
        return None, False
    # C-style comments instead of ARO comments
    if '//' in stripped and '(*' not in stripped:
        return None, False
    # Check any line looks like a real ARO statement (angle-bracket variables)
    has_aro_stmt = any(_re.search(r'<[a-z][-a-z0-9]*', line)
                       for line in stripped.split('\n')
                       if not line.strip().startswith('(*'))
    if not has_aro_stmt:
        return None, False

    has_return = any(_re.match(r'\s*(Return|Throw)\b', line)
                     for line in stripped.split('\n'))
    indented = '\n'.join(f'    {line}' for line in stripped.split('\n'))
    if has_return:
        wrapped = f'(Application-Start: Example) {{\n{indented}\n}}'
    else:
        wrapped = (f'(Application-Start: Example) {{\n{indented}\n'
                   f'    Return an <OK: status> for the <result>.\n}}')
    return wrapped, True


# ── Canonical verb validation (issue #386) ───────────────────────────────────
# Hallucinated action verbs are one of the most damaging error classes
# (FIXTRAIN.md catalogues Subscribe/Set/Build/while among others). Every
# generating notebook should verify verbs against this shared set instead of
# maintaining its own list.

_ARO_COMMENT_RE = _re.compile(r'\(\*.*?\*\)', _re.DOTALL)

# Core verbs that knowledge.json extraction sometimes misses (documented in
# CLAUDE.md action roles and the language proposals).
VERB_SUPPLEMENT = frozenset({
    'return', 'compute', 'throw',            # RESPONSE / OWN roles
    'publish',                                # EXPORT role
    'split',                                  # ARO-0037 regex split
    'configure',                              # ARO-0035 configurable runtime
    'parameters',                             # ARO-0047 CLI parameters
    'intersect', 'difference', 'union',       # ARO-0042 set operations
    'tee',                                    # ARO-0051 streaming
})

# Reserved words that can open a statement without being an action call —
# `require`, `if`, `for each`, `while`. The list is aro_oracle's, taken from
# the lexer's own table; a gate that knows only the ActionRegistry calls
# `Require the <console> from the <framework>.` a hallucination, and
# Examples/Conditionals runs on exactly that line.
def _language_keywords():
    try:
        import aro_oracle
        return set(aro_oracle.LANGUAGE_KEYWORDS)
    except Exception:
        return {'for', 'when', 'match', 'if', 'case', 'parallel', 'otherwise'}


CONTROL_FLOW_WORDS = frozenset(_language_keywords())


def authoritative_action_verbs():
    """The runtime ActionRegistry verb set (ground truth), read from
    aro_action_verbs.json (regenerate with extract_action_verbs.py). This is the
    complete set incl. aliases; knowledge.json omitted 16 of them (update, set,
    modify, insert, join, respond, ...), which made valid verbs count as
    hallucinations (issue #436)."""
    p = paths.ACTION_VERBS
    try:
        return {v.lower() for v in json.loads(p.read_text())}
    except Exception:
        return set()


def authoritative_action_catalog():
    """The authoritative per-action catalog (issue #437): for each action, its
    role, valid prepositions, and verb aliases — extracted straight from the
    ActionImplementation / SynchronousAction structs. Read from
    aro_action_catalog.json (regenerate with extract_action_catalog.py). Keyed
    by canonical verb; every alias is present in authoritative_action_verbs().
    Returns {} if the catalog hasn't been generated."""
    p = paths.ACTION_CATALOG
    try:
        return json.loads(p.read_text())
    except Exception:
        return {}


def canonical_verb_set(kb=None):
    """All valid ARO action verbs (lowercased): the authoritative ActionRegistry
    set (aro_action_verbs.json) plus knowledge.json verbs, the documented
    supplement, and control-flow keywords."""
    try:
        verbs = valid_action_verbs(kb)
    except Exception:
        # knowledge.json not built yet — fall back to the static supplement
        verbs = set()
    return (set(verbs) | authoritative_action_verbs()
            | set(VERB_SUPPLEMENT) | set(CONTROL_FLOW_WORDS))


_STATEMENT_VERB_RE = _re.compile(r'^\s*([A-Z][a-z]+(?:[A-Z][a-z]+)*)\s+', _re.MULTILINE)


def hallucinated_verbs_in_code(code, valid_verbs=None):
    """Return the set of statement-leading verbs in `code` that are not in
    `valid_verbs` (defaults to canonical_verb_set()). Comments are stripped
    first so English prose inside (* ... *) is not misidentified."""
    valid = valid_verbs if valid_verbs is not None else canonical_verb_set()
    valid = {v.lower() for v in valid}
    stripped = _ARO_COMMENT_RE.sub('', code or '')
    used = set()
    for m in _STATEMENT_VERB_RE.finditer(stripped):
        verb = m.group(1)
        if verb.lower() not in valid:
            used.add(verb)
    return used


# ── Verb + preposition signature validation (issue #402) ─────────────────────
# `aro check` validates syntax, not action signatures. These helpers validate
# extracted verb+preposition combinations against the metadata mined from
# Swift source in knowledge.json (e.g. `Log … to`, never `Log … for`).

# `as` was in this set and should never have been: it introduces a result
# type (`Compute the <n> as Float from <s>.`) and the Publish alias
# (`Publish as <alias> <variable>.`), not an action's object. With it here the
# gate reported seventeen perfectly valid Compute statements as using a
# preposition Compute does not take.
ARO_PREPOSITIONS = frozenset({
    'from', 'to', 'with', 'for', 'on', 'into', 'at', 'by',
    'where', 'against', 'via', 'using', 'in',
})
# Always allowed regardless of the action: `when` guards and `where` queries.
_ALWAYS_ALLOWED_PREPS = frozenset({'when', 'where'})

_VP_STMT_RE = _re.compile(r'^\s*([A-Z][A-Za-z]+)\s+(?:the\s+|an?\s+)?<[^>]*>\s+([a-z]+)\b')


def build_verb_preposition_map(kb=None):
    """Return {verb(lower): set(prepositions)}.

    The authoritative catalog comes first (GitLab #779): it is generated from
    `aro actions --format json`, so it knows every alias a registered action
    answers to and the prepositions the runtime will accept for it.
    knowledge.json is mined from prose and had six of those sets wrong —
    `Compare … from` and `Sort … from` missing, `Store … in` invented — which
    is a gate rejecting valid code and passing code `aro check` refuses.
    knowledge.json fills in only verbs the catalog does not cover."""
    vp = {}
    for meta in authoritative_action_catalog().values():
        preps = {p.lower() for p in meta.get('prepositions', [])}
        if not preps:
            continue
        for v in meta.get('aliases', []):
            vp.setdefault(v.lower(), set()).update(preps)
    try:
        kb = kb or load_knowledge()
    except Exception:
        return vp
    for a in kb.get('actions', []):
        preps = {p.lower() for p in a.get('prepositions', [])}
        for v in a.get('verbs', []):
            if v.lower() not in vp:
                vp.setdefault(v.lower(), set()).update(preps)
    return vp


def check_verb_prepositions(code, vp_map):
    """Return a list of human-readable violations where a statement uses a
    preposition that is not documented for its verb. Verbs without documented
    prepositions are skipped (no data — no verdict)."""
    violations = []
    stripped = _ARO_COMMENT_RE.sub('', code or '')
    for line in stripped.splitlines():
        m = _VP_STMT_RE.match(line)
        if not m:
            continue
        verb, word = m.group(1).lower(), m.group(2).lower()
        if word not in ARO_PREPOSITIONS:
            continue
        allowed = vp_map.get(verb)
        if not allowed:
            continue
        if word in allowed or word in _ALWAYS_ALLOWED_PREPS:
            continue
        violations.append(
            f'`{m.group(1)} … {word}` — documented prepositions: '
            f'{", ".join(sorted(allowed))}'
        )
    return violations


# ── OpenAPI contract cross-check (issue #402) ────────────────────────────────

_OPENAPI_OPID_RE = _re.compile(r'operationId:\s*([\w.-]+)')
_OPENAPI_PATH_RE = _re.compile(r'^\s{0,6}(/[^\s:]*):\s*$', _re.MULTILINE)
_PATH_PARAM_RE = _re.compile(r'\{([\w-]+)\}')
_FEATURESET_NAME_RE = _re.compile(r'\(\s*([^:()\n]+?)\s*:\s*[^)]*\)\s*\{')
_PATHPARAM_EXTRACT_RE = _re.compile(r'<pathParameters:\s*([\w-]+)\s*>')


def check_openapi_contract(aro_code, openapi_yaml):
    """Cross-check ARO feature sets against an OpenAPI contract.

    Flags operationIds without a matching feature-set name and
    `<pathParameters: x>` extractions for parameters never declared in any
    path template. Returns a list of violation strings (empty = OK).
    """
    violations = []
    yaml_text = openapi_yaml or ''
    code = aro_code or ''
    op_ids = _OPENAPI_OPID_RE.findall(yaml_text)
    feature_names = {n.strip() for n in _FEATURESET_NAME_RE.findall(code)}
    for op in op_ids:
        if op not in feature_names:
            violations.append(f'operationId `{op}` has no matching feature set')
    declared_params = set()
    for path in _OPENAPI_PATH_RE.findall(yaml_text):
        declared_params.update(_PATH_PARAM_RE.findall(path))
    for param in _PATHPARAM_EXTRACT_RE.findall(code):
        if declared_params and param not in declared_params:
            violations.append(
                f'`pathParameters: {param}` is not declared in any openapi path'
            )
    return violations


# ── Paraphrase consistency judge (issue #401) ────────────────────────────────
# Replaces NB14's word-overlap heuristic: the LLM judges whether a reworded
# instruction still asks for what the source comment describes. Same
# conservative YES-on-uncertainty policy as semantic_alignment_check.

_PARAPHRASE_JUDGE_SYSTEM_PROMPT = (
    'You are a strict data-quality judge. Compare a SOURCE description '
    '(a code comment) with a REWRITTEN instruction. Decide whether the '
    'rewritten instruction asks for the same behaviour the source describes. '
    'Be lenient on style and phrasing; strict on meaning — the instruction '
    'must not add, drop, or change the described operation. Respond on a '
    'single line in the form `YES: <reason>` or `NO: <reason>`. '
    'If genuinely unsure, answer YES.'
)


def word_overlap_ratio(source, candidate, min_word_len=5):
    """Cheap lexical pre-filter: fraction of long source words present in the
    candidate. 1.0 when the source has no long words (nothing to test)."""
    s_words = {w.lower() for w in (source or '').split() if len(w) >= min_word_len}
    if not s_words:
        return 1.0
    c_words = {w.lower() for w in (candidate or '').split()}
    return len(s_words & c_words) / len(s_words)


def paraphrase_consistency_check(source_text, instruction, chat_fn, max_tokens=120):
    """Ask the local model whether `instruction` preserves the meaning of
    `source_text`. Returns (consistent: bool, judge_reason: str)."""
    msgs = [
        {'role': 'system', 'content': _PARAPHRASE_JUDGE_SYSTEM_PROMPT},
        {'role': 'user', 'content':
            f'Source comment:\n{source_text}\n\n'
            f'Rewritten instruction:\n{instruction}\n\n'
            'Does the rewritten instruction ask for the same thing the '
            'source comment describes?'},
    ]
    try:
        response = chat_fn(msgs, max_tokens=max_tokens, temp=0.0)
    except TypeError:
        # Older chat_fn signatures don't accept `temp=`; fall back.
        response = chat_fn(msgs, max_tokens=max_tokens)
    head = (response or '').strip().lstrip('`').split('\n', 1)[0].strip().lower()
    return (not head.startswith('no')), (response or '').strip()[:240]


# ── FIXTRAIN lint gate (issue #410) ──────────────────────────────────────────
# FIXTRAIN.md catalogues 83 concrete bad-data patterns found in
# knowledge_pairs.jsonl; fix_training_data.py hardcodes the wrong→right pairs.
# These rules encode the 13 issue *classes* as permanent guardrails so the
# same bad patterns cannot re-enter the dataset on the next run. Rule names
# reference the FIXTRAIN ISSUE ids they cover.
#
# The gate runs inside save_notebook_pair()/save_notebook_pairs(), i.e. on
# every pair any notebook emits. Only assistant/output ARO blocks are linted —
# instructions legitimately quote wrong code ("Fix this: …"), and blocks that
# an answer explicitly labels as wrong/negative examples are skipped.

# GitLab #486 — qualifier existence. Unlike every other rule here, this one
# can't be a literal pattern: the set of legal names is whatever the runtime
# registers, and the whole failure mode was that nobody was checking against
# it. `_COMPUTE_QUALIFIER_RE` finds the candidates; the catalog decides.
_COMPUTE_QUALIFIER_RE = _re.compile(
    r'\bComput\w*\s+(?:the\s+|an?\s+)?<\s*[\w-]+\s*:\s*([\w.\-|+]+)\s*>')


def _unknown_compute_qualifier(code):
    """First Compute qualifier in `code` that the runtime cannot resolve.

    Returns the matched text, or None when every qualifier resolves. Plugin
    namespacing, chains and date offsets are all legal without being catalog
    entries — `is_known` handles those three, and they are what keeps the
    false-positive rate at zero on the existing corpus.
    """
    catalog = _qualifier_catalog()
    if not catalog:
        # No catalog on this host: stay silent rather than reject every
        # sample. A gate that can't tell right from wrong must not guess.
        return None
    for m in _COMPUTE_QUALIFIER_RE.finditer(code):
        name = m.group(1)
        if not _qualifier_is_known(name, catalog):
            return m.group(0)
    return None


def _qualifier_catalog():
    """Cached qualifier catalog, or {} when it can't be loaded."""
    cached = globals().get('_QUALIFIER_CATALOG_CACHE')
    if cached is not None:
        return cached
    try:
        from extract_qualifier_catalog import load as _load_qualifiers
        catalog = _load_qualifiers()
    except Exception:
        catalog = {}
    globals()['_QUALIFIER_CATALOG_CACHE'] = catalog
    return catalog


def _qualifier_is_known(name, catalog):
    try:
        from extract_qualifier_catalog import is_known
    except Exception:
        return True
    return is_known(name, catalog)


FIXTRAIN_RULES = [
    {
        'name': 'unknown-compute-qualifier', 'severity': 'error',
        'message': 'Compute qualifier is not registered in the runtime — see '
                   'aro_qualifier_catalog.json (GitLab #486)',
        'check': _unknown_compute_qualifier,
        'wrong': 'Compute the <total: sumify> from <amounts>.',
        'corrected': 'Compute the <amounts> from [1, 2, 3].\n'
                     'Compute the <total: sum> from <amounts>.',
    },
    {
        'name': 'string-concat-plus', 'severity': 'error',
        'message': 'string concatenation must use `++`, not `+` '
                   '(FIXTRAIN ISSUE-003/014/026/037)',
        'pattern': _re.compile(r'"[^"\n]*"\s*\+(?!\+)|(?<!\+)\+\s*"'),
        'wrong': 'Compute the <label> from "Order placed: " + <order-id>.',
        'corrected': 'Compute the <order-id> from "A-17".\n'
                     'Compute the <label> from "Order placed: " ++ <order-id>.',
    },
    {
        'name': 'emit-with-destination', 'severity': 'error',
        'message': 'Emit takes no destination — use `Emit a <Name: event> with <data>.` '
                   '(FIXTRAIN ISSUE-001/011/029/041)',
        'pattern': _re.compile(r'\bemit\b[^.\n]*\bto\s+the\b', _re.IGNORECASE),
        'wrong': 'Emit the <user> to the <user-created-event>.',
        'corrected': 'Create the <user> with { name: "Ada" }.\n'
                     'Emit a <UserCreated: event> with <user>.',
    },
    {
        'name': 'emit-missing-event-qualifier', 'severity': 'error',
        'message': 'Emit result needs a lowercase `: event` qualifier '
                   '(FIXTRAIN ISSUE-021/029/041)',
        'pattern': _re.compile(r'\bEmit\s+(?:the\s+|an?\s+)?<(?![^>]*:\s*event\b)[^>]*>'),
        'wrong': 'Emit a <UserCreated> with <user>.',
        'corrected': 'Create the <user> with { name: "Ada" }.\n'
                     'Emit a <UserCreated: event> with <user>.',
    },
    {
        'name': 'log-for-console', 'severity': 'error',
        'message': 'Log uses `to the <console>`, never `for` (FIXTRAIN ISSUE-002)',
        'pattern': _re.compile(r'\bLog\b[^.\n]*\bfor\s+the\s+<console>'),
        'wrong': 'Log the <message> for the <console> with "Calculator ready".',
        'corrected': 'Log "Calculator ready" to the <console>.',
    },
    {
        'name': 'log-extra-clauses', 'severity': 'error',
        'message': 'Log accepts no clauses after `to the <console>` (FIXTRAIN ISSUE-010)',
        'pattern': _re.compile(r'to\s+the\s+<console>\s+(?:for|with)\b'),
        'wrong': 'Log <debug> to the <console> for the <application> with <level>.',
        'corrected': 'Compute the <debug> from "starting".\n'
                     'Log <debug> to the <console>.',
    },
    {
        'name': 'publish-not-as-form', 'severity': 'error',
        'message': 'Publish syntax is `Publish as <alias> <variable>.` '
                   '(FIXTRAIN ISSUE-012/030)',
        'pattern': _re.compile(r'^\s*Publish\s+(?!as\b)', _re.MULTILINE),
        'wrong': 'Publish the <result> as <build>.',
        'corrected': 'Compute the <result> from "green".\n'
                     'Publish as <build> <result>.',
    },
    {
        'name': 'when-block', 'severity': 'error',
        'message': '`when <cond> { … }` blocks do not exist — `when` is a '
                   'per-statement suffix guard (FIXTRAIN ISSUE-013/033)',
        'pattern': _re.compile(r'^\s*when\b[^.{}\n]*\{\s*$', _re.MULTILINE),
        'wrong': 'when <ready> {\n'
                 '    Log "active" to the <console>.\n'
                 '}',
        'corrected': 'Compute the <ready> from true.\n'
                     'Log "active" to the <console> when <ready>.',
    },
    {
        'name': 'else-block', 'severity': 'error',
        'message': '`else { … }` does not exist in ARO (FIXTRAIN ISSUE-013)',
        'pattern': _re.compile(r'^\s*\}?\s*else\s*\{', _re.MULTILINE),
        'wrong': 'Log "active" to the <console> when <ready>.\n'
                 'else {\n'
                 '    Log "inactive" to the <console>.\n'
                 '}',
        'corrected': 'Compute the <ready> from true.\n'
                     'Log "active" to the <console> when <ready>.\n'
                     'Log "inactive" to the <console> when not <ready>.',
    },
    {
        'name': 'while-loop', 'severity': 'error',
        'message': '`while` loops do not exist — use For-each (FIXTRAIN ISSUE-005)',
        'pattern': _re.compile(r'^\s*while\b[^.\n]*\{', _re.MULTILINE),
        'wrong': 'while <count> <= 3 {\n'
                 '    Log <count> to the <console>.\n'
                 '}',
        'corrected': 'Compute the <items> from [1, 2, 3].\n'
                     'for each <item> in <items> {\n'
                     '    Log <item> to the <console>.\n'
                     '}',
    },
    {
        'name': 'hallucinated-subscribe', 'severity': 'error',
        'message': '`Subscribe` is not an ARO action — handlers register by '
                   'naming convention (FIXTRAIN ISSUE-022)',
        'pattern': _re.compile(r'^\s*Subscribe\b', _re.MULTILINE),
        'wrong': 'Subscribe the <handler> to the <UserCreated: event>.',
        'corrected': '(Send Welcome Email: UserCreated Handler) {\n'
                     '    Extract the <user> from the <event: user>.\n'
                     '    Log <user> to the <console>.\n'
                     '    Return an <OK: status> for the <notification>.\n'
                     '}',
    },
    {
        'name': 'hallucinated-set', 'severity': 'error',
        'message': '`Set` is not an ARO action — variables are immutable '
                   '(FIXTRAIN ISSUE-023)',
        'pattern': _re.compile(r'^\s*Set\s+the\s+<', _re.MULTILINE),
        'wrong': 'Set the <count> to 5.',
        'corrected': 'Compute the <count> from 5.',
    },
    {
        'name': 'hallucinated-build', 'severity': 'error',
        'message': '`Build` is not an ARO action (FIXTRAIN ISSUE-012)',
        'pattern': _re.compile(r'^\s*Build\s+(?:the\s+)?<', _re.MULTILINE),
        'wrong': 'Build the <report> from <rows>.',
        'corrected': 'Compute the <rows> from [1, 2].\n'
                     'Create the <report> with { rows: <rows> }.',
    },
    {
        'name': 'missing-angle-brackets', 'severity': 'error',
        'message': 'variables must be wrapped in angle brackets (FIXTRAIN ISSUE-007)',
        'pattern': _re.compile(
            r'^\s*(?:Extract|Retrieve|Transform|Filter|Compute|Create|Store'
            r'|Delete|Update|Send)\s+the\s+[a-z][\w-]*\s+'
            r'(?:from|to|into|with|for)\s+the\s+[a-z]', _re.MULTILINE),
        'wrong': 'Extract the age from the person.',
        'corrected': 'Create the <person> with { age: 41 }.\n'
                     'Extract the <age> from the <person: age>.',
    },
    {
        'name': 'feature-set-missing-activity', 'severity': 'error',
        'message': 'feature set headers need `(Name: Business Activity)` — the '
                   'colon and activity are mandatory (FIXTRAIN ISSUE-019/020/025/032)',
        'pattern': _re.compile(r'^\s*\((?!\*)[^:()\n]*\)\s*\{', _re.MULTILINE),
        'wrong': '(ExtractDemo) {\n'
                 '    Log "hi" to the <console>.\n'
                 '}',
        'corrected': '(ExtractDemo: Demo API) {\n'
                     '    Log "hi" to the <console>.\n'
                     '    Return an <OK: status> for the <demo>.\n'
                     '}',
    },
    {
        'name': 'feature-set-keyword-header', 'severity': 'error',
        'message': '`Application X {` / `Feature set X {` are not valid feature '
                   'set declarations (FIXTRAIN ISSUE-006)',
        'pattern': _re.compile(
            r'^\s*(?:Application\s+[A-Z][\w ]*|Feature\s+[Ss]et:?\s+[^\n{]*)\{',
            _re.MULTILINE),
        'wrong': 'Application ExtractDemo {\n'
                 '    Log "hi" to the <console>.\n'
                 '}',
        'corrected': '(ExtractDemo: Demo API) {\n'
                     '    Log "hi" to the <console>.\n'
                     '    Return an <OK: status> for the <demo>.\n'
                     '}',
    },
    {
        'name': 'compute-from-with-arithmetic', 'severity': 'error',
        'message': '`Compute … from X with Y` is only for set operations with a '
                   'qualifier; arithmetic goes entirely after `from` '
                   '(FIXTRAIN ISSUE-004/016/018)',
        'pattern': _re.compile(
            r'\bCompute\s+the\s+<[^>:]*>\s+from\s+(?:the\s+)?<[^>]*>\s+with\b'),
        'wrong': 'Compute the <total> from the <quantity> with <price>.',
        'corrected': 'Compute the <quantity> from 3.\n'
                     'Compute the <price> from 5.\n'
                     'Compute the <total> from <quantity> * <price>.',
    },
    {
        'name': 'throw-wrong-preposition', 'severity': 'error',
        'message': 'Throw accepts only `for` (FIXTRAIN ISSUE-009/035)',
        'pattern': _re.compile(r'^\s*Throw\b[^.\n]*\b(?:with|to)\b', _re.MULTILINE),
        'wrong': 'Throw an <Unauthorized: error> for the <admin> with <no-access>.',
        'corrected': 'Compute the <admin> from "root".\n'
                     'Throw an <Unauthorized: error> for the <admin>.',
    },
    {
        'name': 'transform-using', 'severity': 'error',
        'message': '`using` is not an ARO preposition — put the qualifier on the '
                   'result variable (FIXTRAIN ISSUE-027)',
        'pattern': _re.compile(r'^\s*Transform\b[^.\n]*\busing\b', _re.MULTILINE),
        'wrong': 'Transform the <count> from the <raw> using int.',
        'corrected': 'Compute the <raw> from "42".\n'
                     'Transform the <count: int> from <raw>.',
    },
    {
        'name': 'delete-with-dict', 'severity': 'error',
        'message': 'Delete uses `from … where`, not a `with { }` dictionary '
                   '(FIXTRAIN ISSUE-036)',
        'pattern': _re.compile(r'^\s*Delete\b[^.\n]*\bwith\s*\{', _re.MULTILINE),
        'wrong': 'Delete the <user> from the <user-repository> with { id: <id> }.',
        'corrected': 'Create the <user> with { id: 1, status: "cancelled" }.\n'
                     'Store the <user> into the <user-repository>.\n'
                     'Delete the <purged> from the <user-repository> where <status> is "cancelled".',
    },
    {
        'name': 'execute-from', 'severity': 'error',
        'message': 'Execute identifies the command with `for`, not `from` '
                   '(FIXTRAIN ISSUE-008)',
        'pattern': _re.compile(r'^\s*Execute\b[^.\n]*\bfrom\s+the\b', _re.MULTILINE),
        'wrong': 'Execute the <result> from the <console> with "date +%Y-%m-%d".',
        'corrected': 'Compute the <command> from "date +%Y-%m-%d".\n'
                     'Execute the <result> for the <command>.',
    },
    {
        'name': 'listen-from', 'severity': 'error',
        'message': 'Listen identifies what it listens to with `for`, not `from` '
                   '— `Listen the <event-listener> for the <events: eventname>.` '
                   '(FIXTRAIN ISSUE-043)',
        'pattern': _re.compile(r'^\s*Listen\b[^.\n]*\bfrom\s+the\b', _re.MULTILINE),
        'wrong': 'Listen the <event-listener> from the <events: eventname>.',
        'corrected': 'Listen the <event-listener> for the <events: eventname>.',
    },
    {
        'name': 'return-from', 'severity': 'error',
        'message': 'Return uses `with`/`for`, never `from` (FIXTRAIN ISSUE-044)',
        'pattern': _re.compile(r'^\s*Return\b[^.\n]*\bfrom\b', _re.MULTILINE),
        'wrong': 'Return an <OK: status> from the <user>.',
        'corrected': 'Create the <user> with { name: "Ada" }.\n'
                     'Return an <OK: status> with <user>.',
    },
    {
        'name': 'accept-wrong-preposition', 'severity': 'error',
        'message': 'Accept transitions state — '
                   '`Accept the <transition: draft_to_placed> on <order: status>.`; '
                   'no `from`/`with` clauses (FIXTRAIN ISSUE-024/034)',
        'pattern': _re.compile(r'^\s*Accept\b[^.\n]*\b(?:from|with)\b', _re.MULTILINE),
        'wrong': 'Accept the <transition: draft_to_placed> from the <order: status>.',
        'corrected': 'Create the <order> with { status: "draft" }.\n'
                     'Accept the <transition: draft_to_placed> on <order: status>.',
    },
    {
        'name': 'arrow-assignment', 'severity': 'error',
        'message': '`<-` arrow assignment / type-annotated assignment is not ARO '
                   '(FIXTRAIN ISSUE-038/041)',
        'pattern': _re.compile(r'(?:\s|\))<-'),
        'wrong': 'Compute the <total> from 42.\n'
                 '<total> <- 42',
        'corrected': 'Compute the <total> from 42.',
    },
    # ── warn-severity: reported but not dropped ─────────────────────────────
    {
        'name': 'render-from', 'severity': 'warn',
        'message': 'Render normally targets `to the <console>` — check `from` '
                   'usage (FIXTRAIN ISSUE-040)',
        'pattern': _re.compile(r'^\s*Render\b[^.\n]*\bfrom\s+the\b', _re.MULTILINE),
        'wrong': 'Render the <menu> from the <console>.',
        'corrected': 'Compute the <menu> from "1) go".\n'
                     'Render the <menu> to the <console>.',
    },
    {
        'name': 'store-in-preposition', 'severity': 'warn',
        'message': 'canonical Store preposition is `into` (the runtime accepts '
                   '`in`, docs use `into`) (FIXTRAIN ISSUE-028)',
        'pattern': _re.compile(r'\bStore\s+(?:the\s+)?<[^>]+>\s+in\s+the\b'),
        'wrong': 'Create the <user> with { id: 1 }.\n'
                 'Store the <user> in the <user-repository>.',
        'corrected': 'Create the <user> with { id: 1 }.\n'
                     'Store the <user> into the <user-repository>.',
    },
]


def check_fixtrain_issues(code, include_warnings=False):
    """Lint ARO source against the FIXTRAIN.md catalogue of known-bad patterns.

    Returns a list of violation dicts {rule, severity, message, match}.
    ARO comments are stripped first so prose never triggers rules.
    """
    violations = []
    stripped = _ARO_COMMENT_RE.sub('', code or '')
    if not stripped.strip():
        return violations
    for rule in FIXTRAIN_RULES:
        if rule['severity'] == 'warn' and not include_warnings:
            continue
        # A rule is either a literal pattern or a callable that returns the
        # offending text. Callables exist for checks whose answer depends on
        # generated data (the qualifier catalog) rather than on a fixed shape.
        check = rule.get('check')
        if check is not None:
            match = check(stripped)
            if not match:
                continue
        else:
            m = rule['pattern'].search(stripped)
            if not m:
                continue
            match = stripped[m.start():m.end()]
        violations.append({
            'rule':     rule['name'],
            'severity': rule['severity'],
            'message':  rule['message'],
            'match':    match[:80].strip(),
        })
    return violations


# Gate state — per-run report of everything the lint caught.
FIXTRAIN_GATE_ENABLED = True
FIXTRAIN_VIOLATION_COUNTS = _Counter()
_FIXTRAIN_DROP_LOG_LIMIT = 10
_fixtrain_drops_logged = {'count': 0}

# Blocks preceded by these markers are quoted as deliberate negative examples
# ("WRONG:", "Fix this…", "❌ …") and must not be linted as if they were
# training targets.
_NEGATIVE_CONTEXT_MARKERS = (
    'wrong', 'incorrect', 'invalid', 'not valid', 'instead', "don't", 'do not',
    'avoid', '❌', 'bad', 'error', 'fails', 'broken', 'bug',
)


def _pair_assistant_text(pair):
    """Assistant/output text of a training pair in either format."""
    msgs = pair.get('messages')
    if isinstance(msgs, list):
        for msg in reversed(msgs):
            if isinstance(msg, dict) and msg.get('role') == 'assistant':
                return msg.get('content') or ''
    return pair.get('output') or pair.get('response') or ''


def lint_pair_output(pair):
    """Run the FIXTRAIN lint over a pair's assistant/output ARO blocks.

    Returns the list of error-severity violations (empty = pair is clean).
    Warn-severity findings are counted in FIXTRAIN_VIOLATION_COUNTS but do
    not appear in the returned list. Blocks explicitly framed as negative
    examples are skipped.
    """
    text = _pair_assistant_text(pair)
    if '```aro' not in (text or ''):
        return []
    errors = []
    for m in _re.finditer(r'```aro\n(.*?)```', text, _re.DOTALL):
        preceding = text[max(0, m.start() - 200):m.start()].lower()
        if any(k in preceding for k in _NEGATIVE_CONTEXT_MARKERS):
            continue
        for v in check_fixtrain_issues(m.group(1), include_warnings=True):
            FIXTRAIN_VIOLATION_COUNTS[v['rule']] += 1
            if v['severity'] == 'error':
                errors.append(v)
    return errors


def fixtrain_report(reset=False):
    """Print the per-run FIXTRAIN violation report. Optionally reset counts."""
    if not FIXTRAIN_VIOLATION_COUNTS:
        print('fixtrain-gate: no violations recorded this run')
    else:
        print('fixtrain-gate violation report:')
        for rule, n in FIXTRAIN_VIOLATION_COUNTS.most_common():
            print(f'  {n:5d}x  {rule}')
    counts = dict(FIXTRAIN_VIOLATION_COUNTS)
    if reset:
        FIXTRAIN_VIOLATION_COUNTS.clear()
        _fixtrain_drops_logged['count'] = 0
    return counts


def _fixtrain_gate_pair(pair, notebook_tag=''):
    """True when the pair passes the gate; logs and counts drops."""
    if not FIXTRAIN_GATE_ENABLED:
        return True
    violations = lint_pair_output(pair)
    if not violations:
        return True
    _fixtrain_drops_logged['count'] += 1
    if _fixtrain_drops_logged['count'] <= _FIXTRAIN_DROP_LOG_LIMIT:
        v = violations[0]
        tag = f'[{notebook_tag}] ' if notebook_tag else ''
        print(f'  {tag}fixtrain-gate drop: {v["rule"]} — {v["match"][:60]!r}',
              flush=True)
    return False


# ── What counts as a thinking trace (GitLab #789) ────────────────────────────
# The booster's stage scored a trace on "at least 40 characters inside
# <think>" plus `aro check` on the answer. 1 154 of its 1 156 traces were the
# same template — a per-statement enumeration of each verb's role and
# preposition, 1 640 characters of it on average — and another 1 192 rows had
# no think block at all, so the model learned to think or not at random.
#
# Three things a trace must be, none of which a character count can tell:
# present (never mixed with rows that have none), not the template, and
# reasoning about something that happened rather than reciting a table.

THINK_RE = _re.compile(r'<think>(.*?)</think>', _re.DOTALL)
THINK_MIN_CHARS = 120

# The template's fingerprint. `a EXPORT action`, `a OWN action`: the wrong
# article, and, for Log, the wrong role — the registry says RESPONSE.
_TEMPLATED_THINK_RES = (
    _re.compile(r'\ba (?:EXPORT|OWN|REQUEST|RESPONSE|SERVER) action\b'),
    _re.compile(r'It takes the preposition `\w+`\.\s*\n\s*-'),
    _re.compile(r'Let me work out the ARO\.'),
)


def thinking_trace(text):
    """The contents of the <think> block, or None."""
    match = THINK_RE.search(text or '')
    return match.group(1).strip() if match else None


def thinking_trace_is_templated(text) -> bool:
    trace = thinking_trace(text) or text or ''
    return any(pattern.search(trace) for pattern in _TEMPLATED_THINK_RES)


def validate_thinking_row(row, require_system_prompt=True):
    """Problems with one thinking-booster row; empty means it is usable."""
    problems = []
    messages = row.get('messages') or []
    roles = [m.get('role') for m in messages if isinstance(m, dict)]
    if require_system_prompt and 'system' not in roles:
        problems.append('no system prompt (`aro ask` always sends one)')
    answer = _pair_assistant_text(row)
    trace = thinking_trace(answer)
    if trace is None:
        problems.append('no <think> block (think and no-think must not mix)')
    else:
        if len(trace) < THINK_MIN_CHARS:
            problems.append(f'think block is {len(trace)} chars')
        if thinking_trace_is_templated(answer):
            problems.append('templated pseudo-reasoning')
    return problems


# ── Deduplication at the door (GitLab #784) ──────────────────────────────────
# Deduplication happened once, at assembly, on the first 300 characters of the
# instruction plus a Jaccard threshold — and never on outputs. So 284 repeated
# instructions and 199 byte-identical pairs survived, and, far worse, 2 710
# repeated *answers*: one commit message is the answer to 379 different
# prompts. The comment-extraction stage generates nine paraphrases in each
# direction, which turns roughly 1 300 comments into 23 057 rows sharing
# 1 149 distinct outputs — twenty copies of every answer.
#
# Memorisation is the predictable result, and the SFT notebook's own note
# about validation loss rising after ~400 iterations is consistent with it.
#
# Three caps, applied where pairs are written rather than where they are
# assembled:
DEDUP_EXACT_PAIRS = True        # never write the same (instruction, output) twice
MAX_REPEATS_PER_INSTRUCTION = int(
    os.environ.get('ARO_TRAIN_MAX_PER_INSTRUCTION', '3'))
MAX_REPEATS_PER_OUTPUT = int(
    os.environ.get('ARO_TRAIN_MAX_PER_OUTPUT', '3'))

DEDUP_STATS = _Counter()
_seen_pairs = set()
_seen_instructions = _Counter()
_seen_outputs = _Counter()
_dedup_loaded = {'from': None}

_WHITESPACE_RE = _re.compile(r'\s+')


def normalize_for_dedup(text) -> str:
    """Whitespace-folded, case-folded text — the unit both caps count."""
    return _WHITESPACE_RE.sub(' ', (text or '').strip().lower())


def _pair_prompt_text(pair):
    msgs = pair.get('messages')
    if isinstance(msgs, list):
        for msg in msgs:
            if isinstance(msg, dict) and msg.get('role') == 'user':
                return msg.get('content') or ''
        return ''
    return pair.get('instruction') or pair.get('prompt') or ''


def pair_fingerprint(pair) -> tuple:
    return (normalize_for_dedup(_pair_prompt_text(pair)),
            normalize_for_dedup(_pair_assistant_text(pair)))


def _load_dedup_index(path=None):
    """Seed the caps from the corpus already on disk, so a rerun cannot
    reintroduce what a previous run already wrote."""
    path = Path(path) if path else PAIRS_FILE
    if _dedup_loaded['from'] == str(path):
        return
    _seen_pairs.clear()
    _seen_instructions.clear()
    _seen_outputs.clear()
    _dedup_loaded['from'] = str(path)
    if not path.exists():
        return
    with open(path) as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            if is_jsonl_metadata_record(record):
                continue
            instruction, output = pair_fingerprint(record)
            _seen_pairs.add((instruction, output))
            _seen_instructions[instruction] += 1
            _seen_outputs[output] += 1


def _dedup_gate(pair, notebook_tag=''):
    """True when the pair is new enough to be worth writing."""
    if not DEDUP_EXACT_PAIRS:
        return True
    _load_dedup_index()
    instruction, output = pair_fingerprint(pair)
    if not instruction and not output:
        return True
    if (instruction, output) in _seen_pairs:
        DEDUP_STATS['exact_pair'] += 1
        return False
    if (MAX_REPEATS_PER_INSTRUCTION
            and _seen_instructions[instruction] >= MAX_REPEATS_PER_INSTRUCTION):
        DEDUP_STATS['instruction_cap'] += 1
        return False
    if (MAX_REPEATS_PER_OUTPUT
            and _seen_outputs[output] >= MAX_REPEATS_PER_OUTPUT):
        DEDUP_STATS['output_cap'] += 1
        return False
    _seen_pairs.add((instruction, output))
    _seen_instructions[instruction] += 1
    _seen_outputs[output] += 1
    return True


def dedup_report(reset=False):
    """What the caps kept out this run."""
    if not DEDUP_STATS:
        print('dedup: nothing dropped this run')
    else:
        print('dedup drops:')
        for reason, n in DEDUP_STATS.most_common():
            print(f'  {n:6d}x  {reason}')
    counts = dict(DEDUP_STATS)
    if reset:
        DEDUP_STATS.clear()
    return counts


# ── task_type is not optional (GitLab #782) ──────────────────────────────────
# 4 822 of the 10 007 rows carried `task_type: None` — the book-QA, knowledge
# extraction and LLM-extraction stages simply never set one. 17_dataset_assembly
# then guessed from the source prefix and 20_evaluation stratified the holdout
# on that guess, which is how a 200-row holdout ended up with exactly one
# translation, one correction and one multi_file_application sample in it.
#
# The guess lives here now, where it can be tested, and it is a guess of last
# resort: a stage that knows what it is producing should say so.

TASK_TYPE_SOURCE_PREFIXES = (
    ('book_qa:', 'syntax_qa'),
    ('wiki:', 'syntax_qa'),
    ('actions_explain', 'syntax_qa'),
    ('actions_which', 'syntax_qa'),
    ('actions_alias', 'syntax_qa'),
    ('proposal:', 'syntax_qa'),
    ('repair', 'correction'),
    ('fix_', 'correction'),
    ('diagnostic', 'correction'),
    ('git_', 'debugging'),
    ('mutation', 'code_generation'),
    ('recombination', 'code_generation'),
    ('spec_to_code', 'code_generation'),
    ('readme_to_code', 'code_generation'),
    ('example:', 'code_generation'),
    ('book:', 'code_generation'),
    ('curated/', 'code_generation'),
    ('aro_by_example', 'code_generation'),
    ('actions_usage', 'code_generation'),
    ('actions_context', 'code_generation'),
    ('multi_turn', 'tool_calling'),
    ('notebook', 'notebook_qa'),
)

# `## openapi.yaml` + `## main.aro`, or any two `## <file>` headings: the
# answer is a whole application, not a snippet. These were being filed as
# `code_generation` and the one task type the caps care most about was
# invisible.
_MULTI_FILE_HEADING_RE = _re.compile(r'^\s*#{2,3}\s+[\w./-]+\.(aro|yaml|yml|store|json)\s*$',
                                     _re.MULTILINE)


def looks_like_multi_file_application(text) -> bool:
    headings = _MULTI_FILE_HEADING_RE.findall(text or '')
    return len(headings) >= 2


def infer_task_type(pair, default=None):
    """Best guess at a pair's task_type, or `default` when there is none.

    Order matters: the shape of the answer beats the source tag, because a
    source that usually produces snippets sometimes produces an application.
    """
    explicit = pair.get('task_type')
    if explicit:
        return explicit
    answer = _pair_assistant_text(pair)
    prompt = ''
    msgs = pair.get('messages')
    if isinstance(msgs, list):
        for msg in msgs:
            if isinstance(msg, dict) and msg.get('role') == 'user':
                prompt = msg.get('content') or ''
                break
        if any(isinstance(m, dict) and m.get('role') == 'tool' for m in msgs) \
                or '<tool_call>' in answer:
            return 'tool_calling'
    else:
        prompt = pair.get('instruction') or pair.get('prompt') or ''
    if looks_like_multi_file_application(answer):
        return 'multi_file_application'
    prov = pair.get('provenance') or {}
    source = str(prov.get('source') or pair.get('source')
                 or prov.get('generation_strategy') or '').lower()
    for prefix, task_type in TASK_TYPE_SOURCE_PREFIXES:
        if source.startswith(prefix):
            return task_type
    lowered = prompt.lower()
    if lowered.startswith('fix this') or 'what is wrong' in lowered:
        return 'correction'
    if '```aro' in answer:
        return 'code_generation'
    if '?' in prompt:
        return 'syntax_qa'
    return default


class MissingTaskType(ValueError):
    """Raised when a pair reaches the corpus without a task_type and none can
    be inferred. Caps and the stratified holdout are computed from this field;
    a row without one is a row nobody can account for."""


REQUIRE_TASK_TYPE = os.environ.get(
    'ARO_TRAIN_REQUIRE_TASK_TYPE', '1').strip().lower() not in ('0', 'false', 'no')


def ensure_task_type(pair, notebook_tag=''):
    """Fill in `task_type`, or raise. Returns the pair."""
    task_type = infer_task_type(pair)
    if task_type:
        pair['task_type'] = task_type
        return pair
    if REQUIRE_TASK_TYPE:
        raise MissingTaskType(
            f'[{notebook_tag or "?"}] pair has no task_type and none could be '
            f'inferred; set it explicitly when you save the pair. '
            f'Instruction: {(pair.get("instruction") or "")[:100]!r}')
    return pair


def task_type_census(path=None):
    """{task_type: count} over a corpus file, `None` included as a key."""
    path = Path(path) if path else PAIRS_FILE
    counts = _Counter()
    if not path.exists():
        return {}
    with open(path) as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            if is_jsonl_metadata_record(record):
                continue
            counts[record.get('task_type') or '(none)'] += 1
    return dict(counts.most_common())


# ── The save-time runtime gate (GitLab #780) ─────────────────────────────────
# The verb-authority and FIXTRAIN gates existed, but only the eval-derived
# merge stage applied them. Everything that writes through save_notebook_pairs
# — the git pairs, the actions rows, the knowledge extraction, the book QA —
# went in ungated, and about a hundred and seventy pairs carrying verbs no
# action implements (Hash, Grant, Process, Encrypt, Require, Greet, Deduct …)
# reached the corpus that way. Hallucinated actions are the top failure class
# in the eval results; training on these re-teaches them.
#
# So the gate moves to the one door every stage goes through, and it asks the
# binary as well as the catalogs. ARO_TRAIN_PAIR_GATE picks how much:
#
#   full    (default) catalogs + `aro check` on every ```aro block
#   static            catalogs only — no subprocess, for a fast dry run
#   off               nothing, for bootstrapping a corpus before a build
PAIR_GATE_MODE = os.environ.get('ARO_TRAIN_PAIR_GATE', 'full').strip().lower()
PAIR_GATE_STATS = _Counter()
PAIR_GATE_BY_SOURCE = {}
_PAIR_GATE_DROP_LOG_LIMIT = 10
_pair_gate_drops_logged = {'count': 0}
_pair_gate_cache = {}

# ── Pair-gate check cache: disk persistence + parallel pre-warm ──────────────
#
# Every unique ```aro block the pair gate validates costs one `aro check`
# subprocess (~160 ms of process-spawn each on this machine). Seeding the git
# pairs spent ~3 minutes inside save_notebook_pairs for that reason — nearly
# all of it in spawns, not in mining. Two mitigations that change no verdict:
#
#   1. Disk cache — a verdict is deterministic given (block text, aro version),
#      so it persists under data/gate_cache/ and a rerun skips re-spawning the
#      blocks it already checked. The file is namespaced by `aro --version`,
#      so a binary upgrade re-checks everything once.
#   2. Parallel pre-warm — save_notebook_pairs warms the in-process CheckCache
#      with every checkable block its pairs carry BEFORE the sequential gate
#      loop, so the spawns run concurrently instead of one-by-one. The dedup
#      and FIXTRAIN gates stay sequential (they are stateful) but are cheap.
#
# Keys are sha1(block) exactly as CheckCache.check computes them.

_GATE_CACHE_FLUSH_EVERY = 32            # new misses between incremental writes
_GATE_CACHE_WORKERS = int(os.environ.get('ARO_TRAIN_GATE_WORKERS', '8'))
_gate_cache_dirty = {'count': 0}
_gate_cache_seen_calls = {'value': 0}
_gate_cache_hydrated = False


def _gate_cache_path():
    """Where this binary's verdicts live, or None when they cannot be keyed."""
    try:
        import revalidate_corpus as _rc
        version = _rc.aro_oracle.aro_version()
    except Exception:
        return None
    if not version:
        return None
    safe = str(version).strip().replace(' ', '_')
    try:
        directory = DATA_ROOT / 'gate_cache'
        directory.mkdir(parents=True, exist_ok=True)
    except Exception:
        return None
    return directory / f'aro-check-{safe}.json'


def _gate_binary_identity():
    """(path, mtime_ns, size) of the binary the verdicts were checked with."""
    try:
        import revalidate_corpus as _rc
        from pathlib import Path as _Path
        binary = _rc.aro_oracle.aro_bin()
        if not binary:
            return None
        stat = _Path(str(binary)).stat()
        return {'path': str(binary), 'mtime_ns': stat.st_mtime_ns,
                'size': stat.st_size}
    except Exception:
        return None


def _hydrate_gate_cache(cache):
    """Load persisted `aro check` verdicts into a freshly created CheckCache.

    The file records the binary's (path, mtime, size); a rebuild invalidates
    it — a worktree build reports version 'dev', so the version string alone
    cannot be trusted to change when the grammar does.
    """
    global _gate_cache_hydrated
    if _gate_cache_hydrated or cache is None:
        return
    _gate_cache_hydrated = True
    path = _gate_cache_path()
    if not path or not path.exists():
        return
    try:
        raw = json.loads(path.read_text())
    except Exception:
        return
    identity = _gate_binary_identity()
    stored = raw.get('binary') or {}
    if not identity or stored.get('path') != identity['path'] \
            or stored.get('mtime_ns') != identity['mtime_ns'] \
            or stored.get('size') != identity['size']:
        if path.exists():
            print(f'  [gate-cache] {path.name} was written by a different '
                  f'binary build — re-checking everything once', flush=True)
        return
    loaded = 0
    for key, verdict in (raw.get('verdicts') or {}).items():
        if isinstance(verdict, list) and len(verdict) == 2:
            cache._cache.setdefault(key, (verdict[0], verdict[1]))
            loaded += 1
    if loaded:
        print(f'  [gate-cache] hydrated {loaded} `aro check` verdicts from '
              f'{path.name}', flush=True)


def _warm_pair_gate_cache(pairs):
    """Check every checkable ```aro block the pairs carry, concurrently.

    Populates the in-process CheckCache before the sequential gate loop asks
    for the same blocks one at a time. Verdicts are identical to what the
    loop would compute; only their arrival changes.
    """
    if PAIR_GATE_MODE in ('off', 'static'):
        return 0
    cache = _pair_gate_cache.get('cache')
    if cache is None:
        # The gate has not run yet in this process — create its CheckCache the
        # same way validate_pair_aro does, so pre-warming never silently no-ops
        # on the first save call.
        try:
            import revalidate_corpus as _rc_warm
            binary = _rc_warm.aro_oracle.aro_bin()
        except Exception:
            return 0
        if not binary:
            return 0
        cache = _pair_gate_cache.setdefault(
            'cache', _rc_warm.CheckCache(binary))
        _hydrate_gate_cache(cache)
    try:
        import hashlib
        import revalidate_corpus as _rc
    except Exception:
        return 0
    todo, seen = {}, set()
    for pair in pairs:
        text = _rc.answer_text(pair)
        for code, preceding in _rc.blocks_with_context(text):
            ok_to_check, _reason = _rc.block_is_checkable(code, preceding)
            if not ok_to_check:
                continue
            key = hashlib.sha1(code.encode('utf-8', 'replace')).hexdigest()
            if key in cache._cache or key in seen:
                continue
            seen.add(key)
            todo[key] = code
    if not todo:
        return 0
    from concurrent.futures import ThreadPoolExecutor
    workers = max(1, min(_GATE_CACHE_WORKERS, len(todo)))
    t0 = time.time()
    try:
        with ThreadPoolExecutor(workers) as pool:
            list(pool.map(cache.check, todo.values()))
    except Exception as exc:
        print(f'  [gate-cache] pre-warm failed ({exc}) — the gate falls back '
              f'to sequential checks', flush=True)
        return 0
    print(f'  [gate-cache] pre-warmed {len(todo)} blocks with {workers} '
          f'workers in {time.time() - t0:.1f}s', flush=True)
    return len(todo)


def _persist_gate_cache(cache, force=False):
    """Write accumulated verdicts back when enough new ones arrived."""
    if cache is None:
        return
    path = _gate_cache_path()
    if not path:
        return
    new_misses = cache.calls - _gate_cache_seen_calls['value']
    if new_misses > 0:
        _gate_cache_dirty['count'] += new_misses
        _gate_cache_seen_calls['value'] = cache.calls
    if not force and _gate_cache_dirty['count'] < _GATE_CACHE_FLUSH_EVERY:
        return
    try:
        verdicts = {k: [v[0], v[1]] for k, v in cache._cache.items()}
        payload = {'binary': _gate_binary_identity(), 'verdicts': verdicts}
        tmp = path.with_suffix('.json.tmp')
        tmp.write_text(json.dumps(payload, indent=1))
        os.replace(str(tmp), str(path))
        _gate_cache_dirty['count'] = 0
    except Exception as exc:
        print(f'  [gate-cache] persist failed: {exc}', flush=True)


def _pair_gate_tools():
    """The validator's gates, imported lazily so importing config stays cheap
    and a host without an `aro` binary can still import it."""
    import revalidate_corpus as _rc
    if 'catalogs' not in _pair_gate_cache:
        _pair_gate_cache['catalogs'] = _rc.load_catalogs()
        _pair_gate_cache['checks'] = {}
    return _rc, _pair_gate_cache['catalogs']


def validate_pair_aro(pair, mode=None):
    """Ask the runtime about a pair's ```aro blocks before it is written.

    Returns the verdict dict that is stored on the pair as `validation`:
    `valid`, the `aro_version` that said so, and the specific complaints.
    Never raises — a gate that dies on a malformed pair stops a pipeline that
    should merely have dropped one row.
    """
    mode = (mode or PAIR_GATE_MODE)
    if mode == 'off':
        return {'valid': True, 'gate': 'off'}
    try:
        rc, (verbs, vp, qualifier_known) = _pair_gate_tools()
    except Exception as exc:                                   # pragma: no cover
        return {'valid': True, 'gate': f'unavailable: {exc}'}
    cache = None
    if mode != 'static':
        binary = rc.aro_oracle.aro_bin()
        if binary:
            cache = _pair_gate_cache.setdefault(
                'cache', rc.CheckCache(binary))
            _hydrate_gate_cache(cache)
    try:
        verdict = rc.validate_pair(pair, verbs, vp, qualifier_known, cache)
    except Exception as exc:                                   # pragma: no cover
        return {'valid': True, 'gate': f'error: {exc}'}
    verdict['gate'] = mode if cache else f'{mode} (no binary)'
    return verdict


def _pair_gate(pair, notebook_tag=''):
    """True when the pair may be written. Records why, when it may not."""
    if PAIR_GATE_MODE == 'off':
        return True
    verdict = validate_pair_aro(pair)
    prov = pair.get('provenance') or {}
    source = (prov.get('source') or pair.get('source')
              or prov.get('generation_strategy') or pair.get('category')
              or notebook_tag or '?')
    bucket = PAIR_GATE_BY_SOURCE.setdefault(source, _Counter())
    bucket['seen'] += 1
    if verdict.get('valid'):
        bucket['passed'] += 1
        pair['validation'] = verdict
        return True
    import revalidate_corpus as _rc
    reasons = _rc.failure_reasons(verdict) or ['unknown']
    PAIR_GATE_STATS.update(reasons)
    _pair_gate_drops_logged['count'] += 1
    if _pair_gate_drops_logged['count'] <= _PAIR_GATE_DROP_LOG_LIMIT:
        detail = (verdict.get('unknown_verbs') or verdict.get('bad_prepositions')
                  or verdict.get('unknown_qualifiers')
                  or [(verdict.get('check_errors') or [''])[0][:80]])
        tag = f'[{notebook_tag}] ' if notebook_tag else ''
        print(f'  {tag}pair-gate drop ({", ".join(reasons)}): {detail}',
              flush=True)
    return False


def pair_gate_report(reset=False):
    """Per-source pass rates for everything written this run.

    This table is what was missing: the gate ran at one stage, so nobody could
    see that the git pairs failed nine times as often as the curated ones.
    """
    if not PAIR_GATE_BY_SOURCE:
        print('pair-gate: nothing recorded this run '
              f'(mode={PAIR_GATE_MODE})')
        return {}
    print(f'pair-gate ({PAIR_GATE_MODE}) per-source pass rate:')
    print(f'  {"source":<44} {"seen":>7} {"kept":>7} {"pass %":>7}')
    rows = sorted(PAIR_GATE_BY_SOURCE.items(),
                  key=lambda kv: (kv[1]['passed'] / max(1, kv[1]['seen']), kv[0]))
    for source, counts in rows:
        seen, passed = counts['seen'], counts['passed']
        print(f'  {source[:44]:<44} {seen:>7} {passed:>7} '
              f'{100.0 * passed / seen if seen else 0:>6.1f}%')
    if PAIR_GATE_STATS:
        print(f'  drop reasons: {dict(PAIR_GATE_STATS)}')
    snapshot = {s: dict(c) for s, c in PAIR_GATE_BY_SOURCE.items()}
    if reset:
        PAIR_GATE_BY_SOURCE.clear()
        PAIR_GATE_STATS.clear()
        _pair_gate_drops_logged['count'] = 0
    return snapshot


# ── Semantic near-duplicate detection (issue #404) ───────────────────────────

def _dup_token_set(text):
    return set(_re.findall(r'[a-z0-9]+', (text or '').lower()))


def near_duplicate_filter(samples, get_text, get_score=None, threshold=0.92,
                          jaccard_threshold=0.65, use_embeddings=True, label=''):
    """Drop semantic near-duplicates, keeping the highest-scored representative
    per cluster.

    Prefers all-MiniLM sentence embeddings (cosine >= `threshold` = duplicate);
    falls back to token-set Jaccard (>= `jaccard_threshold`) when
    sentence-transformers is unavailable. Greedy: samples are visited in
    score-descending order and kept only if not too similar to anything
    already kept — so the best sample of each cluster survives.

    Returns (kept_samples, n_dropped). Original relative order is preserved.
    """
    n = len(samples)
    if n <= 1:
        return list(samples), 0
    texts = [get_text(s) or '' for s in samples]
    scores = [(get_score(s) if get_score else 1.0) for s in samples]
    order = sorted(range(n), key=lambda i: (-scores[i], i))

    emb = None
    if use_embeddings:
        try:
            from sentence_transformers import SentenceTransformer
            import numpy as np
            _st_model = SentenceTransformer('all-MiniLM-L6-v2')
            emb = np.asarray(_st_model.encode(
                texts, normalize_embeddings=True, show_progress_bar=False))
        except Exception as e:
            print(f'  near-dup: embeddings unavailable ({type(e).__name__}) — '
                  f'token-overlap fallback', flush=True)
            emb = None

    kept_flags = [False] * n
    dropped = 0

    if emb is not None:
        import numpy as np
        kept_matrix = np.empty((n, emb.shape[1]), dtype=emb.dtype)
        k = 0
        for i in order:
            v = emb[i]
            if k and float(np.max(kept_matrix[:k] @ v)) >= threshold:
                dropped += 1
                continue
            kept_matrix[k] = v
            k += 1
            kept_flags[i] = True
    else:
        token_sets = [_dup_token_set(t) for t in texts]
        index = {}  # token -> list of kept indices
        for i in order:
            toks = token_sets[i]
            if not toks:
                kept_flags[i] = True
                continue
            cand = _Counter()
            for t in toks:
                for j in index.get(t, ()):
                    cand[j] += 1
            is_dup = False
            for j, shared in cand.most_common(20):
                union = len(toks | token_sets[j])
                if union and shared / union >= jaccard_threshold:
                    is_dup = True
                    break
            if is_dup:
                dropped += 1
                continue
            kept_flags[i] = True
            for t in toks:
                index.setdefault(t, []).append(i)

    kept = [s for s, keep in zip(samples, kept_flags) if keep]
    if label:
        print(f'  near-dup [{label}]: {n} → {len(kept)} (dropped {dropped})',
              flush=True)
    return kept, dropped


# ── Per-source quality scores and soft weighting (issue #407) ────────────────
# Curated sources score 1.0; mined/noisy sources score lower. NB16 uses these
# for soft down-weighting instead of hard caps, and can blend in pass rates
# derived from NB15 validation results.

SOURCE_QUALITY_SCORES = {
    # curated, deterministic, or hand-verified
    'example':                1.0,
    'actions_usage':          1.0,
    'actions_explain':        1.0,
    'actions_which':          1.0,
    'actions_context_static': 1.0,
    'error_pattern':          1.0,
    'proposal':               0.95,
    'comment':                0.95,
    # book-grounded / validated LLM generations
    'book':                   0.9,
    'aro_by_example':         0.9,
    'actions_alias':          0.9,
    'actions_context':        0.85,
    'repair':                 0.85,
    'book_qa':                0.8,
    'wiki':                   0.8,
    'synthetic':              0.8,
    # mined / mutated — noisiest sources
    'mutation':               0.75,
    'recombination':          0.75,
    'readme':                 0.7,
    'external_repo':          0.7,
    'readme_to_code':         0.7,
    # Mined from git history (GitLab #781). Real code, but the answer side is
    # a commit message and a diff, which is the weakest supervision in the
    # mixture; it was 36% of the corpus scoring the 0.8 default because every
    # row carried its own `path@sha` as its source and no two rows shared one.
    'git':                    0.6,
}
DEFAULT_SOURCE_QUALITY = 0.8

# Per-source ceilings, counted on the family rather than the tag (GitLab
# #781). The share knobs below act on a source's share of the train set, which
# only works when a source is one name: git-mined pairs were three thousand
# distinct sources of one row each, so the 0.30 soft cap never saw the 36%.
SOURCE_CAPS = {
    'git': 1200,
}
DEFAULT_SOURCE_CAP = None

# Assembly-time policy knobs (used by NB16)
AUTO_WRAP_MAX_SHARE   = 0.35   # max share of code_generation pairs that may be auto-wrapped (issue #380)
SOURCE_SOFT_CAP_SHARE = 0.30   # sources above this share get soft down-weighted
SOURCE_SHARE_FLAG     = 0.40   # flag any source above this share of the train set


_GIT_SOURCE_RE = _re.compile(r'\.aro@[0-9a-f]{6,40}$', _re.IGNORECASE)


def source_family(source):
    """The one name a source tag belongs to.

    Share caps and quality scores are computed per source, so a stage that
    tags every row with its own file path and SHA is not one source at 36% of
    the corpus but three thousand sources of one row each — and no cap ever
    fires. `path.aro@<sha>` is the git miner; a bare absolute path is NB14's
    comment extraction.
    """
    src = (source or '').strip()
    if not src:
        return 'unknown'
    if _GIT_SOURCE_RE.search(src):
        return 'git'
    if src.startswith('/') or src.endswith('.aro'):
        return 'comment'
    return src.split(':')[0].strip().lower()


def source_quality_score(source, notebook=None):
    """Quality score in (0, 1] for a pair's `source` tag."""
    family = source_family(source)
    if family == 'unknown':
        return DEFAULT_SOURCE_QUALITY
    if family == 'comment':
        # NB14 comment pairs carry a file path as source — hand-written code.
        return SOURCE_QUALITY_SCORES.get('comment', 0.95)
    return SOURCE_QUALITY_SCORES.get(family, DEFAULT_SOURCE_QUALITY)


def source_cap(source):
    """How many pairs of this source's family the dataset will take, or None."""
    return SOURCE_CAPS.get(source_family(source), DEFAULT_SOURCE_CAP)


def derive_source_quality_from_validation(validated_samples, min_count=20):
    """Auto-derive per-source-prefix pass rates from NB15's all_samples.jsonl
    records. Returns {source_prefix: pass_rate} for prefixes with at least
    `min_count` samples (fewer = too noisy to trust)."""
    totals, passed = _Counter(), _Counter()
    for s in validated_samples:
        prefix = (s.get('source') or 'unknown').split(':')[0].strip().lower()
        totals[prefix] += 1
        if s.get('valid') is True:
            passed[prefix] += 1
    return {p: passed[p] / totals[p] for p in totals if totals[p] >= min_count}


# ── Generation-failure feedback loop (issue #396) ─────────────────────────────
# When NB07/NB10 generation fails `aro check` / `aro run`, the failure is no
# longer thrown away: each one is categorized and appended to
# GENERATION_FAILURES_FILE. On the next pipeline run, NB06 reads this file and
# turns the most common *novel* error classes (classes not already covered by
# its static ERROR_PATTERNS) into wrong-code → fixed-code correction pairs.

GENERATION_FAILURES_FILE = DATA_ROOT / 'generation_failures.jsonl'

# (category, substring-or-regex patterns). First match wins. Categories that
# overlap the static NB06 ERROR_PATTERNS carry static_covered=True so the
# feedback loop can focus on genuinely novel error classes.
_ERROR_CATEGORY_PATTERNS = [
    ('string_concat_plus',       [r"Expected '?'?>'?, but got \+", r'\+\+ .*concat', r"got '\+'"], True),
    ('rebind_variable',          [r'Cannot rebind variable', r'rebind'], True),
    ('reserved_prefix',          [r"Reserved prefix", r"reserved prefix"], True),
    ('wrong_preposition',        [r'Expected preposition'], True),
    ('expr_in_angle_brackets',   [r"Expected '>', but got"], True),
    ('dot_in_angle_brackets',    [r"Expected '>'.*got \."], True),
    ('double_equals',            [r"got =="], True),
    ('where_misuse',             [r'Expected identifier, but got where', r"'where'"], True),
    ('invalid_verb',             [r'Expected action verb', r'Unknown action', r'unknown verb'], True),
    ('missing_application_start', [r'Entry point not found', r'Application-Start'], True),
    ('multiple_application_start', [r'[Mm]ultiple Application-Start'], False),
    ('missing_period',           [r"Expected '\.'"], False),
    ('unexpected_token',         [r'[Uu]nexpected token'], False),
    ('unknown_qualifier',        [r'[Uu]nknown qualifier', r'qualifier'], False),
    ('symbol_not_found',         [r'Symbol .* not found', r'SymbolLookupError', r'[Uu]ndefined symbol'], False),
    ('runtime_crash',            [r'Fatal error', r'[Cc]rashed', r'non-zero exit'], False),
    ('timeout',                  [r'^timeout$', r'TIMEOUT'], False),
    ('no_aro_block',             [r'No ```aro``` block'], False),
    ('comment_heavy',            [r'comment lines'], False),
    ('semantic_misalignment',    [r'does not address the original', r'semantic'], False),
]


def categorize_aro_error(error_text: str) -> str:
    """Map an `aro check`/`aro run` stderr string to a stable error category."""
    text = (error_text or '').strip()
    if not text:
        return 'empty_error'
    for category, patterns, _static in _ERROR_CATEGORY_PATTERNS:
        for pat in patterns:
            if _re.search(pat, text):
                return category
    return 'uncategorized'


def error_category_is_static(category: str) -> bool:
    """True when the category is already covered by NB06's static ERROR_PATTERNS."""
    for cat, _patterns, static in _ERROR_CATEGORY_PATTERNS:
        if cat == category:
            return static
    return False


def record_generation_failure(notebook_tag: str, task_type: str,
                              instruction: str, code: str, error: str,
                              phase: str = 'check') -> str:
    """Append one failed generation to GENERATION_FAILURES_FILE.

    `phase` is 'check' (aro check failed) or 'run' (aro run failed).
    Returns the assigned error category. Best-effort: any I/O problem is
    swallowed so a broken failure log can never break generation itself.
    """
    category = categorize_aro_error(error)
    rec = {
        'notebook':    notebook_tag,
        'task_type':   task_type,
        'phase':       phase,
        'category':    category,
        'instruction': (instruction or '')[:1500],
        'code':        (code or '')[:3000],
        'error':       (error or '')[:600],
    }
    try:
        GENERATION_FAILURES_FILE.parent.mkdir(parents=True, exist_ok=True)
        with open(GENERATION_FAILURES_FILE, 'a') as f:
            f.write(json.dumps(rec) + '\n')
    except Exception as e:  # pragma: no cover - diagnostics only
        sys.stderr.write(f'[config] Warning: could not record generation failure: {e}\n')
    return category


def load_generation_failures() -> list[dict]:
    """Load all recorded generation failures (may be empty)."""
    failures = []
    if not GENERATION_FAILURES_FILE.exists():
        return failures
    with open(GENERATION_FAILURES_FILE) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                failures.append(json.loads(line))
            except Exception:
                pass
    return failures


def summarize_generation_failures(failures=None, top_n: int = 15) -> list[dict]:
    """Aggregate failures by category. Returns a list of
    {category, count, novel, example} dicts sorted by count desc.
    `example` is one representative failure (code + error) per category."""
    from collections import Counter as _C
    failures = failures if failures is not None else load_generation_failures()
    counts = _C(f.get('category', 'uncategorized') for f in failures)
    summary = []
    for category, count in counts.most_common(top_n):
        example = next(
            (f for f in failures
             if f.get('category') == category and f.get('code') and f.get('error')),
            None,
        )
        summary.append({
            'category': category,
            'count':    count,
            'novel':    not error_category_is_static(category),
            'example':  example,
        })
    return summary


# ── `aro ask` tool inventory extraction (issue #397) ──────────────────────────
# NB11 trains function calling against the REAL `aro ask` toolset. The source
# of truth is the Swift sources under Sources/AROAsk/ — every tool is declared
# as an AskToolDescriptor(name:, description:, parameters:) where parameters
# is a JSON-schema literal built from JSONValue .object/.array/.string nodes.
# This extractor parses those literals at pipeline runtime so the training
# data can never drift from the shipped tool inventory.

_ASK_TOOL_SOURCE_DIRS = ('Sources/AROAsk/Tools', 'Sources/AROAsk/Retrieval')


def _swift_balanced_block(text: str, open_idx: int) -> str:
    """Return the text of a balanced [...] block starting at text[open_idx]=='['.
    String-literal aware (Swift double-quoted strings with backslash escapes)."""
    assert text[open_idx] == '['
    depth = 0
    in_string = False
    escape = False
    for i in range(open_idx, len(text)):
        ch = text[i]
        if escape:
            escape = False
            continue
        if ch == '\\' and in_string:
            escape = True
            continue
        if ch == '"':
            in_string = not in_string
            continue
        if in_string:
            continue
        if ch == '[':
            depth += 1
        elif ch == ']':
            depth -= 1
            if depth == 0:
                return text[open_idx:i + 1]
    raise ValueError('unbalanced bracket block in Swift source')


def _swift_top_level_keys(block: str) -> list[tuple[str, int]]:
    """Given a `[ "key": value, ... ]` block, return [(key, position)] for keys
    at depth 1 only (nested object keys are ignored)."""
    keys = []
    depth = 0
    in_string = False
    escape = False
    string_start = None
    i = 0
    while i < len(block):
        ch = block[i]
        if escape:
            escape = False
        elif ch == '\\' and in_string:
            escape = True
        elif ch == '"':
            if in_string:
                # closing quote — is this a key at depth 1?
                if depth == 1:
                    j = i + 1
                    while j < len(block) and block[j] in ' \t\n':
                        j += 1
                    if j < len(block) and block[j] == ':':
                        keys.append((block[string_start + 1:i], string_start))
                in_string = False
            else:
                in_string = True
                string_start = i
        elif not in_string:
            if ch == '[':
                depth += 1
            elif ch == ']':
                depth -= 1
        i += 1
    return keys


def _swift_value_after_key(block: str, key_pos: int) -> str:
    """Return the raw value text following the `"key":` at key_pos in block."""
    colon = block.index(':', key_pos + 1)
    rest = block[colon + 1:]
    open_rel = rest.find('[')
    if open_rel == -1:
        # scalar value — up to next comma at this level (best effort)
        return rest.split(',', 1)[0].strip()
    inner = _swift_balanced_block(rest, open_rel)
    return rest[:open_rel] + inner


def _parse_parameters_block(params_block: str) -> tuple[list[str], list[str]]:
    """Parse a JSONValue `.object([ ... ])` parameters literal.
    Returns (property_names, required_names) at the TOP level of the schema."""
    props: list[str] = []
    required: list[str] = []
    for key, pos in _swift_top_level_keys(params_block):
        if key == 'properties':
            value = _swift_value_after_key(params_block, pos)
            open_idx = value.find('[')
            if open_idx != -1:
                inner = _swift_balanced_block(value, open_idx)
                props = [k for k, _ in _swift_top_level_keys(inner)]
        elif key == 'required':
            value = _swift_value_after_key(params_block, pos)
            required = _re.findall(r'\.string\("([^"]+)"\)', value)
    return props, required


def _parse_tool_parameter_schema(block: str) -> tuple[list[str], list[str]]:
    """Parse a `ToolParameterSchema([ .required(...), .optional(...), ... ])`
    array literal (the text of the `[...]` block, brackets included).

    Returns (property_names, required_names) for the TOP-LEVEL parameters
    only. Parameters nested inside `.object([...])` / `.array(of:)` /
    `.enumeration([...])` values are ignored — they belong to a compound
    type, not the tool's argument list.
    """
    props: list[str] = []
    required: list[str] = []
    depth = 0            # nesting depth of `[` brackets within the block
    in_string = False
    escape = False
    i, n = 0, len(block)
    while i < n:
        ch = block[i]
        if escape:
            escape = False
            i += 1
            continue
        if ch == '\\' and in_string:
            escape = True
            i += 1
            continue
        if ch == '"':
            in_string = not in_string
            i += 1
            continue
        if in_string:
            i += 1
            continue
        if ch == '[':
            depth += 1
            i += 1
            continue
        if ch == ']':
            depth -= 1
            i += 1
            continue
        # Only `.required(` / `.optional(` at the outer array level (depth 1)
        # are the tool's own parameters; nested ones sit at depth >= 2.
        if depth == 1 and ch == '.':
            matched = False
            for kind, is_req in (('required', True), ('optional', False)):
                token = '.' + kind + '('
                if block.startswith(token, i):
                    m = _re.search(r'\s*"((?:[^"\\]|\\.)*)"', block[i + len(token):])
                    if m:
                        name = m.group(1)
                        props.append(name)
                        if is_req:
                            required.append(name)
                    i += len(token)
                    matched = True
                    break
            if matched:
                continue
        i += 1
    return props, required


def extract_ask_tools(aro_root=None) -> list[dict]:
    """Extract the real `aro ask` tool inventory from the Swift sources.

    Returns a list of dicts:
        {'name': str, 'description': str, 'params': [str],
         'required': [str], 'source_file': str}
    where `params` uses the NB11 convention of a trailing '?' for optional
    parameters (e.g. ['path', 'offset?', 'limit?']).

    Raises RuntimeError if no tool descriptors can be found — the training
    notebook must fail loudly rather than silently train on a stale copy.
    """
    root = Path(aro_root) if aro_root else ARO_ROOT
    swift_files = []
    for rel in _ASK_TOOL_SOURCE_DIRS:
        d = root / rel
        if d.is_dir():
            swift_files.extend(sorted(d.glob('*.swift')))
    if not swift_files:
        raise RuntimeError(
            f'aro ask tool sources not found under {root} '
            f'(looked in {", ".join(_ASK_TOOL_SOURCE_DIRS)})'
        )

    tools: list[dict] = []
    for path in swift_files:
        text = path.read_text(errors='replace')

        # Positions of named JSONValue parameter declarations, e.g.
        #   let params: JSONValue = .object([ ... ])
        decl_positions: list[tuple[int, str, int]] = []  # (pos, name, block_open_idx)
        for m in _re.finditer(r'let\s+(\w+)\s*:\s*JSONValue\s*=\s*\.object\(\s*\[', text):
            decl_positions.append((m.start(), m.group(1), m.end() - 1))

        descriptor_positions = [m.start() for m in _re.finditer(r'AskToolDescriptor\(', text)]
        for idx, pos in enumerate(descriptor_positions):
            end = descriptor_positions[idx + 1] if idx + 1 < len(descriptor_positions) else len(text)
            chunk = text[pos:end]

            name_m = _re.search(r'name:\s*"([^"]+)"', chunk)
            if not name_m:
                continue
            name = name_m.group(1)
            desc_m = _re.search(r'description:\s*"((?:[^"\\]|\\.)*)"', chunk)
            description = desc_m.group(1).replace('\\"', '"') if desc_m else ''

            props: list[str] = []
            required: list[str] = []
            # Current form (#357): `schema: ToolParameterSchema([ .required(…) ])`
            # or `schema: .empty` for zero-argument tools.
            schema_m = _re.search(r'schema:\s*ToolParameterSchema\(\s*\[', chunk)
            inline_m = _re.search(r'parameters:\s*\.object\(\s*\[', chunk)
            if schema_m:
                block = _swift_balanced_block(chunk, schema_m.end() - 1)
                props, required = _parse_tool_parameter_schema(block)
            elif _re.search(r'schema:\s*\.empty\b', chunk):
                props, required = [], []
            # Legacy form: `parameters: .object([ … ])` JSON literal.
            elif inline_m:
                block = _swift_balanced_block(chunk, inline_m.end() - 1)
                props, required = _parse_parameters_block(block)
            else:
                ref_m = _re.search(r'parameters:\s*(\w+)', chunk)
                if ref_m:
                    ref = ref_m.group(1)
                    candidates = [d for d in decl_positions if d[1] == ref and d[0] < pos]
                    if candidates:
                        _dpos, _dname, open_idx = candidates[-1]
                        block = _swift_balanced_block(text, open_idx)
                        props, required = _parse_parameters_block(block)

            params = [p if p in required else f'{p}?' for p in props]
            # required-first, then optional, preserving declaration order within each
            params.sort(key=lambda p: p.endswith('?'))
            tools.append({
                'name':        name,
                'description': description,
                'params':      params,
                'required':    required,
                'source_file': str(path.relative_to(root)),
            })

    if not tools:
        raise RuntimeError(
            f'No AskToolDescriptor definitions found in {len(swift_files)} Swift '
            f'files under {root} — the `aro ask` tool inventory could not be '
            f'extracted. Refusing to fall back silently.'
        )

    # Deduplicate by name (keep first occurrence) and sort for stable output.
    seen: dict[str, dict] = {}
    for t in tools:
        seen.setdefault(t['name'], t)
    return sorted(seen.values(), key=lambda t: t['name'])
