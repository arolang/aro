# ARORuntime static-linking compatibility layer

**Goal:** make `libARORuntime.a` statically linkable so `aro build` no longer
requires a full Swift toolchain install — only `clang` (already used as the link
driver in `AROCompiler/Linker.swift`) plus the bundled static Swift stdlib.

## Why full `Foundation` is the blocker

The link line in `Linker.swift` unconditionally pulls in `libFoundation`,
`libFoundationEssentials`, and `libFoundationNetworking`. On Linux, full
`Foundation` is **dynamic-only** — it depends on ICU / libcurl / libxml and is
not shipped in `swift_static/linux` (see the comment at
`Linker.swift:565`). `FoundationEssentials` (the pure-Swift core: `Data`,
`String`, `Date`, `JSONEncoder`, `URL`, `FileManager`) **is** statically
linkable. So the path to a self-contained runtime is to move every source file
off full `Foundation` and onto `FoundationEssentials`, isolating the handful of
places that genuinely need OS-facing APIs.

## Inventory (at branch `feature/staticly`)

170 of 184 runtime files imported `Foundation`. Classification by the
non-Essentials APIs they use:

| Bucket | Files | Blocking APIs |
|--------|------:|---------------|
| **Flippable** (this branch) | **89** | none — moved to conditional `FoundationEssentials` |
| Hard | 44 | `FileHandle` (98), `URLSession`/`FoundationNetworking`, `Process`/`Pipe`, `RunLoop`, `Timer`, `NSCache`, streams |
| Regex/date/NS-lite | 37 | `NSRegularExpression`, `ISO8601DateFormatter`/`DateFormatter`/`Calendar`/`TimeZone`, `NSString`/`NSRange`/`NSNumber`/`NSNull` |

## Done in this branch (Phase 1)

- **`AROLock.swift`** — pure-Swift `AROLock` / `ARORecursiveLock` backed directly
  by `pthread`, replacing `NSLock` / `NSRecursiveLock` (67 uses). Their API
  mirrors `NSLock`, so adoption was a mechanical type-name swap. This alone freed
  19 files that were blocked only by locks.
- **89 files** moved from `import Foundation` to:
  ```swift
  #if canImport(FoundationEssentials)
  import FoundationEssentials
  #else
  import Foundation
  #endif
  ```

## Done in this branch (Phase 2)

- **`RegexCache` rewritten** to compile and cache the standard library's `Regex`
  instead of `NSRegularExpression` — no Foundation, no ICU. New Foundation-free
  helpers cover every call-site shape: `matches(_:in:)` (boolean),
  `firstRange(of:in:)` / `String.regexFirstRange`, `replacingAll(in:pattern:with:)`,
  `replacingMatches(in:pattern:template:)` (`$n` expansion), and
  `escapedPattern(for:)`.
- **All ICU regex removed** — every `NSRegularExpression` (17 sites across 13
  files) *and* every `String.range(of:options:.regularExpression)` /
  `replacingOccurrences(...options:.regularExpression)` (9 sites) now route
  through `RegexCache`. 4 more files became Essentials-clean and were flipped
  (→ 93 flipped total).
- ✅ **`swift build --target ARORuntime` succeeds** on macOS with phases 1+2.

## Remaining phases

3. **Dates** — ISO8601 via `Date.ISO8601FormatStyle` (Essentials). `Calendar`
   arithmetic (`ARORecurrence`, `DateOffset`) genuinely needs ICU; either accept
   `FoundationInternationalization` there or reimplement the proleptic-Gregorian
   math.
4. **Networking** — route `URLSession` through the existing `AsyncHTTPClient`
   backend and delete `HTTP/Client/URLSessionHTTPClient.swift`. Removes `libcurl`.
5. **Subprocess / FileHandle** — the deepest change: adopt `swift-subprocess` /
   `swift-system` (or thin POSIX wrappers) to drop `Process`/`Pipe`/`FileHandle`.
6. **Linker** — add a `--static` link path (the `staticLink` mode already exists
   in `Linker.swift`) that links `swift_static/linux` archives once Foundation is
   out of the graph, and bundle those archives in the ARO release so
   `SWIFT_LIB_PATH` can point at them with no toolchain install.

**Status: Phase 1 only. The branch is not expected to build cleanly yet** — the
89 flipped files may still reference Foundation-only APIs not caught by the
static classification, and phases 2–5 are unstarted.
