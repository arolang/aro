#!/usr/bin/env bash
# A deferred action's failure stops the statement that first reads its result
# (ARO-0088 §3, GitLab #960): the run exits 1 with the git error, and the Log
# that would have printed the empty value's length never runs. Both modes.
set -u

ARO="${ARO_BIN:-./.build/debug/aro}"
case "$ARO" in /*) ;; *) ARO="$PWD/$ARO" ;; esac
APP="$PWD/Examples/DeferredFailureRead"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; rm -f "$APP/DeferredFailureRead"' EXIT
mkdir "$WORK/not-a-repository"   # exists, but is not a git repository

check() {  # check <mode> <command...>
    local mode="$1"; shift
    (cd "$WORK" && exec "$@") > "$WORK/$mode.log" 2>&1
    local status=$?
    [ "$status" = "1" ] || { echo "FAIL [$mode]: exit $status, expected 1"; cat "$WORK/$mode.log"; exit 1; }
    # The two modes word it differently ("Cannot retrieve the log from the
    # git: …" / "Not a Git repository: …"); both name the path.
    grep -q 'not-a-repository' "$WORK/$mode.log" \
        || { echo "FAIL [$mode]: the git error was not reported"; cat "$WORK/$mode.log"; exit 1; }
    if grep -q 'Recent commits' "$WORK/$mode.log"; then
        echo "FAIL [$mode]: a statement ran on the failed read's empty value"; cat "$WORK/$mode.log"; exit 1
    fi
}

check interpreter "$ARO" run "$APP"

"$ARO" build "$APP" > "$WORK/build.log" 2>&1 \
    || { echo "FAIL [compiled]: aro build failed"; tail -20 "$WORK/build.log"; exit 1; }
check compiled "$APP/DeferredFailureRead"

echo "DeferredFailureRead: the read fails in both modes"
