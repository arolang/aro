// ============================================================
// PluginCompiler.swift
// ARO CLI - Managed plugin pre-compilation for native builds
// ============================================================
//
// Extracted from BuildCommand (#366): the plugin clone/compile/rename/embed
// pipeline used to live inline in `BuildCommand.run()`. Pulling it into a
// dedicated type keeps the build flow readable and lets other commands reuse
// the same static-linking logic.
//
// Behaviour is intentionally identical to the previous inline version:
// verbose output text, warnings, and error/exit paths are preserved verbatim.

#if !os(Windows)

import ArgumentParser
import Foundation
import AROCompiler
import ARORuntime
import AROToolchain
import AROPackageManager

/// Pre-compiles managed plugins (from a `Plugins/` directory) for inclusion in
/// a native binary produced by `aro build`.
///
/// - Native plugins (C/Rust/Swift) are compiled, their symbols renamed to avoid
///   collisions, and returned as `StaticPluginInfo` for static linking plus
///   `StaticPluginIRInfo` for LLVM IR generation.
/// - Python plugins are returned as `EmbeddedPythonPluginIRInfo` (they run via an
///   embedded interpreter) or, when python3 is unavailable, fall back to legacy
///   base64 embedding.
///
/// The type is a `struct` with explicit inputs; it holds no mutable shared state,
/// matching the `Sendable`, value-typed style of the CLI layer.
struct PluginCompiler: Sendable {

    /// Directory containing the managed plugin sources (`Plugins/` or `plugins/`).
    let sourcePluginsDir: URL
    /// Directory the managed plugin compiler writes compiled artifacts into.
    let outputPluginsDir: URL
    /// Directory under `.build` where renamed static object files are staged.
    let staticBuildDir: URL
    /// How the binary will be linked. Baking a plugin's object files into the
    /// executable is what `--static` means; a `--dynamic` build leaves the
    /// plugin's shared library beside the binary and loads it at startup. The
    /// stage used to run without knowing which it was in (GitLab #815).
    let linkMode: CCompiler.LinkMode
    /// What the plugin objects are compiled for (GitLab #459). Under a musl
    /// target every native plugin is rebuilt for that triple — Swift with
    /// `--swift-sdk`, Rust with `--target <arch>-unknown-linux-musl`, C with
    /// clang against the SDK's sysroot — and objects a host build left
    /// behind are never picked up: they are glibc or Mach-O objects.
    let buildTarget: BuildTarget
    /// Whether to print progress to stdout.
    let verbose: Bool

    init(
        sourcePluginsDir: URL,
        outputPluginsDir: URL,
        staticBuildDir: URL,
        linkMode: CCompiler.LinkMode,
        buildTarget: BuildTarget = .native,
        verbose: Bool
    ) {
        self.sourcePluginsDir = sourcePluginsDir
        self.outputPluginsDir = outputPluginsDir
        self.staticBuildDir = staticBuildDir
        self.linkMode = linkMode
        self.buildTarget = buildTarget
        self.verbose = verbose
    }

    /// `swift build` arguments that select the musl SDK, or none.
    var swiftSDKArguments: [String] {
        buildTarget.triple.map { ["--swift-sdk", $0] } ?? []
    }

    /// Everything the build flow needs from plugin pre-compilation, ready to feed
    /// into LLVM IR generation and linking.
    struct Result {
        /// Python plugins that fall back to legacy base64 embedding (run via subprocess).
        var embeddedPlugins: [(name: String, yaml: String, base64Library: String)] = []
        /// Native plugins ready to statically link (renamed .o files + symbols).
        var staticPluginInfos: [StaticPluginInfo] = []
        /// Native plugin metadata for LLVM IR generation.
        var staticPluginIRInfos: [StaticPluginIRInfo] = []
        /// Python plugins embedded via the in-binary interpreter.
        var pythonPluginIRInfos: [EmbeddedPythonPluginIRInfo] = []
        /// Extra linker flags (e.g. `-lpython3.12`) required by embedded Python plugins.
        var pythonLinkerFlags: [String] = []
        /// System libraries a statically linked plugin's Swift package depends
        /// on (e.g. `-lsqlite3`), which SwiftPM resolves for its own link and
        /// we have to resolve for ours. See `swiftPackageSystemLibraryFlags`.
        var pluginLinkerFlags: [String] = []
        /// Set when an embeddable CPython was found: the standard library to
        /// copy next to the finished binary, and the version that names the
        /// directory. Staging happens after linking, because only the build
        /// command knows where the binary landed (#856).
        var pythonStdlibToStage: (stdlibPath: String, version: String)?
    }

