# ARO-0009: Native Compilation

* Proposal: ARO-0009
* Author: ARO Language Team
* Status: **Implemented**
* Requires: ARO-0001, ARO-0004, ARO-0005

## Abstract

This proposal defines native binary compilation for ARO applications via the `aro build` command. ARO programs are compiled to LLVM IR, then to native machine code, enabling deployment as standalone executables while maintaining full access to runtime services through a Swift-based runtime library.

## Motivation

While the interpreted `aro run` command is excellent for development and rapid iteration, production deployments benefit from native compilation:

1. **Faster Startup** - No interpreter initialization overhead
2. **Lower Memory Footprint** - No interpreter runtime in memory
3. **Distribution Simplicity** - Single binary deployment
4. **Cross-Platform Deployment** - Compile for different target platforms
5. **Integration** - Link with existing native codebases

---

## 1. Compilation Pipeline

The `aro build` command transforms ARO source files into a native executable through a multi-stage pipeline:

```
+----------------------------------------------------------+
|                    ARO Source Files                       |
|                      (.aro files)                         |
+---------------------------+------------------------------+
                            |
                            v
+----------------------------------------------------------+
|                       AROParser                           |
|                                                           |
|          Lexer --> Parser --> Semantic Analyzer           |
+---------------------------+------------------------------+
                            |
                            v
+----------------------------------------------------------+
|                   LLVMCodeGenerator                       |
|                                                           |
|              Transforms AST to LLVM IR text               |
+---------------------------+------------------------------+
                            |
                            v
+----------------------------------------------------------+
|                    LLVM IR Text (.ll)                     |
|                                                           |
|           Feature sets as LLVM function calls             |
+---------------------------+------------------------------+
                            |
                            v
+----------------------------------------------------------+
|                  llc (LLVM Compiler)                      |
|                                                           |
|              Compiles IR to object file (.o)              |
+---------------------------+------------------------------+
                            |
                            v
+----------------------------------------------------------+
|                    Linker (clang)                         |
|                                                           |
|              Links with libARORuntime.a                  |
+---------------------------+------------------------------+
                            |
                            v
+----------------------------------------------------------+
|                    Native Binary                          |
|                                                           |
|               Standalone executable                       |
+----------------------------------------------------------+
```

### Pipeline Stages

| Stage | Input | Output | Tool |
|-------|-------|--------|------|
| Parse | `.aro` files | AST | AROParser |
| Code Gen | AST | LLVM IR (.ll) | LLVMCodeGenerator |
| Compile | LLVM IR | Object file (.o) | llc |
| Link | Object file + runtime | Executable | clang |

---

## 2. The aro build Command

### Basic Usage

```bash
# Compile application to native binary
aro build ./MyApp

# Output: ./MyApp/MyApp (executable)
```

### Command Options

| Option | Description |
|--------|-------------|
| `--verbose` | Show detailed compilation progress |
| `--optimize` | Enable LLVM optimizations (O2) |
| `--emit-llvm` | Output LLVM IR file for inspection |
| `--keep-intermediate` | Preserve `.ll` and `.o` files |
| `--static` | Link mode; the default (see Linking below) |
| `--dynamic` | Link mode: resolve the Swift runtime and libgit2 outside the binary |
| `--target <t>` | `native` (default), `linux-musl`, `x86_64-linux-musl`, `aarch64-linux-musl` |
| `--check-toolchain` | List the tools and archives a build for `--target` needs, then exit (1 if one is missing) |

### Examples

```bash
# Basic build
aro build ./MyApp

# Verbose build with optimizations
aro build ./MyApp --verbose --optimize

# Emit LLVM IR for inspection
aro build ./MyApp --emit-llvm

# Keep intermediate files for debugging
aro build ./MyApp --keep-intermediate

# Fully static Linux binary, also as a cross build from macOS
aro build ./MyApp --target aarch64-linux-musl

# What would that build need, and what is missing?
aro build --check-toolchain --target aarch64-linux-musl ./MyApp
```

### Linking

What a built binary depends on is specified per platform in **ARO-0093**;
this is the summary.

