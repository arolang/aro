// ============================================================
// CompilationStrategy.swift
// ARO CLI - Native binary compilation pipeline
// ============================================================
//
// Extracted from BuildCommand (#354): the native-compilation pipeline used to
// live inline in `BuildCommand.run()`. Pulling it into a dedicated strategy
// keeps the command a thin coordinator and isolates the LLVM/link/sign steps.
//
// Behaviour is intentionally identical to the previous inline version: every
// verbose string, log call, warning, and error/exit path is preserved verbatim.
//
// The whole file is `#if !os(Windows)` because it depends on `AROCompiler`
// (LLVM) types that are unavailable on Windows. On Windows, `BuildCommand`
// prints the "not yet supported" message and exits before reaching here.

#if !os(Windows)

import ArgumentParser
import Foundation
import AROParser
import ARORuntime
import AROToolchain
import AROCompiler

/// Owns the native binary pipeline for `aro build`: LLVM IR generation → write
/// IR → emit object file → find runtime lib → link → post-strip → bundle Swift
/// `.so` (Linux) → codesign (macOS) → cleanup intermediates.
struct CompilationStrategy: Sendable {

    /// Everything the native pipeline needs, gathered by `BuildCommand` before
    /// the strategy runs.
    struct Request {
        /// The merged, analyzed program to compile.
        var mergedProgram: AnalyzedProgram
        /// Final executable path.
        var binaryPath: URL
        /// Intermediate LLVM IR (.ll) path.
        var llPath: URL
        /// Intermediate object (.o) path.
        var objectPath: String
        /// Application `.build` directory (for intermediate-kept messaging).
        var buildDir: URL
        /// Serialized OpenAPI spec to embed, if present.
        var openAPISpecJSON: String?
        /// Serialized templates to embed, if present.
        var templatesJSON: String?
        /// Serialized .store seed files to embed, if present (ARO-0073 §6).
        var storesJSON: String?

        // Issue #231 — DWARF source-mapping provenance.
        /// Absolute app source directory, used as `DW_AT_comp_dir`.
        var sourceDirectory: String
        /// Feature-set name → origin `.aro` basename (for per-function DIFile).
        var sourceFileMap: [String: String]
        /// Basename of the file holding `Application-Start`; CU filename +
        /// fallback for feature sets missing from `sourceFileMap`.
        var entryFilename: String

        // Plugin pre-compilation results (from PluginCompiler).
        var embeddedPlugins: [(name: String, yaml: String, base64Library: String)]
        var staticPluginInfos: [StaticPluginInfo]
        var staticPluginIRInfos: [StaticPluginIRInfo]
        var pythonPluginIRInfos: [EmbeddedPythonPluginIRInfo]
        var pythonLinkerFlags: [String]
        /// System libraries a statically linked plugin's Swift package needs
        /// (e.g. `-lsqlite3`), discovered from its system-library targets.
        var pluginLinkerFlags: [String] = []

        // Resolved flags.
        var optimize: Bool
        var size: Bool
        var strip: Bool
        var release: Bool
        /// How the Swift runtime is bound to the binary. Resolved once by
        /// `BuildCommand` (GitLab #815) so the plugin pre-compile stage and
        /// this pipeline cannot disagree about which build they are in.
        var linkMode: CCompiler.LinkMode
        /// Link target (GitLab #454). `.linuxMusl` selects the Swift Static
        /// Linux SDK so the output has no dynamic dependencies at all — the
        /// one configuration where "static" means what the word says.
        var buildTarget: BuildTarget = .native
        var verbose: Bool
        var keepIntermediate: Bool
        var emitLLVM: Bool
        /// Build a test-harness binary rather than the application's
        /// (`aro build --tests`, GitLab #694): test feature sets are kept and
        /// `main` drives them instead of calling `Application-Start`.
        var testHarness: Bool = false

        #if os(macOS)
        var sign: String? = nil
        var hardenedRuntime: Bool = false
        /// `xcrun notarytool` keychain profile to submit the signed binary
        /// under (ARO-0093 §Distributing a macOS binary, GitLab #617).
        var notarizeProfile: String? = nil
        #endif
    }

