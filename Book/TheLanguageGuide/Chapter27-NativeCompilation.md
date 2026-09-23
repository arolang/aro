# Chapter 27: Native Compilation

*"From script to standalone binary."*

---

## 27.1 What Is Native Compilation?

ARO can compile applications to standalone native binaries that run without the ARO runtime installed. This transforms your application from an interpreted script into a self-contained executable that can be deployed anywhere the target platform runs.

The native compilation process translates ARO source code into LLVM IR (intermediate representation), compiles it to machine code, and links the result with a precompiled runtime library. The output is a native executable—a binary file that the operating system can run directly without any interpreter.

This capability matters for deployment scenarios. When you deploy an interpreted ARO application, you must ensure the ARO runtime is available on the target system. When you deploy a native binary, you deploy just the binary — a single self-contained executable with the OpenAPI specification, templates, and plugins all embedded inside it. This simplifies deployment, reduces dependencies, and can improve startup time.

Native binaries also provide some intellectual property protection. While not impossible to reverse engineer, native binaries obscure your application logic more than source code would. For applications where source visibility is a concern, native compilation provides a degree of protection.

---

## 27.2 The Build Command

The aro build command compiles an ARO application to a native binary. You provide the path to your application directory, and the compiler produces an executable.

The basic invocation takes just the application path. The output executable is named after your application directory. If you want a different name, use the output option to specify it explicitly.

Optimization options control how aggressively the compiler optimizes the generated code. The optimize flag enables performance optimizations that may increase compile time but produce faster code. The size flag optimizes for smaller binary size. The strip flag removes debug symbols, reducing binary size but making debugging harder.

The release flag combines optimization, size optimization, and symbol stripping for production builds. This produces the smallest and fastest binaries at the cost of debugging capability. Use release for deployment; use unoptimized builds during development when you might need to debug.

Verbose output shows what the compiler is doing at each step: discovering source files, parsing, generating LLVM IR, compiling to machine code, and linking. This visibility helps diagnose build problems and understand what the compiler does.

---

## 27.3 The Compilation Pipeline

