#!/usr/bin/env bash
# Run the full ARO training pipeline from the command line.
#
# Executes Train/notebooks/00_META_PIPELINE.ipynb headlessly via jupyter
# nbconvert. The META_PIPELINE itself runs every numbered notebook
# (01 → 24) in sequence, each in its own kernel, with live status output.
#
# Usage:
#   Train/training.sh                  # run the full pipeline
#   Train/training.sh --from 17        # resume: run notebook 17 onward, skip
#                                        every notebook numbered below it.
#                                        Accepts "17" or "18_finetune".
#   Train/training.sh --skip 03,07     # skip specific notebooks (forwarded
#                                        as SKIP env var read by the meta
#                                        notebook). Combine with --from.
#   Train/training.sh --exact 18       # run notebook 18 only, then stop.
#                                        Accepts "18" or "18_finetune".
#                                        Cannot be combined with --from.
#   Train/training.sh --no-stop        # keep going past failing notebooks
#                                        (default: STOP_ON_FAILURE=True)
#   Train/training.sh --fresh          # let 01_init wipe output/work even
#                                        when later stages left output there,
#                                        and forget every stage completion
#                                        record (same as ARO_TRAIN_FRESH=1)
#   Train/training.sh --force 11,15    # run these stages even when their
#                                        completion record says nothing changed
#   Train/training.sh --no-cache       # run every stage and generate every
#                                        LLM call afresh (records and the
#                                        generation cache are still written)
#   Train/training.sh --rehearse       # every stage end to end on a tiny
#                                        model, capped generation/training,
#                                        under output/rehearsal/, no uploads
#   Train/training.sh --proxy --data DIR --label NAME
#                                      # data ablation instead of a run: train
#                                        a small proxy on a sample of DIR and
#                                        score it on the functional benchmark,
#                                        ≤ 1 h (scripts/proxy_ablation.py)
#   Train/training.sh --forge [--rounds N] [--tasks N] [--train-student] [--approve]
#                                      # the self-improving loop (GitLab #946):
#                                        `aro ask` attempts tasks, the toolchain
#                                        judges, verified rows train a proxy
#                                        (and with --train-student the 8B
#                                        student, gated on the served path;
#                                        --approve promotes). Runs the ARO
#                                        application Train/scripts/forge;
#                                        ARO_FORGE_ENGINE=python runs the same
#                                        steps from Python. Every other flag
#                                        (--k, --model, --max-tokens, …) goes to
#                                        `python -m forge start --help`.
#
# A rerun skips (⏭️ cached) every stage whose code, config, environment and
# declared inputs (lib/stage_graph.py) are unchanged since it last succeeded
# and whose outputs are still there; see output/work/.stage_state/.
#   Train/training.sh --no-execute     # generate the meta script but don't
#                                        run it (smoke test the wiring without
#                                        burning GPU time)
#
# The meta notebook is converted to a plain script and run with `python -u`
# so per-notebook progress streams live to your terminal (▶ / ✅ done / a
# running done/failed/skipped tally after each notebook) instead of being
# buffered inside nbconvert until the whole run ends.
#
# Outputs:
#   Train/logs/stages/00_META_PIPELINE.gen.py           generated script
#   Train/logs/stages/<NN>_*.ipynb                       per-step executed
#                                                                notebooks
#   Train/logs/stages/<NN>_*.log                         per-step full logs
#   Per-notebook progress streams live to your terminal.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NB_DIR="${SCRIPT_DIR}/notebooks"          # pipeline stages 00–27
LIB_DIR="${SCRIPT_DIR}/lib"               # config + shared modules
TOOLS_DIR="${SCRIPT_DIR}/scripts"         # standalone stages + helper CLIs
META_NB="${NB_DIR}/00_META_PIPELINE.ipynb"
OUT_DIR="${SCRIPT_DIR}/logs/stages"

if [[ ! -f "${META_NB}" ]]; then
  echo "error: META_PIPELINE not found at ${META_NB}" >&2
  exit 2
fi

mkdir -p "${OUT_DIR}"

