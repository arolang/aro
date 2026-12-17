# ARO Trainer UI

A SwiftUI macOS application for controlling and monitoring the ARO training
pipeline (`Train/training.sh` + `Train/notebooks/` + `Train/scripts/`).

## Features

- **Start/Stop training** — launch the full pipeline, or individual stages
- **Stage queue** — running a stage executes it plus any preceding stages that
  haven't run yet (each via `training.sh --exact`), and never any stage after
  the one you clicked
- **Live log viewer** — real-time streaming with per-stage filters and search
- **Metrics charts** — loss / accuracy / throughput parsed from on-disk stage
  logs and the live run, merged into one series
- **Model evaluation** — run `aro ask` against a selected model from the HF
  cache or locally produced adapters
- **Reset** — removes `logs/` and `output/` (including stage state) after
  confirmation, and clears the in-memory view

## Architecture

```
Sources/AROTrainer/
├── AROTrainerApp.swift        # App entry, sidebar, stage rows, reset
├── Models/
│   ├── Models.swift            # Stage, StageStatus, LogLine, MetricPoint
│   └── StageRegistry.swift    # Stage discovery + completion state from disk
├── Services/
│   ├── PipelineController.swift  # PipelineManager: subprocess + log streaming
│   ├── StageLogStore.swift       # On-disk stage logs: read, parse, watch
│   └── ModelEvaluator.swift     # `aro ask` evaluation runner
└── Views/
    └── DashboardView.swift     # Logs / Metrics / Evaluate tabs
```

Stage completion is read from `Train/output/work/.stage_state/<stage>.json`
(written by `lib/stage_runner.py`); running stages are detected by log-file
modification time. Both are polled while the window is open, so the sidebar
updates even for runs started from a terminal.

## Usage

```bash
# Build
cd Train/UI
swift build

# Run
swift run

# Point the UI at a different pipeline tree (default: ~/Projects/ARO/ARO-Lang/Train)
ARO_TRAIN_DIR=/path/to/Train .build/debug/AROTrainer
```

## Notes

- The app runs `training.sh` as a child process and streams its stdout/stderr
  through a readability handler; stopping terminates the process and clears the
  queue.
- A stage that exits non-zero stops the queue and is flagged red in the
  toolbar and sidebar.
- The pipeline is designed to run for hours or days, so the app is built to
  handle long-running processes with proper cleanup on stop.