    /// Run the full plugin pre-compilation pipeline.
    ///
    /// - Parameter buildDir: the application's `.build` directory, used for the
    ///   Python venv when embedded Python plugins declare requirements.
    /// - Throws: `ExitCode.failure` when a native plugin fails to produce object
    ///   files or is missing the `aro_plugin_info` symbol — matching the previous
    ///   inline behaviour that aborts the build.
    func compile(buildDir: URL) async throws -> Result {
        var result = Result()

        guard FileManager.default.fileExists(atPath: sourcePluginsDir.path) else {
            return result
        }

        if verbose { print("Compiling managed plugins...") }

        var hasPythonPlugins = false
        var pythonPluginNames: [String] = []
        var pythonRequirementsFiles: [URL] = []

        do {
            let sourceResolved = sourcePluginsDir.standardizedFileURL.path
            let outputResolved = outputPluginsDir.standardizedFileURL.path
            if sourceResolved != outputResolved,
               FileManager.default.fileExists(atPath: outputPluginsDir.path) {
                try FileManager.default.removeItem(at: outputPluginsDir)
            }
            let pluginCompileFailures = try await PluginLoader.shared.compileManagedPluginsParallel(
                from: sourcePluginsDir, to: outputPluginsDir
            )
            for (failedPlugin, compileError) in pluginCompileFailures.sorted(by: { $0.key < $1.key }) {
                print("Warning: plugin '\(failedPlugin)' failed to compile:")
                print("  \(compileError)")
            }

            let symbolRenamer = PluginSymbolRenamer(verbose: verbose)
            try? FileManager.default.createDirectory(at: staticBuildDir, withIntermediateDirectories: true)

            // Process each compiled plugin
            let pluginDirs = (try? FileManager.default.contentsOfDirectory(
                at: outputPluginsDir,
                includingPropertiesForKeys: [.isDirectoryKey]
            )) ?? []
            for pluginDir in pluginDirs {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: pluginDir.path, isDirectory: &isDir),
                      isDir.boolValue else { continue }
                let pluginName = pluginDir.lastPathComponent
                let yamlPath = pluginDir.appendingPathComponent("plugin.yaml")
                let yamlContent = (try? String(contentsOf: yamlPath, encoding: .utf8)) ?? ""

                // Check if this is a Python plugin
                let isPythonPlugin = Self.manifestDeclaresPythonPlugin(yamlContent)
                if isPythonPlugin {
                    pythonPluginNames.append(pluginName)
                    // Embedded Python: read source, install deps, link libpython
                    let searchDirs = [
                        pluginDir,
                        pluginDir.appendingPathComponent("src"),
                        sourcePluginsDir.appendingPathComponent(pluginName).appendingPathComponent("src"),
                    ]
                    for searchDir in searchDirs {
                        guard FileManager.default.fileExists(atPath: searchDir.path) else { continue }
                        let contents = (try? FileManager.default.contentsOfDirectory(at: searchDir, includingPropertiesForKeys: nil)) ?? []
                        if let pyFile = contents.first(where: { $0.pathExtension == "py" }) {
                            if let source = try? String(contentsOf: pyFile, encoding: .utf8) {
                                result.pythonPluginIRInfos.append(EmbeddedPythonPluginIRInfo(
                                    name: pluginName,
                                    yaml: yamlContent,
                                    source: source
                                ))
                                hasPythonPlugins = true
                                if verbose {
                                    print("  Python plugin '\(pluginName)' (\(source.count) bytes source)")
                                }
                            }
                            break
                        }
                    }

                    // Check for requirements.txt and install deps
                    let reqCandidates = [
                        pluginDir.appendingPathComponent("requirements.txt"),
                        sourcePluginsDir.appendingPathComponent(pluginName).appendingPathComponent("requirements.txt"),
                    ]
                    if let reqFile = reqCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                        pythonRequirementsFiles.append(reqFile)
                    }

                    continue
                }

                // Skip plugins that declare no native code (e.g. aro-files-only
                // plugins that ship feature sets and nothing to statically link).
                // Without this guard, the hard-error path below fires on any
                // plugin that legitimately has no .o files to bake.
                //
                // A manifest saying "no native code" is believed. **No manifest
                // at all is not the same claim**, and treating it as one is how
                // a Swift package with real sources came to be skipped here
                // while `aro run` loaded it perfectly well (GitLab #884): the
                // loader accepts a bare package without a `plugin.yaml`, so the
                // builder has to recognise one too. Where there is nothing to
                // read, look at what is on disk instead.
                let hasNativeType = Self.manifestDeclaresNativePlugin(yamlContent)
                    || (yamlContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && Self.directoryHoldsNativeSources(pluginDir, sourcePluginsDir: sourcePluginsDir, name: pluginName))
                if !hasNativeType {
                    if verbose {
                        print("  Skipping '\(pluginName)' — no native plugin code to statically link")
                    }
                    continue
                }

                // Where the plugin's Swift package lives and builds. Needed by
                // both link modes, so it is resolved before they diverge.
                // The managed plugin compiler builds into `.build-aro`.
                let sourcePluginDir = sourcePluginsDir.appendingPathComponent(pluginName)
                let spmBuildCandidates = [
                    pluginDir.appendingPathComponent(".build-aro"),
                    pluginDir.appendingPathComponent(".build"),
                    sourcePluginDir.appendingPathComponent(".build-aro"),
                    sourcePluginDir.appendingPathComponent(".build"),
                ]
                // A musl build gets a scratch path of its own, so a host build's
                // products are never mistaken for the target's (GitLab #459).
                let spmBuildDir = buildTarget.triple.map { pluginDir.appendingPathComponent(".build-aro-\($0)") }
                    ?? spmBuildCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) })
                    ?? sourcePluginDir.appendingPathComponent(".build-aro")
                // Determine which directory contains the Package.swift for --show-bin-path
                let packageDir = FileManager.default.fileExists(atPath: pluginDir.appendingPathComponent("Package.swift").path) ? pluginDir : sourcePluginDir
                let hasPackageManifest = FileManager.default.fileExists(
                    atPath: packageDir.appendingPathComponent("Package.swift").path
                )

                // Build the package ourselves rather than hoping someone already
                // did. A Swift plugin's object files and its shared library both
                // exist only because SPM produced them, and the managed compile
                // is not a reliable source of either: it looks for a built
                // library in a layout SwiftPM no longer uses, reports "Built
                // library not found", and leaves nothing behind — after which
                // `aro build` said "No object files found … use a Package.swift
                // so SPM produces .o files" at a plugin that had a Package.swift
                // all along (GitLab #815).
                //
                // `swift build` is idempotent, so on CI — where the plugin
                // packages are pre-warmed — this costs a manifest check.
                var packageBinPath: URL? = nil
                if hasPackageManifest {
                    let built = Self.buildSwiftPackage(
                        packageDir: packageDir, scratchPath: spmBuildDir, verbose: verbose,
                        extraArguments: swiftSDKArguments
                    )
                    if !built, verbose {
                        print("  swift build failed for '\(pluginName)'; falling back to whatever artifacts exist")
                    }
                    packageBinPath = Self.swiftPackageBinPath(packageDir: packageDir, scratchPath: spmBuildDir,
                                                              extraArguments: swiftSDKArguments)
                }

                // A `--dynamic` build bakes nothing in: the plugin's shared
                // library ships beside the binary and the runtime dlopens it at
                // startup, exactly as the interpreter does. So there are no
                // object files to hunt for and nothing to say about static
                // linking — which is what this stage used to say regardless,
                // because it never learned which build it was in (GitLab #815).
                if linkMode == .dynamicLink {
                    var searchRoots = [pluginDir, sourcePluginDir]
                    if let packageBinPath { searchRoots.insert(packageBinPath, at: 0) }
                    if let library = Self.findPluginSharedLibrary(in: searchRoots) {
                        let staged = Self.stageDynamicPluginLibrary(
                            library, pluginName: pluginName, into: pluginDir
                        )
                        if verbose {
                            print("  Dynamic plugin '\(pluginName)' → \(staged.path)")
                        }
                    } else {
                        print("Error: plugin '\(pluginName)' produced no loadable library — cannot bundle it with a --dynamic build.")
                        if let compileError = pluginCompileFailures[pluginName] {
                            print("  Root cause — the plugin failed to compile:")
                            print("  \(compileError)")
                        } else {
                            print("  A --dynamic build loads plugins from a shared library next to the binary.")
                            print("  Expected lib\(pluginName).\(Self.sharedLibraryExtension) (or \(pluginName).\(Self.sharedLibraryExtension)) under the plugin directory.")
                        }
                        throw ExitCode.failure
                    }
                    continue
                }

                // Native plugin: find .o files from SPM/cargo build, rename symbols, link statically
                var objectFiles: [String] = []

                // Create a working directory for this plugin's renamed object files.
                // Wipe it on every build: extractObjectFiles lists every .o in the
                // dir, so leftover renamed files from a previous build would be
                // treated as fresh extracts and renamed-again, producing duplicate
                // symbols at link time.
                let pluginWorkDir = staticBuildDir.appendingPathComponent(pluginName)
                try? FileManager.default.removeItem(at: pluginWorkDir)
                try? FileManager.default.createDirectory(at: pluginWorkDir, withIntermediateDirectories: true)

                // Strategy 1: harvest .o files from the SPM build.
                if let releaseDir = packageBinPath {
                    objectFiles.append(contentsOf: Self.collectPackageObjectFiles(in: releaseDir))
                }

                // Strategy 2: Find .o from Rust cargo build.
                // Cargo can be in plugin root or in src/, and most plugins ship a
                // cdylib-only crate-type. Static linking needs a libfoo.a, so if no
                // staticlib is present we run `cargo rustc --crate-type=staticlib`
                // ourselves — Rust users no longer need to add `staticlib` manually.
                if objectFiles.isEmpty {
                    // Under musl, cargo builds for the target and files it under
                    // target/<rust triple>/release.
                    let rustTarget = buildTarget.architecture.map { "\($0)-unknown-linux-musl" }
                    let releaseDir = rustTarget.map { "target/\($0)/release" } ?? "target/release"
                    let cargoCandidates: [(project: URL, target: URL)] = [
                        (sourcePluginDir, sourcePluginDir.appendingPathComponent(releaseDir)),
                        (sourcePluginDir.appendingPathComponent("src"),
                         sourcePluginDir.appendingPathComponent("src/\(releaseDir)")),
                    ]

                    for candidate in cargoCandidates {
                        let cargoToml = candidate.project.appendingPathComponent("Cargo.toml")
                        guard FileManager.default.fileExists(atPath: cargoToml.path) else { continue }

                        var aFile = Self.findRustStaticLib(in: candidate.target)
                        if aFile == nil {
                            if verbose {
                                print("  No staticlib for '\(pluginName)', running cargo rustc --crate-type=staticlib")
                            }
                            do {
                                try Self.produceRustStaticLib(at: candidate.project, verbose: verbose,
                                                              rustTarget: rustTarget)
                            } catch {
                                print("Error: cargo failed to produce staticlib for '\(pluginName)': \(error)")
                                print("  Hint: ensure cargo is on PATH and the crate compiles cleanly.")
                                throw ExitCode.failure
                            }
                            aFile = Self.findRustStaticLib(in: candidate.target)
                        }

                        if let aFile {
                            objectFiles = try symbolRenamer.extractObjectFiles(from: aFile.path, to: pluginWorkDir.path)
                            break
                        }
                    }
                }

                // Strategy 3: Find .o from direct C compilation. Also search
                // the source plugin dir: compileSingleManagedPlugin only writes
                // a .dylib to the output, so any pre-existing .o files live
                // alongside the C sources in the source tree. Never under musl:
                // whatever compiled those was the host's compiler.
                if objectFiles.isEmpty, !buildTarget.isMusl {
                    let searchDirs = [
                        pluginDir, pluginDir.appendingPathComponent("src"),
                        sourcePluginDir, sourcePluginDir.appendingPathComponent("src"),
                    ]
                    for searchDir in searchDirs {
                        guard FileManager.default.fileExists(atPath: searchDir.path) else { continue }
                        let contents = (try? FileManager.default.contentsOfDirectory(at: searchDir, includingPropertiesForKeys: nil)) ?? []
                        objectFiles.append(contentsOf: contents.filter { $0.pathExtension == "o" }.map { $0.path })
                    }
                }

                // Strategy 4: Recompile from .c source files to .o. Search the
                // source plugin dir too (the output dir only holds the .dylib),
                // and pass -I for include/ so headers like aro_plugin_sdk.h
                // resolve — same lookup NativePluginHost uses.
                if objectFiles.isEmpty {
                    let searchDirs = [
                        pluginDir, pluginDir.appendingPathComponent("src"),
                        sourcePluginDir, sourcePluginDir.appendingPathComponent("src"),
                    ]
                    var includeFlags: [String] = []
                    for root in [pluginDir, sourcePluginDir] {
                        let rootInc = root.appendingPathComponent("include")
                        if FileManager.default.fileExists(atPath: rootInc.path) {
                            includeFlags.append("-I\(rootInc.path)")
                        }
                        let srcInc = root.appendingPathComponent("src/include")
                        if FileManager.default.fileExists(atPath: srcInc.path) {
                            includeFlags.append("-I\(srcInc.path)")
                        }
                    }
                    for searchDir in searchDirs {
                        guard FileManager.default.fileExists(atPath: searchDir.path) else { continue }
                        let contents = (try? FileManager.default.contentsOfDirectory(at: searchDir, includingPropertiesForKeys: nil)) ?? []
                        let cFiles = contents.filter { $0.pathExtension == "c" }
                        for cFile in cFiles {
                            let oPath = pluginWorkDir.appendingPathComponent(cFile.deletingPathExtension().lastPathComponent + ".o").path
                            let compileProcess = Process()
                            let (cc, targetFlags) = try cCompilerForTarget()
                            compileProcess.executableURL = URL(fileURLWithPath: cc)
                            compileProcess.arguments = ["-c", "-fPIC", "-O2"] + targetFlags + includeFlags + ["-o", oPath, cFile.path]
                            compileProcess.standardOutput = FileHandle.nullDevice
                            compileProcess.standardError = FileHandle.nullDevice
                            // A launch failure (no clang at that path) must not
                            // fall through: `waitUntilExit` and
                            // `terminationStatus` on a Process that was never
                            // started raise, so the old `try?` turned a missing
                            // compiler into a crash instead of a skipped file.
                            do {
                                try compileProcess.run()
                            } catch {
                                continue
                            }
                            compileProcess.waitUntilExit()
                            if compileProcess.terminationStatus == 0 {
                                objectFiles.append(oPath)
                            }
                        }
                        if !objectFiles.isEmpty { break }
                    }
                }

                if objectFiles.isEmpty, !Self.manifestDeclaresNativePlugin(yamlContent) {
                    // Reached only via the no-manifest fallback above. Before
                    // that fallback existed this plugin was skipped silently;
                    // turning that into a failed build would be a worse
                    // regression than the bug being fixed, so it degrades to
                    // the old behaviour and says why.
                    print("Warning: plugin '\(pluginName)' has native sources but produced no object files — not statically linked.")
                    print("  The binary will not carry it. Build with `aro build --dynamic`, or add a plugin.yaml declaring its type.")
                    continue
                }

                if objectFiles.isEmpty {
                    print("Error: No object files found for plugin '\(pluginName)' — cannot statically link.")
                    if let compileError = pluginCompileFailures[pluginName] {
                        print("  Root cause — the plugin failed to compile:")
                        print("  \(compileError)")
                    } else {
                        print("  Static linking requires .o files:")
                        print("    • Rust:  cargo must be installed and the crate must build (`cargo rustc --crate-type=staticlib` is invoked automatically)")
                        print("    • Swift: a Package.swift is built automatically — check that `swift build -c release` succeeds in \(packageDir.path)")
                        print("    • C:     place .c files in the plugin's src/ or root directory")
                        print("  Or build with `aro build --dynamic`, which ships the plugin's shared library")
                        print("  next to the binary instead of baking it in.")
                    }
                    throw ExitCode.failure
                }

                // Rename plugin symbols to avoid collisions
                let renamedFiles = try symbolRenamer.renamePluginSymbols(
                    objectFiles: objectFiles,
                    pluginName: pluginName,
                    outputDir: pluginWorkDir.path
                )

                // Discover which symbols this plugin actually exports
                let availableSymbols = try symbolRenamer.discoverSymbols(in: renamedFiles, pluginName: pluginName)

                if !availableSymbols.contains("aro_plugin_info") {
                    print("Error: Plugin '\(pluginName)' is missing the aro_plugin_info symbol — cannot statically link.")
                    print("  Define aro_plugin_info() with C ABI:")
                    print("    • Rust:  #[no_mangle] pub extern \"C\" fn aro_plugin_info() -> *mut c_char")
                    print("    • C/C++: use the ARO_PLUGIN(...) macro from aro_plugin_sdk.h")
                    print("    • Swift: apply @AROExport to your AROPlugin definition")
                    throw ExitCode.failure
                }

                // The package's object files are only half of what SwiftPM
                // linked. Carry its system-library dependencies across too, or
                // the binary is short every symbol they provide (GitLab #884).
                if hasPackageManifest {
                    let systemLibraries = Self.swiftPackageSystemLibraryFlags(
                        packageDir: packageDir, scratchPath: spmBuildDir
                    )
                    for flag in systemLibraries where !result.pluginLinkerFlags.contains(flag) {
                        result.pluginLinkerFlags.append(flag)
                    }
                    if verbose, !systemLibraries.isEmpty {
                        print("  Plugin '\(pluginName)' links \(systemLibraries.joined(separator: " "))")
                    }
                }

                result.staticPluginInfos.append(StaticPluginInfo(
                    name: pluginName,
                    yaml: yamlContent,
                    objectFiles: renamedFiles,
                    availableSymbols: availableSymbols
                ))
                result.staticPluginIRInfos.append(StaticPluginIRInfo(
                    name: pluginName,
                    yaml: yamlContent,
                    availableSymbols: availableSymbols
                ))

                if verbose {
                    let totalSize = renamedFiles.compactMap { try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? Int }.reduce(0, +)
                    print("  Static plugin '\(pluginName)' (\(totalSize) bytes, \(availableSymbols.count) symbols)")
                }
            }
        } catch let exit as ExitCode {
            // Plugin baking errors raised inside the loop should abort the build.
            throw exit
        } catch {
            print("Warning: Failed to compile managed plugins: \(error)")
        }

        // A fully static musl binary cannot carry a Python plugin: CPython and
        // its C extensions are glibc builds, and there is no dlopen to load
        // them with (GitLab #459). Refused by name, before anything links.
        if hasPythonPlugins, buildTarget.isMusl {
            print("Error: --target \(buildTarget.rawValue) cannot include Python plugins (\(pythonPluginNames.joined(separator: ", "))).")
            print("  A fully static binary has no Python interpreter to run them and no dlopen to load one.")
            print("  Build for the native target instead (aro build, or --dynamic).")
            throw ExitCode.failure
        }

        // If Python plugins were found, find libpython and prepare deps
        if hasPythonPlugins {
            let pythonFinder = PythonLibraryFinder(verbose: verbose)
            let buildMachinePython = pythonFinder.findPython()

            // GitLab #608 said now what the binary cannot do later; #856
            // added the case where it *can*, given a CPython to carry. One
            // decision covers both, so there is one set of rules rather than
            // two that can drift apart.
            let embeddingStatically = try applyEmbeddedPythonPolicy(
                plugins: pythonPluginNames,
                buildMachinePython: buildMachinePython,
                into: &result
            )

            if let pythonPaths = buildMachinePython {
                if !embeddingStatically {
                    result.pythonLinkerFlags = pythonPaths.linkerFlags
                }
                if verbose {
                    print("Python \(pythonPaths.version) found: \(pythonPaths.executable)")
                    print("  Linker flags: \(result.pythonLinkerFlags.joined(separator: " "))")
                }

                // Install requirements to a temporary venv if needed
                if !pythonRequirementsFiles.isEmpty {
                    let venvDir = buildDir.appendingPathComponent("python-venv")
                    if verbose { print("  Installing Python dependencies...") }

                    // Create venv
                    let venvProcess = Process()
                    venvProcess.executableURL = URL(fileURLWithPath: pythonPaths.executable)
                    venvProcess.arguments = ["-m", "venv", venvDir.path]
                    venvProcess.standardOutput = FileHandle.nullDevice
                    venvProcess.standardError = FileHandle.nullDevice
                    try? venvProcess.run()
                    venvProcess.waitUntilExit()

                    // Install requirements
                    let pip = venvDir.appendingPathComponent("bin/pip").path
                    for reqFile in pythonRequirementsFiles {
                        let pipProcess = Process()
                        pipProcess.executableURL = URL(fileURLWithPath: pip)
                        pipProcess.arguments = ["install", "-r", reqFile.path, "--quiet"]
                        pipProcess.standardOutput = verbose ? FileHandle.standardOutput : FileHandle.nullDevice
                        pipProcess.standardError = verbose ? FileHandle.standardError : FileHandle.nullDevice
                        try? pipProcess.run()
                        pipProcess.waitUntilExit()
                    }

                    if verbose { print("  Python dependencies installed") }
                }
            } else if embeddingStatically {
                // The interpreter travels with the binary, so the build
                // machine not having one of its own is irrelevant — except
                // for `requirements.txt`, which needs a pip to run.
                if !pythonRequirementsFiles.isEmpty {
                    print("Warning: Python plugin requirements cannot be installed — no python3 on this machine")
                    print("  The embedded interpreter carries the standard library only.")
                }
            } else {
                print("Warning: Python plugins found but python3 not available on build machine")
                print("  Python plugins will use legacy base64 embedding")
                // Fall back: convert Python IR infos back to legacy base64 embedded plugins
                for pyPlugin in result.pythonPluginIRInfos {
                    if let data = pyPlugin.source.data(using: .utf8) {
                        result.embeddedPlugins.append((
                            name: pyPlugin.name,
                            yaml: pyPlugin.yaml,
                            base64Library: data.base64EncodedString()
                        ))
                    }
                }
                result.pythonPluginIRInfos.removeAll()
            }
        }

        return result
    }

    // MARK: - Embedded Python and the standalone contract (#608, #856)

    /// Decide what this build may claim about a Python plugin, and act on it.
    ///
    /// `aro build --static` (the default) promises one file you can copy. A
    /// Python plugin is the one plugin kind that cannot simply be folded in:
    /// it needs an interpreter, and the interpreter, `libpython` and standard
    /// library would otherwise be resolved from the machine that ran the
    /// build. None of those survive the copy, and the failure they cause
    /// happens on somebody else's machine, at startup, long after the build
    /// said `[OK]`.
    ///
    /// So the build says it instead, while the person who can do something
    /// about it is still watching — or, given a CPython it can carry
    /// (`ARO_STATIC_PYTHON`), embeds it, and the promise holds.
    ///
    /// The rules live in `EmbeddedPythonPolicy`, in AROCompiler, so they are
    /// testable without running a build. This method is where the decision
    /// meets the build: the only place that throws, prints, or writes linker
    /// flags. #608 and #856 arrived as two separate reporting paths saying
    /// overlapping things about the same situation; they are one here,
    /// because two copies of a rule is how the two of them drift apart.
    ///
    /// - Returns: whether the interpreter is being embedded, which tells the
    ///   caller not to overwrite the linker flags with the build machine's.
    @discardableResult
    func applyEmbeddedPythonPolicy(
        plugins: [String],
        buildMachinePython: PythonLibraryFinder.PythonPaths?,
        into result: inout Result
    ) throws -> Bool {
        let environment = ProcessInfo.processInfo.environment
        let decision = EmbeddedPythonPolicy.decide(
            plugins: plugins,
            linkMode: linkMode,
            distribution: StaticPythonDistribution.locate(environment: environment),
            buildMachinePython: buildMachinePython.map {
                (executable: $0.executable, libraryPath: $0.libraryPath, stdlibPath: $0.stdlibPath)
            },
            overrideEnabled: environment[EmbeddedPythonPolicy.overrideEnvironmentVariable] == "1"
        )

        switch decision {
        case .notApplicable:
            return false
        case .refuse(let reason):
            print("Error: \(reason)")
            throw ExitCode.failure
        case .buildWithWarning(let reason):
            print("Warning: \(reason)")
            return false
        case .embedStatically(let distribution):
            result.pythonLinkerFlags = distribution.linkerFlags
            result.pythonStdlibToStage = (stdlibPath: distribution.stdlibPath,
                                          version: distribution.version)
            print("Embedding CPython \(distribution.version) from \(distribution.root)")
            if verbose {
                print("  Archive: \(distribution.archivePath)")
                print("  Stdlib:  \(distribution.stdlibPath)")
            }
            return true
        }
    }

    // MARK: - Toolchain Helpers

    /// The shared-library extension this platform's plugins are built with.
    static var sharedLibraryExtension: String {
        #if os(Windows)
        return "dll"
        #elseif os(Linux)
        return "so"
        #else
        return "dylib"
        #endif
    }

    /// Find a plugin's built shared library under any of the given roots.
    ///
    /// Mirrors where `compileSingleManagedPlugin` writes one: the plugin root,
    /// its `Sources/`, `src/`, and cargo's `target/release/`.
    static func findPluginSharedLibrary(in roots: [URL]) -> URL? {
        let ext = sharedLibraryExtension
        var searched: [URL] = []
        for root in roots {
            searched.append(root)
            searched.append(root.appendingPathComponent("Sources"))
            searched.append(root.appendingPathComponent("src"))
            searched.append(root.appendingPathComponent("target/release"))
        }
        for dir in searched {
            guard let contents = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            if let lib = contents.first(where: { $0.pathExtension == ext }) {
                return lib
            }
        }
        return nil
    }

    /// Modules that belong to the macro toolchain rather than to the plugin.
    ///
    /// `@AROExport` is a macro, so every Swift plugin package drags swift-syntax
    /// and a compiler-plugin executable in with it. Those are build-time tools;
    /// baking their objects into the host binary is both pointless and a source
    /// of duplicate symbols.
    static func isToolchainModule(_ moduleName: String) -> Bool {
        moduleName.hasSuffix("-tool")
            || moduleName.contains("SwiftSyntax")
            || moduleName.contains("SwiftParser")
            || moduleName.contains("SwiftOperators")
            || moduleName.contains("SwiftBasicFormat")
            || moduleName.contains("SwiftDiagnostics")
            || moduleName.contains("SwiftLexicalLookup")
            || moduleName.contains("SwiftCompiler")
            || moduleName.contains("_SwiftSyntax")
            || moduleName.contains("SwiftIfConfig")
            || moduleName.contains("SwiftRefactor")
            || moduleName.contains("SwiftIDEUtils")
            || moduleName == "_SwiftSyntaxCShims"
            || moduleName.contains("GenericTestSupport")
    }

    /// Collect the object files SPM produced for a package, from either layout
    /// its build directory can take.
    ///
    /// The build system SwiftPM shipped for years put them in
    /// `<bin>/<Module>.build/*.o`; the current one emits one merged
    /// `<bin>/<Module>.o` per module instead. Only the first was ever looked
    /// for, so on a toolchain using the new build system every Swift plugin
    /// came back with zero objects and `aro build` blamed the plugin for not
    /// having a Package.swift (GitLab #815). Read both — they do not coexist,
    /// so there is nothing to deduplicate.
    static func collectPackageObjectFiles(in binPath: URL) -> [String] {
        var objectFiles: [String] = []
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: binPath, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }

        // Current layout: one merged object per module, directly in the bin dir.
        for file in contents where file.pathExtension == "o" {
            let moduleName = file.deletingPathExtension().lastPathComponent
            guard !isToolchainModule(moduleName) else { continue }
            objectFiles.append(file.path)
        }

        // Previous layout: a <Module>.build directory per module.
        for dir in contents where dir.pathExtension == "build" {
            let moduleName = dir.deletingPathExtension().lastPathComponent
            guard !isToolchainModule(moduleName) else { continue }
            if let oFiles = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for oFile in oFiles where oFile.pathExtension == "o" {
                    objectFiles.append(oFile.path)
                }
            }
        }

        return objectFiles
    }

    /// Ask SwiftPM where it put this package's products.
    ///
    /// `/usr/bin/swift` does not exist on every host — the Linux CI image
    /// installs Swift to /usr/share/swift/usr/bin — so `resolveSwiftExecutable`
    /// probes known locations and respects `$SWIFT` before giving up.
    static func swiftPackageBinPath(packageDir: URL, scratchPath: URL,
                                    extraArguments: [String] = []) -> URL? {
        guard let swiftPath = resolveSwiftExecutable() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: swiftPath)
        process.arguments = ["build", "-c", "release", "--show-bin-path", "--scratch-path", scratchPath.path]
            + extraArguments
        process.currentDirectoryURL = packageDir
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus == 0,
           let path = String(data: data, encoding: .utf8)?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty {
            return URL(fileURLWithPath: path)
        }

        // `--show-bin-path` re-resolves dependencies, so it fails on a runner
        // with no route to the dependency host even when the package is
        // already built in `scratchPath` — which is how a plugin that CI had
        // just compiled successfully reported no bin path at all. The layout
        // is conventional, so look for it rather than giving up (GitLab #884).
        let conventional = [
            scratchPath.appendingPathComponent("release"),
            scratchPath.appendingPathComponent("debug"),
        ]
        for dir in conventional where FileManager.default.fileExists(atPath: dir.path) {
            return dir
        }
        // Triple-prefixed layout: <scratch>/<arch>-<vendor>-<os>/release.
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: scratchPath, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) {
            for entry in entries {
                let release = entry.appendingPathComponent("release")
                if FileManager.default.fileExists(atPath: release.path) { return release }
            }
        }
        return nil
    }

    /// The system libraries a Swift package plugin's dependency graph declares,
    /// as linker flags.
    ///
    /// Harvesting a package's `.o` files and linking them into the ARO binary
    /// takes the code but not the link line SwiftPM built around it. A package
    /// that reaches a C library does so through a **system-library target**,
    /// whose module map carries the `link "sqlite3"` directive that puts
    /// `-lsqlite3` on SwiftPM's link. Nothing re-reads that directive here, so
    /// SQLite.swift compiled, linked on macOS, and failed on Linux with a page
    /// of `undefined reference to 'sqlite3_*'` (GitLab #884).
    ///
    /// Why it only ever broke on Linux: Swift also records these dependencies
    /// in the object files — `LC_LINKER_OPTION` on Mach-O, a
    /// `.swift1_autolink_entries` section on ELF — and `ld64` reads the Mach-O
    /// form by itself. No ELF linker reads the other one; the Swift driver runs
    /// `swift-autolink-extract` to turn it into flags, and the static-link path
    /// never does. This runs on both platforms anyway, so the mechanism is
    /// exercised where it can be tested; on macOS it finds nothing to add, and
    /// a flag ld64 had already worked out for itself would be a duplicate
    /// rather than a problem.
    ///
    /// Reading the module maps rather than the autolink sections is what makes
    /// this need no exclusion list: a system-library target names a C library
    /// and nothing else, so `libswiftCore` and `libFoundation` — already on the
    /// link line, inside a `-Bstatic` bracket for `--static` — can never come
    /// back through here and be linked a second time, dynamically.
    ///
    /// A library the host does not have is dropped instead of emitted. A
    /// package may declare a system target for a platform this build is not,
    /// and a `-l` that resolves to nothing would turn a link error naming the
    /// real missing symbols into one naming a library nobody asked for.
    static func swiftPackageSystemLibraryFlags(packageDir: URL, scratchPath: URL) -> [String] {
        var names: [String] = []
        var seen = Set<String>()
        for root in [scratchPath.appendingPathComponent("checkouts"), packageDir] {
            for name in moduleMapLinkDirectives(under: root) where seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names.filter { hostHasLibrary($0) }.map { "-l\($0)" }
    }

    /// Every `link "name"` directive in the module maps under `root`.
    ///
    /// `link framework "name"` is ignored. A framework is not a `-l`, and
    /// taking the last quoted token off that line would emit `-lSecurity` —
    /// which resolves to nothing on Linux, replacing a real missing-symbol
    /// error with a missing-library one.
    static func moduleMapLinkDirectives(under root: URL) -> [String] {
        guard let walker = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        // A dependency graph with swift-syntax in it is tens of thousands of
        // files, and none of the ones worth reading are under a checkout's own
        // build or history directories.
        let pruned: Set<String> = [".build", ".build-aro", ".git", ".index-build"]

        var names: [String] = []
        for case let url as URL in walker {
            if pruned.contains(url.lastPathComponent) {
                walker.skipDescendants()
                continue
            }
            guard url.lastPathComponent == "module.modulemap" else { continue }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("link "), !trimmed.hasPrefix("link framework") else { continue }
                guard let open = trimmed.firstIndex(of: "\""),
                      let close = trimmed.lastIndex(of: "\""),
                      open < close else { continue }
                let name = String(trimmed[trimmed.index(after: open)..<close])
                if !name.isEmpty { names.append(name) }
            }
        }
        return names
    }

    /// Whether `-l<name>` will resolve on this host.
    ///
    /// Answered by linking it rather than by looking for the file. Guessing at
    /// `/usr/lib` misses the multiarch directories; `-print-file-name` searches
    /// a different set of paths than the link does. The question here is
    /// exactly "would the linker find this", so the probe is a link: an empty
    /// shared object against that one library.
    static func hostHasLibrary(_ name: String) -> Bool {
        guard let clang = ToolchainLocator.find("clang") else { return false }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("aro-lib-probe-\(UUID().uuidString).so")
        defer { try? FileManager.default.removeItem(at: output) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: clang)
        process.arguments = ["-shared", "-o", output.path, "-x", "c", "/dev/null", "-l\(name)"]
        process.environment = ToolchainEnvironment.forExternalToolchain()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Put the plugin's shared library where the runtime looks for it.
    ///
    /// A `--dynamic` binary loads plugins the way the interpreter does: from
    /// `Plugins/<name>/Sources/lib<name>.<ext>` next to the executable. SwiftPM
    /// leaves it in its own build directory under the *module's* name, and the
    /// managed compile that was supposed to copy it across looks in a layout
    /// SwiftPM no longer writes — so the build succeeded and the binary then
    /// reported an unknown action verb (GitLab #815).
    ///
    /// Returns where the library ended up: the copy if one was made, the
    /// original if it was already in place or could not be copied.
    static func stageDynamicPluginLibrary(_ library: URL, pluginName: String, into pluginDir: URL) -> URL {
        let ext = sharedLibraryExtension
        let destination = pluginDir
            .appendingPathComponent("Sources")
            .appendingPathComponent("lib\(pluginName).\(ext)")

        // Already where the runtime looks — nothing to do.
        if library.standardizedFileURL == destination.standardizedFileURL { return library }

        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: library, to: destination)
        } catch {
            // Best effort: report where the library actually is so the failure
            // at run time is traceable to a copy that did not happen.
            FileHandle.standardError.write(
                Data("[PluginCompiler] Warning: could not stage \(library.path) next to the binary: \(error)\n".utf8)
            )
            return library
        }

        // Dependencies the plugin links (AROPluginKit, AROPluginSDK, …) travel
        // with it, under their own names, so the loader resolves them.
        let sourceDir = library.deletingLastPathComponent()
        let destinationDir = destination.deletingLastPathComponent()
        if let siblings = try? FileManager.default.contentsOfDirectory(
            at: sourceDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) {
            for sibling in siblings where sibling.pathExtension == ext && sibling != library {
                let target = destinationDir.appendingPathComponent(sibling.lastPathComponent)
                if !FileManager.default.fileExists(atPath: target.path) {
                    try? FileManager.default.copyItem(at: sibling, to: target)
                }
            }
        }

        return destination
    }

    /// The C compiler and target flags for a plugin's C sources: the host's
    /// clang for a native build, clang against the Static Linux SDK's sysroot
    /// for a musl one (GitLab #459).
    func cCompilerForTarget() throws -> (String, [String]) {
        guard let triple = buildTarget.triple, let llvmTriple = buildTarget.llvmTriple else {
            #if os(macOS)
            return ("/usr/bin/clang", [])
            #else
            return (Toolchain.find("clang") ?? "/usr/bin/clang", [])
            #endif
        }
        guard let sdk = StaticLinuxSDK.locate(triple: triple, executablePath: CommandLine.arguments.first) else {
            print("Error: --target \(buildTarget.rawValue): no Static Linux SDK to compile C plugins against.")
            throw ExitCode.failure
        }
        let clang = (try? CCompiler.muslLinker().clang) ?? Toolchain.find("clang") ?? "clang"
        return (clang, ["--target=\(llvmTriple)", "--sysroot=\(sdk.sysroot)"])
    }

    /// Build a Swift package plugin so its object files exist.
    ///
    /// Returns whether `swift build -c release` succeeded. Failure is not fatal
    /// on its own: the caller still looks for objects, and reports the real
    /// problem if there are none.
    static func buildSwiftPackage(packageDir: URL, scratchPath: URL, verbose: Bool,
                                  extraArguments: [String] = []) -> Bool {
        guard let swiftPath = resolveSwiftExecutable() else { return false }
        if verbose {
            print("  swift build -c release \(extraArguments.joined(separator: " ")) (\(packageDir.lastPathComponent))")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: swiftPath)
        process.arguments = ["build", "-c", "release", "--scratch-path", scratchPath.path] + extraArguments
        process.currentDirectoryURL = packageDir
        // Same reason cargo gets this environment: an installation that points
        // DYLD_LIBRARY_PATH at our LLVM would force that libLLVM on the Swift
        // toolchain's own tools.
        process.environment = ToolchainEnvironment.forExternalToolchain()
        process.standardOutput = verbose ? FileHandle.standardOutput : FileHandle.nullDevice
        process.standardError = verbose ? FileHandle.standardError : FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Locate the `swift` executable across known install paths so
    /// `swift build --show-bin-path` works on hosts where /usr/bin/swift
    /// does not exist (notably the Linux CI image at /usr/share/swift).
    ///
    /// The candidate table this used to carry now lives in
    /// `AROPackageManager.ToolchainLocator`, which the plugin installer shares:
    /// the installer was hard-coding `/usr/bin/swift` for exactly the hosts this
    /// helper existed to handle (GitLab #669). `$SWIFT` still wins, and `PATH` is
    /// searched after the known locations.
    static func resolveSwiftExecutable() -> String? {
        ToolchainLocator.find("swift")
    }

    // MARK: - Manifest language detection

    // These mirror the plugin-language branch selection in `compile()`. They read
    // the `plugin.yaml` manifest — no filesystem or toolchain access — so the
    // pipeline's Python-vs-native routing can be unit-tested without a real
    // build (#435, follow-up to !351).
    //
    // GitLab #734: they used to ask whether the manifest *text* contained
    // "rust-plugin" and friends, so a comment or a description mentioning a
    // plugin type decided how the plugin was compiled. They go through
    // `PluginManifest` now — the same reader `aro add`, `aro plugins list` and
    // the scanner use — and look at the decoded `provides:` entries.

    /// Whether a managed plugin's `plugin.yaml` declares a Python plugin
    /// (routed to the embedded-interpreter / base64 path rather than static
    /// linking).
    static func manifestDeclaresPythonPlugin(_ yaml: String) -> Bool {
        parseManifest(yaml)?.declaresPythonPlugin ?? false
    }

    /// Whether a managed plugin's `plugin.yaml` declares native code
    /// (Swift/C/C++/Rust) that must be compiled and statically linked into the
    /// host binary. A manifest with none of these ships only feature sets and
    /// is skipped by the static-link path.
    /// Whether a plugin directory holds native sources, for a plugin that
    /// ships no `plugin.yaml` to declare them (GitLab #884).
    ///
    /// Only consulted when there is no manifest. A manifest that says a plugin
    /// is aro-files-only is a statement of intent and is believed; silence is
    /// not a statement, and the loader reads these layouts regardless — a bare
    /// Swift package, a Cargo crate, loose `.swift` or C sources. Asking the
    /// filesystem the question the manifest did not answer keeps the builder
    /// and the loader agreeing about what a plugin is.
    static func directoryHoldsNativeSources(
        _ pluginDir: URL,
        sourcePluginsDir: URL,
        name: String
    ) -> Bool {
        let fm = FileManager.default
        let roots = [pluginDir, sourcePluginsDir.appendingPathComponent(name)]
        for root in roots {
            // A package or crate manifest is the strongest signal.
            for marker in ["Package.swift", "Cargo.toml", "CMakeLists.txt", "Makefile"]
            where fm.fileExists(atPath: root.appendingPathComponent(marker).path) {
                return true
            }
            // Otherwise, loose sources in the usual places.
            for sub in ["", "Sources", "src"] {
                let dir = sub.isEmpty ? root : root.appendingPathComponent(sub)
                guard let found = fm.enumerator(at: dir,
                                                includingPropertiesForKeys: nil,
                                                options: [.skipsHiddenFiles]) else { continue }
                for case let file as URL in found
                where ["swift", "c", "cc", "cpp", "m", "rs"].contains(file.pathExtension) {
                    return true
                }
            }
        }
        return false
    }

    static func manifestDeclaresNativePlugin(_ yaml: String) -> Bool {
        parseManifest(yaml)?.declaresNativePlugin ?? false
    }

    /// Decode a manifest for language routing, or `nil` if it cannot be read.
    ///
    /// The `try?` is deliberate and is the reason for the warning: a manifest
    /// this can't decode declares nothing we can act on, and the plugin is
    /// skipped. Failing the whole build over it would be worse — but so would
    /// skipping it in silence, which is what the substring checks effectively
    /// did for a manifest whose `provides:` block was malformed.
    private static func parseManifest(_ yaml: String) -> PluginManifest? {
        guard !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        do {
            // `decode`, not `parse`: routing asks what language the plugin is,
            // not whether its name obeys the package-name rule (GitLab #734).
            return try PluginManifest.decode(yaml: yaml)
        } catch {
            FileHandle.standardError.write(Data(
                "[PluginCompiler] Warning: plugin.yaml could not be read (\(error)); treating the plugin as declaring no code to link.\n".utf8))
            return nil
        }
    }

    /// Locate a Rust staticlib (lib*.a) inside cargo's target/release directory.
    static func findRustStaticLib(in dir: URL) -> URL? {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return contents.first { $0.pathExtension == "a" && $0.lastPathComponent.hasPrefix("lib") }
    }

    /// Run `cargo rustc --release --crate-type=staticlib` to produce a libfoo.a.
    /// Most ARO Rust plugins only declare `cdylib`, but static linking into the
    /// host binary needs a staticlib — we build it transparently rather than
    /// asking every plugin author to edit their Cargo.toml.
    static func produceRustStaticLib(at projectDir: URL, verbose: Bool, rustTarget: String? = nil) throws {
        // The candidate list moved to `Toolchain` (GitLab #733), which `aro
        // plugins rebuild` was already searching through a second, differently
        // ordered copy of its own.
        guard let cargoPath = Toolchain.find("cargo") else {
            throw StaticLibBuildError.cargoNotFound
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: cargoPath)
        process.arguments = ["rustc", "--release", "--crate-type=staticlib"]
            + (rustTarget.map { ["--target", $0] } ?? [])
        process.currentDirectoryURL = projectDir
        // rustc brings its own LLVM; ours must not be forced on it.
        process.environment = ToolchainEnvironment.forExternalToolchain()

        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = verbose ? FileHandle.standardOutput : FileHandle.nullDevice

        try process.run()
        process.waitUntilExit()

        if process.terminationStatus != 0 {
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let message = String(data: errorData, encoding: .utf8) ?? "unknown error"
            throw StaticLibBuildError.cargoFailed(message)
        }
    }

    enum StaticLibBuildError: Error, CustomStringConvertible {
        case cargoNotFound
        case cargoFailed(String)

        var description: String {
            switch self {
            case .cargoNotFound:
                return "cargo not found — install Rust to build Rust plugins, or set $CARGO"
            case .cargoFailed(let msg):
                return "cargo rustc --crate-type=staticlib failed: \(msg)"
            }
        }
    }
}

#endif  // !os(Windows)
