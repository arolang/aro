#!/usr/bin/env bash
# A Keepalive in an event handler blocks until SIGINT and then exits 0, in
# `aro run` and in the `aro build` binary (GitLab #956).
#
# ARO_EVENT_HANDLER_TIMEOUT=1 shrinks the shutdown drain's stall window, so a
# drain that took the waiting handler for a stalled one would abandon it — and
# exit 1 — within about a second, well before the 4 s check below.
set -u

ARO="${ARO_BIN:-./.build/debug/aro}"
case "$ARO" in /*) ;; *) ARO="$PWD/$ARO" ;; esac
APP="$PWD/Examples/KeepaliveInHandler"
WORK="$(mktemp -d)"
PID=""
trap '[ -n "$PID" ] && kill -9 "$PID" 2>/dev/null; rm -rf "$WORK"; rm -f "$APP/KeepaliveInHandler"' EXIT
export ARO_EVENT_HANDLER_TIMEOUT=1

check() {  # check <mode> <command...>
    local mode="$1"; shift
    # Run from an empty directory: the file monitor watches ".".
    (cd "$WORK" && exec "$@") > "$WORK/$mode.log" 2>&1 &
    PID=$!
    sleep 4
    kill -0 "$PID" 2>/dev/null \
        || { echo "FAIL [$mode]: exited before SIGINT"; cat "$WORK/$mode.log"; exit 1; }
    grep -q watching "$WORK/$mode.log" \
        || { echo "FAIL [$mode]: the handler never ran"; cat "$WORK/$mode.log"; exit 1; }
    kill -INT "$PID"
    wait "$PID"; local status=$?
    PID=""
    [ "$status" = "0" ] \
        || { echo "FAIL [$mode]: exit $status after SIGINT, expected 0"; cat "$WORK/$mode.log"; exit 1; }
}

check interpreter "$ARO" run "$APP"

"$ARO" build "$APP" > "$WORK/build.log" 2>&1 \
    || { echo "FAIL [compiled]: aro build failed"; tail -20 "$WORK/build.log"; exit 1; }
check compiled "$APP/KeepaliveInHandler"

echo "KeepaliveInHandler: blocks until SIGINT in both modes"
