#!/bin/sh
# Regenerate Train/data/served/ from the Swift registry (GitLab #919).
#
# `aro ask` attaches its tool registry — built-ins plus the `aro mcp` bridge —
# to every request, and the training rows are rendered from this export, so
# the two cannot drift. Run it whenever a tool is added, renamed, re-described
# or re-scoped; `ServedFormatExportTests` (swift test) and
# `lib/tests/test_served_format.py` fail until you do. Then regenerate the
# datasets (NB17 onward) — the model was trained on the old set.
#
#   sh Train/scripts/export_served_format.sh
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"
# The MCP tools come from a running `aro mcp`; build the aro of THIS checkout,
# or the bridge would list whatever tools the installed binary has.
swift build --build-system native --product aro
BIN="$ROOT/.build/debug/aro"
ARO_REGENERATE_SERVED_FORMAT=1 ARO_BIN="$BIN" \
    swift test --build-system native --filter ServedFormatExportTests
# Twice: the golden rendering reads the export the first pass wrote.
ARO_REGENERATE_SERVED_FORMAT=1 ARO_BIN="$BIN" \
    swift test --build-system native --filter ServedFormatExportTests
swift test --build-system native --filter ServedFormatExportTests
git -C "$ROOT" status --short Train/data/served
