# ARO-0093: Standalone Binary Contract

**Status:** Draft
**Tracking:** GitLab #450 (epic), #460 (this document), #462 (CI gate), #627 (documentation pass)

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
at all: `ldd` prints `not a dynamic executable`, and the binary
runs on `FROM scratch`, `alpine:3.20` and `debian:bookworm-slim`
with nothing installed. It is linked against the Swift Static Linux
SDK — musl libc, the Swift runtime and **full Foundation**
(Networking and XML included), each as an archive, together with
the C libraries Foundation reaches. It can be built from macOS or
from the other CPU. §The musl target has the details.

Verification: `Scripts/check-dynamic-deps.sh <binary> --profile static`.

**`--static` on glibc — the C runtime and libcurl.** Swift,
Foundation and libgit2 are linked in, and so are libstdc++ and libz
when the host has their archives (GitLab #626). What remains
dynamic is libc, libm, libpthread, libdl and libcurl. It runs on
`debian:bookworm-slim` with `libcurl4` and `ca-certificates`;
`docker/runtime/Dockerfile` is that image (`libcurl4`,
`ca-certificates`, `libstdc++6`, `libatomic1`, no Swift).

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

The same correction applies to musl, where this document made the
claim a second time: that full Foundation is not musl-static-safe,
so the `FoundationEssentials` migration was a prerequisite for the
musl target. It is not (GitLab #622) — the Static Linux SDK ships
full Foundation too. The migration (#451–#453, #621, #623) is
quality work, not a blocker for any static binary.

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
- Everything else — a finding. That includes `--dynamic`: it no
  longer embeds a host search path such as `/opt/homebrew/lib`,
  because what it needs travels beside the binary instead (§The
  other flag).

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

#### The design, once it runs — *DLL CRT, DLL Swift runtime*

**A fully static Windows binary is not possible with the current
Swift toolchain** (#461). It distributes its runtime as DLLs, with
no `swift_static` equivalent to link against, so every `.exe`
requires `swiftCore.dll` and its siblings whatever the flags say.
That is a toolchain limitation rather than a flag we have failed to
pass.

It also decides the C runtime. MSVC ships the CRT twice — import
libraries for the DLLs (`/MD`) and static archives (`/MT`:
`libucrt`, `libvcruntime`, `libcmt`) — and the two are never mixed.
An earlier draft linked `/MT` for `--static`, which looked like one
redistributable fewer. But `swiftCore.dll` is built `/MD`, so an
`/MT` `.exe` that loads it carries two CRTs, two heaps and two sets
of stdio state: the classic duplicate-symbol mixing moved from link
time to run time, where it is harder to see (GitLab #613). So
`WindowsCRT` keeps the **DLL CRT in both modes** while the Swift
runtime is DLL-only.

`WindowsCRT.requiresSwiftRuntimeDLLs` states the gap in code, and
`WindowsCRT.staticUnsupportedReason` is the message `--static`
reports instead of linking something that still needs the runtime
DLLs and calling it static. Both change in one place — and `/MT`
becomes the right answer for `--static` — on the day the toolchain
ships static Swift archives for Windows.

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
| `--dynamic` | 29 817 016 B | libgit2 (bundled beside the binary, below) |

What the flag changes differs per platform, because what is
available to link against differs:

- **macOS — libgit2, and only libgit2.** The Swift runtime is
  Apple's, lives in `/usr/lib/swift`, and is dynamic in both modes;
  macOS ships no static Swift to choose instead. So the observable
  difference is which file the autolinked `-lgit2` resolves to: 8.7
  MB of archive, or a dylib. That dylib — and every non-system
  dylib it depends on in turn — is copied beside the executable,
  its references are rewritten to `@executable_path/…`, and the
  result is re-signed ad hoc (GitLab #603). The output is a
  directory, as on Linux; no Homebrew path is named and no host
  rpath is embedded (GitLab #602). "Non-system" is decided the way
  dyld decides it: an `@rpath/…` reference that resolves through a
  system `LC_RPATH` entry — `/usr/lib/swift`, which every output
  carries for the back-deployment shims — is the OS's and stays
  there, even when the file on disk is only a symlink into the dyld
  shared cache, as `libswiftCompatibilitySpan.dylib` is on macOS 26+.
  A weak reference that cannot be found is skipped, since dyld
  launches without it; any other unresolved reference is an error.
- **Linux — the Swift runtime as well.** `--dynamic` links
  `libswiftCore.so` and its siblings rather than the
  `swift_static/linux` archives, embeds `rpath=$ORIGIN`, and copies
  the runtime `.so`s next to the executable. The output is a
  directory rather than a single file, and libgit2 comes from the
  distribution's `libgit2.so`.
- **Windows — nothing, today.** Both modes use the DLL CRT while
  the Swift runtime is DLL-only (§Windows); `--dynamic` is the
  only mode that can be honest there.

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
Linux SDK: a musl sysroot and static archives for everything above
it, so libc itself ends up inside the binary (#454). It is the only
configuration in which "static" means what the word says, and it is
met: `ldd` prints `not a dynamic executable`, and the output runs on
`FROM scratch`, `alpine:3.20` and `debian:bookworm-slim` with
nothing installed.

### Targets

| `--target` | Builds for |
|---|---|
| `linux-musl` | the host CPU |
| `x86_64-linux-musl` (alias `amd64-linux-musl`) | `x86_64-swift-linux-musl` |
| `aarch64-linux-musl` (alias `arm64-linux-musl`) | `aarch64-swift-linux-musl` |

A misspelled target is an error; `--target linux_musl` must not
mean "native".

### Cross builds

Objects are emitted for the target, not the host:
`llc -mtriple=<arch>-unknown-linux-musl` produces ELF whatever
machine runs it, and clang drives `ld.lld` against the SDK's
sysroot for the link. Nothing of the host enters the binary, so the
same command works from macOS and from the other Linux CPU (GitLab
#614, #615) — CI builds both architectures on one x86_64 runner.

```
  *.aro --> LLVM IR --> llc -mtriple=<arch>-unknown-linux-musl --> app.o (ELF)
                                                                      |
  Static Linux SDK  <arch>-swift-linux-musl                           |
    musl libc, Swift runtime, Foundation (+Networking, XML),          v
    libcurl, libxml2, OpenSSL, zlib, libc++  (all .a)  ---------> clang + ld.lld
  libARORuntime.a   built for <arch>-swift-linux-musl  --------->     |
  libgit2.a         built for musl / <arch>            --------->     v
                                                         app (ldd: not a dynamic
                                                              executable)
```

On macOS `ld.lld` comes from Homebrew (`brew install lld`); Apple's
toolchain has no ELF linker. `ARO_LLD` names a different `ld.lld`
and `ARO_MUSL_CC` a different clang driver.

### Full Foundation is in the SDK (#622)

The SDK ships `libFoundation.a`, `libFoundationNetworking.a`,
`libFoundationXML.a` and `lib_FoundationICU.a`, and static
`libcurl.a`, `libxml2.a`, `libssl.a`, `libcrypto.a`, `libz.a` and
`libc++.a` for them to reach. Full Foundation therefore links
statically under musl.

An earlier draft of this document said it did not — that Foundation
was not musl-static-safe, and that the musl target was blocked on
moving the runtime to `FoundationEssentials` (#452, #453). Both
halves were wrong. What a musl build was actually missing were
musl builds of the runtime archive and of libgit2 (#606, below). The
`FoundationEssentials` work (#451–#453, #621, #623) continues as
quality work, not as a prerequisite.

### Three target-specific pieces (#606)

A musl link needs three things built for the target, and a glibc
build of any of them is never substituted — a glibc archive names
glibc symbols, and the link either fails somewhere unhelpful or
produces a binary that is not what the flag asked for:

```
  piece              looked up in (first match wins)
  -----------------  ---------------------------------------------------
  Static Linux SDK   ARO_SWIFT_SDK
                     ~/.swiftpm/swift-sdks
                     ~/Library/org.swift.swiftpm/swift-sdks     (macOS)
                     ~/.config/swiftpm/swift-sdks
                     <prefix>/lib/aro/swift-sdk/<triple>/       (link-only)
  libARORuntime.a    ARO_MUSL_LIB_PATH
                     <prefix>/lib/aro/<triple>/libARORuntime.a
                     .build/<triple>/{release,debug}/
  libgit2.a          ARO_LIBGIT2_STATIC_MUSL
                     <prefix>/lib/aro/<triple>/libgit2.a
                     Vendor/libgit2-musl/<arch>/lib/libgit2.a
```

`<triple>` is `<arch>-swift-linux-musl`. The SDK is recognised by
its `swift-sdk.json`. A missing piece is a hard error naming the
command that produces it:

```bash
# the runtime archive, from a checkout, with the musl libgit2's
# pkg-config so the Clibgit2 module resolves against it
PKG_CONFIG_PATH=$PWD/Vendor/libgit2-musl/<arch>/lib/pkgconfig \
  swift build -c release --swift-sdk <arch>-swift-linux-musl --product ARORuntime

# libgit2, self-contained, for musl
Scripts/build-static-libgit2.sh --musl --arch <arch>
```

It refuses rather than falls back for the same reason the target
exists. `--target linux-musl` is a request for a binary with no
dynamic dependencies; quietly producing a glibc-linked binary
instead would hand back something that passes every check the
developer runs and fails on the container it was built for.

### Getting the SDK

swift.org publishes the SDK as
`swift-<ver>-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz`. The
bundle version has been `0.1.0` since Swift 6.2.4; before that it
was `0.0.1`. CI once concluded that no Static Linux SDK existed for
Swift 6.3 because it asked for `0.0.1` — the URL and checksum now
come from swift.org's release index rather than being guessed.

```bash
# checksum from https://www.swift.org/api/v1/install/releases.json
swift sdk install <url> --checksum <sha256>

# or download first; installing from a file needs no checksum
swift sdk install ./swift-<ver>-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz
```

### A link-only SDK for application CI (#458)

The SDK is about 2 GB, most of it what `swift build` needs and
`aro build` does not. `Scripts/package-musl-sdk.sh` copies the
link-only part to `<prefix>/lib/aro/swift-sdk/<triple>/`, which is
on the lookup path above. Together with the musl `libARORuntime.a`
and `libgit2.a` under `<prefix>/lib/aro/<triple>/`, an application
CI box then needs `aro`, clang, `ld.lld` and `llc` — no Swift
toolchain.

### Checking a toolchain (#609)

```bash
aro build --check-toolchain --target aarch64-linux-musl ./MyApp
```

lists every tool and archive a build for that target needs, where
each was found, and how to get the ones that are missing, then
exits — `1` if a required piece is missing. Without `--target` it
checks the native build. It is the first thing to run when a musl
build refuses.

### Two flags disappear (#457)

- **`-ldl`.** musl has no separate libdl and naming it fails the
  link. That absence is also why a fully static binary cannot
  `dlopen` a plugin — see §Plugins.
- **`-rdynamic`.** There is no dynamic symbol table to export into.
  The HTTP path's feature-set lookup uses the static registry.

### Verification

On every merge request, `main` and tag (§Open items has the table):
`static:musl` builds the musl runtime and libgit2 for x86_64 and
aarch64, packages the link-only SDK, cross-builds `HelloWorld`,
`HTTPServer` and `Computations` for both architectures with only
that release layout, and holds each to
`check-dynamic-deps.sh --profile static`. `static:musl:alpine` runs
them on `alpine:3.20` with nothing installed — including the HTTP
server answering a request, and the aarch64 build under qemu-user
— and `static:musl:debian` on `debian:bookworm-slim`.

The integration harness takes `ARO_BUILD_TARGET=linux-musl` to run
the compiled half of every example through the musl target instead
of the native one.

## Runtime images

Two base images, one per Linux contract (GitLab #625):

| Image | Base | Carries | For |
|---|---|---|---|
| `docker/runtime` | `debian:bookworm-slim` | `libcurl4`, `ca-certificates`, `libstdc++6`, `libatomic1` | glibc `--static` output |
| `docker/runtime-static` | `scratch` | `/etc/ssl/certs/ca-certificates.crt` | `--target linux-musl` output |

`docker/runtime` no longer installs `libxml2` or `libzmq5`; nothing
an `aro build` output links needs them. `docker/runtime-static`
carries only the TLS roots, because a fully static binary brings
everything else itself and still needs something to verify an
HTTPS peer against.

## Plugins

A self-contained binary cannot load a shared object, so the plugin
contract has two halves (#459):

- **Plugins present when `aro build` runs are baked in.** Native
  Swift, Rust and C plugins are compiled to object files, their ABI
  symbols renamed to avoid collisions, and linked into the
  executable. This is what makes plugins work in a fully static
  binary at all.
- **Plugins installed after the build need a build that can
  `dlopen`** — `--dynamic`, on the native target. Under musl there
  is no libdl to link and no dynamic linker in the process, so
  `dlopen` returns NULL for every path it is handed.

Under musl the baked-in objects are **rebuilt for the target**;
host-built objects are never reused, since a Mach-O or glibc object
in a musl link is the same mistake as a glibc runtime archive:

| Plugin | Built for musl with |
|---|---|
| Swift | `swift build --swift-sdk <arch>-swift-linux-musl` |
| Rust | `cargo rustc --target <arch>-unknown-linux-musl --crate-type=staticlib` (needs `rustup target add <arch>-unknown-linux-musl`) |
| C / C++ | clang `--target=<arch>-unknown-linux-musl --sysroot=<sdk>` |
| Python | refused by name before anything links: CPython and its C extensions are glibc builds, and there is no `dlopen` to load them with |

The second half of the contract is a real limitation of a
single-file binary, not an oversight, and the only honest thing to
do with it is say so at the moment it bites. The loader's own
message does not: it reads like a broken plugin, when the plugin is
fine and the binary simply has no loader in it.
`DynamicLoading.isAvailable` asks first, and the error names the
build mode — which is the actual cause, and the only thing the user
can change.

## Open items

Linux's gates, and which of them block:

| Job | Bar | Blocks |
|---|---|---|
| `static:musl` | `--target {x86_64,aarch64}-linux-musl` outputs pass `--profile static` | **yes** |
| `static:musl:alpine` | those outputs run on `alpine:3.20` with nothing installed, HTTP server included | **yes** |
| `static:musl:debian` | and on `debian:bookworm-slim` | **yes** |
| `static:deps:app` | a glibc `--static` output: the dependencies this epic removed stay removed, and it runs | no — until a pipeline shows it green (#600) |
| `static:deps:app:debian` | that output runs on `debian:bookworm-slim` with only `libcurl4` and `ca-certificates` | no |
| `static:deps` | the `aro` toolchain binary itself is fully static | no |

The glibc gates watch regressions that happened once already and
went unnoticed — `-lxml2` outlived Kanna by an entire migration
(#456), and libgit2 was linked into every binary whether or not the
program used Git (#455).

**FoundationEssentials** (#451–#453, #621, #623) is quality work:
`AROLock` instead of `NSLock`, the standard library's `Regex`
instead of ICU, an `AROCalendar` that does not need `TimeZone`. It
no longer stands between any configuration and a static binary.

**Windows fully-static** (#461) is blocked on the Swift toolchain,
not on ARO: it needs static Swift archives for Windows, which the
toolchain does not ship. Until then both modes link the DLL CRT, and
`WindowsCRT.requiresSwiftRuntimeDLLs` is the one place to change
when it does.
