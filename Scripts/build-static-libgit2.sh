#!/usr/bin/env bash
#
# build-static-libgit2.sh — build a self-contained static libgit2
# for `aro build` to link (GitLab #455).
#
# libgit2 is the last third-party dynamic dependency in a binary
# `aro build` produces, and on macOS it is the only one — the single
# Homebrew path that makes an otherwise system-only binary fail the
# ARO-0093 standalone contract.
#
# The distro archives do not solve it. Homebrew ships a libgit2.a,
# but built against llhttp, libssh2 and OpenSSL, and ships no
# libllhttp.a — linking it swaps a libgit2 dylib for an llhttp
# dylib. So we build one whose dependencies are only ever things
# the target already has:
#
#   bundled zlib          no libz
#   bundled HTTP parser   no llhttp
#   builtin regex         no libpcre
#   SSH off               no libssh2
#   TLS via the platform  SecureTransport (macOS) / OpenSSL (Linux)
#
# The regex backend is the one that bit in CI rather than locally:
# libgit2's cmake picks PCRE when it finds it, and the Swift image
# has it, so the archive came out referencing pcre_compile /
# pcre_exec / pcre_free with nothing to resolve them against. On a
# Mac with no PCRE it had quietly chosen regcomp_l and linked fine.
# Pinning the backend makes the archive the same everywhere.
#
# On macOS that leaves CoreFoundation and Security, both in
# /System, both always present. ARO-0093 permits system frameworks
# and nothing else, so this lands inside the contract.
#
# Usage:
#   Scripts/build-static-libgit2.sh [--version 1.9.6] [--prefix Vendor/libgit2]
#
# Output: <prefix>/lib/libgit2.a, where the linker looks by default
# (Libgit2Locator.vendoredRelativePath). Override the search with
# ARO_LIBGIT2_STATIC=/path/to/libgit2.a.

set -euo pipefail

VERSION=""
PREFIX=""
JOBS="$( (command -v nproc >/dev/null && nproc) || sysctl -n hw.ncpu 2>/dev/null || echo 4)"

while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --prefix)  PREFIX="$2"; shift 2 ;;
    --jobs)    JOBS="$2"; shift 2 ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PREFIX="${PREFIX:-$REPO_ROOT/Vendor/libgit2}"

# Pinned, not discovered (GitLab #611).
#
# This used to be `pkg-config --modversion libgit2` — the version of
# whatever the *host* happened to have installed — falling back to 1.9.6.
# So the archive shipped in a release depended on the build machine, and
# two CI runners with different libgit2 packages produced two different
# ARO releases. That is the opposite of what vendoring is for.
#
# `Sources/Clibgit2` is a shim over the system `git2.h`, so nothing in the
# tree pins the ABI on its behalf; this line is the pin. Bump it
# deliberately, having checked the release notes, rather than by upgrading
# a laptop.
#
# `--version` still overrides, for exactly that deliberate bump.
LIBGIT2_PINNED_VERSION="1.9.7"
if [ -z "$VERSION" ]; then
  VERSION="$LIBGIT2_PINNED_VERSION"
fi

command -v cmake >/dev/null || { echo "error: cmake is required" >&2; exit 1; }

echo "libgit2 $VERSION → $PREFIX"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

TARBALL="$WORK/libgit2.tar.gz"
URL="https://github.com/libgit2/libgit2/archive/refs/tags/v${VERSION}.tar.gz"

echo "==> fetching $URL"
# curl or wget, whichever the machine has. The Swift CI images ship
# wget and no curl, which failed this script at exit 127 with
# "curl: command not found" — a build-tooling assumption, not a
# missing dependency worth documenting.
if command -v curl >/dev/null 2>&1; then
  curl -sSLf -o "$TARBALL" "$URL"
elif command -v wget >/dev/null 2>&1; then
  wget -qO "$TARBALL" "$URL"
else
  echo "error: need curl or wget to fetch libgit2" >&2
  exit 1
fi
[ -s "$TARBALL" ] || { echo "error: download produced an empty file" >&2; exit 1; }
tar xzf "$TARBALL" -C "$WORK"
SRC="$WORK/libgit2-${VERSION}"
[ -d "$SRC" ] || { echo "error: unexpected archive layout" >&2; exit 1; }

case "$(uname -s)" in
  Darwin) TLS_BACKEND="SecureTransport" ;;
  # Linux: no TLS backend at all (GitLab #612).
  #
  # `USE_HTTPS=OpenSSL` made the "static" archive need libssl.so and
  # libcrypto.so — which the `standalone` profile forbids, which the Swift
  # Static Linux SDK does not ship, and whose sonames differ across
  # distributions (libssl.so.3 vs .1.1). An archive that is not
  # self-contained is the same failure this script exists to avoid, just
  # less obvious than the dynamic libgit2 it replaces.
  #
  # SecureTransport on Darwin is fine: it is part of the OS, which is
  # exactly the macOS contract (ARO-0093 §macOS).
  #
  # What this costs: libgit2 cannot itself speak HTTPS on Linux, so
  # `Clone` and `Fetch` over https:// fall back to the `git` CLI — which
  # `Push` and `Pull` already require, so it is a boundary the Git actions
  # already live with rather than a new one.
  *)      TLS_BACKEND="OFF" ;;
esac

echo "==> configuring (TLS: $TLS_BACKEND)"
cmake -S "$SRC" -B "$SRC/build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DBUILD_SHARED_LIBS=OFF \
  -DBUILD_TESTS=OFF \
  -DBUILD_CLI=OFF \
  -DBUILD_EXAMPLES=OFF \
  -DUSE_SSH=OFF \
  -DUSE_HTTPS="$TLS_BACKEND" \
  -DUSE_SHA1=CollisionDetection \
  -DUSE_HTTP_PARSER=builtin \
  -DUSE_BUNDLED_ZLIB=ON \
  -DREGEX_BACKEND=builtin \
  >/dev/null

echo "==> building with $JOBS jobs"
cmake --build "$SRC/build" -j "$JOBS" >/dev/null

echo "==> installing"
cmake --install "$SRC/build" >/dev/null

ARCHIVE="$PREFIX/lib/libgit2.a"
[ -f "$ARCHIVE" ] || { echo "error: $ARCHIVE was not produced" >&2; exit 1; }

# The archive must be alone in its directory. The autolinked -lgit2
# resolves by search order, so a dylib sitting beside it would win
# and the whole exercise would be silently undone.
if ls "$PREFIX/lib/"libgit2*.dylib "$PREFIX/lib/"libgit2*.so* >/dev/null 2>&1; then
  echo "error: a libgit2 shared library is present in $PREFIX/lib" >&2
  echo "       -lgit2 would resolve to it instead of the archive" >&2
  exit 1
fi

echo
echo "✅ $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
echo
echo "   aro build picks this up automatically from the repository root."
echo "   Elsewhere: export ARO_LIBGIT2_STATIC=$ARCHIVE"