<div style="text-align: center; margin: 2em 0;">
<svg width="500" height="180" viewBox="0 0 500 180" xmlns="http://www.w3.org/2000/svg">  <!-- Row 1 -->  <!-- Discovery -->  <rect x="10" y="20" width="70" height="45" rx="4" fill="#f3e8ff" stroke="#a855f7" stroke-width="2"/>  <text x="45" y="38" text-anchor="middle" font-family="sans-serif" font-size="9" font-weight="bold" fill="#7c3aed">DISCOVER</text>  <text x="45" y="52" text-anchor="middle" font-family="sans-serif" font-size="8" fill="#9333ea">.aro files</text>  <!-- Arrow -->  <line x1="80" y1="42" x2="95" y2="42" stroke="#9ca3af" stroke-width="1.5"/>  <polygon points="95,42 89,38 89,46" fill="#9ca3af"/>  <!-- Parse -->  <rect x="100" y="20" width="70" height="45" rx="4" fill="#dbeafe" stroke="#3b82f6" stroke-width="2"/>  <text x="135" y="38" text-anchor="middle" font-family="sans-serif" font-size="9" font-weight="bold" fill="#1e40af">PARSE</text>  <text x="135" y="52" text-anchor="middle" font-family="sans-serif" font-size="8" fill="#3b82f6">→ AST</text>  <!-- Arrow -->  <line x1="170" y1="42" x2="185" y2="42" stroke="#9ca3af" stroke-width="1.5"/>  <polygon points="185,42 179,38 179,46" fill="#9ca3af"/>  <!-- Semantic -->  <rect x="190" y="20" width="70" height="45" rx="4" fill="#dcfce7" stroke="#22c55e" stroke-width="2"/>  <text x="225" y="38" text-anchor="middle" font-family="sans-serif" font-size="9" font-weight="bold" fill="#166534">ANALYZE</text>  <text x="225" y="52" text-anchor="middle" font-family="sans-serif" font-size="8" fill="#22c55e">semantics</text>  <!-- Arrow -->  <line x1="260" y1="42" x2="275" y2="42" stroke="#9ca3af" stroke-width="1.5"/>  <polygon points="275,42 269,38 269,46" fill="#9ca3af"/>  <!-- Code Gen -->  <rect x="280" y="20" width="70" height="45" rx="4" fill="#fef3c7" stroke="#f59e0b" stroke-width="2"/>  <text x="315" y="38" text-anchor="middle" font-family="sans-serif" font-size="9" font-weight="bold" fill="#92400e">GENERATE</text>  <text x="315" y="52" text-anchor="middle" font-family="sans-serif" font-size="8" fill="#f59e0b">→ LLVM IR</text>  <!-- Arrow -->  <line x1="350" y1="42" x2="365" y2="42" stroke="#9ca3af" stroke-width="1.5"/>  <polygon points="365,42 359,38 359,46" fill="#9ca3af"/>  <!-- Compile -->  <rect x="370" y="20" width="55" height="45" rx="4" fill="#fee2e2" stroke="#ef4444" stroke-width="2"/>  <text x="397" y="38" text-anchor="middle" font-family="sans-serif" font-size="9" font-weight="bold" fill="#991b1b">COMPILE</text>  <text x="397" y="52" text-anchor="middle" font-family="sans-serif" font-size="8" fill="#ef4444">llc</text>  <!-- Arrow -->  <line x1="425" y1="42" x2="440" y2="42" stroke="#9ca3af" stroke-width="1.5"/>  <polygon points="440,42 434,38 434,46" fill="#9ca3af"/>  <!-- Link -->  <rect x="445" y="20" width="45" height="45" rx="4" fill="#1f2937" stroke="#1f2937" stroke-width="2"/>  <text x="467" y="38" text-anchor="middle" font-family="sans-serif" font-size="9" font-weight="bold" fill="#ffffff">LINK</text>  <text x="467" y="52" text-anchor="middle" font-family="sans-serif" font-size="8" fill="#9ca3af">binary</text>  <!-- Bottom: File representations -->  <text x="45" y="85" text-anchor="middle" font-family="monospace" font-size="8" fill="#6b7280">*.aro</text>  <text x="135" y="85" text-anchor="middle" font-family="monospace" font-size="8" fill="#6b7280">AST</text>  <text x="225" y="85" text-anchor="middle" font-family="monospace" font-size="8" fill="#6b7280">validated</text>  <text x="315" y="85" text-anchor="middle" font-family="monospace" font-size="8" fill="#6b7280">*.ll</text>  <text x="397" y="85" text-anchor="middle" font-family="monospace" font-size="8" fill="#6b7280">*.o</text>  <text x="467" y="85" text-anchor="middle" font-family="monospace" font-size="8" fill="#6b7280">MyApp</text>  <!-- Runtime library connection -->  <rect x="370" y="110" width="120" height="35" rx="4" fill="#e0e7ff" stroke="#6366f1" stroke-width="1" stroke-dasharray="4,2"/>  <text x="430" y="125" text-anchor="middle" font-family="sans-serif" font-size="9" fill="#4338ca">ARO Runtime Library</text>  <text x="430" y="138" text-anchor="middle" font-family="monospace" font-size="8" fill="#6366f1">libaro.a</text>  <!-- Dashed line to Link -->  <line x1="430" y1="110" x2="467" y2="65" stroke="#6366f1" stroke-width="1" stroke-dasharray="3,2"/></svg>
</div>
Native compilation proceeds through a series of transformations that convert ARO source code into an executable binary.
The process begins with discovery. The compiler scans your application directory for ARO source files and auxiliary files like the OpenAPI specification. It validates that exactly one Application-Start feature set exists.
Parsing converts source text into abstract syntax trees. Each source file is parsed independently, producing AST representations of the feature sets and statements it contains. Parse errors at this stage indicate syntax problems in your source code.
Semantic analysis validates the parsed code. It checks that referenced variables are defined, that actions are used with valid prepositions, and that data flows correctly through feature sets. Semantic errors indicate logical problems that cannot be detected from syntax alone.
Code generation produces LLVM IR from the validated AST. Each ARO statement becomes one or more calls to the runtime library. The generated code follows a straightforward translation pattern that preserves the semantics of the original ARO code.
Compilation uses the LLVM toolchain to compile the generated IR into object code. Optimization happens at this stage—LLVM can apply its full range of optimizations to the generated code.
Linking combines the object code with the ARO runtime library to produce the final executable. The runtime library contains implementations of all the built-in actions, the event bus, HTTP client and server, and other infrastructure your application depends on.
---