# Parse our own flags before handing the remainder to nbconvert.
EXECUTE=1
PROXY=0
FORGE=0
SKIP=""
FROM=""
EXACT=""
STOP_ON_FAILURE=""
EXTRA_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip)
      SKIP="$2"
      shift 2
      ;;
    --from)
      # Start at notebook N: skip every notebook numbered below it. Accepts
      # "17" or "18_finetune" — only the leading number is used.
      FROM="${2%%_*}"
      shift 2
      ;;
    --exact)
      # Run exactly notebook N and stop after it. Same "18" / "18_finetune"
      # forms as --from.
      EXACT="${2%%_*}"
      shift 2
      ;;
    --no-stop)
      STOP_ON_FAILURE="False"
      shift
      ;;
    --rehearse)
      # paths.REHEARSAL: tiny teacher and student, capped tokens/iterations,
      # its own output tree, PUBLISH_ALLOWED false. Always fresh, and the
      # release gate grades the core suite, not the 1,000-task release one.
      export ARO_TRAIN_REHEARSAL=1 ARO_TRAIN_FRESH=1 ARO_GATE_SUITE=core
      unset HF_TOKEN
      shift
      ;;
    --fresh)
      export ARO_TRAIN_FRESH=1
      shift
      ;;
    --force)
      # Same "11" / "11_synthetic…" forms as --skip, comma-separated.
      export ARO_TRAIN_FORCE="$2"
      shift 2
      ;;
    --proxy)
      PROXY=1
      shift
      ;;
    --forge)
      FORGE=1
      shift
      ;;
    --no-cache)
      export ARO_TRAIN_NO_CACHE=1
      export ARO_TRAIN_GEN_CACHE=off
      shift
      ;;
    --no-execute)
      EXECUTE=0
      shift
      ;;
    --)
      shift
      EXTRA_ARGS+=("$@")
      break
      ;;
    -h|--help)
      sed -n '2,68p' "$0"
      exit 0
      ;;
    *)
      EXTRA_ARGS+=("$1")
      shift
      ;;
  esac
done

if [[ -n "${EXACT}" && -n "${FROM}" ]]; then
  echo "error: --exact and --from are mutually exclusive" >&2
  exit 2
fi

# ── Virtualenv + requirements management ──────────────────────────────────
# Every run uses Train/.venv with the exact stack pinned in
# Train/requirements.txt. Creating a venv is idempotent: we recreate it
# only when missing; we run `pip install -r` every time but pip skips
# packages already at the right version, so the cost on warm runs is just
# the wheel-cache lookup.
#
# Set ARO_TRAIN_PYTHON to override the bootstrap python (the one that
# *creates* the venv). The venv's own python is used for everything else.

VENV_DIR="${SCRIPT_DIR}/.venv"
REQS_FILE="${SCRIPT_DIR}/requirements.txt"
BOOTSTRAP_PYTHON="${ARO_TRAIN_PYTHON:-python3}"

if [[ ! -x "${VENV_DIR}/bin/python" ]]; then
  echo "==> Creating venv at ${VENV_DIR}"
  "${BOOTSTRAP_PYTHON}" -m venv "${VENV_DIR}"
fi

PYTHON="${VENV_DIR}/bin/python"

# ── Which aro ────────────────────────────────────────────────────────────
# Most stages shell out to a bare `aro`, and on a developer machine the first
# one on PATH is the installed release — so the corpus, the gates and the
# training pairs were checked against last month's language rather than this
# checkout's. Resolve it once, the way aro_oracle.aro_bin() does (ARO_BIN, then
# this repo's own build, then PATH), make it absolute (the sandbox runs stages
# from a temp directory, where a relative path names nothing), and put its
# directory first on PATH so every bare `aro` agrees.
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
if [[ -z "${ARO_BIN:-}" ]]; then
  for candidate in "${REPO_ROOT}/.build/release/aro" "${REPO_ROOT}/.build/debug/aro"; do
    if [[ -x "${candidate}" ]]; then ARO_BIN="${candidate}"; break; fi
  done
