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
#               third-party dylib is a failure. macOS ships no static
#               Swift runtime at all, so the Swift libraries are part
#               of the OS and this is the honest contract there
#               (#460, #601). The minimum OS version is the other
#               half of it, and is printed above the check.
#               On Linux the same profile permits the C runtime and
#               what ships with it (libc, libm, libstdc++, libz, …)
#               and fails on anything else. A glibc `aro build` output
#               is expected to meet it once the Foundation archives
#               are linked statically (#600) — libcurl and ICU come in
#               through Foundation, and `swift_static/linux` ships
#               those archives despite the comment that long said it
#               did not.
#
#   static      (Linux) — nothing at all may be dynamic. `ldd` must
#               report "not a dynamic executable" (the vDSO and the
#               loader itself excepted).
#
#   regression  (any) — fails only on the specific third-party
#               libraries this epic removed, and reports everything
#               else for the record. Narrow on purpose: it is the
#               strongest claim that is *true today* on Linux, where
#               Foundation is still dynamic, so it is the one that
#               can block a merge. `-lxml2` outlived Kanna by a whole
#               migration (#456) and libgit2 was linked into every
#               binary whether or not the program used Git (#455);
#               this is what stops either coming back quietly.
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

# The macOS contract is "system-only dependencies, minimum macOS N"
# (ARO-0093 §macOS, GitLab #601). The minimum OS is half of that, so
# record it: a binary whose LC_BUILD_VERSION drifted from the runtime
# archive's target promises to run somewhere it cannot.
if [ "$PLATFORM" = "macos" ] && command -v vtool >/dev/null 2>&1; then
  echo "  build version:"
  vtool -show-build "$BINARY" 2>/dev/null \
    | grep -E 'platform|minos|sdk' | sed 's/^/    /' || true
fi

FAILURES=0

# Libraries this epic removed. Any of them reappearing is a
# regression whatever else the binary depends on.
FORBIDDEN="libgit2 libxml2"

if [ "$PROFILE" = "regression" ]; then
  case "$PLATFORM" in
    macos) DEPS=$(otool -L "$BINARY" | tail -n +2 | awk '{print $1}') ;;
    linux) DEPS=$(ldd "$BINARY" 2>/dev/null | awk '{print $1}') ;;
    *)     echo "error: unknown platform $PLATFORM" >&2; exit 2 ;;
  esac

  echo "  dependencies:"
  echo "$DEPS" | sed 's/^/    /'

  for name in $FORBIDDEN; do
    if echo "$DEPS" | grep -q "$name"; then
      echo "  ✗ $name is back — it was removed by the static-bin work" >&2
      FAILURES=$((FAILURES + 1))
    fi
  done

  if [ "$FAILURES" -gt 0 ]; then
    echo
    echo "FAIL: $FAILURES removed dependenc$([ "$FAILURES" -eq 1 ] && echo y || echo ies) reappeared." >&2
    exit 1
  fi
  echo "OK: none of the removed dependencies are back ($FORBIDDEN)."
  exit 0
fi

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
            continue
          fi
          # standalone (Linux): the C runtime and the libraries that
          # ship with it are part of any distro that can run a binary
          # at all. Everything else has to be installed by hand on the
          # target, which is precisely what #450 is removing — libgit2
          # was the last one (#455).
          #
          # This profile is the honest bar until the musl SDK lands
          # (#454). It is not "fully static", and it does not pretend
          # to be; it is "nothing the target does not already have".
          case "$SONAME" in
            libc.so*|libm.so*|libdl.so*|libpthread.so*|librt.so*|libutil.so*)
              ;;
            libstdc++.so*|libgcc_s.so*)
              # Pulled in by BoringSSL via NIOSSL. Present wherever a
              # C++ toolchain runtime is, which is every glibc distro.
              ;;
            libz.so*)
              ;;
            *)
              echo "  ✗ third-party dynamic dependency: $SONAME" >&2
              FAILURES=$((FAILURES + 1))
              ;;
          esac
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
