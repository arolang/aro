# Changelog

Notable changes to ARO, newest first. Issue numbers refer to the GitLab
project (`git.ausdertechnik.de/arolang/aro`); an entry names the issue so
the full discussion is one click away. The specification is in
`Proposals/`, and it wins where this file and a proposal disagree.

## 0.14.1 — 2026-12-18

### Language and runtime

- The parser accepts `=`, `in`, `not in`, `starts with` and `ends with`
  after a qualified reference, so a condition over a referenced object's
  field parses (!713).
- `take` and `clip` with a negative count fail the statement instead of
  returning a misleading slice (!714).
- A for-each loop's variable is the item's value in a rendered template
  (!712).
- `aro check` no longer reports a lifecycle verb on a service object as a
  rebinding (!715).

### Standalone binaries

- `.store` seed files are embedded into the compiled binary, so a static
  build carries its seed data and resolves it without the files beside it
  (!716).
- `--dynamic` on macOS leaves the OS's `@rpath` Swift shims alone instead
  of re-bundling them (!711).

### SOLARO

- Opening a project can no longer truncate its source files. The editor
  published a file's URL before its text had loaded, and the change
  delegate echoed that stale buffer straight back over the file on disk.

The training pipeline (`Train/`) recovers over-length rows by splitting
them (!718), the student SFT validates like the teacher (!719), the forge's
human queue is a view rather than just a file (!720), prose knowledge
summaries are mined from the books (!717), and the mixture shares and the
execution weight are measured (!721).

## 0.14.0 — 2026-12-15

### Standalone binaries (ARO-0093)

- **`aro build` is static by default on every platform** (#450). The Swift
  runtime, Foundation and libgit2 are linked into the binary; on macOS it
  depends on the system only, on Linux (glibc) on libc, libm, libpthread,
  libdl and libcurl. libgit2 is linked statically (#455) with its regex
  backend pinned, and the binary no longer carries paths of the machine
  that built it (#602, #611).
- **`--dynamic` means something again** (#450): a smaller binary that
  resolves Swift and libgit2 from the host. On Linux the Swift `.so`s are
  copied beside it with `rpath=$ORIGIN`; on macOS libgit2 and its
  non-system dependencies are copied beside it and the binary is re-signed
  ad hoc (#602, #603).
- **`--target linux-musl`**, `x86_64-linux-musl` and `aarch64-linux-musl`
  build a fully static binary (`ldd`: "not a dynamic executable") that runs
  on `scratch`, alpine or debian-slim (#454, #457, #458). Cross builds work,
  from macOS too (#614, #615). Native plugins are rebuilt for the target
  (#459); Python plugins are refused with the reason.
- **`aro build --check-toolchain`** lists every tool and archive a build
  needs, where each was found and how to get the rest (#609).
- **macOS distribution:** `--sign` implies the hardened runtime and
  `--notarize` submits and waits (#617). `--strip` now removes global
  symbols too, keeping the `aro_*`/`Py*` entry points `dlsym` needs.
- HTTP route dispatch in a compiled binary no longer goes through `dlsym`.
- Windows links the static CRT under `--static` (#461).
- `ARORuntime` moved from Foundation to FoundationEssentials where it can,
  with Foundation-free ISO 8601 and calendar code (#451) and Swift `Regex`
  in place of `NSRegularExpression`, so the runtime archive links
  statically without ICU.
- New release asset **`aro-musl-sdk-linux.tar.gz`**: the musl runtime and
  libgit2 for x86_64 and aarch64 plus the link-only Static Linux SDK.
  Unpack it over an aro install.
- SOLARO's Build sheet offers the same choices: target, toolchain check,
  strip, size report and signing.

### Language and runtime

- **A failed deferred action fails the statement that reads it** (#960),
  rather than surfacing later or not at all.
- **Exit status is honest in both modes.** A compiled binary exits 1 when
  `Application-Start` fails (#963) or when an event handler threw (#955),
  the same as `aro run`.
- **Shutdown drain** (ARO-0088 §7): it waits for handlers that are still
  making progress and exits 1 when it gives up, instead of abandoning a
  handler mid-statement and reporting success (#947).
  `ARO_EVENT_HANDLER_TIMEOUT` sets the stall window; `0` waits
  indefinitely. A timeout is no longer misreported as drained.
- A `Keepalive` inside an event handler blocks until SIGINT, as it does in
  `Application-Start` (#956).
- **`Execute`** (argv form) takes a timeout, a working directory and an
  environment, keeps stdout and stderr apart, and shows output live (#949).
- **File events:** one `Write` into a watched directory runs a
  `File Event Handler` once, naming the written file rather than the atomic
  write's temporary path, interpreted and compiled (#914). Paths containing
  a space are reported (#957).
- HTTP response bodies spell a `Float` the same way files do, on macOS and
  Linux, in both modes: `99.95`, not `99.950000000000003` (#908).
- String repetition with a non-`Int` count is a type mismatch in both modes,
  rather than two different guesses (#911).
- The parser accepts a numeric segment in a feature-set name
  (`(step-2: Demo)`), and other statements can refer to it (#952, #954).
- `aro check` analyses `Deliver` cycles too, and an `Emit` cycle bounded by
  a `when` guard warns instead of failing (#948).
- `aro test` handles an application with both `Application-End` handlers
  and registers user-defined actions (ARO-0015).
- `aro new plugin` no longer writes the legacy `handler:` key into C and
  Python manifests.

### Notebooks and SOLARO

- SOLARO notebooks answer `Prompt`, `Select` and `Ask` inline (#912).
- Output from a background handler (a file watcher's `Log`) appears when it
  happens, under the active or last cell, in SOLARO and in the Jupyter shim
  (#917, #959).
- A notebook kernel takes its base directory from `ARO_BASE_DIR`, so
  `<git: "..">` resolves against the notebook's folder (#918).

### `aro ask` (ARO-0092)

- The model can stay resident across one-shot invocations (`--serve`,
  #936). The MLX KV cache is reused across tool rounds and conversations
  (#934), and the visible answer streams as it is generated (#935).
- **`--json`** returns one turn as one JSON object, and `--json --batch`
  processes one request per line with the model loaded once (#946).
- **`--seed`** / `ARO_ASK_SEED` make a run reproducible, carried through
  `--dump-request`, `--json` records and batch lines (#953).
- `--stats` and `--telemetry-log` report per-round latency, prefill and
  decode rates (#942). Every request has a ceiling inside the context
  window (#941).
- One system prompt is both trained and served (#920), with a shorter
  first-turn prefix (#937).
- On Linux, llama-server is given a GGUF build, and an optional draft
  model enables speculative decoding (#939, #940).
- The answer that failed and first-try repairs are logged (#930).

The training pipeline behind it (`Train/`) was restructured and gained
stage caching, batched teacher generation, a proxy-model loop for data
ablations and a self-improving "forge" loop judged by the toolchain
(#919–#946).

### Platforms and distribution

- **Linux arm64 release:** `aro-linux-arm64.tar.gz` is built natively on
  arm64 and passes the same integration suite as x86_64 before it ships
  (#614).
- The GitHub Linux downloads are built on **Ubuntu 24.04** and link glibc
  2.39 and `libgit2.so.1.7`, matching GitLab's build (#897). They need
  Ubuntu 24.04 or newer, and `Retrieve the <log> from the <git>` now works
  on a shallow clone.
- Non-tag GitHub builds report their `git describe` version instead of
  `dev`.