fi
if [[ -z "${ARO_BIN:-}" ]]; then
  ARO_BIN="$(command -v aro || true)"
fi
if [[ -z "${ARO_BIN}" || ! -x "${ARO_BIN}" ]]; then
  echo "error: no aro binary — build one (make aro) or set ARO_BIN" >&2
  exit 2
fi
ARO_BIN="$(cd "$(dirname "${ARO_BIN}")" && pwd)/$(basename "${ARO_BIN}")"
export ARO_BIN
export PATH="$(dirname "${ARO_BIN}"):${PATH}"
echo "==> aro: ${ARO_BIN} ($("${ARO_BIN}" --version 2>/dev/null | head -1))"

# `aro ask` runs the model on the GPU through MLX, which needs its compiled
# Metal shaders beside the binary. SwiftPM does not compile .metal files, so a
# local build has none until tools/build-metallib.sh runs; without it every
# served-path evaluation in stages 26/27 fails ("MLX Metal shader library not
# found") hours into the run. Build it now, for a binary of this checkout.
if [[ "$(uname -s)" == "Darwin" ]]; then
  ARO_BIN_DIR="$(dirname "${ARO_BIN}")"
  if [[ ! -f "${ARO_BIN_DIR}/mlx-swift_Cmlx.bundle/default.metallib" \
        && ! -f "${ARO_BIN_DIR}/mlx.metallib" \
        && ! -f "${ARO_BIN_DIR}/../share/aro/mlx.metallib" ]]; then
    if [[ "${ARO_BIN_DIR}" == "${REPO_ROOT}/.build/"* ]]; then
      echo "==> building MLX Metal shaders for ${ARO_BIN}"
      MODE="$(basename "${ARO_BIN_DIR}")"
      (cd "${REPO_ROOT}" && bash tools/build-metallib.sh "${MODE}" "${ARO_BIN_DIR}")
    else
      echo "warning: no mlx.metallib beside ${ARO_BIN}; aro ask cannot run a model" >&2
    fi
  fi
fi

# Every child process — the meta script, each stage kernel, the tools they
# shell out to — imports the library by bare name (`import config`).
export PYTHONPATH="${LIB_DIR}:${TOOLS_DIR}${PYTHONPATH:+:${PYTHONPATH}}"

# Always upgrade pip first — old pips silently drop newer wheel formats
# and confuse the error reporting later in the install.
"${PYTHON}" -m pip install --quiet --upgrade pip >/dev/null 2>&1 || true

if [[ -f "${REQS_FILE}" ]]; then
  echo "==> Installing/upgrading requirements from ${REQS_FILE#${SCRIPT_DIR}/}"
  "${PYTHON}" -m pip install --quiet --upgrade -r "${REQS_FILE}"
else
  echo "warning: ${REQS_FILE} missing; falling back to minimal install"
  "${PYTHON}" -m pip install --quiet nbconvert nbclient nbformat ipykernel
fi

# mlx-lm ships Qwen3 MoE routers that forget to stop the gradient on their
# expert indices, so the first LoRA backward pass dies with "[gather_axis]
# Cannot calculate VJP with respect to indices" — after validation has already
# run clean, which makes it look like a data problem. Re-apply the missing
# stop_gradient to the freshly installed package. Idempotent, and a no-op once
# upstream fixes it; see Train/scripts/patch_mlx_lm.py.
"${PYTHON}" "${TOOLS_DIR}/patch_mlx_lm.py"

# ── Proxy ablation (GitLab #945) ──────────────────────────────────────────
# Not a pipeline run: no teacher, no preflight, no 60 GB prefetch. The rest of
# the command line (--data, --label, --iters, --baseline, --compare, …) goes
# to the script. `${A[@]+…}`: bash 3.2 (macOS) treats an empty array as unset.
if [[ "${PROXY}" -eq 1 ]]; then
  echo "==> proxy ablation (scripts/proxy_ablation.py)"
  exec "${PYTHON}" -u "${TOOLS_DIR}/proxy_ablation.py" ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}