    /// Result of running the pipeline.
    enum Outcome {
        /// A native binary was produced.
        case built
        /// `--emit-llvm` was requested; only the `.ll` text was written.
        case emittedLLVMOnly
    }

    /// Resolve `--static` / `--dynamic` into the single link mode the whole
    /// build runs under.
    ///
    /// It lives here, and is called once from `BuildCommand` before anything
    /// else happens, because the choice used to be read *inside* `execute()` —
    /// long after managed plugins had already been baked for a static link. A
    /// `--dynamic` build therefore reported a static-linking failure it could
    /// never have hit (GitLab #815). One read, one value, passed to everything
    /// that acts on it.
    ///
    /// `--dynamic` wins when both are given: it was asked for explicitly, while
    /// `--static` is also the default.
    static func resolveLinkMode(staticLink: Bool, dynamicLink: Bool,
                                target: BuildTarget = .native) throws -> CCompiler.LinkMode {
        // Resolved once, here, before plugins are compiled (GitLab #815), by
        // the decision table that can be tested without running a link
        // (GitLab #450) and that knows a musl target cannot be dynamic (#454).
        do {
            return try CCompiler.LinkMode.resolve(
                staticRequested: staticLink,
                dynamicRequested: dynamicLink,
                target: target)
        } catch let conflict as LinkModeConflict {
            print("Error: \(conflict.description)")
            throw ExitCode.failure
        }
    }

