# ARORuntime static-linking compatibility layer

**Goal:** make `libARORuntime.a` statically linkable so `aro build` no longer
requires a full Swift toolchain install — only `clang` (already used as the link
driver in `AROCompiler/Linker.swift`) plus the bundled static Swift stdlib.

## Full `Foundation` is not a blocker — for glibc or for musl

This section used to say full `Foundation` was the blocker twice over. Both
claims were wrong:

- **glibc** (GitLab #600): the toolchain ships `libFoundation.a`,
  `libFoundationNetworking.a` and the rest in `swift_static/linux`, and
  `Linker.swift` links them inside the `-Bstatic` bracket. A glibc `--static`
  binary needs no Swift or Foundation on the host.
- **musl** (GitLab #622): the claim was that full `Foundation` is not
  musl-static-safe because it reaches ICU, libcurl and libxml. The Swift Static
  Linux SDK ships `libFoundation.a`, `libFoundationNetworking.a`,
  `libFoundationXML.a` and `lib_FoundationICU.a`, with static `libcurl.a`,
  `libxml2.a`, `libssl.a`, `libcrypto.a`, `libz.a` and `libc++.a` behind them.
  `aro build --target linux-musl` links full Foundation and produces a binary
  with no dynamic dependencies at all (ARO-0093 §The musl target). What that
  target had actually been missing were musl builds of `libARORuntime.a` and
  `libgit2.a` (GitLab #606).

So this layer (GitLab #451–#453, #621, #623) is **quality work**, not a
prerequisite for any static binary: `AROLock` instead of `NSLock`, the standard
library's `Regex` instead of ICU-backed `NSRegularExpression`, Foundation-free
ISO 8601, and an `AROCalendar` that does not need `Calendar`/`TimeZone`. Each
removes a dependency on a large, platform-variable API surface; none of them
gates a link.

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

## Done in this branch (Phase 3a — ISO 8601 dates)

- **`Compat/AROISO8601.swift`** — Foundation-free ISO 8601 (UTC) formatting and
  parsing. On this toolchain even `ISO8601FormatStyle` / `TimeZone` / `Calendar`
  are *absent* from `FoundationEssentials`, so this uses **only**
  `Date.timeIntervalSince1970` plus integer arithmetic (Hinnant's proleptic-
  Gregorian day-count). Verified byte-for-byte against `ISO8601DateFormatter`
  across epoch, pre-1970, year 9999, leap day, fractional seconds, `±hh:mm`
  offsets, and round-trips.
- **All peripheral `ISO8601DateFormatter` sites removed** (Metrics, Git,
  SendableConversion, ActionBridge, ServerActions, FormatSerializer,
  FileSystem\*, EventObject, ConnectionObject, TemplateExecutor ISO parse),
  including dropping passed/stored formatter objects.
- `EventObject` flipped; `ConnectionObject` deliberately kept on `Foundation`
  (it uses `JSONSerialization`, which is not in Essentials).
- ✅ **`swift build --target ARORuntime` succeeds** (phases 1+2+3a).

## Remaining phases

3b. **Calendar dates** — `ARODate.iso` (timezone-aware) and the `Calendar` math in
   `ARORecurrence` / `ARODateRange` / `DateService` need a proleptic-Gregorian
   `AROCalendar` (day-of-week, nth-weekday, month arithmetic) since `Calendar` /
   `TimeZone` are not in Essentials here. The `AROISO8601` day-count core is a
   starting point.
4. **Networking** — route `URLSession` through the existing `AsyncHTTPClient`
   backend and delete `HTTP/Client/URLSessionHTTPClient.swift`. Removes `libcurl`.
5. **Subprocess / FileHandle** — the deepest change: adopt `swift-subprocess` /
   `swift-system` (or thin POSIX wrappers) to drop `Process`/`Pipe`/`FileHandle`.
6. **Linker** — ~~add a `--static` link path~~ **done** (GitLab #600). The
   `staticLink` mode links `swift_static/linux` archives, Foundation included,
   and carries no rpath into the build machine's toolchain. It did not need
   Foundation to be out of the graph first; that assumption is what #600
   corrected. For musl, `Scripts/package-musl-sdk.sh` bundles a link-only
   copy of the Static Linux SDK at `<prefix>/lib/aro/swift-sdk/<triple>/`, so
   an application CI box needs no Swift toolchain (GitLab #458).

**Status: Phase 1 lands; the branch builds.** The repository builds and its
tests pass on this branch — the "not expected to build cleanly yet" that stood
here described the state at `feature/staticly`, before the work was merged
forward, and was stale on both counts (GitLab #627). Phases 3b–5 remain open as
quality work; the musl target builds and runs without them.