fi

# ── The forge (GitLab #946) ───────────────────────────────────────────────
# Not a pipeline run either: no preflight and no 60 GB prefetch, because the
# rounds load only the candidate (and, with --teacher, the teacher) — the
# steps that train (--train-student) and package (--approve) call this script
# again with --exact 22 / --exact 27, and those runs do their own checks.
# `--rounds` is the ARO application's; everything else is the round
# configuration `python -m forge start` reads, passed after `--`.
if [[ "${FORGE}" -eq 1 ]]; then
  FORGE_ROUNDS=1
  FORGE_ARGS=()
  set -- ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --rounds) FORGE_ROUNDS="$2"; shift 2 ;;
      *) FORGE_ARGS+=("$1"); shift ;;
    esac
  done
  export ARO_FORGE_PYTHON="${PYTHON}"
  if [[ "${ARO_FORGE_ENGINE:-aro}" == "python" ]]; then
    echo "==> forge (python -m forge round): ${FORGE_ROUNDS} round(s)"
    exec "${PYTHON}" -u -m forge round --rounds "${FORGE_ROUNDS}" ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"}
  fi
  echo "==> forge (aro run Train/scripts/forge): ${FORGE_ROUNDS} round(s)"
  exec "${ARO_BIN}" run "${TOOLS_DIR}/forge" --rounds "${FORGE_ROUNDS}" -- ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"}
fi

# ── mlx preflight (GitLab #793) ───────────────────────────────────────────
# LoRA on the 30B MoE teacher used to die inside its first validation pass
# because the metallib mlx shipped had no float32 `steel_gather_mm_rhs_nax`
# kernel (Train/docs/ISSUE-MLX.md). The workaround was a source build of mlx with a
# one-line patch — which the `pip install --upgrade` just above was free to
# replace, silently, with a wheel that would crash again hours later.
#
# Run the check here, immediately after the install and before any GPU time is
# spent. It takes about a second: it looks for the kernel inside the metallib
# this interpreter will load, rather than trusting the version string, because
# a cached wheel or a hand-built mlx can make those two disagree.
#
# Exit 2 means "not applicable" (not Apple Silicon, mlx not installed) and is
# not a failure. Set ARO_TRAIN_SKIP_MLX_PREFLIGHT=1 to run anyway.
if [[ "${ARO_TRAIN_SKIP_MLX_PREFLIGHT:-0}" != "1" ]]; then
  echo "==> mlx preflight"
  set +e
  "${PYTHON}" "${TOOLS_DIR}/mlx_preflight.py"
  PREFLIGHT_STATUS=$?
  set -e
  if [[ ${PREFLIGHT_STATUS} -eq 1 ]]; then
    echo
    echo "Refusing to start: this mlx build cannot train the MoE teacher." >&2
    echo "See ${SCRIPT_DIR}/docs/ISSUE-MLX.md. Override with ARO_TRAIN_SKIP_MLX_PREFLIGHT=1." >&2
    exit 3
  fi
fi

# ── Model prefetch ───────────────────────────────────────────────────────────
# Download the model here, in the terminal, rather than inside the first stage
# that loads it — where the download is invisible to the stall watchdog and a
# slow 60 GB fetch is killed as a hang.
if [[ "${ARO_TRAIN_SKIP_MODEL_PREFETCH:-0}" != "1" ]]; then
  echo "==> model prefetch"
  if ! (cd "${NB_DIR}" && "${PYTHON}" "${TOOLS_DIR}/model_prefetch.py"); then
    echo "Refusing to start: the model could not be downloaded." >&2
    echo "Re-run to resume, or set ARO_TRAIN_SKIP_MODEL_PREFETCH=1." >&2
    exit 4
  fi
fi

# Register a Jupyter kernel inside the venv so nbconvert can resolve
# 'python3' to *our* interpreter instead of the system one. Idempotent.
"${PYTHON}" -m ipykernel install --user --name=aro-train --display-name='ARO Train' \
    >/dev/null 2>&1 || true