| Platform | `--static` (default) | `--dynamic` | `--target *-linux-musl` |
|----------|----------------------|-------------|--------------------------|
| macOS | system-only dependencies (`/usr/lib`, `/System`), minimum macOS N; the Swift runtime is the OS's | libgit2 and its non-system dependencies copied beside the binary as `@executable_path/…`, re-signed ad hoc | cross build: a fully static Linux binary |
| Linux (glibc) | Swift, Foundation, libgit2 (and libstdc++, libz when the host has archives) linked in; libc, libm, libpthread, libdl, libcurl dynamic | Swift `.so`s copied beside the binary, `rpath=$ORIGIN` | fully static: `ldd` says "not a dynamic executable" |
| Windows | `aro build` does not run (no LLVM there); a static `.exe` is not possible while the Swift runtime is DLL-only | — | — |

`--static` and `--dynamic` are mutually exclusive, and `--dynamic` is refused
with a musl target, whose SDK ships archives only. The musl target links
against the Swift Static Linux SDK (full Foundation included) and needs a musl
`libARORuntime.a` and `libgit2.a`; objects are emitted for the target triple
and linked with `ld.lld`, so the host may be macOS or the other CPU. A missing
piece is an error naming the fix, never a fallback to glibc.

### Output Structure

```
MyApp/
+-- main.aro
+-- users.aro
+-- MyApp              # Final executable
+-- .build/            # Build artifacts (if --keep-intermediate)
    +-- MyApp.ll       # Generated LLVM IR
    +-- MyApp.o        # Object file
```

---

## 3. LLVM Code Generation

The `LLVMCodeGenerator` transforms the analyzed AST into textual LLVM IR.

### Generation Strategy

1. **Module Header** - Target triple and data layout
2. **Type Definitions** - Descriptor structures for ARO statements
3. **External Declarations** - Runtime function declarations
4. **String Constants** - All string literals as global constants
5. **Feature Set Functions** - One LLVM function per feature set
6. **Main Function** - Entry point calling Application-Start

### Example Transformation

**ARO Source:**
```aro
(Application-Start: Hello World) {
    Create the <greeting> with "Hello, World!".
    Log "Ready!" to the <console>.
    Return an <OK: status> for the <application>.
}
```

**Generated LLVM IR:**
```llvm
; ModuleID = 'aro_program'
source_filename = "aro_program.ll"
target triple = "arm64-apple-macosx14.0.0"

; Type definitions
%AROResultDescriptor = type { ptr, ptr, i32 }
%AROObjectDescriptor = type { ptr, i32, ptr, i32 }

; External runtime function declarations
declare ptr @aro_runtime_init()
declare void @aro_runtime_shutdown(ptr)
declare ptr @aro_context_create_named(ptr, ptr)
declare void @aro_context_destroy(ptr)
declare void @aro_variable_bind_string(ptr, ptr, ptr)
declare ptr @aro_action_create(ptr, ptr, ptr)
declare ptr @aro_action_log(ptr, ptr, ptr)
declare ptr @aro_action_return(ptr, ptr, ptr)
declare void @aro_value_free(ptr)

; String constants
@.str.fs_name = private unnamed_addr constant [18 x i8] c"Application-Start\00"
@.str.greeting = private unnamed_addr constant [14 x i8] c"Hello, World!\00"
@.str.ready = private unnamed_addr constant [7 x i8] c"Ready!\00"
@.str.console = private unnamed_addr constant [8 x i8] c"console\00"

; Feature Set: Application-Start
define ptr @aro_fs_application_start(ptr %ctx) {
entry:
  %__result = alloca ptr
  store ptr null, ptr %__result

  ; Create the <greeting> with "Hello, World!"
  call void @aro_variable_bind_string(ptr %ctx, ptr @.str.greeting, ptr @.str.greeting)
  ; ... descriptor setup and action call ...

  ; Log "Ready!" to the <console>
  ; ... log action call ...

  ; Return an <OK: status> for the <application>
  ; ... return action call ...

  %final_result = load ptr, ptr %__result
  ret ptr %final_result
}

; Main entry point
define i32 @main(i32 %argc, ptr %argv) {
entry:
  %runtime = call ptr @aro_runtime_init()
  %runtime_null = icmp eq ptr %runtime, null
  br i1 %runtime_null, label %runtime_fail, label %runtime_ok

runtime_fail:
  ret i32 1

runtime_ok:
  %ctx = call ptr @aro_context_create_named(ptr %runtime, ptr @.str.fs_name)
  %result = call ptr @aro_fs_application_start(ptr %ctx)
  call void @aro_context_destroy(ptr %ctx)
  call void @aro_runtime_shutdown(ptr %runtime)
  ret i32 0
}
```

### Descriptor Structures

ARO statements pass metadata to runtime functions through descriptor structures:

