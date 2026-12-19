# ARO Training Center

A macOS 26 SwiftUI app for running, understanding and testing the ARO training
pipeline (`Train/training.sh`, `Train/notebooks/`, `Train/scripts/`). It is
built to Apple's Human Interface Guidelines for Liquid Glass: glass appears only
on the navigation layer (the sidebar, the toolbar and the floating graph controls),
and content uses standard fills.

## What it shows

| Section | What it does |
|---------|--------------|
| **Overview** | Stage progress, a phase-by-phase pipeline map, pool and dataset sizes, model count, release-gate pass rates, pairs per source tag, dataset task mix, student-vs-teacher scores per category, stage durations, recent activity and the live run console. |
| **Data Flow** | The pipeline as a graph: every stage and every artefact it reads or writes, laid out left to right from sources to release. Select a node to highlight its upstream, downstream or full lineage. For a model, upstream is every source and stage that shaped its training data. Toolchain-gate and dedup-context edges can be toggled. The inspector lists inputs, outputs, sizes and pair tags, and links to the data. |
| **Stage pages** | Status, last completion record (duration, fingerprint), every declared input and output with its on-disk state, metrics parsed from the log (loss, val loss, progress, speed), the chart the stage wrote, its pair-writer runs from `experiments.db`, and the log tail. Run a stage with its missing upstream prerequisites, alone, from here onward, or forced. |
| **Datasets** | Browse every artefact by kind. JSONL files (even 250 MB ones) are indexed and paged; each record renders as a chat transcript, a chosen/rejected preference pair or structured JSON. Search rows, and group by any field (`task_type`, `notebook`, …) with a chart. Also previews JSON, text, PDFs, images and safetensors headers (tensor count, parameters, dtypes). |
| **Models** | Every fused model, LoRA adapter and release build in the tree, plus models `aro ask` has installed. For each: its training summary (`meta.json`), warnings such as "validation loss never improved", rows by task, promotion-gate results or distillation scores, and the stages and sources it came from. |
| **Playground** | Test any intermediate model, alone or side by side with another. **Served** runs `aro ask --json` with the candidate linked into a temporary `HF_HOME` (as `lib/served_eval.py` does), so you see the system users get: tools, self-repair and telemetry. **Raw** runs `mlx_lm generate`, which also works for adapters. Every ARO code block in an answer is graded with `aro check`. Prompts can be picked from `data/eval/eval_prompts.json`. |
| **Experiments** | The `runs` table from `logs/experiments.db`: rows in and out, retention, and each run's config, metrics and drop reasons. |
| **Logs** | The run console and every stage log, filterable by level and text, following new output. |

The **Live / Rehearsal** switch in the toolbar changes which tree the app reads:
`output/` and `logs/`, or the `training.sh --rehearse` tree under
`output/rehearsal/`. A stage run from the app in rehearsal mode sets
`ARO_TRAIN_REHEARSAL=1` but not `ARO_TRAIN_FRESH`, so running one stage does not
wipe the rest of the rehearsal.

## Where the data comes from

- **Stages and the graph**: `lib/stage_graph.py` (`STAGES`) and the `NOTEBOOKS`
  list in `notebooks/00_META_PIPELINE.ipynb`, read through Python at launch.
  The app draws the same graph the stage runner caches on.
- **Completion**: `output/work/.stage_state/<stage>.json`. A stage counts as
  running while its log is being written, even when the run was started from a
  terminal.
- **Numbers**: `work/02_knowledge/knowledge_pairs.jsonl`, `work/05_dataset/stats.json`,
  `work/06_distill/metrics.json`, `models/**/meta.json`,
  `release/aro-coder-6bit/promotion_gate.json`, `release/release_state.json`.

## Architecture

```
Sources/AROTrainer/
├── AROTrainerApp.swift          # App, AppModel, split view, sidebar, toolbar, menus, Settings
├── Models/
│   ├── Models.swift             # TrainTree (paths.py in Swift), phases, statuses, formatting
│   ├── PipelineGraph.swift      # Stages, artefact grouping, graph loader, completion records
│   └── GraphLayout.swift        # Layered left-to-right layout with crossing reduction
├── Services/
│   ├── PipelineRunner.swift     # Shell helpers, streaming processes, training.sh runner
│   ├── StageLogStore.swift      # Stage logs: stamps, parsing, metric samples
│   ├── DataInspector.swift      # JSONL index/search/facets, sizes, safetensors headers
│   ├── Insights.swift           # Overview numbers, experiments.db (SQLite)
│   └── ModelRunner.swift        # Model discovery, aro ask / mlx_lm runs, aro check grading
└── Views/                       # Overview, DataFlow, StageDetail, Datasets, Models,
                                 # Playground, Experiments, Logs, shared components
```

## Usage

```bash
cd Train/UI
swift build
swift run            # or .build/debug/AROTrainer

# Another pipeline tree (default: the Train/ this binary was built in,
# then ~/Projects/ARO/ARO-Lang/Train; also settable in Settings)
ARO_TRAIN_DIR=/path/to/Train .build/debug/AROTrainer

# Open straight into a section, tree or graph node
ARO_TRAINER_OPEN=flow ARO_TRAINER_TREE=rehearsal \
  ARO_TRAINER_FOCUS=models:distill/student .build/debug/AROTrainer
```

Requires macOS 26 and Swift 6.2 or later. The `aro` binary and Python are found
automatically: Homebrew and `/usr/local` for `aro`, `Train/.venv` for Python.
Both can be overridden in Settings (⌘,).

| Shortcut | Action |
|----------|--------|
| ⌘1 – ⌘7 | Overview, Data Flow, Datasets, Models, Playground, Experiments, Logs |
| ⌘⇧↩ | Run the full pipeline |
| ⌘↩ | Run the selected stage (with missing prerequisites) |
| ⌘. | Stop |
| ⌘R / ⌘⇧R | Refresh data / reload the stage graph |
| ⌥⌘↩ | Run the Playground prompt |

**Reset** (in Settings) moves the regenerated outputs to the Trash instead of
deleting them. It covers `output/work`, `models`, `release` and the stage logs,
or the whole rehearsal tree, and never touches committed run records or
`experiments.db`.