# Forward SKIP / STOP_ON_FAILURE into the meta notebook via env vars. The
# meta notebook reads them at runtime (the cell sets defaults only when
# the var is unset), so this is the seam for the CLI options above.
[[ -n "${SKIP}" ]] && export ARO_TRAIN_SKIP="${SKIP}"
[[ -n "${FROM}" ]] && export ARO_TRAIN_FROM="${FROM}"
[[ -n "${EXACT}" ]] && export ARO_TRAIN_EXACT="${EXACT}"
[[ -n "${STOP_ON_FAILURE}" ]] && export ARO_TRAIN_STOP_ON_FAILURE="${STOP_ON_FAILURE}"

# Default to the venv kernel we just registered so notebook cells run
# with the requirements.txt environment, not the system one. Export so
# child subprocesses (the meta notebook spawns one per child notebook
# via `jupyter nbconvert --execute`) inherit the same choice.
export KERNEL_NAME="${KERNEL_NAME:-aro-train}"

# Run the orchestrator as a plain, UNBUFFERED Python script instead of via
# `jupyter nbconvert --execute`. nbconvert captures every cell's stdout into
# the output .ipynb and never echoes it to the terminal, so the per-notebook
# progress (the run loop's ▶ / ✅ done / running done/failed/skipped tally)
# was invisible until the entire run finished — which looked like the pipeline
# "just stopping". Converting the meta notebook to a script and running it with
# `python -u` streams each line live. The CHILD notebooks are still executed
# from inside the orchestrator, through lib/nb_exec.py — which streams each
# cell's output the same way for the same reason, since the stall watchdog that
# decides whether a stage is wedged has nothing but that log to read. Their full
# output lands in ${OUT_DIR}/<NN>_*.log and their executed copies in ${OUT_DIR}.
META_PY="${OUT_DIR}/00_META_PIPELINE.gen.py"
"${PYTHON}" -m jupyter nbconvert --to script --stdout "${META_NB}" > "${META_PY}"

echo "==> Running META_PIPELINE (live)"
echo "    notebook:  ${META_NB}"
echo "    script:    ${META_PY}"
echo "    logs:      ${OUT_DIR}/<NN>_*.log  (per child notebook)"
echo "    from:      ${ARO_TRAIN_FROM:-(start)}"
echo "    exact:     ${ARO_TRAIN_EXACT:-(all)}"
echo "    skip:      ${ARO_TRAIN_SKIP:-(none)}"
echo "    force:     ${ARO_TRAIN_FORCE:-(none)}"
echo "    cache:     $([[ "${ARO_TRAIN_NO_CACHE:-0}" == "1" ]] && echo off || echo on)"
echo "    stop-on-failure: ${ARO_TRAIN_STOP_ON_FAILURE:-True (default)}"
echo "    kernel:    ${KERNEL_NAME}"
echo

if [[ "${EXECUTE}" -eq 0 ]]; then
  echo "--no-execute: generated ${META_PY} without running it."
  exit 0
fi

# Run from the notebook directory (Train/notebooks), NOT training.sh's own dir.
# The meta notebook derives SCRIPT_DIR/OUTPUT_DIR and the child-notebook paths
# from `Path('.')`, i.e. the process cwd. `nbconvert --execute` used to set the
# kernel cwd to the notebook's directory for us; running as a script we must cd
# there ourselves, or it looks for 03_corpus_collection.ipynb in the wrong place.
cd "${NB_DIR}"
# -u: unbuffered stdout/stderr so progress streams line-by-line.
"${PYTHON}" -u "${META_PY}"
META_STATUS=$?

# Post-training PDF report: a management summary, the charts that best describe
# training quality (each explained by the local Qwen model), and a conclusion,
# saved to Train/logs/reports/. Best-effort — never fails the run.
echo
echo "==> Generating post-training report (Train/logs/reports/)"
"${PYTHON}" "${TOOLS_DIR}/generate_training_report.py" \
  || echo "  (report generation skipped/failed — see output above)"

exit ${META_STATUS}
