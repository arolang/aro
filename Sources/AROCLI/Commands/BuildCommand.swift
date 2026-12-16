// ============================================================
// BuildCommand.swift
// ARO CLI - Build Command (Native Compilation)
// ============================================================

import ArgumentParser
import Foundation
import AROParser
import ARORuntime
#if !os(Windows)
import AROCompiler
#endif
import AROVersion

struct BuildCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "build",
        abstract: "Compile an ARO application to a native binary",
        discussion: """
            The default (--static) is one self-contained file. On macOS it \
            depends on system libraries only (/usr/lib, /System -- the Swift \
            runtime is part of the OS) and is stamped with a minimum macOS \
            version. On Linux (glibc) Swift, Foundation and libgit2 are linked \
            in; libc, libm, libpthread, libdl and libcurl stay dynamic.

            --target linux-musl produces a fully static Linux binary with no \
            dynamic dependencies at all; it runs on a `FROM scratch` image. It \
            builds from macOS or from the other CPU. Run --check-toolchain \
            first: it lists what the target needs and how to get it. The \
            release asset aro-musl-sdk-linux.tar.gz, unpacked over the aro \
            install prefix, provides the musl archives and a link-only SDK.

            Native plugins present at build time are baked into the binary; \
            plugins installed later need --dynamic. Python plugins are refused \
            under --target linux-musl. Windows: `aro build` is not available yet.

            Examples:
              aro build ./MyApp
              aro build ./MyApp --release
              aro build ./MyApp --target aarch64-linux-musl
              aro build --check-toolchain --target linux-musl ./MyApp

            Details: Proposals/ARO-0093-standalone-binaries.md
            """
    )

    @Argument(help: "Path to the application directory or .aro file")
    var path: String

    @Option(name: .shortAndLong, help: "Output binary name")
    var output: String?

    @Flag(name: .customLong("optimize"), help: "Optimize the generated code (LLVM -O2, thin LTO)")
    var optimize: Bool = false

    @Flag(name: .long, help: "Optimize for size instead of speed (-Os)")
    var size: Bool = false

    @Flag(name: .long, help: "Strip the symbol table (smaller binary, no source-level debugging). Unreachable code is dead-stripped in every build.")
    var strip: Bool = false

    @Flag(name: .long, help: "Release build (optimize + size + strip)")
    var release: Bool = false

    @Flag(name: .customLong("static"), help: "One self-contained file (default). Linux: Swift, Foundation and libgit2 linked in; libc and libcurl stay dynamic. macOS: system libraries only -- the Swift runtime in /usr/lib/swift is part of the OS, and Apple ships no static one.")
    var staticLink: Bool = false

    @Flag(name: .customLong("dynamic"), help: "Smaller output that loads shared libraries at run time; the output is a directory. Linux: the Swift runtime, Foundation and libgit2 .so files are copied next to the binary (rpath=$ORIGIN). macOS: libgit2 and its non-system dylibs are copied beside it (@executable_path) and the binary is re-signed ad hoc. Required for plugins installed after the build. Not combinable with --static or a musl --target.")
    var dynamicLink: Bool = false

    @Option(
        name: .long,
        help: """
            Link target: 'native' (default), or a fully static Linux binary via \
            the Swift Static Linux SDK: 'linux-musl' (this CPU), \
            'x86_64-linux-musl' (alias 'amd64-linux-musl') or \
            'aarch64-linux-musl' (alias 'arm64-linux-musl'). Cross-builds from \
            macOS and from the other CPU. Needs the SDK, a musl libARORuntime.a \
            and libgit2.a, llc, clang and ld.lld (macOS: brew install lld); \
            --check-toolchain lists what is missing.
            """
    )
    // Spelled as a literal, not `BuildTarget.native.rawValue`: AROCompiler
    // is not imported on Windows, and an argument declaration cannot be
    // conditionally compiled without also splitting the command.
    var target: String = "native"

    @Flag(name: .shortAndLong, help: "Enable verbose logging")
    var verbose: Bool = false

    @Flag(name: .customLong("check-toolchain"), help: "List the tools and archives a build for --target (native if omitted) needs, where each was found, and how to get the missing ones; then exit without building (exit 1 if a required piece is missing).")
    var checkToolchain: Bool = false

    @Flag(name: .long, help: "Keep intermediate files (.ll, .o)")
    var keepIntermediate: Bool = false

    @Flag(name: .long, help: "Emit LLVM IR text instead of binary")
    var emitLLVM: Bool = false

    @Flag(name: .long, help: "Build a test-harness binary: keep the application's test feature sets and run them instead of Application-Start. This is what `aro test --compiled` builds.")
    var tests: Bool = false

    #if os(macOS)
    @Option(name: .long, help: "Code signing identity (e.g. 'Apple Development: Name (TEAMID)' or '-' for ad-hoc)")
    var sign: String?

    @Flag(name: .long, help: "Enable hardened runtime (implied by --sign; required for notarization)")
    var hardenedRuntime: Bool = false

    @Option(name: .long, help: "Notarize the signed binary with this `xcrun notarytool` keychain profile. Requires --sign.")
    var notarize: String?
    #endif


    #if !os(Windows)
    /// `--target` parsed, with a typo reported rather than silently
    /// treated as native — `--target linux_musl` producing a glibc
    /// binary is the failure mode #454 exists to close.
    private func resolveTarget() throws -> BuildTarget {
        guard let resolved = BuildTarget(rawValue: target) else {
            let known = BuildTarget.allCases.map(\.rawValue).joined(separator: ", ")
            throw ValidationError("Unknown --target '\(target)'. Known targets: \(known)")
        }
        return resolved
    }
    #endif

    func run() async throws {
        let resolvedPath = URL(fileURLWithPath: path)
        let startTime = Date()

        #if !os(Windows)
        if checkToolchain {
            guard ToolchainCheck.run(target: try resolveTarget()) else { throw ExitCode.failure }
            return
        }
        #endif

        // `--target *-linux-musl` cross-builds from any host (GitLab #615):
        // the object is emitted for the target triple and linked with lld
        // against the Static Linux SDK, so nothing here depends on the host's
        // object format.

        if verbose {
            AROLogger.setLevel(.debug)
        }

        AROLogger.debug("Starting aro build for \(resolvedPath.path)", subsystem: "build")

        if verbose {
            print("ARO Compiler v\(AROVersion.shortVersion)")
            print("Build: \(AROVersion.buildDate)")
            print("========================")
            print("Source: \(resolvedPath.path)")
            print()
        }

        // Discover application with import resolution (#361 — shared helper)
        let appConfig: DiscoveredApplication
        do {
            appConfig = try await ApplicationResolver.resolve(
                at: resolvedPath,
                includePlugins: true
            )
            AROLogger.debug("Discovery completed, found \(appConfig.sourceFiles.count) files", subsystem: "build")
        } catch {
            AROLogger.error("Discovery failed: \(error)", subsystem: "build")
            throw error
        }

        if verbose {
            print("Discovered application:")
            print("  Root: \(appConfig.rootPath.path)")
            print("  Source files: \(appConfig.sourceFiles.count)")
            for file in appConfig.sourceFiles {
                print("    - \(file.lastPathComponent)")
            }
            if !appConfig.storeFiles.isEmpty {
                print("  Store files: \(appConfig.storeFiles.count)")
                for store in appConfig.storeFiles {
                    let mode = store.isWritable ? "writable" : "read-only"
                    print("    - \(store.filePath.lastPathComponent) -> \(store.repositoryName) (\(mode))")
                }
            }
            print()
        }

        // Inform about writable .store files — compiled binaries persist changes
        // back to the .store file placed next to the executable (issue #442),
        // matching `aro run`. The o+w bit is preserved into the bundle.
        let writableStores = appConfig.storeFiles.filter { $0.isWritable }
        if !writableStores.isEmpty {
            print("Note: Writable store files persist changes to the .store file next to the binary.")
            for store in writableStores {
                print("  - \(store.filePath.lastPathComponent) -> \(store.repositoryName) (writable, persisted next to the binary)")
            }
            print("Hint: the .store file next to the binary must be writable by the running user; chmod o-w <file>.store for a read-only (seed-only) store.")
        }

        // Compile all source files to AST
        let compiler = Compiler()
        var allDiagnostics: [Diagnostic] = []
        var compiledPrograms: [AnalyzedProgram] = []

        // Issue #231 — DWARF source-mapping provenance. The AST does not
        // track which file a feature set came from, so we record it here
        // while we still know the origin file: map each feature-set name
        // to its `.aro` basename, and remember the file that holds
        // `Application-Start` (the entry / fallback file).
        var sourceFileMap: [String: String] = [:]
        var entryFilename: String?

        AROLogger.debug("Starting compilation of \(appConfig.sourceFiles.count) files", subsystem: "build")

        // Application-wide user-defined actions, collected before the per-file
        // compile loop so a cross-file `Application.<Name>` call compiles here
        // exactly as it runs under `aro run` (#587).
        let declaredActions = UserActionRegistry.declared(inFiles: appConfig.sourceFiles)

        for sourceFile in appConfig.sourceFiles {
            if verbose {
                print("Parsing: \(sourceFile.lastPathComponent)")
            }

            let source: String
            do {
                source = try String(contentsOf: sourceFile, encoding: .utf8)
            } catch {
                print("Error reading \(sourceFile.lastPathComponent): \(error)")
                throw ExitCode.failure
            }

            let result = compiler.compile(source, declaredUserActions: declaredActions)
            allDiagnostics.append(contentsOf: result.diagnostics)

            if result.isSuccess {
                compiledPrograms.append(result.analyzedProgram)
                let basename = sourceFile.lastPathComponent
                for afs in result.analyzedProgram.featureSets {
                    let name = afs.featureSet.name
                    sourceFileMap[name] = basename
                    if name == "Application-Start" {
                        entryFilename = basename
                    }
                }
            }
        }

        // Absolute app source directory becomes DW_AT_comp_dir; a real
        // (non-empty) comp_dir is what makes macOS `ld64` emit an N_OSO
        // stab for our object so `dsymutil` relocates our DWARF (#231).
        let sourceDirectory = appConfig.rootPath.standardizedFileURL.path
        let resolvedEntryFilename = entryFilename
            ?? appConfig.sourceFiles.first?.lastPathComponent
            ?? "aro_program.aro"

        AROLogger.debug("Compilation completed, \(compiledPrograms.count) programs", subsystem: "build")

        // Report compilation errors
        let errors = allDiagnostics.filter { $0.severity == .error }
        let warnings = allDiagnostics.filter { $0.severity == .warning }

        if !warnings.isEmpty && verbose {
            print("\nWarnings:")
            for warning in warnings {
                print("  \(warning)")
            }
        }

        if !errors.isEmpty {
            AROLogger.error("Compilation errors found: \(errors.count)", subsystem: "build")
            print("\nCompilation errors:")
            for error in errors {
                print("  \(error)")
            }
            throw ExitCode.failure
        }

        // Transitions the contract does not declare (GitLab #507).
        //
        // `Accept the <transition: draft_to_shiped> on <order: status>.`
        // compiles — the runtime only ever checked the from-state, so a
        // misspelled or simply illegal destination became a new state at
        // run time. The contract knows better: the entity's states are the
        // string enum on its state property. Both halves must be declared,
        // and this is the last moment to say so before the binary exists.
        //
        // No `openapi.yaml` (or no enum on that property) means no
        // enforcement — contract-first is opt-in, and a contract-less
        // project must keep building exactly as it did.
        let transitionErrors = TransitionContractValidator.validate(
            compiledPrograms.flatMap { $0.featureSets.map(\.featureSet) },
            inDirectory: appConfig.rootPath
        )
        if !transitionErrors.isEmpty {
            AROLogger.error("Undeclared state transitions: \(transitionErrors.count)", subsystem: "build")
            print("\nUndeclared state transitions:")
            for error in transitionErrors {
                let location = error.location.map { "\($0.line):\($0.column): " } ?? ""
                print("  \(location)error: \(error.message)")
                for hint in error.hints {
                    print("    hint: \(hint)")
                }
            }
            throw ExitCode.failure
        }

        // Merge programs
        guard let mergedProgram = mergePrograms(compiledPrograms) else {
            AROLogger.error("No programs to merge", subsystem: "build")
            print("Error: No programs to compile")
            throw ExitCode.failure
        }

        AROLogger.debug("Merged \(mergedProgram.featureSets.count) feature sets", subsystem: "build")


        if verbose {
            print("\nParsing successful!")
            print("Feature sets found:")
            for fs in mergedProgram.featureSets {
                print("  - \(fs.featureSet.name): \(fs.featureSet.businessActivity)")
            }
            print()
        }

        // Determine output paths. Binary layout + platform-flag concerns (the
        // Windows .exe suffix, .build intermediates, managed-plugin dirs) live in
        // BuildLayout (#354) so the command stays a thin coordinator.
        let layout = BuildLayout(rootPath: appConfig.rootPath, output: output)
        let binaryPath = layout.binaryPath
        let buildDir = layout.buildDir
        let llPath = layout.llPath
        let objectPath = layout.objectPath
        let sourceManagedPluginsDirEarly = layout.sourceManagedPluginsDir
        let outputManagedPluginsDirEarly = layout.outputManagedPluginsDir

        AROLogger.debug("Binary path: \(binaryPath.path)", subsystem: "build")

        // Create build directory and binary parent dir (needed when --output points outside rootPath)
        await FileOps.createDirectoryIfNeeded(at: buildDir)
        await FileOps.createDirectoryIfNeeded(at: binaryPath.deletingLastPathComponent())

        // Resolve --static / --dynamic once, here, before anything acts on it.
        // Plugin pre-compilation is the first thing that needs to know (a
        // `--dynamic` build must not bake plugins as static archives), and it
        // runs before CompilationStrategy — which is where the flags used to be
        // read, hence the static-link error a `--dynamic` build could report
        // (GitLab #815).
        // The target is resolved first: on a musl target "static" is the only
        // thing the word can mean, so it takes part in the decision (#454).
        let buildTarget = try resolveTarget()
        let effectiveLinkMode = try CompilationStrategy.resolveLinkMode(
            staticLink: staticLink, dynamicLink: dynamicLink, target: buildTarget
        )

        // Pre-compile managed plugins for inclusion in the binary.
        // Native plugins (C/Rust/Swift) are statically linked via symbol renaming.
        // Python plugins fall back to base64 embedding (they run via subprocess).
        // The full pipeline lives in PluginCompiler (#366) so it stays reusable.
        let pluginCompiler = PluginCompiler(
            sourcePluginsDir: sourceManagedPluginsDirEarly,
            outputPluginsDir: outputManagedPluginsDirEarly,
            staticBuildDir: layout.staticPluginsDir,
            linkMode: effectiveLinkMode,
            buildTarget: buildTarget,
            verbose: verbose
        )
        let compiledPlugins = try await pluginCompiler.compile(buildDir: buildDir)
        let embeddedPlugins = compiledPlugins.embeddedPlugins
        let staticPluginInfos = compiledPlugins.staticPluginInfos
        let staticPluginIRInfos = compiledPlugins.staticPluginIRInfos
        let pythonPluginIRInfos = compiledPlugins.pythonPluginIRInfos
        let pythonLinkerFlags = compiledPlugins.pythonLinkerFlags
        let pluginLinkerFlags = compiledPlugins.pluginLinkerFlags

        // Generate LLVM IR
        if verbose {
            print("Generating LLVM IR...")
        }

        AROLogger.debug("Starting LLVM IR generation", subsystem: "build")

        // Gather assets embedded into the binary (OpenAPI contract + templates +
        // .store seed files). The serialization / directory-walking lives in
        // BuildAssetCollector (#354); both return nil to fall back to file-based
        // loading at runtime.
        let openAPISpecJSON = BuildAssetCollector.openAPISpecJSON(from: appConfig.openAPISpec, verbose: verbose)
        let templatesJSON = BuildAssetCollector.templatesJSON(rootPath: appConfig.rootPath, verbose: verbose)
        let storesJSON = BuildAssetCollector.storesJSON(rootPath: appConfig.rootPath, verbose: verbose)

        #if os(Windows)
        // `aro build` does not exist on Windows (GitLab #613).
        //
        // `CompilationStrategy` is wrapped in `#if !os(Windows)` because it
        // depends on `AROCompiler`, which needs LLVM. So the Windows link
        // path in `Linker.swift` and all of `WindowsCRT.swift` are
        // unreachable, and `--static` / `--dynamic` / `--target` are parsed
        // and discarded here rather than meaning anything.
        //
        // Said plainly, because the flags being accepted is what makes this
        // confusing: a Windows user can write `aro build --static` and get
        // an error that talks about LLVM, with no hint that the flag would
        // have been ignored even if the command had run.
        FileHandle.standardError.write(Data("""
            Error: `aro build` is not available on Windows.

            Native compilation needs LLVM, which this build does not link on \
            Windows, so no binary can be produced — and --static, --dynamic \
            and --target have no effect here.

            Use `aro run` to execute the application in the interpreter, \
            which is fully supported on Windows.

            Tracked as GitLab #613; ARO-0093 §Windows records what the
            target needs.

            """.utf8))
        throw ExitCode.failure
        #else
        // Hand the native-compilation pipeline to CompilationStrategy (#354):
        // LLVM IR generation → object emission → link → strip → .so bundling
        // (Linux) → codesign (macOS) → intermediate cleanup. BuildCommand stays
        // a thin coordinator around discovery, merging, and plugin pre-compile.
        let strategy = CompilationStrategy()
        var request = CompilationStrategy.Request(
            mergedProgram: mergedProgram,
            binaryPath: binaryPath,
            llPath: llPath,
            objectPath: objectPath,
            buildDir: buildDir,
            openAPISpecJSON: openAPISpecJSON,
            templatesJSON: templatesJSON,
            storesJSON: storesJSON,
            sourceDirectory: sourceDirectory,
            sourceFileMap: sourceFileMap,
            entryFilename: resolvedEntryFilename,
            embeddedPlugins: embeddedPlugins,
            staticPluginInfos: staticPluginInfos,
            staticPluginIRInfos: staticPluginIRInfos,
            pythonPluginIRInfos: pythonPluginIRInfos,
            pythonLinkerFlags: pythonLinkerFlags,
            pluginLinkerFlags: pluginLinkerFlags,
            optimize: optimize,
            size: size,
            strip: strip,
            release: release,
            linkMode: effectiveLinkMode,
            buildTarget: buildTarget,
            verbose: verbose,
            keepIntermediate: keepIntermediate,
            emitLLVM: emitLLVM,
            testHarness: tests
        )
        #if os(macOS)
        request.sign = sign
        // Hardened runtime is implied by signing (GitLab #617). Notarisation
        // rejects a binary without it, and a Developer ID signature that
        // cannot be notarised is a signature nobody can use — so the flag is
        // only worth having as an opt-*in* for the ad-hoc case, where it is
        // meaningless anyway.
        request.hardenedRuntime = hardenedRuntime || sign != nil
        request.notarizeProfile = notarize
        #endif

        switch try strategy.execute(request) {
        case .emittedLLVMOnly:
            return
        case .built:
            break
        }

        // Compile legacy plugins/ if present (ARO-0031: plugins are compiled during build, not at runtime)
        // Skip if it resolves to the same directory as Plugins/ (case-insensitive FS).
        let sourcePluginsDir = appConfig.rootPath.appendingPathComponent("plugins")
        let outputPluginsDir = binaryPath.deletingLastPathComponent().appendingPathComponent("plugins")

        // On case-insensitive filesystems (macOS, Docker virtiofs mounts), "plugins/" and
        // "Plugins/" resolve to the same directory. Skip legacy compilation in that case to
        // avoid double-compiling managed plugins and causing module-cache conflicts.
        let isLegacySameAsManaged: Bool = {
            // Best-effort inode probe. If either directory is missing or
            // unreadable we can't prove they're the same file, so `try?` →
            // nil → the guard returns false (treat them as distinct). That's
            // the safe default: worst case we attempt legacy compilation on a
            // dir that isn't there, which the fileExists check below skips.
            guard let legacyAttrs = try? FileManager.default.attributesOfItem(atPath: sourcePluginsDir.path),
                  let managedAttrs = try? FileManager.default.attributesOfItem(atPath: sourceManagedPluginsDirEarly.path),
                  let legacyInode = legacyAttrs[.systemFileNumber] as? UInt,
                  let managedInode = managedAttrs[.systemFileNumber] as? UInt else {
                return false
            }
            return legacyInode == managedInode
        }()

        if FileManager.default.fileExists(atPath: sourcePluginsDir.path) && !isLegacySameAsManaged {
            if verbose {
                print("Compiling plugins...")
            }

            do {
                try await PluginLoader.shared.compilePluginsParallel(from: sourcePluginsDir, to: outputPluginsDir)
                if verbose {
                    // Count compiled plugins for the verbose report only. A
                    // failed listing (`try?` → nil) just prints "0 plugin(s)";
                    // the build already succeeded, so this is cosmetic.
                    let pluginFiles = try? FileManager.default.contentsOfDirectory(at: outputPluginsDir, includingPropertiesForKeys: nil)
                    let dylibCount = pluginFiles?.filter { $0.pathExtension == "dylib" || $0.pathExtension == "so" }.count ?? 0
                    print("  \(dylibCount) plugin(s) compiled to: \(outputPluginsDir.path)")
                }
            } catch {
                print("Warning: Plugin compilation failed: \(error)")
                // Continue - plugins are optional
            }
        }

        // An embeddable CPython was found, so the standard library travels
        // with the binary: copy the parts a plugin can actually use into
        // `aro-python<version>/` beside the executable, which is where the
        // embedded interpreter sets PYTHONHOME (#856).
        if let staging = compiledPlugins.pythonStdlibToStage {
            do {
                let destination = PythonStdlibBundle.pythonHome(
                    besideExecutable: binaryPath.path, version: staging.version)
                let report = try PythonStdlibBundle.stage(
                    stdlibPath: staging.stdlibPath, into: destination)
                let megabytes = Double(report.byteCount) / 1_048_576.0
                print("  Python \(staging.version) standard library: \(report.fileCount) files, "
                      + String(format: "%.1f MB", megabytes))
                if verbose { print("    → \(report.destination)") }
            } catch {
                print("Error: failed to stage the Python standard library: \(error)")
                print("  The binary would start without one; refusing to call it standalone.")
                throw ExitCode.failure
            }
        }

        // Managed plugins were pre-compiled above (before LLVM IR generation) so they
        // could be embedded in the binary. Report the count if verbose.
        if verbose && !embeddedPlugins.isEmpty {
            print("  \(embeddedPlugins.count) managed plugin(s) embedded in binary")
        }

        // All managed plugins are now baked into the binary (statically linked or
        // embedded). For out-of-place builds, drop the next-to-binary Plugins/ —
        // shipping it duplicates the bake and can let the runtime re-invoke
        // cargo/swift on a missing artifact. For in-place builds (source == output)
        // we leave the user's source tree alone.
        do {
            let sourceResolved = sourceManagedPluginsDirEarly.standardizedFileURL.path
            let outputResolved = outputManagedPluginsDirEarly.standardizedFileURL.path
            if sourceResolved != outputResolved,
               FileManager.default.fileExists(atPath: outputManagedPluginsDirEarly.path) {
                await FileOps.removeItemIfPresent(at: outputManagedPluginsDirEarly)
                if verbose {
                    print("  Cleaned next-to-binary Plugins/ (all plugins baked into binary)")
                }
            }
        }

        let elapsed = Date().timeIntervalSince(startTime)

        AROLogger.debug("Binary created successfully", subsystem: "build")
        AROLogger.debug("Path: \(binaryPath.path)", subsystem: "build")
        if FileManager.default.fileExists(atPath: binaryPath.path) {
            // Diagnostic size readout only; `try?` → nil prints "nil" in the
            // debug line and changes nothing about the build.
            AROLogger.debug("Binary exists, size: \(String(describing: try? FileManager.default.attributesOfItem(atPath: binaryPath.path)[.size]))", subsystem: "build")
        } else {
            AROLogger.error("Binary NOT found after build!", subsystem: "build")
        }

        print("Built: \(binaryPath.path)")
        if verbose {
            print("Completed in \(String(format: "%.2f", elapsed))s")
        }
        #endif  // !os(Windows)
    }

    private func mergePrograms(_ programs: [AnalyzedProgram]) -> AnalyzedProgram? {
        guard !programs.isEmpty else { return nil }

        var allFeatureSets: [AnalyzedFeatureSet] = []
        let globalRegistry = GlobalSymbolRegistry()
        // Application-wide, like the published symbols beside it (#587).
        var userActions = UserActionRegistry()

        for program in programs {
            allFeatureSets.append(contentsOf: program.featureSets)

            for (_, info) in program.globalRegistry.allPublished {
                globalRegistry.register(symbol: info.symbol, fromFeatureSet: info.featureSet)
            }

            userActions = userActions.merging(program.userActions)
        }

        // Strip test feature sets from a shipped binary (ARO-0015 §5.3).
        //
        // `--tests` is the exception, and the reason the flag exists: a test
        // harness has to keep them, because they are what it runs (GitLab #694).
        // Before it, a compiled binary could not contain a test at all, so
        // nothing ever evaluated a `Given`/`When`/`Then` through the code
        // generator and every compiled-mode divergence tracked by GitLab #838
        // was invisible to `aro test`.
        //
        // Application-Start and Application-End are never stripped. A harness
        // does not call Application-Start, but it is still compiled: a test may
        // reach the same production feature sets, and leaving the entry point
        // out would change which code the harness exercises.
        let productionFeatureSets = tests ? allFeatureSets : allFeatureSets.filter { fs in
            let name = fs.featureSet.name
            if name == "Application-Start" || name.hasPrefix("Application-End") {
                return true
            }
            return !TestFeatureSetNaming.isTest(activity: fs.featureSet.businessActivity)
        }

        if verbose && productionFeatureSets.count < allFeatureSets.count {
            let testCount = allFeatureSets.count - productionFeatureSets.count
            print("  Stripped \(testCount) test feature set(s) from binary")
        }

        if verbose && tests {
            let testCount = allFeatureSets.filter {
                TestFeatureSetNaming.isTest(activity: $0.featureSet.businessActivity)
            }.count
            print("  Test harness: kept \(testCount) test feature set(s) in binary")
        }

        let mergedASTFeatureSets = productionFeatureSets.map { $0.featureSet }
        let mergedAST = Program(
            featureSets: mergedASTFeatureSets,
            span: programs[0].program.span
        )

        return AnalyzedProgram(
            program: mergedAST,
            featureSets: productionFeatureSets,
            globalRegistry: globalRegistry,
            userActions: userActions
        )
    }
}