```llvm
; Result descriptor: base name, specifiers array, specifier count
%AROResultDescriptor = type { ptr, ptr, i32 }

; Object descriptor: base name, preposition enum, specifiers array, count
%AROObjectDescriptor = type { ptr, i32, ptr, i32 }
```

### Preposition Encoding

Prepositions are encoded as integers for efficient runtime dispatch:

| Preposition | Integer Value |
|-------------|---------------|
| `from` | 1 |
| `for` | 2 |
| `with` | 3 |
| `to` | 4 |
| `into` | 5 |
| `via` | 6 |
| `against` | 7 |
| `on` | 8 |
| `by` | 9 |
| `at` | 10 |

All ten cases of `Preposition` are encoded (`LLVMTypeMapper.prepositionValue`).
This table used to stop at 8, which read as though `at` and `by` had no native
encoding (GitLab #831).

---

## 4. The Runtime Bridge

The runtime bridge is a Swift static library (`libARORuntime.a`) that provides C-callable functions for the compiled code.

### Architecture

```
+----------------------------------------------------------+
|                    Compiled ARO Binary                    |
|                                                           |
|  main() --> aro_fs_*() --> aro_action_*() calls          |
+---------------------------+------------------------------+
                            |
                            | C function calls
                            v
+----------------------------------------------------------+
|                    libARORuntime.a                       |
|                                                           |
|  +----------------+  +----------------+  +-------------+  |
|  | RuntimeBridge  |  | ActionBridge   |  | ServiceBridge| |
|  |                |  |                |  |             |  |
|  | @_cdecl funcs  |  | @_cdecl funcs  |  | @_cdecl     |  |
|  | for lifecycle  |  | for all 50     |  | for HTTP,   |  |
|  |                |  | actions        |  | File, Socket|  |
|  +----------------+  +----------------+  +-------------+  |
+---------------------------+------------------------------+
                            |
                            | Swift calls
                            v
+----------------------------------------------------------+
|                      ARORuntime                           |
|                                                           |
|        ExecutionEngine, ActionRegistry, Services          |
+----------------------------------------------------------+
```

### @_cdecl Function Declarations

Swift functions are exposed to C using the `@_cdecl` attribute:

```swift
@_cdecl("aro_runtime_init")
public func aro_runtime_init() -> UnsafeMutableRawPointer? {
    let runtime = ARORuntime()
    return Unmanaged.passRetained(runtime).toOpaque()
}

@_cdecl("aro_action_log")
public func aro_action_log(
    _ ctx: UnsafeRawPointer?,
    _ result: UnsafeRawPointer?,
    _ object: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    guard let ctx = ctx else { return nil }
    let context = Unmanaged<ExecutionContext>.fromOpaque(ctx).takeUnretainedValue()
    // Execute log action...
    return nil
}
```

### Source Files

```
Sources/ARORuntime/Bridge/
+-- RuntimeCoreBridge.swift       # Core runtime C interface
+-- ActionBridge.swift            # Action @_cdecl exports
+-- ServiceBridge.swift           # HTTP/File/Socket C interface
+-- FileSystemBridge.swift        # File and watcher C interface
+-- RuntimeExecutionBridge.swift  # Expression evaluation for compiled code
```

There is no separate `AROCRuntime` module and there never shipped one. The
bridge lives inside `ARORuntime`, and the archive the linker takes is
`libARORuntime.a` — this section named three files in a module that does not
exist (GitLab #833).

### Async-by-Default Action Execution

Action calls from compiled binaries are async-by-default. `aro_action_*`
returns immediately — most calls return an `AROFuture` handle whose
underlying Task is already running on a custom `TaskExecutor` (a
GCD-backed elastic queue, distinct from Swift's cooperative pool). The
calling pthread is not blocked; the binding slot now holds the future,
not the materialized value.

The runtime materializes the value at *force points*. There are three:

1. **Sync value-accessors** (`aro_value_as_string`, `aro_value_as_int`,
   `aro_value_as_double`). When the generated code reads a binding
   that holds a future, the accessor blocks the calling pthread on the
   future's `DispatchGroup` until the result is ready, then returns
   the materialized scalar.
2. **Force-at-site verbs** (see "Effect Ordering" below). The bridge
   skips wrapping the result in a future and binds the materialized
   value directly, so the next statement sees an eager value.
3. **Explicit `aro_future_force(...)`**. Used by code that needs the
   raw value of a binding without going through a typed accessor.

Because force points block on the custom executor (not the cooperative
pool), cascading event chains — `Emit` → handler → `Emit` → … — cannot
starve themselves: the elastic queue spawns additional threads under
load. This is the deadlock-free property described in issue #55.

The slow-force diagnostic (`ARO_FORCE_WARN_SECONDS`, default 5s) emits
a single line to stderr identifying the binding name and source
location whenever a force exceeds the budget. The wait then continues
indefinitely — the warning is informational, not a deadline. Set
`ARO_FORCE_WARN_SECONDS=0` to disable; any positive number to
override.

### Effect Ordering Rule

Lazy execution must not reorder *observable* side effects. The runtime
guarantees this by tagging effectful verbs as **force-at-site**: they
run synchronously at the call site with their inputs already
materialized, and their result is bound eagerly so subsequent
statements never see a deferred handle.

| Verb | Why it's force-at-site |
|------|------------------------|
| `Log` | writes to stdout/stderr/template buffer/file |
| `Return` / `Throw` | response materialization & control flow |
| `Publish` | exports a concrete value into `GlobalSymbolRegistry` |
| `Emit` | bus delivery; emitter waits for all matching handlers |
| `Compare` / `Validate` / `Accept` | result feeds an `if` / `when` / state branch |

For every other verb (`Extract`, `Compute`, `Retrieve`, `Transform`,
…) the result is wrapped in an `AROFuture` and forced transparently
when the next consumer reads it. Programs cannot tell the difference
at the language level — laziness is an implementation strategy, not
something users need to reason about.

`Emit` is special: the verb itself is force-at-site (so the bus
delivery and the handler wait happen at the call site), but it
captures payload values *without* forcing them. The first handler to
read a payload field forces the underlying future once, and the
result is memoized for every other handler that reads the same field.

---

## 5. Runtime Function Table

### Lifecycle Functions

| Function | Description |
|----------|-------------|
| `aro_runtime_init` | Initialize the ARO runtime, returns runtime pointer |
| `aro_runtime_shutdown` | Shutdown runtime and cleanup resources |
| `aro_context_create` | Create anonymous execution context |
| `aro_context_create_named` | Create named execution context |
| `aro_context_destroy` | Destroy execution context |

### Variable Functions

| Function | Description |
|----------|-------------|
| `aro_variable_bind_string` | Bind string value to variable |
| `aro_variable_bind_int` | Bind integer value to variable |
| `aro_variable_bind_double` | Bind float value to variable |
| `aro_variable_bind_bool` | Bind boolean value to variable |
| `aro_variable_resolve` | Resolve variable to value |
| `aro_value_free` | Free allocated value memory |

### Action Functions

All built-in actions are exposed as C-callable functions:

**Request Actions (External --> Internal):**

| Function | Verb |
|----------|------|
| `aro_action_extract` | Extract |
| `aro_action_parse` | Parse |
| `aro_action_retrieve` | Retrieve |
| `aro_action_fetch` | Fetch |
| `aro_action_read` | Read |
| `aro_action_receive` | Receive |
| `aro_action_get` | Get |
| `aro_action_load` | Load |

**Own Actions (Internal --> Internal):**

| Function | Verb |
|----------|------|
| `aro_action_compute` | Compute |
| `aro_action_validate` | Validate |
| `aro_action_compare` | Compare |
| `aro_action_transform` | Transform |
| `aro_action_filter` | Filter |
| `aro_action_sort` | Sort |
| `aro_action_merge` | Merge |
| `aro_action_create` | Create |
| `aro_action_update` | Update |
| `aro_action_delete` | Delete |

**Response Actions (Internal --> External):**

| Function | Verb |
|----------|------|
| `aro_action_return` | Return |
| `aro_action_throw` | Throw |

**Export Actions:**

| Function | Verb |
|----------|------|
| `aro_action_send` | Send |
| `aro_action_log` | Log |
| `aro_action_store` | Store |
| `aro_action_write` | Write |
| `aro_action_publish` | Publish |
| `aro_action_emit` | Emit |

**Server Actions:**

| Function | Verb |
|----------|------|
| `aro_action_start` | Start |
| `aro_action_stop` | Stop |
| `aro_action_listen` | Listen |
| `aro_action_keepalive` | Keepalive |

**External Actions:**

| Function | Verb |
|----------|------|
| `aro_action_call` | Call |

### Service Functions

| Function | Description |
|----------|-------------|
| `aro_http_server_create` | Create HTTP server instance |
| `aro_http_server_start` | Start listening on host:port |
| `aro_http_server_stop` | Stop the server gracefully |
| `aro_http_client_request` | Make HTTP request |
| `aro_file_read` | Read file contents |
| `aro_file_write` | Write file contents |
| `aro_file_watch` | Start watching file/directory |
| `aro_socket_connect` | Connect to socket server |
| `aro_socket_send` | Send data over socket |
| `aro_socket_close` | Close socket connection |

---

## 6. Platform Support

### Supported Platforms

| Platform | Architecture | Status |
|----------|--------------|--------|
| macOS | arm64 (Apple Silicon) | Supported |
| macOS | x86_64 (Intel) | Supported |
| Linux | x86_64 | Supported |
| Linux | arm64 | Supported |
| Linux (musl, fully static) | x86_64, arm64 | Supported — `--target`, buildable from macOS or either Linux CPU |
| Windows | x86_64 | Not supported — `aro build` is compiled out (GitLab #613) |

### Requirements

| Dependency | Purpose | Installation |
|------------|---------|--------------|
| LLVM | Compile IR to object code | `brew install llvm@20` (macOS), `apt-get install llvm-20` (Linux) |
| Clang | Link object files | Included with Xcode / LLVM |
| Swift | Build ARORuntime | Swift 6.3+ toolchain |
| `ld.lld` | Link a musl target | `brew install lld` (macOS); ships with the Swift toolchain on Linux |
| Static Linux SDK | musl sysroot and static archives | `swift sdk install <url> --checksum <sha>` (ARO-0093) |

### Target Triple Examples

```llvm
; macOS Apple Silicon
target triple = "arm64-apple-macosx14.0.0"

; macOS Intel
target triple = "x86_64-apple-macosx14.0.0"

; Linux x86_64
target triple = "x86_64-unknown-linux-gnu"

; Linux ARM64
target triple = "aarch64-unknown-linux-gnu"

; --target x86_64-linux-musl / aarch64-linux-musl
target triple = "x86_64-unknown-linux-musl"
target triple = "aarch64-unknown-linux-musl"
```

---

## 7. Binary Structure

### What Gets Linked

The final executable contains:

```
+----------------------------------------------------------+
|                     Final Executable                      |
+----------------------------------------------------------+
|                                                           |
|  +----------------------------------------------------+  |
|  |              Compiled ARO Code                      |  |
|  |                                                     |  |
|  |  - main() entry point                              |  |
|  |  - aro_fs_*() feature set functions               |  |
|  |  - String constants                                |  |
|  +----------------------------------------------------+  |
|                                                           |
|  +----------------------------------------------------+  |
|  |              libARORuntime.a                       |  |
|  |                                                     |  |
|  |  - Runtime initialization/shutdown                 |  |
|  |  - All action implementations                      |  |
|  |  - Service implementations (HTTP, File, Socket)    |  |
|  +----------------------------------------------------+  |
|                                                           |
|  +----------------------------------------------------+  |
|  |              Swift Runtime Libraries                |  |
|  |                                                     |  |
|  |  - libswiftCore                                    |  |
|  |  - libswiftFoundation                              |  |
|  |  - libswift_Concurrency                            |  |
|  +----------------------------------------------------+  |
|                                                           |
|  +----------------------------------------------------+  |
|  |              System Libraries                       |  |
|  |                                                     |  |
|  |  - libc                                            |  |
|  |  - libpthread                                      |  |
|  |  - Network frameworks (platform-specific)          |  |
|  +----------------------------------------------------+  |
|                                                           |
+----------------------------------------------------------+
```

### Dependencies at Runtime

What a built binary depends on is the subject of **ARO-0093**, which has the
per-platform contract, the verification script and the reasons. In summary:

| Dependency | `--static` (default) | `--dynamic` | `--target linux-musl` |
|------------|----------------------|-------------|------------------------|
| ARO code | compiled in | compiled in | compiled in |
| ARORuntime | statically linked | statically linked | statically linked |
| Swift runtime | statically linked on Linux; on macOS it is `/usr/lib/swift`, part of the OS — Apple ships no static one | resolved from the host, `.so` files copied beside the binary on Linux | statically linked |
| Foundation | statically linked from `swift_static/linux` | dynamic | statically linked (full Foundation, from the Static Linux SDK) |
| libgit2 | statically linked | resolved from the host on Linux; on macOS copied beside the binary as `@executable_path/…` | statically linked (musl build) |
| System libraries | dynamic (Linux: libc, libm, libpthread, libdl, libcurl) | dynamic | **none** |

`--static` is the default. `--dynamic` is the smaller binary that resolves the
runtime from the machine it runs on, and the two are mutually exclusive.

### Binary Size Considerations

| Component | Approximate Size |
|-----------|------------------|
| Compiled ARO code | ~10-100 KB |
| AROCRuntime | ~1-5 MB |
| Swift runtime overhead | ~20-50 MB when linked in (`--static`); none under `--dynamic`, which resolves it from the host |

Every build dead-strips and folds: `-dead_strip -deduplicate` on macOS,
`--gc-sections` on Linux, with `-function-sections -data-sections` on the
emitted object so there is something to collect. Removing code the program
cannot reach is not a speed/size trade the way `-Os` is, so it is not gated
behind `--strip` or `--release` — a one-feature-set application dropped from
39 184 088 to 34 126 088 bytes on macOS arm64 when it stopped being.

`--strip` (and `--release`) removes the symbol table, which on macOS is most
of what is left: the Swift runtime carries ~30 000 global symbols. A plain
`strip` would also make `dlsym` miss every symbol of the executable, so it
keeps exactly the names something looks up at run time — the `aro_*` C ABI
(feature-set entry points, the bridge a `dynamic_lookup` plugin binds) and,
when CPython is embedded, the `Py*` API — and drops the rest. On
`Examples/CSVProcessor` that is 28.5 MB → 14.6 MB; the earlier `strip -S -x`,
which kept every global, stopped at 25.9 MB. Linux strips with `-s`, which
leaves `.dynsym` and therefore `dlsym` intact.

This is only safe because the compiled feature sets are anchored. Nothing in
the binary *calls* a route handler: HTTP dispatch resolves
`aro_fs_<operationId>` with `dlsym`, which no linker can see. The code
generator therefore lists every feature-set function in `llvm.used`, which
lowers to `.no_dead_strip` on Mach-O and `SHF_GNU_RETAIN` on ELF. Without it
the linker deletes exactly the functions the server needs and every route
answers `501 Not Implemented`.

`-rdynamic` stays on the Linux link for the same reason: `dlsym` on the
executable's own symbols needs them in `.dynsym`, and on ELF only `-rdynamic`
puts them there. It comes off when — and not before — dispatch stops going
through `dlsym`. (Under `--target linux-musl` there is no dynamic symbol
table at all, which is why that target already drops the flag.)

---

## 8. Test Feature Set Exclusion

When compiling, test feature sets are automatically excluded from the binary. Feature sets with business activity ending in "Test" or "Tests" are stripped:

```aro
(* Included in binary *)
(User Authentication: Security) {
    ...
}

(* Excluded from binary - ends in "Test" *)
(User Authentication: Security Test) {
    ...
}

(* Excluded from binary - ends in "Tests" *)
(API Endpoints: Integration Tests) {
    ...
}
```

`aro build --tests` is the one exception, and the reason it exists is this
proposal's own promise: §1 says a compiled binary answers a program the same way
the interpreter does, and nothing checked it, because a binary could not contain
a test. `--tests` keeps the test feature sets and emits a `main` that drives them
instead of calling `Application-Start`, which is what `aro test --compiled` runs
(ARO-0015 §3.4, GitLab #694). A shipped binary is unaffected: stripping is still
the default.

---

## Complete Example

### Source

**HelloWorld/main.aro:**
```aro
(Application-Start: Hello World) {
    Log "Hello, World!" to the <console>.
    Log "Native compilation works!" to the <console>.
    Return an <OK: status> for the <application>.
}
```

### Build

```bash
$ aro build ./HelloWorld --verbose

[1/4] Parsing HelloWorld/main.aro...
[2/4] Generating LLVM IR...
[3/4] Compiling to object file...
[4/4] Linking with ARORuntime...

Build complete: HelloWorld/HelloWorld
```

### Run

```bash
$ ./HelloWorld/HelloWorld
Hello, World!
Native compilation works!
```

---

## Summary

| Aspect | Description |
|--------|-------------|
| **Command** | `aro build ./MyApp` |
| **Pipeline** | AST --> LLVM IR --> Object --> Executable |
| **Runtime** | libARORuntime.a (Swift static library) |
| **Bridge** | @_cdecl functions for C interoperability |
| **Platforms** | macOS (arm64, x86_64), Linux (x86_64, arm64) |
| **Output** | Single standalone executable |
| **Test Exclusion** | Feature sets ending in "Test/Tests" stripped (`--tests` keeps them, for a test harness) |

Native compilation provides production-ready deployment while preserving the full ARO programming model and runtime services.
