#!/usr/bin/env bash
# A failing event handler fails the run: exit 1 and a one-line summary on
# stderr, in `aro run` and in the `aro build` binary alike (GitLab #955).
set -u

ARO="${ARO_BIN:-./.build/debug/aro}"
APP=./Examples/HandlerFailureExit
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; rm -f "$APP/HandlerFailureExit"' EXIT

check() {  # check <mode> <exit status> <output file>
    local mode="$1" status="$2" out="$3"
    [ "$status" = "1" ] || { echo "FAIL [$mode]: exit $status, expected 1"; cat "$out"; exit 1; }
    grep -q '\[ARO\] 1 event handler failed: Reject Order' "$out" \
        || { echo "FAIL [$mode]: no handler-failure summary"; cat "$out"; exit 1; }
    grep -q '\[OK\] startup' "$out" \
        || { echo "FAIL [$mode]: startup did not complete"; cat "$out"; exit 1; }
}

"$ARO" run "$APP" > "$WORK/run.log" 2>&1
check interpreter "$?" "$WORK/run.log"

"$ARO" build "$APP" > "$WORK/build.log" 2>&1 \
    || { echo "FAIL [compiled]: aro build failed"; tail -20 "$WORK/build.log"; exit 1; }
"$APP/HandlerFailureExit" > "$WORK/bin.log" 2>&1
check compiled "$?" "$WORK/bin.log"

echo "HandlerFailureExit: exit 1 in both modes"