    /// Run the native compilation pipeline.
    ///
    /// - Throws: `ExitCode.failure` on any hard failure (code generation, IR
    ///   write, object emission, missing runtime, or linking) — matching the
    ///   previous inline behaviour.
    func execute(_ request: Request) throws -> Outcome {
        let llvmResult: LLVMCodeGenerationResult

        do {
            let codeGenerator = LLVMCodeGenerator()
            // A musl object carries the musl triple (GitLab #606).
            codeGenerator.targetTriple = request.buildTarget.llvmTriple
            llvmResult = try codeGenerator.generate(
                program: request.mergedProgram,
                openAPISpecJSON: request.openAPISpecJSON,
                templatesJSON: request.templatesJSON,
                storesJSON: request.storesJSON,
                embeddedPlugins: request.embeddedPlugins.isEmpty ? nil : request.embeddedPlugins,
                staticPlugins: request.staticPluginIRInfos.isEmpty ? nil : request.staticPluginIRInfos,
                pythonPlugins: request.pythonPluginIRInfos.isEmpty ? nil : request.pythonPluginIRInfos,
                linkMode: request.linkMode.recordedName,
                sourceFilename: request.entryFilename,
                sourceDirectory: request.sourceDirectory,
                sourceFileMap: request.sourceFileMap,
                testHarness: request.testHarness
            )
            AROLogger.debug("LLVM IR generated successfully", subsystem: "build")
        } catch {
            AROLogger.error("LLVM generation failed: \(error)", subsystem: "build")
            print("Code generation error: \(error)")
            throw ExitCode.failure
        }

        if request.verbose {
            print("  LLVM module generated")
        }

        // Write LLVM IR text if requested
        if request.emitLLVM {
            do {
                try llvmResult.irText.write(toFile: request.llPath.path, atomically: true, encoding: .utf8)
                print("LLVM IR written to: \(request.llPath.path)")
            } catch {
                print("Error writing LLVM IR: \(error)")
                throw ExitCode.failure
            }
            return .emittedLLVMOnly
        }

        // Write LLVM IR to file for llc
        do {
            try llvmResult.irText.write(toFile: request.llPath.path, atomically: true, encoding: .utf8)
            if request.verbose {
                print("  LLVM IR written: \(request.llPath.lastPathComponent)")
            }
        } catch {
            print("Error writing LLVM IR: \(error)")
            throw ExitCode.failure
        }

        // Compile LLVM IR to object file using llc
        if request.verbose {
            print("Emitting object file...")
        }

        // Release mode enables all optimizations
        let effectiveOptimize = request.optimize || request.release
        let effectiveSize = request.size || request.release
        let effectiveStrip = request.strip || request.release

        let emitter = LLVMEmitter()
        // llc only supports O0-O3, use O2 for both speed and size optimization
        // (size optimization is applied during linking stage with -Os)
        let optLevel: LLVMEmitter.OptimizationLevel = (effectiveOptimize || effectiveSize) ? .o2 : .none

        do {
            try emitter.emitObject(irPath: request.llPath.path, to: request.objectPath, optimize: optLevel,
                                   targetTriple: request.buildTarget.llvmTriple)
            if request.verbose {
                print("  Object file created")
            }
        } catch {
            print("LLVM emission error: \(error)")
            print("LLVM IR at: \(request.llPath.path) for debugging")
            throw ExitCode.failure
        }

        // Find the ARORuntime library (contains C-callable bridge via @_cdecl)
        //
        // `--target linux-musl` needs the runtime compiled for musl. The
        // glibc archive would link against the SDK's libc and fail on
        // glibc-only symbols — or link and misbehave — so it is never a
        // fallback here.
        let runtimeLibrary = request.buildTarget.isMusl
            ? Self.findMuslRuntimeLibrary(triple: request.buildTarget.triple ?? "")
            : Self.findARORuntimeLibrary()
        guard let runtimeLibPath = runtimeLibrary else {
            AROLogger.error("Runtime library not found", subsystem: "build")
            if request.buildTarget.isMusl {
                print("""
                    Error: no musl build of the ARO runtime was found.

                    --target linux-musl links libARORuntime.a compiled for musl. Build it with:
                      swift build -c release --swift-sdk \(request.buildTarget.triple ?? "<arch>-swift-linux-musl") --product ARORuntime

                    or point ARO_MUSL_LIB_PATH at one (an installed aro looks in lib/aro/\(request.buildTarget.triple ?? "<triple>")/).
                    """)
            } else {
                print("Error: ARORuntime library not found.")
            }
            throw ExitCode.failure
        }

        AROLogger.debug("Runtime library found: \(runtimeLibPath)", subsystem: "build")

        if request.verbose {
            print("Using runtime: \(runtimeLibPath)")
        }

        // Link to final executable
        if request.verbose {
            print("Linking executable...")
            // Show Swift library path for debugging
            let linkerTest = CCompiler(runtimeLibraryPath: runtimeLibPath, verbose: request.verbose)
            if let swiftPath = linkerTest.getSwiftLibPath() {
                print("  Swift libraries: \(swiftPath)")
            } else {
                print("  Warning: Swift library path not found")
            }
        }

        AROLogger.debug("Starting linker", subsystem: "build")
        AROLogger.debug("Object file: \(request.objectPath)", subsystem: "build")
        AROLogger.debug("Output path: \(request.binaryPath.path)", subsystem: "build")

        AROLogger.debug("Creating CCompiler with runtime: \(runtimeLibPath)", subsystem: "build")

        let linker = CCompiler(runtimeLibraryPath: runtimeLibPath, verbose: request.verbose)

        AROLogger.debug("CCompiler created", subsystem: "build")

        let effectiveLinkMode = request.linkMode

        if request.verbose {
            switch effectiveLinkMode {
            case .staticLink:
                print("  Link mode: static (one self-contained file)")
            case .dynamicLink:
                print("  Link mode: dynamic (resolves shared libraries from the host)")
            }
        }

        let linkOptions = CCompiler.LinkOptions(
            optimize: effectiveOptimize,
            optimizeForSize: effectiveSize,
            strip: effectiveStrip,
            // GitLab #616: always. Dead-stripping and folding remove code the
            // program cannot reach — they are not a size/speed trade the way
            // `-Os` is, and gating them behind `--strip`/`--size` meant the
            // default build carried 5 057 992 B of unreachable and duplicated
            // runtime for no one's benefit (39 184 088 -> 34 126 088 on
            // Examples/HelloWorld). It stays separate from `strip:`, which
            // deletes the symbol table and with it source-level debugging.
            deadStrip: true,
            linkMode: effectiveLinkMode,
            buildTarget: request.buildTarget
        )

        AROLogger.debug("LinkOptions created", subsystem: "build")
        AROLogger.debug("About to call linker.link() with objectFiles: [\(request.objectPath)], outputPath: \(request.binaryPath.path)", subsystem: "build")

        do {
            AROLogger.debug("Calling linker.link()...", subsystem: "build")

            // Collect all object files: main program + statically-linked plugins + Python lib
            var allObjectFiles = [request.objectPath]
            for pluginInfo in request.staticPluginInfos {
                allObjectFiles.append(contentsOf: pluginInfo.objectFiles)
            }
            // Add Python library if Python plugins are embedded
            allObjectFiles.append(contentsOf: request.pythonLinkerFlags)
            // …and the system libraries the static plugins' packages link
            // against. They go after every object file that references them,
            // which is what a `-l` on a GNU link line requires (GitLab #884).
            allObjectFiles.append(contentsOf: request.pluginLinkerFlags)

            try linker.link(
                objectFiles: allObjectFiles,
                outputPath: request.binaryPath.path,
                outputType: .executable,
                options: linkOptions
            )

            AROLogger.debug("Linking completed", subsystem: "build")

            if request.verbose {
                print("  Executable created")
            }
        } catch {
            AROLogger.error("Linking failed: \(error)", subsystem: "build")
            print("Linking error: \(error)")
            throw ExitCode.failure
        }

        // Post-build strip for maximum size reduction
        if effectiveStrip {
            if request.verbose {
                print("Stripping symbols...")
            }
            try? runStripCommand(on: request.binaryPath.path)
        }

        // Bundle Swift runtime .so files next to the binary when --dynamic
        // (Linux only). The binary already has rpath=$ORIGIN, so the loader
        // picks them up at runtime — no system Swift install needed.
        #if os(Linux)
        if effectiveLinkMode == .dynamicLink {
            let bundleDir = request.binaryPath.deletingLastPathComponent()
            if request.verbose {
                print("Bundling Swift runtime libraries into \(bundleDir.path)...")
            }
            let copied = bundleSwiftRuntimeSOs(
                for: request.binaryPath, into: bundleDir, verbose: request.verbose)
            if request.verbose {
                print("  \(copied) Swift/Foundation .so files copied")
            }
        }
        #endif

        // macOS `--dynamic`: the same deployment unit as Linux's — the binary
        // plus its non-system dylibs beside it, referenced through
        // `@executable_path` (GitLab #603). Before signing, which must stay
        // last.
        #if os(macOS)
        if effectiveLinkMode == .dynamicLink && !request.buildTarget.isMusl {
            do {
                let bundled = try MacOSDylibBundler.bundle(
                    binary: request.binaryPath.path,
                    into: request.binaryPath.deletingLastPathComponent().path,
                    verbose: request.verbose)
                if request.verbose {
                    print("  \(bundled.count) dylib(s) bundled beside the binary: \(bundled.joined(separator: ", "))")
                }
            } catch {
                print("Error: \(error)")
                throw ExitCode.failure
            }
        }
        #endif

        // Code signing (macOS only).
        //
        // This is the LAST step that touches the binary, and has to stay that
        // way: a signature covers the bytes as they were when it was made, so
        // anything that rewrites them afterwards — `install_name_tool`, `strip`,
        // the `--dynamic` bundling pass — invalidates it, and Gatekeeper
        // reports the result as damaged rather than unsigned (GitLab #617).
        #if os(macOS)
        if let signIdentity = request.sign, !request.buildTarget.isMusl {
            if request.verbose {
                print("Signing binary with identity: \(signIdentity)...")
            }
            do {
                try runCodesignCommand(on: request.binaryPath.path, identity: signIdentity, hardened: request.hardenedRuntime)
                if request.verbose {
                    print("  Binary signed successfully")
                }
                if let profile = request.notarizeProfile {
                    try notarize(binary: request.binaryPath, profile: profile, verbose: request.verbose)
                }
            } catch {
                print("Warning: Code signing failed: \(error)")
            }
        } else if request.notarizeProfile != nil {
            print("Warning: --notarize needs --sign; an unsigned binary cannot be notarised.")
        }
        #endif

        // Cleanup intermediate files
        if !request.keepIntermediate {
            try? FileManager.default.removeItem(at: request.llPath)
            try? FileManager.default.removeItem(atPath: request.objectPath)
        } else if request.verbose {
            print("  Intermediate files kept at: \(request.buildDir.path)")
        }

        return .built
    }