## 27.4 Runtime Requirements

Native binaries link against the ARO runtime library, which provides implementations of actions and services. This library is included in every binary.

The binary produced by `aro build` is fully self-contained. The following assets are embedded directly into the binary during compilation—no separate files are needed at runtime:

- **OpenAPI specification** (`openapi.yaml`): Embedded as a string constant. The HTTP server reads it from memory at startup.
- **Templates** (`templates/`): All template files are serialized and embedded. The template engine uses the embedded versions.
- **Plugins** (`Plugins/`): Native plugins (C, Rust, Swift) are compiled and statically linked into the binary via symbol renaming — no `dlopen`, no temporary files. Python plugins are embedded with their source code and executed in-process via an embedded Python interpreter, which avoids the subprocess hop — but the interpreter itself is not something a linker can fold in the way it folds in an object file. Unless the build is given an embeddable CPython through `ARO_STATIC_PYTHON`, the binary would resolve `libpython`, the interpreter and the standard library from the build machine, so `--static` declines rather than hand you a file that copies cleanly and dies at somebody else's startup (GitLab #856). With a distribution it can carry, the interpreter and a trimmed standard library travel with the binary and nothing needs to be installed on the target machine.

This means the output of `aro build` is a single executable file. You do not need to deploy `openapi.yaml`, `templates/`, or `Plugins/` alongside it.

### `--static` (default) vs `--dynamic`

The Swift runtime — `libswiftCore`, `libswift_Concurrency`, `libFoundation`, and so on — plus libgit2 for the Git actions, are the pieces that do *not* live inside `libARORuntime.a`. They have to come from somewhere, and `aro build` gives you two answers.

**`--static` is the default, and the default is the one to want.** It puts those libraries inside the executable. You get one file. You copy it to a machine that has never heard of Swift, and it runs. That is the entire reason `aro build` exists, so it does not wait to be asked.

**`--dynamic` leaves them outside.** The binary names the libraries it needs and the loader finds them on the host at startup. In exchange you get a much smaller file:

| Mode | Size | What the host must provide |
|------|-----:|----------------------------|
| default (`--static`) | 38.9 MB | nothing beyond the operating system |
| `--dynamic` | 29.8 MB | libgit2 (macOS); the Swift runtime and libgit2 (Linux) |

*(Measured on macOS/arm64 for a one-feature-set application. Your numbers will differ; the shape of the difference will not.)*

Pick `--dynamic` when the host already has those libraries and you ship often — a container built `FROM ghcr.io/arolang/aro-runtime`, or a fleet where the runtime is installed once and the application is redeployed twenty times a day. Nine megabytes saved per deploy is nine megabytes not pushed through a registry each time. Pick the default whenever you do not control the target, or do not want to think about it, which is most of the time.

The two flags are mutually exclusive, and `--dynamic` cannot be combined with `--target linux-musl` — that target *is* a fully static link, so the combination asks for two contradictory things. Both are refused with a message naming the flags you typed rather than silently preferring one.

What the flag actually changes depends on the platform, because what is available to link against depends on the platform:

