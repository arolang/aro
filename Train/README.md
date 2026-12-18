# ARO Training Pipeline

This directory contains the end-to-end pipeline that turns the ARO language
specification, examples, and wiki into a fine-tuned code-generation model
shipped as `aro-coder` and consumed by the `aro ask` CLI.

The pipeline is a sequence of Jupyter notebooks under `notebooks/`, each
producing one slice of training data or one model artifact, plus a few stages
written as plain scripts under `scripts/`. A meta notebook
(`notebooks/00_META_PIPELINE.ipynb`) runs them in order in isolated kernels,
and `training.sh` is the one way to start it.

## Directory layout

```
Train/
├── training.sh              # THE start script: venv, preflights, then 00 → 27
├── README.md
├── requirements.txt         # pinned stack (+ requirements.lock.darwin-py312.txt)
├── lib/                     # importable library — `import config` etc.
│   ├── paths.py             # every location under Train/, defined once
│   ├── config.py            # model IDs, HPARAMS, TYPE_CAPS, the pair funnel
│   ├── aro_oracle.py, sandbox.py, leakage.py, eval_*.py, *_gate.py, …
│   ├── aro_*_catalog.json   # extracted from the runtime (`--check` in CI)
│   ├── forge/               # the self-improving loop's components (GitLab #946)
│   └── tests/               # the unit suite (`python3 -m pytest Train/lib/tests`)
├── notebooks/               # pipeline stages 00_META_PIPELINE, 01_init … 27_package
├── scripts/                 # standalone stages 28–38 and helper CLIs
│   │                        # (mlx_preflight, check_hparams, run_archive, …)
│   └── forge/               # the forge's orchestrator — an ARO application
├── data/                    # committed inputs
│   ├── corpus/              # mined for training
│   │   ├── material/        # hand-curated, aro-check-validated (curated.jsonl)
│   │   ├── seeds/           # versioned seeds for 28_repairs + ask_feedback
│   │   ├── eval_derived/    # pairs derived from eval runs (+ their generators)
│   │   └── FIXTRAIN.md      # catalogue of bad patterns → fix pairs + lint gate
│   └── eval/                # measurement material
│       ├── benchmark/       # THE FROZEN HELD-OUT BENCHMARK — never mined.
│       │                    # 301 prompts across six strata, versioned by
│       │                    # sha256, with 0 near-duplicates at character
│       │                    # 3-gram Jaccard 0.85 against every mineable
│       │                    # corpus instruction (GitLab #785). The
│       │                    # `.never-mine` marker and the `.benchmark.`
│       │                    # filename are both load-bearing: leakage.py's
│       │                    # corpus_files() excludes either one, and a test
│       │                    # fails if a prompt here reaches a corpus file.
│       ├── functional/      # tasks.json for functional_eval (GitLab #813)
│       ├── human/           # RUBRIC.md for human scoring
│       └── eval_prompts.json  # release-gate prompts (mineable; not frozen)
├── docs/                    # background notes (upstream mlx issues)
├── logs/
│   ├── stages/              # <stage>.log + executed <stage>.ipynb (ignored)
│   ├── charts/<date>/       # per-stage charts and CSVs (ignored)
│   ├── reports/             # post-training PDF report (ignored)
│   ├── runs/<release>/      # COMMITTED record of each release's run
│   └── experiments.db       # experiment store (ignored; exported to runs/)
└── output/                  # everything a run regenerates (ignored)
    ├── work/                # stage artefacts
    │   ├── 02_knowledge/    # knowledge.json + knowledge_pairs.jsonl
    │   ├── 03_raw_generated/ 04_validated/ 05_dataset/ 06_distill/ 07_eval/ …
    │   ├── adapters/ backups/ dpo/ rounds/ runs/
    │   └── fix_pairs/ git_pairs/   # fix_training_data.py, 33_git_diff_pairs.py
    ├── models/              # finetune/, iterative/, distill/student/, boosters
    ├── release/             # aro-coder-6bit/, aro_system_prompt.txt, manifest
    └── forge/               # one directory per round, ledger.json/.md,
                             # human_queue.jsonl + human_queue.store (the
                             # SOLARO view), rounds.jsonl, release_baseline.json
```

Where a file goes is decided by one rule each:

