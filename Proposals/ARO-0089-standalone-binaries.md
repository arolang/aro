# ARO-0089: Standalone Binary Contract

**Status:** Draft
**Tracking:** GitLab #450 (epic), #460 (this document), #462 (CI gate)

## Summary

What `aro build` promises about the binary it produces, stated
per platform — because the honest answer is different on each, and
leaving it unstated has meant "static" was read as a single
guarantee that only one platform can actually make.

## The problem with one word

`--static` reads as "this binary runs anywhere with nothing
installed". On Linux that is achievable. On macOS it is not, and
no amount of work will make it so: Apple does not support
statically linking `libSystem`, and Foundation ships as a system
dylib. A flag that means different things on different platforms
needs those meanings written down, not inferred from whether the
build happened to work on the machine that ran it.

## Per-platform contract

### Linux — *fully static*

`aro build --static` produces a binary with **no dynamic
dependencies at all**. `ldd` prints `not a dynamic executable`.
It runs on `debian:bookworm-slim` and `alpine` with nothing
installed.

Achieved through the Swift Static Linux SDK (musl): static libc,
static Swift runtime, and static archives for the remaining C
libraries. Full Foundation is not musl-static-safe, which is why
the runtime moved to `FoundationEssentials` (#450 children 1–3).

Verification: `Scripts/check-dynamic-deps.sh <binary> --profile static`.

### macOS — *standalone, not static*

`aro build` produces a binary that depends on:

- **System libraries and frameworks only** — `/usr/lib/*` and
  `/System/Library/*`. These are present on every macOS
  installation of the supported version; depending on them is not
  a deployment requirement.
- **Nothing else.** No Homebrew dylibs, no bundled `@rpath`
  libraries, no third-party dynamic dependencies.

That is the whole contract, and it's the strongest one available.
The Swift runtime links statically; system frameworks cannot.

Verification: `Scripts/check-dynamic-deps.sh <binary> --profile standalone`,
which permits `/usr/lib` and `/System/Library` and fails on
anything else — including `@rpath` entries, since a relative
dependency is a file the user has to receive alongside the binary.

### Windows — *fully static* (planned, #461)

Static CRT plus static Swift runtime. Not yet implemented.

## What "no unexpected dependencies" is worth

A contract nobody checks decays the first time somebody adds a
link flag. `-lxml2` outlived Kanna by a whole migration (#456) and
made every produced binary depend on a system library it never
called; nothing noticed, because nothing was looking.

`Scripts/check-dynamic-deps.sh` is what looks. It reads the
binary's real dependencies (`otool -L` / `ldd`) rather than
trusting the link line, and fails on anything outside the
platform's allowlist. Widening that allowlist requires editing the
script and saying why — which is the point.

## Open items

`libgit2` still links dynamically on every platform (#455). Until
that is statically linked or feature-gated, the CI gate runs in
report-only mode: the check is real, the failure is expected and
recorded rather than blocking, and it flips to blocking the moment
#455 lands. A gate that is switched off is worth nothing; a gate
whose one known failure is written down is worth having.