- **macOS**: libgit2, and nothing else. The Swift runtime is Apple's, ships in `/usr/lib/swift`, and is dynamic in both modes — there is no static Swift on macOS to choose instead. So the whole difference is which libgit2 you get, and `otool -L` shows it: nothing outside `/usr/lib` and `/System` by default, one Homebrew path under `--dynamic`.
- **Linux**: the Swift runtime and Foundation as well. `--static` links them from the toolchain's `swift_static/linux` archives, so a default build runs on a machine with no Swift installed — what stays dynamic is the C runtime plus libcurl and libz, which `debian:bookworm-slim` has. `--dynamic` links `libswiftCore.so` and its siblings instead, embeds `rpath=$ORIGIN`, and copies the runtime `.so` files next to the executable — so that output is a *directory* you `tar`, not a single file. libgit2 comes from the distribution's package.
- **Linux, `--target linux-musl`**: everything, including libc. `ldd` reports "not a dynamic executable" and the binary runs on `scratch`. This is the target the `FoundationEssentials` migration exists for: full Foundation reaches ICU, libcurl and libxml, which the Static Linux SDK does not carry.
- **Windows**: the C runtime. `--static` links the static CRT so the `.exe` does not need the Visual C++ redistributable. The Swift runtime is DLLs either way; the toolchain ships no static alternative.

If you ask for `--dynamic` on a host that has no shared libgit2 at all, the build says so and links the archive instead — there is nothing to link against, and a binary that builds and tells you what it did beats a linker error.

The full per-platform contract, including what "static" can and cannot mean on each, is written down in `Proposals/ARO-0093-standalone-binaries.md`.
---

## 27.5 Binary Size and Performance

Native binaries have characteristic size and performance profiles that differ from interpreted execution.
Binary size depends on the complexity of your application and whether optimizations are enabled. Release builds with stripping produce the smallest binaries.
Startup time improves significantly with native binaries. Interpreted execution must parse source files and compile them to an internal representation before running. Native binaries skip this phase, starting execution immediately. For applications that start frequently—command-line tools, serverless functions—this improvement is meaningful.
Runtime performance for I/O-bound workloads (most ARO applications) is similar between interpreted and native execution. The bottleneck is usually I/O—network requests, database queries, file operations—not the execution of ARO statements. For compute-heavy workloads, native compilation may provide some improvement.
Memory usage is typically lower for native binaries because they do not maintain the interpreter infrastructure. This can be significant for memory-constrained environments.

Compiled binaries use the same async-by-default action execution model as the interpreter. Action calls return immediately—the calling thread is not blocked on async work—and the runtime materializes values only when an effectful action consumes them. This eliminates the cooperative-pool deadlock that older versions of ARO could hit on cascading event chains, and it lets independent actions overlap without you having to express the parallelism explicitly. The behaviour is invisible at the language level: the same ARO source produces the same observable output regardless of mode, because effectful verbs (`Log`, `Return`, `Throw`, `Publish`, `Emit`, `Compare`, `Validate`, `Accept`) force their inputs at the call site. See Chapter 13 §13.13 for the complete effect-ordering rule.
---

## 27.6 Deployment

Native binaries simplify deployment because they are fully self-contained. The single binary executable is all you need to deploy — no OpenAPI specification, templates directory, or Plugins directory required alongside it.
Containerization with Docker works well with native binaries. A two-stage build uses the full ARO development image for compilation and a minimal base image for the final container. The resulting container contains only the binary, producing the smallest possible images:

```dockerfile
FROM ghcr.io/arolang/aro-buildsystem:latest AS builder
WORKDIR /app
COPY . .
RUN aro build . --optimize

FROM ghcr.io/arolang/aro-runtime:latest
WORKDIR /app
COPY --from=builder /app/app ./app
CMD ["./app"]
```
Systemd and other service managers can run native binaries directly. Create a service unit file that specifies the binary location, working directory, user, and restart behavior. The binary behaves like any other system service.
Cloud deployment to platforms that accept binaries—EC2, GCE, bare metal—is straightforward. Upload the binary and supporting files, configure networking and security, and run the binary. Platform-specific considerations like health checks and logging integrations apply as they would to any application.
---