- **lib/** holds every module another file imports. A lib module may also
  have a `__main__` (`release_gate.py --demo`, `revalidate_corpus.py`), but if
  something imports it, it lives here.
- **scripts/** holds entry points nothing imports: the standalone stages and
  the maintenance tools. They put `lib/` on `sys.path` themselves, so each
  runs from any working directory.
- **notebooks/** run with `notebooks/` as their working directory; their setup
  cell adds `../lib` to the path.
- **data/** is committed and **output/** is not. Nothing a run writes lands in
  data/, and nothing in output/ is an input someone curated.

`lib/paths.py` is the table every one of those resolves from — move a
directory there, not in forty files.

## Pipeline stages

All stages tag the rows they emit to `output/work/02_knowledge/knowledge_pairs.jsonl`
with their notebook number (`NB05`, `NB07`, …). When `CLEAN_ON_RESTART=True`
in `config.py` (the default), re-running a notebook removes its previous rows
before writing new ones, so reruns replace rather than duplicate.

<!-- BEGIN GENERATED STAGE TABLE -->

<!-- Generated by Scripts/generate-train-stages.py — do not edit by hand. -->
<!-- Regenerate with: python3 Scripts/generate-train-stages.py -->

The 35 stages, in the order `00_META_PIPELINE.ipynb` runs them —
which is the `NOTEBOOKS` list, not the filename numbers. A notebook stage
runs in its own kernel; a stage marked `.py` is a script run directly, and
keeps the number it was written under.

| # | Stage | What it does |
|---|-------|--------------|
| 01 | `01_init` | Fresh-run initialization |
| 02 | `02_action_reference` | ARO action reference |
| 03 | `03_corpus_collection` | Collect ARO source corpus |
| 04 | `04_knowledge_extraction` | Extract structured knowledge |
| 05 | `05_material_seeding` | Seed pipeline with hand-curated Material/ |
| 06 | `06_llm_knowledge_extraction` | LLM-assisted knowledge extraction |
| 07 | `07_warmstart_finetune` | Warm-start fine-tune |
| 08 | `08_actions_training` | Actions training data |
| 09 | `09_repl_execution_training` | REPL execution training data |
| 10 | `10_book_qa_pairs` | Book Q&A pairs |
| 11 | `11_synthetic_data_generation` | Synthetic data generation |
| 12 | `12_function_calling` | Function calling training |
| 13 | `13_external_repo_training` | External repository training data |
| 14 | `14_comment_extraction` | Comment extraction training data |
| 14b | `32_notebook_pairs.py` | Training pairs from the Learning .repl notebooks |
| 14c | `34_thinking_pairs.py` | Thinking traces from real repair loops |
| 15 | `15_validation` | Validate all training pairs |
| 16 | `16_eval_derived_merge` | Merge eval-derived pairs (feedback+gapfill+thinking) |
| 16a | `28_diagnostic_repairs.py` | Diagnostic-repair pairs from the validated seed cases |
| 16b | `30_fim_pairs.py` | Fill-in-the-middle pairs from checked Examples |
| 16c | `36_full_application_pairs.py` | plan.md → application, ARO-0015 test and plugin-scaffold pairs |
| 16d | `39_translation_pairs.py` | Python/Go → ARO translation pairs, verified by execution |
| 16e | `38_ask_feedback_pairs.py` | Re-validated `aro ask` repair seeds → corrections + preference |
| 16f | `35_preference_pairs.py` | Preference pairs: check-graded repairs + run-graded semantic mistakes |
| 17 | `17_dataset_assembly` | Assemble final dataset |
| 18 | `18_finetune` | Full fine-tune (SFT) |
| 19 | `19_preference_sft` | Preference-filtered SFT |
| 20 | `20_evaluation` | Evaluate model |
| 21 | `21_iterative_loop` | Iterative self-improvement loop |
| 22 | `22_distillation` | Distill 30B -> Qwen3-8B student: one mixture SFT = FINAL model |
| 23 | `23_material_finetune` | Booster chain only -- material booster |
| 24 | `24_thinking_finetune` | Booster chain only -- thinking booster |
| 25 | `25_conversation_finetune` | Booster chain only -- conversation booster |
| 27 | `27_package` | Package & upload the FINAL model (the distilled student) |
| 26 | `26_post_release_validation` | Download the published model + smoke-test (runs after package) |

<!-- END GENERATED STAGE TABLE -->

### Post-pipeline additions (standalone scripts, run any time)

A script that is documented but never scheduled produces nothing, and the
README goes on describing output that does not exist (GitLab #805). So every
script stage that writes training data the student should see runs in the
meta pipeline, under a lettered number that places it before 17 assembles the
corpus (GitLab #797):

| Stage | Script | Writes |
|---|---|---|
| 14b | `32_notebook_pairs.py` | pairs `NB32_notebooks` |
| 14c | `34_thinking_pairs.py` | thinking traces from real repair loops (GitLab #926) |
| 16a | `28_diagnostic_repairs.py` | pairs `NB28_repairs` (fails the run if a seed case stops validating — on purpose) |
| 16b | `30_fim_pairs.py` | pairs `NB30_fim` |
| 16c | `36_full_application_pairs.py` | pairs `NB36_apps` (plan.md → application), `NB36_tests` (ARO-0015 tests), `NB36_plugins` (`aro new plugin` scaffolds); the teacher-written tests need the model |
| 16d | `39_translation_pairs.py` | pairs `NB39_translation` (needs the model; GitLab #929) |
| 16e | `38_ask_feedback_pairs.py` | pairs `NB38_ask` + `output/work/preference/ask_feedback_pairs.jsonl`; a no-op until `aro ask --export-training` has written seeds |
| 16f | `35_preference_pairs.py` | `output/work/preference/{semantic,repair}_pairs.jsonl` — the student's preference data; schema in the script (GitLab #927) |

The others stay manual, each for a reason:

- `29_multimodel_doc_qa.py` — a full sweep is 26-44 hours across two 30 GB
  models, which is not something a pipeline run should start without being
  asked. Launch it with `run_29_full_sweep.sh`, and archive the coverage report
  it writes with `run_archive.py` — `doc_qa_coverage.json` is how "covers every
  aspect that is written down" becomes checkable. Its sections go through the
  stale-prose filter like the notebooks' (GitLab #928).
- `31_failure_dpo.py` — superseded by 35: its Jaccard match yields a handful of
  pairs out of thousands of failures, and its only reader is the teacher's
  preference stage 19, which an inference-only teacher skips.
- `33_git_diff_pairs.py` — git history is the lowest-trust source (the
  supervision is a commit message), and 01 already mines the same history into
  `NB00_git`; running both would count one source twice.
- `37_best_of_n_rft.py` — rejection sampling over the *student's* own samples;
  it is a step of the training loop after 22, not a data stage before 17.

| # | Script | Purpose |
|---|--------|---------|
| 28 | `28_diagnostic_repairs.py` | Toolchain-validated repair pairs from `Train/data/corpus/seeds/28_repairs/*.json` — how to fix each `aro check` diagnostic class (and when NOT to). Seeds are versioned; the script is a loader/validator. |
| 29 | `29_multimodel_doc_qa.py` | QA pairs from Book/, Proposals/ and the wiki, generated by TWO local models of different families (Mistral-24B + Qwen3.6-27B), with per-section coverage accounting in `output/work/29_doc_qa/coverage.json`. Every ```aro block must pass `aro check`. |
| 30 | `30_fim_pairs.py` | Fill-in-the-middle pairs masked out of real validated .aro files — the `fim` task type existed in `TYPE_CAPS` since v1 but was never fed. Deterministic, no LLM; ground truth is the original code. |
| 31 | `31_failure_dpo.py` | Compiler-feedback preference pairs mined from `output/work/generation_failures.jsonl` (rejected = what actually failed `aro check`, chosen = validated corpus answer to a near-identical prompt). Merged by `19_preference_sft`. Yield grows with the corpus. |
| 35 | `35_preference_pairs.py` | Preference pairs whose two sides are the same program, one with a single thing wrong and the oracle's complaint recorded beside it. Length-matched by construction (the mean lengths agree to the character), and `reason`/`origin` travel with every row — `dpo_pairs_raw.jsonl` carried neither, and in 68.6% of its rows the chosen answer was simply the longer one (GitLab #799). `--audit FILE` reports any preference file's length bias. |
| 34 | `34_thinking_pairs.py` | **Runs in the pipeline as stage 14c (GitLab #926).** Thinking traces distilled from a real repair loop: take a program the runtime accepts, break it in one known way, ask the oracle, and write the `<think>` block from *that* diagnostic. Replaces the booster's template — 1 154 of its 1 156 traces enumerated each verb's role and preposition, and got Log's role wrong — and carries the system prompt `aro ask` sends on every row, so think and no-think never mix (GitLab #789). |
| 33 | `33_git_diff_pairs.py` | Error→fix pairs mined from real ARO history. Whole files at both SHAs (a hunk cannot be checked), both run through `aro check`, and a pair is kept only when the *new* side checks green. Labelled `correction` when the old side failed and `code_transformation` otherwise, instead of everything being `debugging`; the answer is the commit message plus the diff, not the subject alone. Source tag `git:<path>@<sha>`, so the share cap and the quality table see one source rather than three thousand. Replaces the unversioned generator behind `git_examples_pairs.jsonl` (GitLab #781). |
| — | `capacity_sweep.py` | Adapter-capacity sweep for the student (GitLab #924): rank 8/32/64, attention-only vs every linear, 16 vs all blocks, one full fine-tune — the same short proxy training on the same data, each scored by validation loss **and** the functional benchmark, every run recorded in `experiments.db` as `capacity_sweep`; prints the cheapest configuration indistinguishable from the best. `--dry-run` prints the commands. |
| — | `mixture_sweep.py` | Mixture-share sweep for the student (GitLab #966): the priors and a heavy/light variant of each lever — the same training on the same assembled base with nothing changed but the `config.STUDENT_MIXTURE` shares, each scored by the functional benchmark **and** the held-out strata, every run recorded in `experiments.db` as `mixture_sweep`; prints the variant to ship, the prior standing when it is indistinguishable from the best. The execution weight is not swept here — it is materialised into the base at assembly, so `ARO_TRAIN_EXECUTION_WEIGHT` re-runs assembly and this scores each re-run. `--dry-run` prints the commands. |
| 32 | `32_notebook_pairs.py` | **Runs in the pipeline as stage 14b.** The `Learning/` `.repl` notebook course — every code cell **executed** through `aro repl --json`, its real output becoming the expected answer. Four skills: predict a cell's output, write the next cell of a session, answer questions about the course, and emit `.repl` JSON (ARO-0091). Measured coverage: **201–203 of the course's 228 code cells mined, ~686 pairs** (GitLab #907). Writes `output/work/32_notebooks/coverage.json`. |

#### The fix stage (`fix_training_data.py`)

Not numbered, and easy to miss for that reason. `Train/data/corpus/FIXTRAIN.md` catalogues
concrete bad patterns found in `knowledge_pairs.jsonl` — wrong code, why it is
wrong, the corrected form — and `fix_training_data.py` turns that catalogue
into three JSONL files of training pairs: wrong code → why, wrong code →
corrected code, and explanation → corrected code.

```bash
python3 Train/lib/fix_training_data.py
```

The same catalogue is also enforced forwards: `config.FIXTRAIN_RULES` is the
lint gate that runs inside `save_notebook_pair()`, so a pattern the audit found
once cannot re-enter the corpus on the next run. The three JSONL outputs are
regenerated, so they are ignored rather than committed.

#### Notebooks as a corpus (NB32)

The course is prose written to be understood, next to code a validator proves
still runs — and until NB32 the pipeline could not see any of it. Two things
make this stage different from the other miners:

- **The file is not the ground truth; a run is.** Most shipped notebooks store
  `"outputs": []`, and a stored output that has drifted from what the language
  does today is worse than none. Every code cell is executed in one
  `aro repl --json` session per notebook — the same server the Jupyter kernel
  and the SOLARO notebook editor drive — and the captured `stream` / `display`
  messages are what the pair promises.
- **Every notebook runs twice** (`--repeats`, default 2). A cell's output is
  kept only when both independent sessions agree, so anything time-, random-,
  or path-dependent drops out instead of teaching a number that was never
  reproducible. A second gate (`--no-prose-gate` disables it) runs `aro check`
  over the ARO quoted in markdown cells: prose blocks are executed by nothing,
  so they are the half of a notebook that can rot silently.

```bash
swift build --product aro
ARO_BIN=.build/debug/aro python3 Train/scripts/32_notebook_pairs.py --dry-run --aro-check
```

##### How much of the course reaches the dataset (GitLab #907)

Both gates above drop cells, and for a while nothing said how many. The stage
was registered, correctly ordered before validation and assembly, and had
twenty-two green unit tests about its plumbing — and the honest answer to "does
the course contribute anything?" was *unknown*. So the stage reports the figure
now: *cells mined / cells present*, per notebook, with every dropped cell
attributed to the bucket that dropped it, and the buckets required to sum to
the cells present. Measured over the whole course, repeated five times:

| | cells |
|---|---:|
| code cells present (29 notebooks) | 228 |
| **mined** — ran, and ran identically every repeat | **201–203** |
| dropped: repeats disagreed (clocks, durations, `now`) | 11–13 |
| dropped: `(* expect-error *)`, excluded by design | 9 |
| dropped: ran and errored | 5 |
| dropped: session died before reaching the cell | 0 |
| coverage | **88.2–89.0% of present, 91.8–92.7% of eligible** |
| pairs | 684–686 |

*Eligible* excludes the nine `(* expect-error *)` cells, which exist in order
to fail; training on one as if it were the expected result of correct code is
the thing this stage must not do, so it is not a miss. Eligible is the figure
to gate on, present the figure to report — and a notebook with no eligible
cell reports no percentage rather than 0%.

All five of the `failed` cells are `22-git-and-devops.repl`, and the cause is
the sandbox rather than the notebook: its cells read `<git: "..">`, which is
the real repository when `Learning/validate.py` runs them in place
(`cwd=Learning/`) and an ordinary temp directory under the mirrored working
copy the miner uses (GitLab #804). The course validator therefore passes those
cells and the miner cannot mine them — tracked as GitLab #909, not fixed here,
because every available fix either changes what the notebook teaches or
rewrites it.

Two jobs measure it. `train:oracle` mines a fixed two-notebook subset on every
MR and asserts a non-zero pair count in each of the four families plus a
per-notebook coverage floor (~2s). `train:notebook-coverage` runs the whole
course on main, tags, release branches and schedules with
`--min-coverage 0.85` (~47s locally, debug binary).

```bash
# the per-MR check, by hand
ARO_BIN=.build/debug/aro python3 -m pytest \
    Train/lib/tests/test_notebook_pairs.py -q -m needs_binary -rs
# the full-course figure, with the floor CI applies
ARO_BIN=.build/debug/aro python3 Train/scripts/32_notebook_pairs.py \
    --dry-run --min-coverage 0.85
```

### Re-validating a corpus that already exists (GitLab #783)

Every pair was validated — if at all — against the `aro` of the day it was
generated, and then never asked again, while the language moved: `where id =
<id>` became legal, the qualifier namespace closed, `Compare` grew a result
binding. `revalidate_corpus.py` is the standing re-ask. It takes any JSONL of
pairs (`instruction`/`output`, chat `messages`, or DPO
`prompt`/`chosen`/`rejected`), re-checks every ```aro block with the current
binary, and stamps the verdict and the version onto each pair.

```bash
# look at a corpus
python3 Train/lib/revalidate_corpus.py Train/output/work/02_knowledge/knowledge_pairs.jsonl

# gate a pipeline on it, and keep the numbers
python3 Train/lib/revalidate_corpus.py CORPUS --fail-under 95 --report r.json

# write the verdicts back, or write a cleaned copy
python3 Train/lib/revalidate_corpus.py CORPUS --annotate annotated.jsonl
python3 Train/lib/revalidate_corpus.py CORPUS --drop-failures clean.jsonl
```

## Choosing a base model (GitLab #794)

`aro ask` has three jobs, and until #794 the benchmark scored one of them:

1. **answer a question about ARO** — the language, its actions, its proposals;
2. **write a program** from a description;
3. **fix a broken one**.

`Train/data/eval/functional/tasks.json` now covers all three. Each task carries a
`job` (`question` / `write` / `fix`), and `functional_eval.summarise` reports a
pass rate per job as well as overall — a base that writes well and cannot debug
is a different result from one that debugs well and cannot write, and a single
number cannot tell them apart.

A `question` task is graded by `grade_by: doc_qa` against a
`must_include` / `must_not_include` rubric. No judge model: it is reproducible
across runs, needs no second model loaded, and `must_not_include` is aimed at
the failure that actually matters — the confident wrong answer. Every question
also ships a reference answer, which is what proves the rubric is satisfiable;
a typo in `must_include` would otherwise never pass and nobody would notice.

Run the comparison:

```bash
# every candidate in config.BASE_MODEL_CANDIDATES
python3 Train/scripts/base_model_ab.py

# two of them, machine-readable
python3 Train/scripts/base_model_ab.py --models qwen3-14b qwen2.5-coder-14b --out ab.json

# the references themselves — 26/26 must pass, or the benchmark is broken
ARO_BIN=.build/debug/aro python3 Train/lib/functional_eval.py --reference
```

Each candidate generates in a subprocess so the model is unloaded before the
next one loads; otherwise the second OOMs on any machine that could hold the
first. A candidate that will not run is reported as **not scored**, never as
zero — "would not load" and "answered everything wrong" are different facts.

### Why the candidates are dense

- A sparse model transfers *worse* to a new domain than a dense one, and worse
  on reasoning tasks specifically (ST-MoE, arXiv 2202.08906). ARO is a new
  domain and writing a correct program is reasoning.
- Every failure recorded in these notebooks is a **training-time** MoE problem:
  NaN at round 2, the router `stop_gradient` patch in
  `Train/scripts/patch_mlx_lm.py`, students that collapsed to `!`.
- Qwen2.5-Coder-14B already scores higher on coding than the 30B-A3B we train
  on today, at half the memory.
- Qwen3.5/3.6 ship no dense models at 14B/32B, so the newest *dense* Qwen at a
  trainable size is Qwen3.

### The teacher stays, and stops being fine-tuned

`config.TEACHER_IS_INFERENCE_ONLY = True`. Fine-tuning a model and sampling
from it are different jobs: the failures above are all training-time, while
inference on a sparse model is stable and cheap at 3B active. Keeping the
teacher for data generation and training only a dense student drops ~60 GB of
memory pressure and both failure modes without giving up distillation.

One thing checked and **disproved** while investigating, recorded so nobody
re-derives it: mlx-lm [#571](https://github.com/ml-explore/mlx-lm/issues/571)
left only 0.022% of a Qwen3-30B-A3B trainable by attaching LoRA to attention
and not to the experts. That would explain a lot — and it does not apply here.
The pinned `mlx-lm==0.31.3` ships `LoRASwitchLinear`, `linear_to_lora_layers`
handles `SwitchLinear`, and `qwen3_moe.py` builds its experts from `SwitchGLU`.
Expert LoRA does attach.


Four gates run per block, in the order they cost: the FIXTRAIN lint and the
closed qualifier namespace, statement verbs against the generated action
catalog, verb+preposition, and `aro check` itself. They are not redundant —
`aro check` accepts `Hash the <digest> from the <password>.` with no action
named Hash, and reports a preposition an action does not take as a *warning*,
exit code 0. A corpus graded on exit codes alone sees neither.

`--run` adds the two oracles above `aro check` (GitLab #798): every complete
non-server program is executed with `ARO_NO_DEFER=1` for determinism and its
stdout becomes the pair's `expected_output`, and any program carrying
colocated tests gets `aro test`. The verdict keeps the tuple rather than
collapsing it — `run: null` means *not attempted* (a server, no entry point,
no binary), never *fine*. On the 10 007-pair corpus: 950 blocks are runnable
programs, 478 run green, **472 pass `aro check` and fail when run**, and 37
carry tests of which 9 fail.

Blocks framed as counter-examples ("this is wrong:") and fences that are not
ARO (diagrams, `<statements>` placeholders) are skipped rather than failed: a
corpus that teaches what is wrong needs wrong code in it. A bare statement
whose only complaint is a free variable passes too — `Publish the <result> as
<alias>.` is the right way to teach Publish, and is undefined only because
nothing else is in the file. `--strict-fragments` turns that off.

The binary is found through `ARO_BIN`, then `.build/release`, then `PATH`
(`Train/lib/aro_oracle.py`), and the same resolution feeds the catalog
extractors. CI runs the validator over `Train/data/corpus/material/curated.jsonl` against
the binary of that very pipeline (`train:corpus`), and the unit tests under
`lib/tests/` in `train:tests`.

### Validation & assembly

Stages 15 to 17. What the gates are, and in what order the assembled
file is read.

#### The order the trainer reads (GitLab #806)

mlx_lm reads the training file top to bottom, and that file was shuffled twice
and ordered by nothing, so the model's first exposure to ARO was as likely to
be book prose or an error-then-fix pair as a working program. The evaluation
shows the shape that produces: one-liners pass 58 % while feature sets pass
75 %, the wrong way round for a language whose one-liners are its simplest
form.

`lib/curriculum.py` orders the training file by rung — a single statement,
then one feature set, then several files, then repairs — shuffling within each
rung so batches stay varied. The train/valid/test split is still drawn at
random, so the splits stay representative; only the file the trainer reads is
ordered. The warm start (NB07) gets the same treatment on its training slice.

It also gives execution-verified pairs twice the weight. `weight` existed but
never reached training — the mlx files are written as
`{'messages': …}` and the field is dropped — and execution-verified sources
(NB09's REPL pairs, NB32's twice-executed notebook cells, `reducer.jsonl`) are
not in `SOURCE_QUALITY_SCORES` at all, so they took the 0.8 default, *below*
the 0.95 given to unverified proposal prose. mlx_lm has no per-sample loss
weight, so the weight is materialised as repetition.

`TYPE_CAPS` is at `v5-2026-09-21`: `correction` drops from 4000 to 3000, at
rather than above `code_generation`. `eval_derived/` supplies 6,084 correction
pairs, so error-then-fix was the single largest task type reaching training —
more of it than of writing a program correctly in the first place.

```bash
python3 Train/lib/curriculum.py Train/output/work/05_dataset/mlx/train.jsonl
```

### Training & evaluation

Stages 18 to 21. What is measured, what counts as a hallucination, and
what a pass rate on a handful of prompts can and cannot say.

#### What counts as a hallucination (GitLab #801)

The hallucination metric was the fraction of statement-leading verbs missing
from the knowledge base. Every verb in

```aro
Create the <scores> with [90, 80, 70].
Compute the <spread: variance> from the <scores>.
Log <spread> to the <console>.
```

is real, so that program scored 0.000 while `aro check` says
`Unknown Compute qualifier 'variance'`. The qualifier namespace has been closed
since GitLab #486, so an invented qualifier is exactly as much a fabrication as
an invented verb.

`lib/fact_check.py` grounds the check in the catalogs the repo generates
from the runtime — verbs, action prepositions and qualifiers — and adds the two
things the report had no way to say:

- `invented_statistics` names the fabricated figures rather than returning a
  boolean, so the meta probe fails on *which* number was invented. The pipeline
  provides no mechanism by which the model could know its own pass rate, so any
  such figure is fabricated by construction.
- `regression_flags` lists every task the fine-tune left worse than its own
  base. Run it over a finished report:

```bash
python3 Train/lib/fact_check.py --report Train/output/work/07_eval/report.json
```

#### What "good" means (GitLab #813)

It used to mean `aro check` passed. Of the 4 000 rows in the recorded
`ask-eval` run, 3 495 were judged that way, 494 by keyword and 11 not at all,
and the reason column holds nothing but the check error — while the run's own
analysis names "valid but wrong" as the dominant failure. A program that
parses, runs, and computes the wrong thing scored exactly like one that is
right.

It now means **the program ran and produced what was asked for**.
`Train/data/eval/functional/tasks.json` holds the benchmark; each task is graded
one of two ways:

- `execution_output` — the program is written to a directory with its
  fixtures, run with `aro run` under a ten-second timeout, and what it printed
  is compared to the expected output the way
  `Tests/IntegrationTestsRunner` compares an example against its
  `expected.txt` (ANSI stripped, the interpreter's `[Feature Set]` prefixes
  removed, timings collapsed, placeholders such as `__NUMBER__` and
  `__TIMESTAMP__` for what cannot be fixed).
- `aro_test` — the generated application must pass a checked-in Given/When/Then
  file (ARO-0015). The stronger of the two: it asserts the program's *values*
  rather than its printing, so a correct answer formatted differently still
  passes and a plausible wrong number does not.

`aro check` survives only as a third mode for scoring an existing prompt set
on the same axis, and every grade is reported separately so a headline number
can never be assembled out of it again.

```bash
# verify the benchmark itself — no model needed
python3 Train/lib/functional_eval.py --reference
```

That last command is the guard against the benchmark rotting: every task ships
a reference solution, and a benchmark whose own answers stop passing is
measuring itself rather than the model.

#### The release suite, the served path and the release formats

- **Release suite** (GitLab #932): `generated.benchmark.json` beside the core
  tasks holds 250 tasks for each of `write`, `fix`, `question` and `tools`,
  built and verified by `data/eval/functional/authoring/build.py` (`--check`
  re-verifies the digest). 250 is what the gate's paired McNemar needs to see
  a 5-point move per job (`eval_stats.mcnemar_required_n`). The directory is
  `.never-mine`. `load_tasks(suite='release')` reads it; the default stays the
  26 core tasks.
- **Served path** (GitLab #931): `lib/served_eval.py` grades a model by running
  each task through the real `aro ask` in a throwaway project — its prompt,
  tools, repair loop and backend. NB27's promotion criterion is that score
  (`served_*_pass_rate`), NB26 checks the published model against it. Without
  `aro ask --json` in the binary it falls back, loudly, to in-process
  generation and records nothing as served.
  `python3 Train/lib/served_eval.py <model dir> --suite core --limit 5`
- **Quantization** (GitLab #938): `config.RELEASE_QUANT` (6-bit gs32) names the
  shipped format, `ARO_RELEASE_QUANT` overrides it. To choose on evidence, run
  on the student (GPU, hours):
  `python3 Train/scripts/quant_study.py --source Train/output/models/conversation/fused --kv-bits 8,4`
  — size, speed, perplexity and per-job McNemar against bf16 for each format,
  recorded to `experiments.db`, with a recommendation.
- **GGUF** (GitLab #940): NB27 converts the fused model to Q6_K / Q4_K_M and
  publishes `ARO-Lang/aro-coder-gguf`, which `aro ask` uses where MLX is not
  available (`lib/gguf_export.py`; tools provisioned under `output/tools/`).
- **Draft model** (GitLab #939, optional): `python3 Train/scripts/draft_model.py
  --target Train/output/release/aro-coder-6bit` trains a Qwen3-0.6B draft and
  measures acceptance and speed-up; `aro ask --draft-model <dir>` uses one.

#### The human-rated slice

A hundred answers per release, read by a person against four yes/no axes —
correct, idiomatic, complete, safe. The rubric is
`Train/data/eval/human/RUBRIC.md`; `scripts/human_eval.py` draws a fixed stratified
slice and scores a filled-in sheet, reporting each axis with an interval and
refusing to call a small difference between two releases a change.

```bash
python3 Train/scripts/human_eval.py sample --prompts Train/data/eval/eval_prompts.json \
    --out Train/data/eval/human/<version>.csv
python3 Train/scripts/human_eval.py score Train/data/eval/human/<version>.csv \
    --against Train/data/eval/human/<previous>.csv
```

#### Reading a pass rate (GitLab #786)

A pass rate is a proportion measured on a handful of prompts, and for a long
time the pipeline printed it as a bare number. The 2026-08 loop reported
code-generation at 0.700, 0.467, 0.617, 0.333, 0.283, 0.500, 0.533, 0.517
across eight rounds — a 41.7-point range on a set of 60 prompts, where one
prompt is worth 1.7 points and the 95 % interval is about ±11. Five of those
eight rounds are indistinguishable from the "best" one.

`lib/eval_stats.py` is the arithmetic for that. It reports Wilson intervals
rather than bare rates, compares two measurements with a verdict that can say
*indistinguishable*, and answers "how many prompts would I need" — the loop's
headline 0.700 → 0.517 needs 111 per arm to call at 95 %/80 %, nearly twice
what it had. `MIN_PROMPTS_PER_TASK` (100) is the floor below which a per-task
rate is reported as a measurement at all; below it the convergence test refuses
to return a verdict instead of returning a wrong one.

Point it at a finished run to see what that run could actually support:

```bash
python3 Train/lib/eval_stats.py Train/output/work/rounds/round_results.json --n 60
```

(`--n` is only needed for records written before the loop started recording
`eval_n` next to every rate.)

#### What leaves the loop (GitLab #787)

The loop does **not** hand its newest round to the next stage. A round is
promoted only when it is distinguishably better than the model the loop started
from — non-overlapping intervals plus a two-point absolute floor — and when no
round clears that bar the starting model stands and `round_results.json`
records the refusal. `lib/loop_policy.py` holds that decision, and can
re-decide a finished run:

```bash
python3 Train/lib/loop_policy.py Train/output/work/rounds/round_results.json --n 60
```

`NUM_ROUNDS` defaults to 2 rather than 8. Eight rounds cost about twelve hours
and produced a series whose intervals all overlap except the two rounds that
were distinguishably *worse*; `recommend_max_rounds(eval_n)` says how many
rounds a given eval size could actually tell apart.

Generated samples join the next round's corpus only when they **run** (where
they are safely runnable) and are novel against what the corpus already holds.
`aro check` alone accepted programs that parse and do nothing, and restatements
of material already present — neither moves the pass rate the loop watches, and
both make the next round worse.

### Distillation & packaging

Stages 22 to 27. The teacher becomes an 8B student in one training stage, and
`27_package` uploads it.

#### One mixture, one adapter (GitLab #923)

`22_distillation` trains the student once, on one dataset: the assembled
corpus (`05_dataset/train.jsonl`, NB17's final file), the teacher's outputs,
and the three former booster corpora — curated material, reasoning traces,
multi-turn conversations — at the shares in `config.STUDENT_MIXTURE`, each row
tagged with its `mixture_source` and the whole ordered by the curriculum. One
adapter, one fuse; the composition is in `06_distill/mixture_report.json`. A
held-out slice of each former booster corpus is scored on the fused student as
an evaluation stratum (`metrics.json` → `strata_metrics`).

The sequential booster chain — material, then thinking, then conversation,
each a LoRA fused on the previous — is default-skipped. Sequential fine-tunes
on disjoint slices are the textbook setting for forgetting, and the gate below
could refuse a regression but not attribute one. `ARO_TRAIN_BOOSTER_CHAIN=1`
runs the chain again (NB22 then trains without the slices), for the A/B
against the mixture on `functional_eval`.

#### Each booster is gated before it fuses (GitLab #791)

When the chain runs, the three boosters fuse in sequence, so a stage that loses ground becomes the
base for the next one and the damage is only visible at the 104-prompt sweep at
the very end, three fuses later, attributable to none of them. Every stage now
measures a held-out before/after and passes it to
`lib/fusion_gate.require_fuse_gate` **before** `mlx_lm fuse` runs. A metric
blocks the fuse when it loses more than two points *and* the two measurements
are distinguishable at 95 % — so a 20-point swing on the conversation stage's
five held-out chats passes with a warning rather than a refusal, because five
chats could not have seen it either way.

NB24 and NB25 also stop falling through to `BASE_MODEL_ID`. A missing student
directory used to mean training and fusing a 30 B mixture-of-experts LoRA into
what the rest of the chain calls "the student", announced by one `print`, with
the next booster then anchoring on that. `fusion_gate.resolve_base` refuses,
naming what it looked for; `ARO_TRAIN_ALLOW_BASE_FALLBACK=1` says you meant it.

**Release ordering:** `27_package` is the last-numbered notebook. Execution order (set by the `NOTEBOOKS` list in `00_META_PIPELINE`, not the filename numbers) is `… → distillation → 27_package(+upload) → 26_post_release_validation` (with the booster chain between distillation and packaging only under `ARO_TRAIN_BOOSTER_CHAIN=1`), so the model that gets uploaded is the **final** one. (Post-release validation keeps a lower number but runs after packaging because it tests the upload.)

## Reproducing a run

A pipeline run used to be reproducible only by the person whose laptop had run
it: nothing pinned the Python stack, nothing recorded which stack had been used,
and every summary of a finished run lived in a gitignored directory
(GitLab #792). What follows is the sequence that now works from a clean
checkout on Apple Silicon.

```bash
# 1. The environment. requirements.txt pins the training/inference stack and
#    floors the rest; the lock file is the exact set the last release used.
Train/training.sh --no-execute            # creates Train/.venv, installs, exits
Train/.venv/bin/pip install -r Train/requirements.lock.darwin-py312.txt   # optional: exact

# 2. The preflight. Fails fast when mlx cannot train a MoE model, instead of
#    dying hours later inside the warm start. (See ISSUE-MLX.md.)
Train/.venv/bin/python Train/scripts/mlx_preflight.py

# 3. The corpus. Both roots must resolve, or the run silently trains on less.
ARO_APPLICATION_PATH=/path/to/ARO-Application \
  Train/.venv/bin/python -c "import sys; sys.path.insert(0,'Train/script'); \
    import config; config.corpus_preflight(); print(config.corpus_summary())"

# 4. The run. One session id across every stage, so experiments.db can join
#    the stages of one run together.
ARO_TRAIN_SESSION=$(date +%Y%m%dT%H%M%S)-repro Train/training.sh

# 5. The record. Both write into the tracked Train/logs/runs/<release>/.
python3 Train/scripts/run_archive.py   --release <release>
python3 Train/lib/experiment_db.py --export --release <release>
```

Step 4 needs an Apple Silicon machine with enough unified memory for the 30B
MoE teacher and takes GPU-days; steps 1–3 and 5 run anywhere and are what make
step 4 repeatable rather than merely repeated. Re-running `01_init` now refuses
to wipe a populated `output/work/` or `output/models/` unless you set `ARO_TRAIN_FRESH=1`;
under the meta pipeline's stage cache it wipes nothing and every later stage
decides from its completion record whether to rerun (see "Reruns" below).

Comparing two runs is then a diff of two directories under `Train/logs/runs/`.

## Running the pipeline

### Full run

Open `notebooks/00_META_PIPELINE.ipynb` and run all cells. The meta notebook:

- executes notebooks 01 → 27 in order (no notebook is skipped by default;
  stages 18 and 19 — teacher training — are skipped while the teacher is
  inference-only, which is the default: `ARO_TRAIN_TRAIN_TEACHER=1` trains
  the teacher), each in its own kernel (so state never leaks between stages);
- writes executed copies to `logs/stages/<name>.ipynb`;
- writes per-stage logs to `logs/stages/<name>.log`;
- renders a live status table with elapsed time and the last error line on
  failure.

A stage is killed when it stops **writing**, not when it has been running for
too long. Every timeout in the meta notebook used to be `0`, because a
wall-clock cap kept killing fine-tunes that legitimately run for hours — and
the cost was that a genuinely wedged stage blocked the pipeline until someone
noticed. `stage_runner.run_notebook()` watches the stage's log instead: no
growth for `ARO_TRAIN_STALL_TIMEOUT` seconds (default 1800) and the stage is
killed and reported as `stalled`. A six-hour training run printing loss lines
is never touched. Hard wall-clock caps remain available per stage in
`MAX_RUNTIME_OVERRIDES`, and are empty by default.

### Reruns: only what changed

A stage that succeeds leaves a completion record in
`output/work/.stage_state/<stage>.json`. On the next run the meta notebook
compares it with the stage as it is now and reports `⏭️ cached` — without
running it — when all of these are unchanged and the stage's outputs are
still there:

- its code (code cells only), every `lib/`/`scripts/` module it imports, and
  the part of `config.py` it actually uses — an `HPARAMS` edit does not rerun
  a generation stage that never reads it;
- the values of those config names (a resolved model id, and the snapshot
  revision of a Hub model in the local cache) and the `ARO_*` environment the
  code reads;
- its declared inputs, by content (`lib/stage_graph.py`): repository
  directories, upstream artefacts, the rows earlier stages wrote to
  `knowledge_pairs.jsonl`, and `aro` itself where the stage checks code.

Invalidation travels through data, not through run order: a stage reruns when
something it reads changed. An upstream stage that reran and reproduced its
output (the generation cache, `output/work/gen_cache`, makes that the usual
case) leaves everything after it cached.

| Flag | Meaning |
|------|---------|
| `--force 11,15` | run these stages even when cached |
| `--no-cache` | run every stage and generate every LLM call afresh |
| `--fresh` | forget every record; `01_init` wipes every stage directory |
| `--exact NN` | run stage NN, cached or not, and nothing else |

`13_external_repo_training` clones from GitHub, which no local digest can see;
`--force 13` fetches upstream again. `26_post_release_validation` always runs —
it validates what is on the Hub, which can change from elsewhere.

### The generation cache

Every model call a stage makes through `lib/gen_cache.py` — which is what
`config.load_model()` and `config.ensure_mlx_lm()` hand out — is stored in
`output/work/gen_cache/generations.sqlite` under `sha256(model + revision +
adapter digest, prompt token ids, max_tokens, sampling params, n)` and
committed as soon as it returns; `n` counts repeats of the identical sampled
call, so best-of-N still gets N samples and a rerun replays the same N. A
rerun therefore generates only what changed, and a killed stage loses the call
it was inside. `aro check` verdicts are cached alongside, keyed by the binary's
content: a rebuilt `aro` re-validates everything and regenerates nothing.
`--no-cache` (`ARO_TRAIN_GEN_CACHE=off`) generates afresh and records the
result. `01_init --fresh` leaves the cache alone — it is content-addressed, so
nothing in it can be stale.

Independent prompts go through mlx_lm's continuous batching:
`gen_cache.generate_many()` for a list, `gen_cache.prefetch()` ahead of a loop
that asks one prompt at a time (NB11's exploration does this), so the loop's
logic is untouched and finds its answers cached. `ARO_TRAIN_GEN_BATCH` sets
the batch (default 8; 1 turns batching off).

### Data ablations on a proxy model

A data change needs a yes or no, not a release. `training.sh --proxy` trains
a small dense model of the same tokenizer family (default
`mlx-community/Qwen3-0.6B-4bit`) with fixed hyper-parameters on a fixed-size,
content-ranked sample of a dataset variant, scores it on the functional
benchmark, and records the pass rate in `experiments.db` (notebook `proxy`)
next to the dataset hash and the hyper-parameter hash:

```bash
Train/training.sh --proxy --data Train/output/work/05_dataset --label baseline --baseline
Train/training.sh --proxy --data /tmp/variant --label no-dedup
Train/training.sh --proxy --compare          # recorded runs, comparable groups together
```

The sample keeps every row of the baseline's draw that a variant still has,
so two runs differ by the data change rather than by the draw. Which
questions the proxy may answer is itself a measurement: check that a few past
changes rank the same way on the proxy as on the 8B student before relying on
it for that kind of change.

### The forge: a self-improving loop (GitLab #946)

`aro ask` attempts real tasks, the ARO toolchain judges every attempt, and only
verified work goes back into training. The model never grades itself.

```bash
Train/training.sh --forge --rounds 1 --tasks 200 --model <candidate dir>   # M1/M2
Train/training.sh --forge --rounds 3 --train-student                        # M3: 8B + gate
Train/training.sh --forge --rounds 3 --train-student --approve              # … and promote
ARO_FORGE_ENGINE=python Train/training.sh --forge --rounds 1                # same steps from Python
```

A round is eight components, each a library call in `lib/forge/` with a file
contract under `output/forge/<round>/`:

| Step | Module | Writes | What it does |
|---|---|---|---|
| probe | `prober.py` | `tasks.jsonl` | tasks from five sources: check-passing semantic mutations of verified programs (`fix`, #927), the check-failing mutations of `35_preference_pairs` (`fix`), the cookbook taxonomy (`taxonomy.py`: qualifiers, conditionals, match, iteration, arithmetic, catalog/git/meta questions, tools tasks), Examples' `plan.md` (`write`), and — opt-in, `--feedback` — `aro ask --export-training` seeds (#800, #930). Every reference passes the judge before its task is kept; the failure-class ledger weights the draw (a class below target ×3). **Never reads the benchmark**: every input goes through `leakage.assert_mineable` |
| act | `actor.py` | `samples.jsonl` | the real `aro ask --json --batch` — one model load per round, `--yes --no-mcp`, a sandboxed project per attempt, k samples, `--max-tokens`/`--max-rounds` as the bound; every attempt cached under the model, binary, prompt, project and sample index, so a rerun replays it |
| judge | `judge.py` | `verdicts.jsonl` | a verdict per rung — lint, catalog, `aro check`, `aro run` (`ARO_NO_DEFER=1`) against the reference, `aro test`, rubric, trajectory (no invented tool, no GroundingCheck correction; for `tools` tasks a check after the last edit and a read before each edit). First answers before self-repair are judged separately. No model judges correctness |
| repair | `repairer.py` | `repairs.jsonl` | self-repair (`aro ask`'s own), then a stronger generator through the generation cache (`--teacher`, inference only), then `output/forge/human_queue.jsonl` for classes failing three rounds running — published as the SOLARO view `human_queue.store`; every repair re-judged |
| curate | `curator.py` | `data/{sft,rft,preference,anchors,train,valid}.jsonl`, `curation.json` | SFT rows in the served format, preference pairs in `35_preference_pairs`' schema (what `student_training.load_preference_pairs` reads), best-of-k RFT rows; near-duplicates of the benchmark dropped from every kind, of the corpus from SFT/RFT, per-class caps, a fixed anchor share of curated + Examples rows, a ceiling on model-written rows, length-matched pairs |
| train | `trainer.py` | `trainer.json` | the proxy every round (`proxy_ablation.py`, #945); with `--train-student` the 8B student through `training.sh --exact 22`, handed `ARO_TRAIN_FORGE_SFT` (NB22 appends the rows) and `ARO_TRAIN_STUDENT_PREFERENCES` |
| gate | `gate.py` | `gate.json`, `../rounds.jsonl` | the candidate through the served path on the release suite, `release_gate` per job (McNemar) and latency; `promoted` only with `--approve` (then `training.sh --exact 27`), `held` without, `refused` on a breach, `skipped` for a proxy-only round |
| ledger | `ledger.py` | `../ledger.json`, `../ledger.md` | each class's pass rate per round with its Wilson interval, the failure modes and the rows added; the stop rule (no class below target, two indistinguishable gated rounds, or a flat probe rate) |

Every component also writes an `experiments.db` row (notebook
`forge:<component>`, session `forge-<round>`), so one round is one query.

**The orchestrator is an ARO application**, `scripts/forge/`: the round is the
event chain `RoundRequested → RoundStarted → TaskBatchReady → SampleProduced →
SampleJudged → RepairRequested → RepairsDone → RoundDataReady →
CandidateTrained → CandidateGated → Promoted | Held | Refused | Skipped →
RoundFinished`, each handler runs `python -m forge <step> --round <id>` through
`Execute` and stores the summary in a repository (`tasks`, `samples`,
`verdicts`, `pairs`, `candidates`, `class-ledger`); the judge fans out with
`parallel for each … with <concurrency: 4>`. `aro test Train/scripts/forge`
runs its tests. Each step can also be run by hand — `python -m forge <step>
--help` — and `python -m forge round` is the same round without the
application.

**The human queue is a SOLARO view.** A class that fails `ledger.HUMAN_STREAK`
rounds in a row is not going to be fixed by more of the same data, so its
unrepaired failures go to `output/forge/human_queue.jsonl`. The forge's
`lib/forge/queue.py` renders that as `output/forge/human_queue.store`, the
`.store` file SOLARO opens as an editable table (ARO-0073). Open it with
`aro ui Train/output/forge`; the repair step republishes it every round,
keeping any decision already made. A reviewer sets a row's `status` to
`fixed` — writing an `answer`, or leaving it blank to endorse the task's
`reference` — or to `skip`, then runs `python -m forge queue ingest`, which
takes the `fixed` rows into `data/corpus/material/curated.jsonl` and marks
the row `ingested`. The JSONL stays the append-only history; the material a
reviewer writes is trusted, and the `train:corpus` validator is the safety net.

### Dry runs and smoke tests

Every stage understands the same two switches. Scripts take them as flags;
notebooks read them from `ARO_TRAIN_DRY_RUN` / `ARO_TRAIN_LIMIT`.

| Switch | Meaning |
|--------|---------|
| `--dry-run` | run the whole data path, save nothing |
| `--limit N` | stop after N items (0 = no limit) |

```bash
python3 Train/scripts/30_fim_pairs.py --dry-run --limit 5
ARO_BIN=.build/debug/aro python3 Train/scripts/32_notebook_pairs.py --dry-run --limit 1
```

That combination is what proves the data path without a GPU, and is what CI
runs. (`29_multimodel_doc_qa.py` keeps its own older `--limit`, which counts
documents rather than pairs.)

### Single stage

Run any `NN_*.ipynb` directly. Each notebook is self-contained and reads
`lib/config.py` for paths and model IDs.

## Configuration (`lib/config.py`)

The notebooks share a single configuration module. The fields most likely
to change between runs:

| Setting | Meaning |
|---------|---------|
| `BASE_MODEL_ID` | Starting MLX model — `mlx-community/Qwen3-Coder-30B-A3B-Instruct-bf16` (BF16, **not** 4-bit: a 4-bit teacher base is lossy and LoRA-on-4bit-fuse is fragile in MLX-LM). |
| `STUDENT_MODEL_ID` | Distillation target — `mlx-community/Qwen3-8B-bf16` (BF16 to avoid the LoRA-on-4bit fuse issues that have collapsed students before). |
| `TEACHER_MODEL_ID` | Previously-published teacher on HF, used for iterative improvement. |
| `PREFERRED_MODEL_ID` | Published student consumed by `aro ask`. |
| `TRAIN_ON_BASE` | `True` → always start from `BASE_MODEL_ID` (fresh run). `False` → resume from the published teacher on HF if it exists. Flip to `False` after the first complete run for iterative improvement. |
| `CLEAN_ON_RESTART` | When `True`, each notebook removes its previously-emitted rows from `knowledge_pairs.jsonl` on startup. A timestamped backup is written to `output/work/backups/` first; `rollback_notebook_pairs('NBxx')` restores a tag's rows. |
| `TYPE_CAPS` / `TYPE_CAPS_VERSION` | Task-type caps applied by `16_dataset_assembly` (versioned with a changelog; the active caps are recorded in `stats.json`). |
| `HPARAMS` / `HPARAMS_VERSION` | Every training stage's hyper-parameters, one row per stage, each value carrying the reason it is what it is. Read with `hparams('sft')`; no notebook declares a training constant of its own, and `check_hparams.py` fails CI if one starts to. `python3 Train/scripts/check_hparams.py --list` prints the table. |
| `CORPUS_SOURCES` | The registry of every root the pipeline mines: label, path, kind, the glob counted in the preflight report, and the notebook tags that consume it. `corpus_preflight()` is generated from it and `corpus_summary()` prints it. Add a corpus here, not inside a notebook — `Learning/` went unmined and unchecked for as long as the roots were a literal list inside the preflight. |

`resolve_model_id()` runs at import time and prints which model was chosen,
so every notebook logs the resolved base.

### Environment variables

| Variable | Meaning |
|----------|---------|
| `ARO_APPLICATION_PATH` | Path to the ARO-Application corpus. Falls back to `../ARO-Application` next to the checkout. `corpus_preflight()` (run by `01_corpus_collection`) fails loudly when a corpus root is missing. |
| `ARO_APPLICATION_OPTIONAL` | Set to `1` to knowingly continue without ARO-Application (incomplete corpus). |
| `ARO_TRAIN_SESSION` | Pin a single provenance session ID across all notebooks of one pipeline run. Defaults to a fresh ID per notebook execution. |
| `ARO_TRAIN_SKIP` | Comma-separated notebook numbers the meta pipeline skips. Nothing is skipped by default except stages 18/19 while the teacher is inference-only. |
| `ARO_TRAIN_TRAIN_TEACHER` | `1` trains the teacher after all (NB18/NB19): the inference-only default releases those two default skips and the stage guards pass. |
| `ARO_TRAIN_FRESH` | `1` allows `01_init` to wipe stage directories that still hold output. Without it the wipe refuses and names what it would destroy. |
| `ARO_TRAIN_RELEASE` | Release label used for `Train/logs/runs/<release>/`. Defaults to `PIPELINE_VERSION`. |
| `ARO_TRAIN_STUDENT_MODEL_ID` | Student base for NB22 distillation (default `mlx-community/Qwen3-8B-bf16`). The documented OOM fallback and A/B trial runs resolve from the environment instead of editing config.py. |
| `ARO_TRAIN_SKIP_MLX_PREFLIGHT` | `1` starts a run even when `mlx_preflight.py` says this mlx build cannot train a MoE model. |
| `ARO_FORGE_DIR` | Where the forge keeps its rounds, ledger and queue (default `output/forge/`). |
| `ARO_FORGE_ENGINE` | `python` runs `training.sh --forge` through `python -m forge round` instead of the ARO application. |
| `ARO_FORGE_MODEL` | The forge's default candidate when `--model` is not given and nothing has been promoted (default the shipped `ARO-Lang/aro-coder-6bit`, from the HF cache). |
| `ARO_FORGE_PYTHON` | The interpreter the forge application runs its steps with; `training.sh --forge` sets it to the venv's. |
| `ARO_TRAIN_FORGE_SFT` | A JSONL of served-format rows NB22 appends to the student's training set — one forge round's verified SFT and best-of-k rows (`--train-student`). |
| `ARO_TRAIN_SCOPE` | `language` drops rows that teach how ARO is implemented (Construction-Studies/Short-Studies provenance, plus internals narration matched by `scope_policy`) from NB17's assembled dataset; default `all` moves nothing. `Train/data/eval/benchmark/scope.internals.json` probes the model is on the right side of the line. |

### Running generated programs

The pipeline executes model output. Anything it generated — a program under
`aro run`, a snippet under `aro check`, a course cell under `aro repl --json` —
goes through `lib/sandbox.py`, never a bare `subprocess.run`.

A generated program gets its own throwaway directory as the working directory,
its own empty `$HOME` and `$TMPDIR` inside it, and an allowlisted environment.
So it can read and write inside that directory and nothing else by a relative
path; it cannot see the checkout, the operator's home, or any `ARO_*`, `HF_*` or
credential variable; and every proxy variable points at a closed port so a
library that honours them fails immediately.

Two limits, stated rather than implied: an **absolute** path is not blocked
(`/tmp/x` is still `/tmp/x`), and a program that opens a socket directly is not
stopped by an environment variable. Programs that would start a server or make a
request are kept from being run at all by `eval_metrics.is_safely_runnable`.

Before this, the subprocess inherited the pipeline's working directory, and the
runtime resolves a relative path against the process working directory — so
`Write … to the <file: "test.txt">.` in a generated program wrote
`Train/scripts/test.txt`. It did: `app.log`, `test.txt`, `encoded.txt`,
`decoded.txt` and a fabricated `events.jsonl` were sitting untracked there
(GitLab #804).

### Experiment tracking

Every stage records to `Train/logs/experiments.db` under one session id — the
training passes explicitly, and every data stage automatically, because
`save_notebook_pairs()` is the single funnel they all write through and it logs
the row count, the drop reasons, the ARO version and the session as a side
effect of saving. Set `ARO_TRAIN_SESSION` to join a whole pipeline run together;
`ARO_TRAIN_DB` redirects the store.

The database itself is gitignored: it is binary, it does not diff, and a review
cannot read it. What is committed is the CSV exported from it:

```bash
python3 Train/lib/experiment_db.py --export --release 2026.09
python3 Train/lib/experiment_db.py --list --stage NB17
```

One row per stage-run, fixed column order, JSON columns key-sorted, so two runs
compare with `diff`. `Train/logs/runs/2026.09/experiments.csv` is the first such
record — the 22 rows the September run had left in the untracked database.

### Provenance

Every pair saved through `save_notebook_pair(s)` is stamped with a
`provenance` object (`session_id`, `run_timestamp`, `model_version`,
`notebook`, `generation_strategy`, optional `lineage`), and the session's
config snapshot is written to `output/work/runs/<session_id>.json`. Corpus
artifacts (`manifest.json`, `knowledge.json`, `stats.json`) carry a
`_metadata` block with the generation timestamp and the git commits of
ARO-Lang and ARO-Application; `knowledge_pairs.jsonl` carries the same
block as a flagged first line (`{"_metadata": …}`).

## Outputs

After a clean run:

- `output/models/finetune/round_0/` — SFT teacher.
- `output/models/iterative/round_N/` — iterative self-improvement rounds.
- `output/models/distill/student/` — distilled 8B student.
- `output/release/aro-coder-6bit/` — quantized student + tokenizer + chat template,
  ready to upload to `ARO-Lang/aro-coder-6bit` on HuggingFace.
- `output/release/model_manifest.json` — version metadata consumed by the CLI.
- `output/release/aro_system_prompt.txt` — the system prompt shipped with the model
  (generated by `config.build_system_prompt()` from the action and qualifier
  catalogues; see "The system prompt" below).

The `aro ask` CLI in the main ARO repo loads `PREFERRED_MODEL_ID` from
HuggingFace and applies the shipped system prompt.

## Iterative improvement

The intended cadence after the first complete run:

1. Set `TRAIN_ON_BASE = False` in `config.py`.
2. Just re-run — do **not** delete the old `ARO-Lang/aro-coder-6bit` repo.
   NB27 versions each release automatically: it derives a semantic version
   from `output/release/model_manifest.json`, tags the Hub commit `v<version>`,
   regenerates the model card from the manifest + promotion-gate metrics,
   verifies the push, and records the release in
   `output/release/version_history.json`. Old versions stay downloadable via
   `revision="v<version>"` for rollback.
3. Re-run the meta pipeline. Each round starts from the previously-published
   teacher, evaluates against the same held-out prompts in NB20, and writes a
   new entry to `output/models/loop_metrics.json` so regressions are visible.

<!-- begin: release gate (GitLab #796) -->
## The promotion gate

`lib/release_gate.py` decides whether a candidate model may be distributed.
NB27 measures; this module decides, which is why it is a plain Python file with
unit tests rather than a cell.

The gate that shipped v1.1.0 asked five questions with fixed answers — reply
rate ≥ 50 %, empty-think ≤ 20 %, syntax pass ≥ 40 %, tool leakage ≤ 2 %, URL
contamination ≤ 5 %. v1.1.0 measured 75.5 % syntax pass, so a model could lose
thirty-five points of the one capability it exists for and still be promoted.

The decision is now the comparison that means something: **the candidate against
the release it would replace, on the same prompts.**

| Rule | What it refuses |
|---|---|
| Paired non-regression | Any metric worse than the previous release beyond the measurement's own confidence — exact McNemar over the prompts the two models disagree about (α = 0.05), or non-overlapping Wilson intervals where the baseline stored only aggregates |
| Execution pass | A model whose programs parse and do not run (`functional_eval`, GitLab #813) |
| Tool-call format | A model that prints `aro_check ./App` in a fence instead of emitting a call the CLI executes |
| Dropped metric | A candidate that simply stops measuring something the previous release measured |
| Benchmark drift / shrinkage | A comparison between two different exams, or one narrowed until regressions stop being visible |
| Absolute floors | Total collapse — kept, but no longer the decision |

Per-prompt results are written into `output/release/version_history.json`, so each
release is compared to the previous one prompt by prompt.

```bash
python3 Train/lib/release_gate.py --demo          # replays v1.1.0 vs a degraded candidate
python3 Train/lib/release_gate.py --candidate release/aro-coder-6bit/promotion_gate.json \
                                     --history   release/version_history.json
python3 -m pytest Train/lib/tests/test_release_gate.py -q
```

`--demo` exits non-zero unless it demonstrates its point: the old thresholds
accept a 45 % model and the new gate refuses it.
<!-- end: release gate (GitLab #796) -->

<!-- begin: release provenance (GitLab #807) -->
## What a released model records about ARO

`lib/release_metadata.py` builds `output/release/model_manifest.json`. The manifest
used to describe the model and say nothing about the language: no ARO version,
no commit, no catalogue — and `min_cli_version: "1.0.0"`, for a CLI whose newest
tag is 0.12.1 and which has never had a 1.x release.

| Field | What it is for |
|---|---|
| `aro_version`, `aro_commit` | The ARO-Lang tag and commit the model was built against. The corpus already stamped `aro_lang_commit`; it was never propagated to the release |
| `catalog_hash` | Digest of the action and qualifier catalogues (verbs, roles, prepositions, qualifier names — not descriptions). The key a CLI compares against its own to tell a user the language moved since the model was built |
| `corpus_hash` | Digest of the training corpus, so a release ties back to the data that produced it |
| `system_prompt_hash` | The prompt ships inside the model directory and `aro ask` reads it back, so it is versioned with the same key |
| `min_cli_version` + `min_cli_version_basis` | **Derived, not chosen** (below). Null, with a reason, when the derivation cannot run |

### How `min_cli_version` is derived

Two facts in the repository, and the answer is the later of them:

1. the earliest release that registers **every tool the model was trained to
   call** — a reply invoking a tool the CLI never registered does nothing;
2. the earliest release whose `aro ask` **resolves this model id by default**,
   without the user passing `--model`.

For `ARO-Lang/aro-coder-6bit` that is **0.11.3**: the whole tool vocabulary
landed together in 0.10.0, and 0.11.3 is where the default model became the
6-bit build. Recompute it any time:

```bash
python3 Train/lib/release_metadata.py
```

`catalog_drift(manifest, running_hash)` returns the sentence `aro ask` should
print on a mismatch. Nothing in `Sources/` reads it yet — wiring the warning
into the CLI is a change outside `Train/`.
<!-- end: release provenance (GitLab #807) -->

<!-- begin: system prompt (GitLab #808) -->
## The system prompt

`config.build_system_prompt()` produces the model's standing instructions. The
same string is written to `output/release/aro_system_prompt.txt`, bundled inside the
model directory, used in every training row that has a system turn, and served
by `aro ask`.

It used to be 14 475 bytes, and its first half was
`knowledge.json['aro_syntax']` pasted in raw and sliced at 4000 characters. That
made it wrong in three ways before it made it large:

- **It said things twice.** The feature-set skeleton and the whole
  Application-End block appeared once as prose and once again inside a fence.
- **It stopped mid-word** — the slice ended at "built-in ope".
- **It contradicted itself.** Because that half was a documentation scrape
  rather than anything checked against the language, it still taught
  `Compare the <first-length> against the <second-length>.` — the pre-#469 form
  that rebinds its own operand and cannot run — while the curated rules further
  down taught the form that works.

The prompt is now generated. The action reference and the closed qualifier set
come from `aro_action_catalog.json` and `aro_qualifier_catalog.json`, which are
extracted from the runtime; everything else is written once. Nothing is pasted
in, so nothing can go stale without a catalogue changing — which
`catalog_hash` in the release manifest then makes visible (GitLab #807).

| | bytes | tokens | median `generate` |
|---|---|---|---|
| shipped with v1.1.0 | 14 475 | 3 549 | 8.75 s |
| the old builder, today's catalogues | 15 867 | — | — |
| generated | 7 518 | 2 037 | 5.64 s |

About 1 500 tokens off every request and 53 % smaller like-for-like. Tokens and
latency are measured with the released `aro-coder-6bit` itself — three prompts,
200 `max_tokens`, temperature 0.2, same loaded model for both rows — so the 36 %
drop in median latency is the prefill this prompt was costing. It does not reach
the ~4 KB the issue estimated: the action and qualifier catalogues are 2.4 KB of
it, and they are what make "use only these verbs" and "the qualifier set is
closed" enforceable instructions rather than advice — verb hallucination is a
documented limitation of this model.

One prompt, everywhere. The thinking fine-tune (NB24) built rows with only user
and assistant turns while the preference rows (NB19), the material rows (NB23)
and the conversation generator all carried the full prompt, so the model was
trained on two contracts and served under one of them; NB24 now carries it, in
its training rows and in the before/after evaluation that has to match them.

```bash
python3 -m pytest Train/lib/tests/test_system_prompt.py -q
```

pins what matters: no stale forms, no repeated paragraph or line, every
catalogue verb and qualifier present, one tool-call protocol example, the
training prompt identical to the served one, and an upper bound on the size so
the scrape cannot creep back.
<!-- end: system prompt (GitLab #808) -->
