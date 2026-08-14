#!/usr/bin/env bash
#
# check-dynamic-deps.sh — assert a built binary carries no
# unexpected dynamic dependencies (GitLab #462).
#
# The static-bin work is only true for as long as nobody adds a
# link flag. This is the gate that notices: it reads the binary's
# actual dynamic dependencies and fails on anything outside a
# per-platform allowlist.
#
# Usage:
#   Scripts/check-dynamic-deps.sh <binary> [--platform linux|macos]
#                                          [--profile standalone|static]
#
# Profiles:
#   standalone  (macOS default) — system dylibs from /usr/lib and
#               /System/Library are expected and permitted; ANY
#               third-party dylib is a failure. macOS cannot link
#               libSystem statically, so this is the honest
#               contract there (#460).
#   static      (Linux) — nothing at all may be dynamic. `ldd` must
#               report "not a dynamic executable" (the vDSO and the
#               loader itself excepted).
#
# Exit codes: 0 clean · 1 unexpected dependency · 2 usage error.

set -euo pipefail

BINARY=""
PLATFORM=""
PROFILE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --platform) PLATFORM="$2"; shift 2 ;;
    --profile)  PROFILE="$2"; shift 2 ;;
    -h|--help)  sed -n '2,26p' "$0"; exit 0 ;;
    *)          BINARY="$1"; shift ;;
  esac
done

if [ -z "$BINARY" ]; then
  echo "usage: $0 <binary> [--platform linux|macos] [--profile standalone|static]" >&2
  exit 2
fi
if [ ! -f "$BINARY" ]; then
  echo "error: $BINARY not found" >&2
  exit 2
fi

if [ -z "$PLATFORM" ]; then
  case "$(uname -s)" in
    Darwin) PLATFORM="macos" ;;
    *)      PLATFORM="linux" ;;
  esac
fi
if [ -z "$PROFILE" ]; then
  case "$PLATFORM" in
    macos) PROFILE="standalone" ;;
    *)     PROFILE="static" ;;
  esac
fi

echo "Checking $BINARY  (platform=$PLATFORM profile=$PROFILE)"
FAILURES=0

case "$PLATFORM" in
  macos)
    DEPS=$(otool -L "$BINARY" | tail -n +2 | awk '{print $1}')
    echo "$DEPS" | sed 's/^/  /'
    while IFS= read -r dep; do
      [ -z "$dep" ] && continue
      case "$dep" in
        /usr/lib/*|/System/Library/*)
          # Expected: macOS cannot statically link libSystem or the
          # system frameworks. That's the documented boundary of
          # "standalone" on this platform (#460).
          ;;
        @rpath/*|@loader_path/*|@executable_path/*)
          echo "  ✗ bundled/relative dependency: $dep" >&2
          FAILURES=$((FAILURES + 1))
          ;;
        *)
          echo "  ✗ third-party dynamic dependency: $dep" >&2
          FAILURES=$((FAILURES + 1))
          ;;
      esac
    done <<< "$DEPS"
    ;;

  linux)
    if OUT=$(ldd "$BINARY" 2>&1); then
      if echo "$OUT" | grep -q "not a dynamic executable"; then
        echo "  not a dynamic executable"
      else
        echo "$OUT" | sed 's/^/  /'
        while IFS= read -r line; do
          # linux-vdso is injected by the kernel and ld-linux /
          # ld-musl is the loader itself — neither is something the
          # target machine has to provide.
          case "$line" in
            *linux-vdso*|*ld-linux*|*ld-musl*|"") continue ;;
          esac
          SONAME=$(echo "$line" | awk '{print $1}')
          [ -z "$SONAME" ] && continue
          if [ "$PROFILE" = "static" ]; then
            echo "  ✗ dynamic dependency in a static build: $SONAME" >&2
            FAILURES=$((FAILURES + 1))
          fi
        done <<< "$OUT"
      fi
    else
      # `ldd` exits non-zero for a static binary on some distros
      # and prints the same sentence — treat that as clean.
      if echo "$OUT" | grep -q "not a dynamic executable"; then
        echo "  not a dynamic executable"
      else
        echo "  ✗ ldd failed: $OUT" >&2
        FAILURES=$((FAILURES + 1))
      fi
    fi
    ;;

  *)
    echo "error: unknown platform $PLATFORM" >&2
    exit 2
    ;;
esac

if [ "$FAILURES" -gt 0 ]; then
  echo
  echo "FAIL: $FAILURES unexpected dynamic dependenc$([ "$FAILURES" -eq 1 ] && echo y || echo ies)." >&2
  echo "If this is intentional, widen the allowlist in $0 and say why." >&2
  exit 1
fi

echo "OK: no unexpected dynamic dependencies."
