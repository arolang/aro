#!/usr/bin/env bash
# A failing Application-Start fails the run: exit 1, the error on the output,
# and nothing after the failed statement — in `aro run` and in the `aro build`
# binary alike (GitLab #963).
set -u

ARO="${ARO_BIN:-./.build/debug/aro}"
case "$ARO" in /*) ;; */*) ARO="$(pwd)/$ARO" ;; esac  # survives the cd below
APP="$(cd ./Examples/StartFailureExit && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; rm -f "$APP/StartFailureExit"' EXIT

check() {  # check <mode> <exit status> <output file>
    local mode="$1" status="$2" out="$3"
    [ "$status" = "1" ] || { echo "FAIL [$mode]: exit $status, expected 1"; cat "$out"; exit 1; }
    grep -q 'starting' "$out" \
        || { echo "FAIL [$mode]: Application-Start did not run"; cat "$out"; exit 1; }
    grep -q 'missing-settings' "$out" \
        || { echo "FAIL [$mode]: the error does not name the missing file"; cat "$out"; exit 1; }
    if grep -q '\[OK\] startup' "$out"; then
        echo "FAIL [$mode]: startup reported OK"; cat "$out"; exit 1
    fi
}

# Run from an empty directory so ./missing-settings.yaml cannot exist.
"$ARO" build "$APP" > "$WORK/build.log" 2>&1 \
    || { echo "FAIL [compiled]: aro build failed"; tail -20 "$WORK/build.log"; exit 1; }

(cd "$WORK" && "$ARO" run "$APP" > "$WORK/run.log" 2>&1)
check interpreter "$?" "$WORK/run.log"

(cd "$WORK" && "$APP/StartFailureExit" > "$WORK/bin.log" 2>&1)
check compiled "$?" "$WORK/bin.log"

echo "StartFailureExit: exit 1 in both modes"