    // MARK: - Runtime library lookup

    /// Locate `libARORuntime.a`.
    ///
    /// This is a *file* search rather than a tool search, so it keeps its own
    /// candidate list — the locations are derived from where `aro` itself is
    /// running, which no shared table can express. What it borrows from
    /// `ToolResolver` is the probe at the end (GitLab #733): the hand-rolled
    /// loop that followed used to classify each candidate as absolute or
    /// relative with a three-branch `if` whose last two branches were identical.
    static func findARORuntimeLibrary() -> String? {
        let fm = FileManager.default

        // Environment variable override: ARO_LIB_PATH points directly to the library file
        if let envPath = ProcessInfo.processInfo.environment["ARO_LIB_PATH"],
           !envPath.isEmpty,
           fm.fileExists(atPath: envPath) {
            return envPath
        }

        // Get the path to the aro executable itself
        let executablePath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let executableDir = executablePath.deletingLastPathComponent()

        // Build search paths array programmatically
        var searchPaths: [String] = []

        // Platform-specific library names to search for
        // Swift uses .a for static libs on all platforms, but we also check .lib for Windows
        let runtimeLibNames = ["libARORuntime.a"]

        // 0. Check ARO_BIN environment variable directory (used in CI)
        if let aroBinPath = ProcessInfo.processInfo.environment["ARO_BIN"] {
            let aroBinDir = URL(fileURLWithPath: aroBinPath).deletingLastPathComponent()
            for libName in runtimeLibNames {
                searchPaths.append(aroBinDir.appendingPathComponent(libName).path)
            }
        }

        // 1. Same directory as executable (for distributed binaries/artifacts)
        // This is the primary location for CI/CD artifacts
        for libName in runtimeLibNames {
            searchPaths.append(executableDir.appendingPathComponent(libName).path)
        }

        // 2. Sibling lib/ directory relative to executable (standard Unix layout)
        // e.g., /usr/local/bin/aro → /usr/local/lib/libARORuntime.a
        let siblingLibDir = executableDir.deletingLastPathComponent().appendingPathComponent("lib")
        for libName in runtimeLibNames {
            searchPaths.append(siblingLibDir.appendingPathComponent(libName).path)
        }

        // 3. Homebrew/system install locations (Unix only)
        #if os(macOS)
        searchPaths.append("/opt/homebrew/lib/libARORuntime.a")  // Apple Silicon
        searchPaths.append("/usr/local/lib/libARORuntime.a")     // Intel Mac
        #elseif os(Linux)
        searchPaths.append("/usr/local/lib/libARORuntime.a")
        searchPaths.append("/usr/lib/libARORuntime.a")
        #endif

        // 4. Development build locations (platform-specific)
        #if os(macOS)
        searchPaths.append(".build/arm64-apple-macosx/release/libARORuntime.a")
        searchPaths.append(".build/arm64-apple-macosx/debug/libARORuntime.a")
        searchPaths.append(".build/x86_64-apple-macosx/release/libARORuntime.a")
        searchPaths.append(".build/x86_64-apple-macosx/debug/libARORuntime.a")
        searchPaths.append(".build/release/libARORuntime.a")
        searchPaths.append(".build/debug/libARORuntime.a")
        #elseif os(Linux)
        searchPaths.append(".build/x86_64-unknown-linux-gnu/release/libARORuntime.a")
        searchPaths.append(".build/x86_64-unknown-linux-gnu/debug/libARORuntime.a")
        searchPaths.append(".build/aarch64-unknown-linux-gnu/release/libARORuntime.a")
        searchPaths.append(".build/aarch64-unknown-linux-gnu/debug/libARORuntime.a")
        searchPaths.append(".build/release/libARORuntime.a")
        searchPaths.append(".build/debug/libARORuntime.a")
        #endif


        // Relative candidates (the `.build/…` development locations) resolve
        // against the working directory; absolute ones are taken as given.
        return ToolResolver.firstExistingPath(searchPaths)
    }

