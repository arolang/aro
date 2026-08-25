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

## libgit2

libgit2 was the last third-party dynamic dependency, and on macOS
the only one — a single Homebrew path in an otherwise system-only
`otool -L`. It is now linked as a static archive (#455).

No linker flag could have done it. `Clibgit2` is a SwiftPM
`systemLibrary` target, so every object importing it carries an
autolink directive naming `-lgit2`, which the linker honours
whether or not the link line repeats it — removing the flag changed
nothing measurable. What the directive does not control is *which
file* `-lgit2` resolves to: it resolves by `-L` search order, so a
directory holding `libgit2.a` and no shared library ahead of
Homebrew's makes the same directive pull the archive.

The archive has to be self-contained, and the distributions' are
not. Homebrew ships a `libgit2.a` built against llhttp, libssh2 and
OpenSSL while shipping no `libllhttp.a`, so linking it trades a
libgit2 dylib for an llhttp dylib — the same contract broken for a
less obvious reason. `Scripts/build-static-libgit2.sh` builds one
with bundled zlib, the bundled HTTP parser, no SSH, and the
platform's own TLS (SecureTransport on macOS). What remains is
`CoreFoundation`, `Security` and `libiconv` — all system, all
inside the contract.

`aro build` finds it via the toolchain, not the working directory:
`aro build ./MyApp` runs in the application's directory, which has
no relationship to where ARO was installed. `ARO_LIBGIT2_STATIC`
overrides the search. With no archive anywhere, the build falls
back to the shared library and says so.

## Open items

**Linux fully-static** (#454) is the remaining gap. Full Foundation
on Linux is dynamic-only, so `ldd` cannot yet print "not a dynamic
executable"; that needs the Swift Static Linux SDK and the
Foundation removal it depends on. Until then Linux has two gates:
`static:deps` holds the toolchain to the fully-static bar and runs
`allow_failure`, with the reason recorded rather than the check
switched off; `static:deps:app` holds an actual `aro build` output
to the bar that is reachable today — nothing the target does not
already have — and blocks.

**Windows** (#461) has no static build yet.