## 27.7 Debugging

Debugging native binaries requires different tools than debugging interpreted execution. The runtime's verbose output is not available; instead, you use traditional native debugging tools.
Compile without the strip flag to retain debug symbols. These symbols map binary locations back to source locations, enabling meaningful stack traces and debugger operation.
System debuggers like lldb on macOS and gdb on Linux can attach to your binary, set breakpoints, examine memory, and step through execution. The code you debug is the compiled machine code rather than the original ARO code, but the relationship is straightforward enough to follow.
Core dumps capture the state of a crashed binary for post-mortem analysis. Enable core dumps in your environment, and when a crash occurs, use the debugger to examine the core file and understand what happened.
Logging becomes more important when detailed runtime output is not available. Include logging statements in your ARO code to provide visibility into execution. The logged output is your primary window into what the native binary does during execution.
---

## 27.8 Output Formatting

Native binaries produce cleaner output than interpreted execution. This difference is intentional and reflects the different contexts in which each mode is used.
When running with the interpreter using `aro run`, log messages include a feature set name prefix:
```
[Application-Start] Starting server...
[Application-Start] Server ready on port 8080
[listUsers] Processing request...
```
When running a compiled binary, the same log messages appear without the prefix:
```
Starting server...
Server ready on port 8080
Processing request...
```
The interpreter's prefix identifies which feature set produced each message. This visibility aids debugging during development—when something goes wrong, you can see exactly where messages originated. The prefix becomes unnecessary noise in production, where the focus shifts from debugging to clean operation.
Response formatting remains unchanged between modes. The `[OK]` status prefix and response data appear identically in both cases, providing consistent machine-parseable output for scripts and monitoring tools.
---

## 27.9 Development Workflow

Development typically uses interpreted execution for rapid iteration. The interpreted mode has faster turnaround—you change code and immediately run the updated version without a compile step. Verbose output shows what the runtime does, aiding debugging and understanding.
Native compilation enters the workflow for testing deployment configurations and for final release builds. Testing with native binaries before deployment catches problems that might only appear in the native build, such as missing files or incorrect paths.
Continuous integration should build and test native binaries to ensure they work correctly. The CI pipeline builds the binary, runs tests against it, and produces artifacts for deployment. Catching problems in CI prevents deployment failures.
Release processes should produce native binaries with release optimizations. Tag releases in version control, build the release binary, and archive it alongside release notes and deployment documentation.
---

## 27.10 Limitations

Native compilation has limitations compared to interpreted execution.
Some runtime reflection capabilities may not be available. Features that depend on examining the structure of running code may behave differently or not work at all in native builds.
Cross-compilation is not currently supported. You build binaries for the platform where you run the compiler. Building for different target platforms requires building on those platforms or using platform emulation.
The compilation step adds time to the development cycle. For rapid iteration, this overhead makes interpreted execution preferable. Native compilation is best reserved for testing and release.
---

## 27.11 Best Practices

Use interpreted mode during development for fast iteration and detailed diagnostics. Switch to native compilation for deployment testing and release.
Test native binaries before deployment. Some problems only appear in native builds—missing files, path issues, platform differences. Running your test suite against the native binary catches these problems early.
Include native binary builds in continuous integration. Automated builds ensure that native compilation continues to work as the codebase evolves.
Use release optimizations for production deployments. The strip, optimize, and size options (or the combined release option) produce the smallest and fastest binaries.
Deploy only the binary. The OpenAPI specification, templates, and plugins are all embedded by `aro build` — the binary alone is sufficient for all applications, including those that serve HTTP requests.
---
*Next: Chapter 28 — Code Signing*