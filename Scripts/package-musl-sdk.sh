#!/usr/bin/env bash
#
# package-musl-sdk.sh — the link-only part of the Swift Static Linux SDK,
# for shipping beside `aro` (GitLab #458).
#
# `aro build --target *-linux-musl` needs the SDK's sysroot and archives to
# link, but not its Swift modules, headers or toolchain: the application is
# compiled by ARO, not by swiftc. This copies exactly what the link reads —
#
#   usr/lib/*.a, crt*.o                     musl libc, libc++, curl, ssl, z, …
#   usr/lib/swift_static/linux-static/*.a   the Swift and Foundation archives
#   usr/lib/swift_static/linux-static/<arch>/swiftrt.o
#   usr/lib/swift_static/linux-static/*.lnk
#   usr/lib/swift/clang/lib                 the SDK's compiler-rt
#
# — into <out>/<arch>-swift-linux-musl/, the flattened layout
# StaticLinuxSDK accepts. Installed at <prefix>/lib/aro/swift-sdk, it is
# found without configuration; elsewhere, ARO_SWIFT_SDK=<out>.
#
# Usage:
#   Scripts/package-musl-sdk.sh --out dist/lib/aro/swift-sdk [--arch aarch64] [--sdk <bundle dir>]

set -euo pipefail

OUT=""
ARCH=""
SDK=""
while [ $# -gt 0 ]; do
  case "$1" in
    --out)  OUT="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --sdk)  SDK="$2"; shift 2 ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$OUT" ] || { echo "error: --out is required" >&2; exit 2; }
if [ -z "$ARCH" ]; then
  case "$(uname -m)" in x86_64|amd64) ARCH=x86_64 ;; aarch64|arm64) ARCH=aarch64 ;; esac
fi

if [ -z "$SDK" ]; then
  for root in "${ARO_SWIFT_SDK:-}" "$HOME/.swiftpm/swift-sdks" "$HOME/Library/org.swift.swiftpm/swift-sdks" "$HOME/.config/swiftpm/swift-sdks"; do
    [ -n "$root" ] && [ -d "$root" ] || continue
    SDK="$(find "$root" -maxdepth 6 -type d -path "*musl*.sdk/$ARCH" 2>/dev/null | sort | tail -1)"
    [ -n "$SDK" ] && break
  done
fi
[ -n "$SDK" ] && [ -d "$SDK/usr/lib/swift_static/linux-static" ] || {
  echo "error: no Static Linux SDK sysroot for $ARCH found; pass --sdk <…/musl-x.y.z.sdk/$ARCH>" >&2
  exit 1
}

DEST="$OUT/$ARCH-swift-linux-musl"
echo "Static Linux SDK ($ARCH): $SDK → $DEST"
rm -rf "$DEST"
mkdir -p "$DEST/usr/lib/swift_static/linux-static/$ARCH" "$DEST/usr/lib/swift/clang"

cp -L "$SDK"/usr/lib/*.a "$SDK"/usr/lib/*.o "$DEST/usr/lib/"
cp "$SDK"/usr/lib/swift_static/linux-static/*.a "$DEST/usr/lib/swift_static/linux-static/"
cp "$SDK"/usr/lib/swift_static/linux-static/*.lnk "$DEST/usr/lib/swift_static/linux-static/"
cp "$SDK/usr/lib/swift_static/linux-static/$ARCH/swiftrt.o" "$DEST/usr/lib/swift_static/linux-static/$ARCH/"
cp -RL "$SDK/usr/lib/swift/clang/lib" "$DEST/usr/lib/swift/clang/"

echo "✅ $(du -sh "$DEST" | cut -f1) in $DEST"