    /// Locate `libARORuntime.a` compiled for musl (`--target linux-musl`).
    ///
    /// A separate search from `findARORuntimeLibrary`, never a fallback to
    /// it: the two archives are for different C libraries, and handing the
    /// glibc one to a musl link is the mistake this exists to prevent.
    static func findMuslRuntimeLibrary(triple: String) -> String? {
        let fm = FileManager.default
        if let envPath = ProcessInfo.processInfo.environment["ARO_MUSL_LIB_PATH"],
           !envPath.isEmpty, fm.fileExists(atPath: envPath) {
            return envPath
        }
        let executableDir = URL(fileURLWithPath: CommandLine.arguments[0])
            .resolvingSymlinksInPath().deletingLastPathComponent()
        let prefix = executableDir.deletingLastPathComponent()
        var searchPaths: [String] = [
            // A release lays it out per triple, beside the libgit2 archive.
            prefix.appendingPathComponent("lib/aro/\(triple)/libARORuntime.a").path,
            executableDir.appendingPathComponent("lib/aro/\(triple)/libARORuntime.a").path,
            executableDir.appendingPathComponent("\(triple)/libARORuntime.a").path,
        ]
        // A development tree: `swift build --swift-sdk <triple>`.
        for config in ["release", "debug"] {
            searchPaths.append(".build/\(triple)/\(config)/libARORuntime.a")
            searchPaths.append(executableDir.appendingPathComponent("../../\(triple)/\(config)/libARORuntime.a").standardized.path)
        }
        return ToolResolver.firstExistingPath(searchPaths)
    }

