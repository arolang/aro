# ARO-0093: Standalone Binary Contract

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

### Linux — *two bars, and both are met*

**`--target linux-musl` — fully static.** No dynamic dependencies
at all; `ldd` prints `not a dynamic executable`, and the binary
runs on `alpine` or `scratch` with nothing installed. Achieved
through the Swift Static Linux SDK: static libc, static Swift
runtime, and static archives for the remaining C libraries. Full
Foundation is not musl-static-safe, which is why the runtime moved
to `FoundationEssentials` (#450 children 1–3).

Verification: `Scripts/check-dynamic-deps.sh <binary> --profile static`.

**`--static` on glibc — the C runtime and two libraries.** Swift
and Foundation are linked in; what remains dynamic is libc, libm,
libpthread, libdl, libstdc++, libgcc_s, libz and libcurl. It runs
on `debian:bookworm-slim` with `libcurl4` and `ca-certificates`,
which is what `docker/runtime/Dockerfile` now is.

This section used to say Foundation could not be part of that,
and it was wrong (GitLab #600). The claim — repeated into the
README, `check-dynamic-deps.sh` and two CI jobs — was that
"Foundation on Linux is dynamic-only … not shipped in
swift_static". The toolchain ARO builds against ships it:

```
$ docker run --rm swift:6.3-jammy ls /usr/lib/swift_static/linux
libFoundation.a  libFoundationEssentials.a  libFoundationInternationalization.a
libFoundationNetworking.a  libFoundationXML.a  lib_FoundationICU.a
lib_FoundationCShims.a  lib_FoundationCollections.a  libCoreFoundation.a  libdispatch.a
```

and the ARO toolchain is itself built `--static-swift-stdlib` while
importing Foundation everywhere, which is direct proof the archives
link. The flags were emitted *after* `-Wl,-Bdynamic`; they are
inside the bracket now, and a `--static` link carries no rpath into
the build machine's toolchain.

The consequence is that the FoundationEssentials migration is a
prerequisite for **musl**, not for a standalone glibc build.

Verification: `Scripts/check-dynamic-deps.sh <binary> --profile standalone`,
and running the output in `debian:bookworm-slim` with no Swift
installed.

### macOS — *standalone, not static*

`aro build` produces a binary that depends on:

- **System libraries and frameworks only** — `/usr/lib/*` and
  `/System/Library/*`. These are present on every macOS
  installation of the supported version; depending on them is not
  a deployment requirement.
- **Nothing else.** No Homebrew dylibs, no bundled `@rpath`
  libraries, no third-party dynamic dependencies.

That is the whole contract, and it is the strongest one available.

It used to be stated as "the Swift runtime links statically; system
frameworks cannot". **The Swift runtime does not link statically on
macOS, and cannot** (GitLab #601): `swift_static/macosx` in the
Xcode 26 toolchain holds two `.swiftmodule` files and no archives —
Apple ships no static Swift runtime for the platform. A built binary
names eight `/usr/lib/swift/*.dylib` plus a dozen weak overlays, and
always will.

That is not a weaker contract than it sounds, because on macOS the
Swift runtime **is** part of the OS. It lives in `/usr/lib/swift`,
it is present on every installation of a supported version, and
depending on it is no more of a deployment requirement than
depending on `libSystem`.

Which makes the other half of the contract load-bearing:

> **system-only dependencies, minimum macOS N.**

The minimum matters because `/usr/lib/swift` differs between
releases. `aro build` stamps it into `LC_BUILD_VERSION`
(`-mmacosx-version-min`), derived from the same constant as the
runtime archive's own deployment target so the two cannot drift —
an object claiming 14.0 linked against an archive built for 15.0
advertises a system it may not run on, which is what it did until
`MacOSDeploymentTarget` replaced the hard-coded triple.

Verification: `Scripts/check-dynamic-deps.sh <binary> --profile standalone`,
which permits `/usr/lib` and `/System/Library`, fails on anything
else — including `@rpath` entries, since a relative dependency is a
file the user has to receive alongside the binary — and prints
`vtool -show-build` so the minimum OS is part of the record rather
than only of the prose.

#### Search paths are part of the contract too

A dependency list can be spotless while the binary still carries the
build machine inside it. `LC_RPATH` names a *directory*, so nothing
in `otool -L` reports it, and every output used to ship three
(GitLab #602):

```
LC_RPATH /Users/<someone>/Projects/ARO/ARO-Lang/.build/debug
LC_RPATH /Applications/Xcode.app/.../usr/lib/swift/macosx
LC_RPATH /opt/homebrew/lib
```

None of them is a directory the target has. The first pointed at the
directory holding `libARORuntime.a` — an *archive*, so there was
never anything there to load. Worse than useless: an rpath into a
user-writable directory is a load-order surface, since a
`libswiftCore.dylib` dropped into `/opt/homebrew/lib` on the target
is searched ahead of the system copy for any `@rpath` reference the
binary carries.

So the rule is: **no absolute search path, with one exception.**

- `/usr/lib/swift` — required, not tolerated. The Swift
  back-deployment shims (`libswiftCompatibilitySpan.dylib` and its
  relatives) are referenced as `@rpath/…` by the toolchain itself, so
  a binary with no rpath at all does not launch: *Library not loaded:
  `@rpath/libswiftCompatibilitySpan.dylib` · no LC_RPATH's found*.
  It is the path `swiftc` gives every macOS executable, it names an
  OS directory under SIP, and it says nothing about the machine that
  did the build.
- `@executable_path` / `$ORIGIN` — only in `--dynamic`, whose
  deployment unit is a directory by definition.
- Everything else — a finding.

`check-dynamic-deps.sh` reads `otool -l` (macOS) and `readelf -d`
(Linux, both `RPATH` and `RUNPATH`) and fails on anything outside
that list.

#### Distributing a macOS binary

A binary that reaches a user over the network is quarantined, and
Gatekeeper refuses it unless it is signed with a Developer ID *and*
notarised. `aro build` output is ad-hoc signed by the linker
(`codesign -dv` reports `linker-signed`), which is enough to run
locally and not enough to ship (GitLab #617).

```bash
# once, per machine
xcrun notarytool store-credentials aro-notary \
    --apple-id you@example.com --team-id TEAMID --password <app-specific>

aro build ./MyApp --sign "Developer ID Application: You (TEAMID)" \
                  --notarize aro-notary
```

- `--sign` **implies the hardened runtime.** Notarisation rejects a
  binary without it, so a Developer ID signature that cannot be
  notarised is a signature nobody can use. `--hardened-runtime`
  remains as an opt-in for the ad-hoc case, where it means nothing.
- `--notarize <profile>` zips the signed binary, submits it with
  `xcrun notarytool submit --wait`, and reports the verdict.
  Credentials come from a keychain profile; ARO never sees an Apple
  ID or an app-specific password.
- **A bare executable cannot be stapled.** A Mach-O has nowhere to
  put the ticket, so the artefact to distribute is the `.zip` the
  submission produced (or a `.dmg`/`.pkg` you build around it) —
  Gatekeeper fetches the ticket from Apple for a notarised binary
  it has never seen, and a stapled archive additionally works
  offline.
- Signing is the **last** step that touches the binary, and has to
  stay that way: a signature covers the bytes as they were, so a
  later `install_name_tool`, `strip`, or `--dynamic` bundling pass
  invalidates it — and Gatekeeper reports an invalidated signature
  as *damaged*, which is a worse diagnostic than *unsigned*.

### Windows — *not yet a target at all*

**`aro build` does not run on Windows** (GitLab #613). It needs
LLVM, which this build does not link there, so
`CompilationStrategy` is compiled out — and with it the Windows
link path in `Linker.swift` and all of `WindowsCRT.swift`. The
command refuses and names the gap; `--static`, `--dynamic` and
`--target` are parsed and discarded.

Everything below this paragraph therefore describes code that is
written and unreachable. It is kept rather than deleted because it
is the design the target will be built to, and deleting it would
lose the reasoning; but nothing in it is observable today, and no
claim in this section should be read as a property of a shipped
Windows binary — there is no shipped Windows binary.

What reaching it needs, in order: LLVM object emission on Windows,
`lld-link` with `swiftrt.obj`, a `--dynamic` that copies the Swift
runtime DLLs and `libgit2.dll` beside the `.exe` (the Windows
loader searches the executable's directory first, so no rpath
equivalent is required), `--static` refusing with a clear message
until `swift_static` exists on Windows, and
`check-dynamic-deps.sh --platform windows` via
`llvm-readobj --coff-imports`.

#### The design, once it runs — *static CRT, dynamic Swift runtime*

`aro build --static` links the **static C runtime** (`/MT`:
`libucrt`, `libvcruntime`, `libcmt`), so the `.exe` does not need
the Visual C++ redistributable installed on the target. `--dynamic`
links the DLL CRT. The two forms are alternatives and never mixed —
combining them is the classic MSVC failure, duplicate symbols if
you are lucky and a heap allocated by one runtime and freed by the
other if you are not.

**This is not a fully static binary, and #461 is not closed by
it.** The Swift toolchain on Windows distributes its runtime as
DLLs, with no `swift_static` equivalent to link against, so the
`.exe` still requires `swiftCore.dll` and its siblings on `PATH`
whichever CRT is chosen. That half is a toolchain limitation rather
than a flag we have failed to pass, and pretending otherwise would
make `--static` mean something different on Windows than it does
everywhere else in this document.

What the CRT half buys is real: one class of "works on my machine"
removed, for a flag that was already being accepted and quietly
ignored. `WindowsCRT.requiresSwiftRuntimeDLLs` states the remaining
gap in code so this claim and the linker cannot drift apart.

## The other flag: `--dynamic`

Static is the default because a single file that runs anywhere is
the point of the command. `--dynamic` is the trade in the other
direction, and it is a real trade rather than a courtesy: the
binary resolves the Swift runtime and libgit2 from the host at load
time, which makes it substantially smaller and faster to ship. That
suits a container built on an image that already carries those
libraries, or a fleet where the runtime is installed once and the
application is deployed twenty times a day.

Measured on macOS (arm64, a one-feature-set application):

| Mode | Size | Non-system dependencies |
|---|---:|---|
| default (static) | 38 944 712 B | none |
| `--dynamic` | 29 817 016 B | `/opt/homebrew/opt/libgit2/lib/libgit2.1.9.dylib` |

What the flag changes differs per platform, because what is
available to link against differs:

- **macOS — libgit2, and only libgit2.** The Swift runtime is
  Apple's, lives in `/usr/lib/swift`, and is dynamic in both modes;
  macOS ships no static Swift to choose instead. So the entire
  observable difference is which file the autolinked `-lgit2`
  resolves to: 8.7 MB of archive, and one line in `otool -L`.
- **Linux — the Swift runtime as well.** `--dynamic` links
  `libswiftCore.so` and its siblings rather than the
  `swift_static/linux` archives, embeds `rpath=$ORIGIN`, and copies
  the runtime `.so`s next to the executable. The output is a
  directory rather than a single file, and libgit2 comes from the
  distribution's `libgit2.so`.
- **Windows — the DLL CRT** rather than the static one (#461).

`--dynamic` is refused alongside `--static`, and alongside
`--target linux-musl`: the Static Linux SDK ships archives and no
shared objects, so the SDK would win the argument silently and hand
back the opposite of the flag that was passed. Both refusals name
what the user typed. Everything else — no flag at all — is static.

When the host has no shared libgit2 to link against, `--dynamic`
falls back to the archive and says so on stderr. There is nothing
to link *to* on such a machine, and `library not found for -lgit2`
teaches less than a build that succeeds and names the library it
used.

### Two ways this was previously untrue

**`--dynamic` did nothing on macOS.** The locator preferred the
vendored archive unconditionally, and since libgit2 is the only
library the mode can act on there, `--dynamic` and the default
produced binaries of identical size — the flag parsed, warned about
nothing, and changed nothing. The mode is now part of the locator's
question.

**The default was not static for a Homebrew install.** `-lgit2`
resolves by `-L` order, and the link line put the *runtime
library's* directory first — which for anyone who installed ARO
with Homebrew is `/opt/homebrew/lib`, holding the `libgit2.dylib`
the formula depends on. The vendored archive's `-L` came second and
lost: the dylib reappeared in `otool -L` with the archive still on
the command line and nothing reporting a problem. The libgit2
search path is now emitted before every other `-L`. Search order
and link order are separate concerns; the archive itself still
trails the objects that reference `git_*`.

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

## The musl target

`aro build --target linux-musl` links against the Swift Static
Linux SDK: a musl sysroot and static Swift archives, so libc itself
ends up inside the binary (#454). It is the only configuration in
which "static" means what the word says.

It refuses rather than falls back. `--target linux-musl` is a
request for a binary with no dynamic dependencies, so a missing SDK
is an error carrying the `swift sdk install` command verbatim —
quietly producing a glibc-linked binary instead would hand back
something that passes every check the developer runs and fails on
the container it was built for. A misspelled target is an error for
the same reason; `--target linux_musl` must not mean "native".

Two flags disappear under musl (#457):

- **`-ldl`.** musl has no separate libdl and naming it fails the
  link. That absence is also why a fully-static binary cannot
  `dlopen` a plugin — see #459.
- **`-rdynamic`.** There is no dynamic symbol table to export into.
  The HTTP path's feature-set lookup uses the static registry.

`ARO_SWIFT_SDK` points at a bundled SDK, so an application CI box
needs no Swift toolchain (#458).

Cross-compiling from macOS is not supported: the object files come
out of LLVM configured for the host, and feeding Mach-O objects to
an ELF link fails somewhere unhelpful. The build says so directly.

Verification is CI's, because it cannot be anywhere else — the path
needs a Linux host and a 2 GB SDK. `static:musl` builds and checks;
`static:musl:alpine` runs the result in a container with no Swift,
no glibc and nothing installed, which is #450's acceptance criterion
stated exactly. Both run `allow_failure`.

They are expected to fail on the Foundation removal (#452, #453) —
the SDK ships `FoundationEssentials` archives and the runtime still
reaches for parts of full Foundation that are not in them — but
that has not been demonstrated yet, and it is worth not claiming it
had been. The first CI run never got that far: `swift sdk install`
rejects a remote URL without `--checksum`, so no SDK was installed
and the build stopped at the missing-SDK error instead. The job now
downloads the bundle and installs from the file, which needs no
checksum and does not rot on the next Swift release.

## Plugins

A self-contained binary cannot load a shared object, so the plugin
contract has two halves (#459):

- **Plugins present when `aro build` runs are baked in.** Native
  Swift, Rust and C plugins are compiled to object files, their ABI
  symbols renamed to avoid collisions, and linked into the
  executable. This is not conditional on `--static`; it is what
  `aro build` has always done, and it is what makes plugins work in
  a fully static binary at all.
- **Plugins installed after the build need a build that can
  `dlopen`.** Under musl there is no libdl to link and no dynamic
  linker in the process, so `dlopen` returns NULL for every path it
  is handed.

The second half is a real limitation of a single-file binary, not
an oversight, and the only honest thing to do with it is say so at
the moment it bites. The loader's own message does not: it reads
like a broken plugin, when the plugin is fine and the binary simply
has no loader in it. `DynamicLoading.isAvailable` asks first, and
the error names the build mode — which is the actual cause, and the
only thing the user can change.

`-rdynamic` is dropped under musl for the same underlying reason
(#454): there is no dynamic symbol table to export into. The HTTP
path's feature-set lookup, which used `dlsym` to find `aro_fs_*`,
uses the static registry instead.

## Open items

**Foundation removal** (#452 networking, #453 subprocess and file
handles) is what stands between the musl target working and the
musl target passing — and it is also why the standalone bar is
still out of reach on Linux for an ordinary `aro build`: Foundation
is dynamic there and pulls in libcurl and ICU behind it, whatever
the link line says.

So Linux has three gates, and only the narrowest of them blocks:

| Job | Bar | Blocks |
|---|---|---|
| `static:deps` | toolchain fully static (`ldd`: not a dynamic executable) | no — needs #454 |
| `static:musl` | an `aro build --target linux-musl` output, fully static | no — needs #452, #453 |
| `static:deps:app` | the dependencies this epic *removed* stay removed | **yes** |

That last bar is deliberately narrow. It is not "standalone"; it is
"libgit2 and libxml2 do not come back", checked against an actual
`aro build` output which is then run. Both of those regressions
happened once already and nothing noticed — `-lxml2` outlived Kanna
by an entire migration, and libgit2 was linked into every binary
whether or not the program used Git. A gate that blocks on a true
claim is worth more than one that aspires and is switched off.

**Windows fully-static** (#461) is blocked on the Swift toolchain,
not on ARO. The static CRT half is done; the runtime half needs
static Swift archives for Windows, which the toolchain does not
ship. `WindowsCRT.requiresSwiftRuntimeDLLs` is the one place to
change when it does.