    // MARK: - Post-link tooling

    #if os(macOS)
    private func runCodesignCommand(on binaryPath: String, identity: String, hardened: Bool) throws {
        guard let codesignPath = Toolchain.find("codesign") else {
            throw CodesignError.failed(status: -1)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: codesignPath)
        var args = ["--sign", identity, "--force"]
        if hardened {
            args += ["--options", "runtime"]
        }
        args.append(binaryPath)
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw CodesignError.failed(status: process.terminationStatus)
        }
    }

    /// Submit a signed binary to Apple's notary service and wait for the
    /// verdict (ARO-0093 §Distributing a macOS binary, GitLab #617).
    ///
    /// The submission is a zip, because `notarytool` takes an archive and
    /// because **a bare executable cannot be stapled**: the ticket has nowhere
    /// to live in a Mach-O. So the zip this writes is the artefact to
    /// distribute — Gatekeeper on the download side fetches the ticket from
    /// Apple, which is what makes it run without a quarantine prompt.
    ///
    /// Credentials come from a keychain profile the user created once with
    /// `xcrun notarytool store-credentials`; ARO never sees an Apple ID or an
    /// app-specific password.
    private func notarize(binary: URL, profile: String, verbose: Bool) throws {
        let archive = binary.appendingPathExtension("zip")
        try? FileManager.default.removeItem(at: archive)

        guard let ditto = ToolResolver.findTool("ditto", fallbackPaths: ["/usr/bin/ditto"]) else {
            print("Warning: ditto not found; cannot build the notarisation archive.")
            return
        }
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: ditto)
        zip.arguments = ["-c", "-k", "--keepParent", binary.path, archive.path]
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else {
            print("Warning: could not archive \(binary.lastPathComponent) for notarisation.")
            return
        }

        guard let xcrun = ToolResolver.findTool("xcrun", fallbackPaths: ["/usr/bin/xcrun"]) else {
            print("Warning: xcrun not found; skipping notarisation.")
            return
        }
        if verbose {
            print("Submitting \(archive.lastPathComponent) to the notary service...")
        }
        let submit = Process()
        submit.executableURL = URL(fileURLWithPath: xcrun)
        submit.arguments = [
            "notarytool", "submit", archive.path,
            "--keychain-profile", profile,
            "--wait"
        ]
        try submit.run()
        submit.waitUntilExit()
        if submit.terminationStatus == 0 {
            print("Notarised. Distribute \(archive.lastPathComponent) — a bare")
            print("executable cannot be stapled, so the archive is the artefact")
            print("whose ticket Gatekeeper can find.")
        } else {
            print("Warning: notarisation failed (notarytool exited \(submit.terminationStatus)).")
            print("  `xcrun notarytool log <submission-id> --keychain-profile \(profile)` has the reason.")
        }
    }

    private enum CodesignError: Error, CustomStringConvertible {
        case failed(status: Int32)
        var description: String { "codesign exited with status \(status)" }
        var status: Int32 {
            switch self { case .failed(let s): return s }
        }
    }
    #endif

    #if os(Linux)
    /// Copy the Swift / Foundation `.so` files required by the linked binary
    /// into `destination`. Returns the number of files actually copied.
    ///
    /// Used by `--dynamic` mode so the produced binary plus the `.so`s next to
    /// it form a self-contained deployment unit — no system Swift install
    /// needed on the target.
    private func bundleSwiftRuntimeSOs(
        for binary: URL, into destination: URL, verbose: Bool
    ) -> Int {
        // Derived from the binary, not from a list (GitLab #604).
        //
        // This used to copy 15 hard-coded names. Three of them
        // (`libicudataswift`, `libicui18nswift`, `libicuucswift`) do not
        // exist in `swift:6.3-jammy` at all — they are Swift 5 spellings — and
        // the list missed `lib_FoundationICU.so`,
        // `libFoundationInternationalization.so`, `libFoundationXML.so`,
        // `libswiftSynchronization.so`, `libswiftObservation.so` and
        // `libswiftRegexBuilder.so`. `libgit2.so` was never copied either,
        // while `--dynamic` *prefers* the host's.
        //
        // So the bundle did not run on a host without Swift, which is the one
        // thing `--dynamic` is sold for. A list maintained by hand against a
        // toolchain that keeps changing is the wrong shape: ask the binary
        // what it actually needs.
        //
        // Everything `ldd` resolves is considered, and anything resolving
        // inside the Swift lib directory is copied, plus libgit2 wherever it
        // lives. The C library and its friends are deliberately left behind:
        // they are the host contract `--dynamic` keeps, and copying a libc
        // next to a binary is how you get two of them.
        guard let needed = resolvedSharedLibraries(of: binary, verbose: verbose) else {
            FileHandle.standardError.write(Data(
                "[bundle] could not read \(binary.lastPathComponent)'s dynamic dependencies; nothing bundled\n".utf8))
            return 0
        }
        guard let swiftLibPath = findSwiftLibPath() else {
            FileHandle.standardError.write(Data("[bundle] swift lib path not found; skipping\n".utf8))
            return 0
        }

        let swiftRoot = URL(fileURLWithPath: swiftLibPath).resolvingSymlinksInPath().path
        let fm = FileManager.default
        var copied = 0

        for path in needed {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let name = URL(fileURLWithPath: path).lastPathComponent
            let isSwift = resolved.path.hasPrefix(swiftRoot)
            let isGit2 = name.hasPrefix("libgit2.so")
            guard isSwift || isGit2 else { continue }

            // Copy under the SONAME the loader will ask for, with the real
            // file behind it — a symlink into /usr/share/swift is exactly
            // the dependency this bundle exists to remove.
            let dst = destination.appendingPathComponent(name)
            try? fm.removeItem(at: dst)
            do {
                try fm.copyItem(at: resolved, to: dst)
                copied += 1
                if verbose { print("    \(name)") }
            } catch {
                if verbose {
                    print("    (skip) \(name): \(error.localizedDescription)")
                }
            }
        }
        return copied
    }

    /// Every shared library `binary` resolves to, via `ldd`.
    ///
    /// Returns nil when `ldd` cannot be run or says nothing useful, so the
    /// caller can report that rather than silently bundling an empty set —
    /// the failure this replaces was precisely a bundle that looked like it
    /// had worked.
    private func resolvedSharedLibraries(of binary: URL, verbose: Bool) -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ldd", binary.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            if verbose { print("    (ldd unavailable: \(error.localizedDescription))") }
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else { return nil }

        // `        libswiftCore.so => /usr/lib/swift/linux/libswiftCore.so (0x…)`
        var paths: [String] = []
        for line in text.split(separator: "\n") {
            guard let arrow = line.range(of: "=> ") else { continue }
            let after = line[arrow.upperBound...]
            guard let open = after.firstIndex(of: "(") else { continue }
            let path = after[..<open].trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty, path != "not found" else { continue }
            paths.append(path)
        }
        return paths.isEmpty ? nil : paths
    }

    /// Locate the Swift dynamic library directory the same way the linker does.
    private func findSwiftLibPath() -> String? {
        if let envPath = ProcessInfo.processInfo.environment["SWIFT_LIB_PATH"],
           FileManager.default.fileExists(atPath: envPath) {
            return envPath
        }
        return ToolResolver.firstExistingPath([
            "/usr/share/swift/usr/lib/swift/linux",
            "/usr/lib/swift/linux",
            "/usr/local/lib/swift/linux",
        ])
    }
    #endif

    private func runStripCommand(on binaryPath: String) throws {
        guard let stripPath = Toolchain.find("strip") else {
            return  // strip is optional — skip silently if not found
        }
        #if os(macOS)
        // `-S -x` kept every global symbol, and a Swift runtime has ~30 000
        // of them: 12.7 MB of the 25.9 MB Examples/CSVProcessor binary was
        // symbol table after it ran. A full strip is 14.6 MB but also makes
        // `dlsym(RTLD_DEFAULT, …)` miss every symbol of the executable
        // (measured; `strip -x` does not), and two lookups depend on it: the
        // embedded Python host resolves `Py_*` from its own image, and a
        // plugin built `-undefined dynamic_lookup` binds `aro_*` from the
        // host. So strip everything except those two families: 14.63 MB,
        // `dlsym` intact.
        if let keepList = Self.writeStripKeepList(for: binaryPath) {
            defer { try? FileManager.default.removeItem(atPath: keepList) }  // temp file; leaking it is harmless
            if Self.run(stripPath, ["-s", keepList, binaryPath]) { return }
            FileHandle.standardError.write(Data(
                "[build] Warning: keep-list strip failed; keeping global symbols (larger binary)\n".utf8))
        }
        // No `nm`, or the keep-list strip failed: the conservative strip.
        _ = Self.run(stripPath, ["-S", "-x", binaryPath])
        #else
        // Linux: strip all symbols. `.dynsym`, which `dlsym` reads, survives.
        _ = Self.run(stripPath, ["-s", binaryPath])
        #endif
    }

    #if os(macOS)
    /// Global symbols a stripped binary must keep so `dlsym` still finds them:
    /// the `aro_*` C ABI and, when CPython is embedded, the `Py*` API. Written
    /// one per line for `strip -s`. `nil` when `nm` is unavailable.
    private static func writeStripKeepList(for binaryPath: String) -> String? {
        guard let nmPath = Toolchain.find("nm") else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: nmPath)
        process.arguments = ["-gUj", binaryPath]  // defined globals, names only
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }

        let keep = String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .filter { $0.hasPrefix("_aro_") || $0.hasPrefix("_Py") || $0.hasPrefix("__Py") }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("aro-strip-keep-\(ProcessInfo.processInfo.processIdentifier).txt").path
        // An empty list is valid: `strip -s` then removes every global.
        let contents = keep.joined(separator: "\n") + "\n"
        guard FileManager.default.createFile(atPath: path, contents: Data(contents.utf8)) else { return nil }
        return path
    }
    #endif

    /// Run a tool to completion; `true` when it exited 0.
    private static func run(_ executable: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

#endif  // !os(Windows)
