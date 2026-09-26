// ============================================================
// NativePluginHost.swift
// ARO Runtime - Native (C/C++/Rust) Plugin Host (ARO-0045)
// ============================================================

import Foundation

#if os(Windows)
import WinSDK
#endif

// MARK: - CPluginString (RAII wrapper)

/// RAII wrapper for C-allocated strings returned by plugin functions.
///
/// Ensures the string is freed when the wrapper goes out of scope, preventing
/// memory leaks even when exceptions are thrown between allocation and cleanup.
///
/// ```swift
/// let managed = CPluginString(ptr: resultPtr, freeFunc: freeFunc)
/// defer { managed.release() }
/// let json = managed.string
/// ```
struct CPluginString {
    let ptr: UnsafeMutablePointer<CChar>
    private let freeFunc: ((UnsafeMutablePointer<CChar>?) -> Void)?

    /// The C string as a Swift `String`.
    var string: String { String(cString: ptr) }

    init(ptr: UnsafeMutablePointer<CChar>, freeFunc: ((UnsafeMutablePointer<CChar>?) -> Void)?) {
        self.ptr = ptr
        self.freeFunc = freeFunc
    }

    /// Free the underlying C memory. Safe to call multiple times (no-op after first).
    func release() {
        freeFunc?(ptr)
    }
}

// MARK: - Native Plugin Host

/// Host for native plugins written in C, C++, or Rust
///
/// Native plugins communicate through a C ABI interface using JSON strings.
///
/// ## Memory Ownership
///
/// All `char*` pointers returned by plugin functions are **owned by the caller**.
/// The caller MUST free them via `aro_plugin_free()`. Conversely, pointers passed
/// INTO plugin functions (e.g., `action`, `input_json`) are borrowed — the plugin
/// must NOT free them.
///
/// The runtime uses `defer { freeFunc?(ptr) }` or `CPluginString` to guarantee
/// cleanup even when exceptions occur between allocation and use.
///
/// ## Required C Interface (ARO-0087)
/// ```c
/// // Get plugin info as JSON (name, version, actions[], qualifiers[], etc.)
/// // Ownership: caller must free the returned pointer via aro_plugin_free().
/// char* aro_plugin_info(void);
///
/// // Free memory allocated by the plugin (required for all returned char* pointers)
/// void aro_plugin_free(char* ptr);
/// ```
///
/// ## Optional C Interface
/// ```c
/// // Execute an action with JSON input, return JSON output
/// // Ownership: caller must free the returned pointer via aro_plugin_free().
/// char* aro_plugin_execute(const char* action, const char* input_json);
///
/// // Execute a qualifier transformation
/// // Ownership: caller must free the returned pointer via aro_plugin_free().
/// char* aro_plugin_qualifier(const char* name, const char* input_json);
///
/// // One-time initialization (DB connections, model loading, etc.)
/// void aro_plugin_init(void);
///
/// // Cleanup on unload (close connections, flush buffers, etc.)
/// void aro_plugin_shutdown(void);
///
/// // Event handler (called when subscribed events fire)
/// void aro_plugin_on_event(const char* event_type, const char* data_json);
///
/// // System object read
/// // Ownership: caller must free the returned pointer via aro_plugin_free().
/// char* aro_object_read(const char* identifier, const char* qualifier);
///
/// // System object write
/// // Ownership: caller must free the returned pointer via aro_plugin_free().
/// char* aro_object_write(const char* identifier, const char* qualifier, const char* value_json);
///
/// // System object list
/// // Ownership: caller must free the returned pointer via aro_plugin_free().
/// char* aro_object_list(const char* pattern);
/// ```
///
/// Sendable-safety: the mutable stored properties (`libraryHandle`,
/// `pluginInfo`, `registry`, `actionDescriptors`, the resolved C function
/// pointers, `eventSubscriptions`, `systemObjects`) are all populated during the
/// one-time setup phase — `init` / `loadLibrary` / `loadPluginInfo`, called
/// before the host is registered and invoked — and are only read during
/// `execute` / `executeQualifier`. There is no post-load mutation path, so the
/// concurrent readers of a loaded host never race a writer. The type is
/// `@unchecked Sendable` because it stores non-Sendable C function pointers and
/// raw handles that the compiler cannot reason about.
///
/// Caveat (documented, not enforced): the shared `encoder`/`decoder` below are
/// reference types reused across calls; correctness relies on a given host
/// instance not being invoked concurrently. See their declaration.
public final class NativePluginHost: @unchecked Sendable, PluginHostProtocol {
    /// Plugin name
    public let pluginName: String

    /// Qualifier namespace (handler name from plugin.yaml)
    ///
    /// Used as the prefix when registering qualifiers (e.g., "collections.reverse")
    /// and actions (e.g., "greeting.greet"). Nil when no explicit handler is set.
    public let qualifierNamespace: String?

    /// Path to the plugin
    public let pluginPath: URL

    /// Loaded library handle
    private var libraryHandle: UnsafeMutableRawPointer?

    /// Plugin info
    private var pluginInfo: NativePluginInfo?

    /// Shared action/verb/metadata/qualifier storage (#324).
    ///
    /// Replaces the former bespoke `actions` (descriptor dict), `actionVerbs`
    /// (name→verbs dict), and `qualifierRegistrations` (array). Populated via
    /// `registry.registerAction` (Native keeps a name→verbs map). The `execute`
    /// snake_case fallback reads `registry.verbsByName`.
    private var registry = PluginActionRegistry()

    /// Descriptors carry the plugin schema (input/output) alongside the metadata
    /// the registry tracks. Keyed by canonical action name, one per
    /// `registry.actionNames` entry.
    private var actionDescriptors: [String: NativeActionDescriptor] = [:]

    // MARK: - Function Types (using raw pointers for C ABI compatibility)

    typealias PluginInfoFunc = @convention(c) () -> UnsafeMutablePointer<CChar>?
    typealias ExecuteFunc = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    typealias FreeFunc = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    typealias QualifierFunc = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    typealias InitFunc = @convention(c) () -> Void
    typealias ShutdownFunc = @convention(c) () -> Void
    typealias OnEventFunc = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Void
    typealias ObjectReadFunc = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    typealias ObjectWriteFunc = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    typealias ObjectListFunc = @convention(c) (UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    typealias InvokeFunc = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    typealias SetInvokeFunc = @convention(c) (InvokeFunc?) -> Void

    private var executeFunc: ExecuteFunc?
    private var freeFunc: FreeFunc?
    private var qualifierFunc: QualifierFunc?
    private var initFunc: InitFunc?
    private var shutdownFunc: ShutdownFunc?
    private var onEventFunc: OnEventFunc?
    private var objectReadFunc: ObjectReadFunc?
    private var objectWriteFunc: ObjectWriteFunc?
    private var objectListFunc: ObjectListFunc?

    /// Event subscriptions from plugin info
    private var eventSubscriptions: [String] = []

    /// System objects declared by this plugin
    private var systemObjects: [SystemObjectDescriptor] = []

    /// Invoke callback: set by the runtime so plugins can call ARO feature sets
    ///
    /// Sendable-safety: installed exactly once via `setInvokeCallback` at runtime
    /// bootstrap, before any plugin executes, and only read afterward (the
    /// `execute` snake_case path reads it). Write-once / read-only, so no locking
    /// is required.
    private nonisolated(unsafe) static var invokeCallback: ((_ featureSet: String, _ inputJSON: String) -> String)?

    /// Qualifier registrations from this plugin.
    ///
    /// Required by `PluginHostProtocol`; backed by the shared registry so the
    /// default `registerQualifiers`/`unloadFromRegistries` implementations
    /// mutate the same storage as the rest of the action metadata.
    public var qualifierRegistrations: [QualifierRegistration] {
        get { registry.qualifierRegistrations }
        set { registry.qualifierRegistrations = newValue }
    }

    /// Reused encoder/decoder.
    ///
    /// Sendable-safety: `JSONEncoder`/`JSONDecoder` are reference types. Reusing a
    /// single instance is sound only while calls into a given host are not
    /// concurrent — which holds because a host is loaded once and its
    /// `execute`/`executeQualifier` are driven serially per action statement.
    /// This is an assumption on the caller, NOT enforced here; if plugin
    /// invocation ever becomes concurrent per-host these must move behind a lock
    /// or become per-call locals. Tracked in the #314 audit.
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    // MARK: - Initialization

    /// Initialize with a plugin path and configuration
    public init(
        pluginPath: URL,
        pluginName: String,
        config: UnifiedProvideEntry,
        qualifierNamespace: String? = nil
    ) throws {
        self.pluginName = pluginName
        self.qualifierNamespace = qualifierNamespace
        self.pluginPath = pluginPath

        // Find and load the library
        try loadLibrary(config: config)

        // Load plugin info
        try loadPluginInfo()
    }

    /// Initialize from statically-linked function pointers (no dlopen).
    ///
    /// Used by compiled binaries where plugin object files are linked directly
    /// into the executable. The function pointers point to renamed symbols
    /// (e.g., `aro_static_GreetingService__aro_plugin_info`).
    public init(
        pluginName: String,
        qualifierNamespace: String?,
        infoFunc: UnsafeRawPointer?,
        executeFunc: UnsafeRawPointer?,
        freeFunc: UnsafeRawPointer?,
        qualifierFunc: UnsafeRawPointer?,
        initFuncPtr: UnsafeRawPointer?,
        shutdownFunc: UnsafeRawPointer?
    ) throws {
        self.pluginName = pluginName
        self.qualifierNamespace = qualifierNamespace
        self.pluginPath = URL(fileURLWithPath: "/static/\(pluginName)")
        self.libraryHandle = nil  // No dynamic library

        // Cast raw pointers to typed function pointers
        if let ptr = executeFunc {
            self.executeFunc = unsafeBitCast(ptr, to: ExecuteFunc.self)
        }
        if let ptr = freeFunc {
            self.freeFunc = unsafeBitCast(ptr, to: FreeFunc.self)
        }
        if let ptr = qualifierFunc {
            self.qualifierFunc = unsafeBitCast(ptr, to: QualifierFunc.self)
        }
        if let ptr = initFuncPtr {
            self.initFunc = unsafeBitCast(ptr, to: InitFunc.self)
        }
        if let ptr = shutdownFunc {
            self.shutdownFunc = unsafeBitCast(ptr, to: ShutdownFunc.self)
        }

        // Call aro_plugin_register equivalent (init lifecycle) if present
        self.initFunc?()

        // Load plugin info from the info function
        guard let infoPtr = infoFunc else {
            throw NativePluginError.missingFunction(pluginName, function: "aro_plugin_info")
        }
        let typedInfoFunc = unsafeBitCast(infoPtr, to: PluginInfoFunc.self)
        if let resultPtr = typedInfoFunc() {
            defer { self.freeFunc?(resultPtr) }
            let infoJSON = String(cString: resultPtr)
            parsePluginInfo(json: infoJSON)
        }

        if pluginInfo == nil {
            pluginInfo = NativePluginInfo(
                name: pluginName,
                version: "1.0.0",
                language: "native",
                actions: []
            )
        }
    }

    // MARK: - Library Loading

    private func loadLibrary(config: UnifiedProvideEntry) throws {
        // GitLab #618 — ask whether this binary may load a plugin shared
        // object, not whether the loader happens to answer right now. The
        // answer was fixed when the binary was linked, and `DynamicLoading`
        // holds what the build recorded. Checked before the compile fallback
        // below, so we don't spend a `swift build` producing something that
        // could never be loaded.
        guard DynamicLoading.canLoadPlugin(ofType: config.type) else {
            throw NativePluginError.dynamicLoadingUnavailable(
                pluginName,
                message: DynamicLoading.unavailableReason(plugin: pluginName, pluginType: config.type)
            )
        }

        // Determine library path
        var libraryPath: URL?

        #if os(Windows)
        let ext = "dll"
        #elseif os(Linux)
        let ext = "so"
        #else
        let ext = "dylib"
        #endif

        if let output = config.build?.output {
            // Output path may be relative to plugin root or to the path
            // Try both: relative to pluginPath and relative to parent (plugin root)
            let pluginRoot = pluginPath.deletingLastPathComponent()
            let candidates = [
                pluginPath.appendingPathComponent(output),
                pluginRoot.appendingPathComponent(output),
            ]

            libraryPath = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) })
        } else {
            // Try common patterns (pluginPath is typically the Sources/ subdirectory)
            let pluginRoot = pluginPath.deletingLastPathComponent()
            var candidates = [
                pluginPath.appendingPathComponent("lib\(pluginName).\(ext)"),
                pluginPath.appendingPathComponent("\(pluginName).\(ext)"),
                pluginPath.appendingPathComponent("target/release/lib\(pluginName).\(ext)"),  // Rust
            ]

            // Also check SPM build output (for Package.swift-based plugins).
            // The library may live under .build/<triple>/release/ in the plugin root.
            let spmBuildDir = pluginRoot.appendingPathComponent(".build")
            if FileManager.default.fileExists(atPath: spmBuildDir.path) {
                // Try .build/release/ first (simple SPM layout)
                let releaseDir = spmBuildDir.appendingPathComponent("release")
                candidates.append(releaseDir.appendingPathComponent("lib\(pluginName).\(ext)"))
                candidates.append(releaseDir.appendingPathComponent("\(pluginName).\(ext)"))

                // Search arch-specific dirs: .build/<triple>/release/
                if let buildContents = try? FileManager.default.contentsOfDirectory(
                    at: spmBuildDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
                ) {
                    for dir in buildContents where dir.lastPathComponent.contains("-") && dir.lastPathComponent != "checkouts" {
                        let archRelease = dir.appendingPathComponent("release")
                        // Look for any dynamic library matching the extension
                        if let libs = try? FileManager.default.contentsOfDirectory(
                            at: archRelease, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                        ) {
                            for lib in libs where lib.pathExtension == ext {
                                candidates.append(lib)
                            }
                        }
                    }
                }
            }

            libraryPath = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) })
        }

        // If library not found, try to compile it
        if libraryPath == nil {
            AROLogger.debug("No pre-built library found for \(pluginName), attempting compilation...", subsystem: "plugins")
            do {
                libraryPath = try compileNativePlugin(config: config, ext: ext)
            } catch let NativePluginError.compilationFailed(name, message) {
                throw ActionError.runtimeError("Plugin '\(name)' failed to compile: \(message)")
            }
        }

        guard let libraryPath = libraryPath else {
            AROLogger.debug("Failed to find or compile library for \(pluginName)", subsystem: "plugins")
            throw NativePluginError.libraryNotFound(pluginName)
        }

        // Load the library
        #if os(Windows)
        let handle = libraryPath.path.withCString(encodedAs: UTF16.self) { LoadLibraryW($0) }
        guard let handle = handle else {
            throw NativePluginError.loadFailed(pluginName, message: "LoadLibraryW failed")
        }
        libraryHandle = UnsafeMutableRawPointer(handle)
        #else
        // On Linux, Swift-built .so files can crash the dynamic linker with RTLD_NOW
        // due to TLS exhaustion.  Use RTLD_LAZY | RTLD_GLOBAL so symbol resolution is
        // deferred and the plugin can share the host process's Swift runtime.
        #if os(Linux)
        let dlopenFlags = RTLD_LAZY | RTLD_GLOBAL
        #else
        let dlopenFlags = RTLD_NOW | RTLD_LOCAL
        #endif

        #if os(Linux)
        // Pre-load dependency libraries (e.g. AROPluginSDK, AROPluginKit) from the same
        // directory with RTLD_GLOBAL so their symbols merge with the host process's Swift
        // runtime. Without this, Swift-built plugins crash on Linux (TLS exhaustion).
        let libDir = libraryPath.deletingLastPathComponent()
        if let siblings = try? FileManager.default.contentsOfDirectory(
            at: libDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) {
            for dep in siblings where dep.pathExtension == ext && dep != libraryPath {
                _ = dlopen(dep.path, Int32(dlopenFlags))
            }
        }
        #endif

        guard let handle = dlopen(libraryPath.path, Int32(dlopenFlags)) else {
            let error = String(cString: dlerror())
            // The "this binary cannot load plugins at all" case (GitLab #459)
            // is answered at the top of loadLibrary now, from what the build
            // recorded rather than from a probe (GitLab #618) — so by the time
            // a dlopen gets here, loading was permitted and the loader's own
            // message is the informative one.
            throw NativePluginError.loadFailed(pluginName, message: error)
        }
        libraryHandle = handle
        #endif
    }

    /// Compile native plugin from source if library doesn't exist
    private func compileNativePlugin(config: UnifiedProvideEntry, ext: String) throws -> URL? {
        // Check for Cargo.toml (Rust plugin) - check current path and parent
        let cargoTomlCandidates = [
            pluginPath.appendingPathComponent("Cargo.toml"),
            pluginPath.deletingLastPathComponent().appendingPathComponent("Cargo.toml"),
        ]

        if let cargoToml = cargoTomlCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            AROLogger.debug("Found Cargo.toml at \(cargoToml.path), compiling Rust plugin: \(pluginName)", subsystem: "plugins")
            let rustProjectDir = cargoToml.deletingLastPathComponent()
            return try compileRustPlugin(projectDir: rustProjectDir, ext: ext)
        }

        // Check for Package.swift (Swift Package plugin with dependencies)
        let packageSwift = pluginPath.appendingPathComponent("Package.swift")
        if FileManager.default.fileExists(atPath: packageSwift.path) {
            AROLogger.debug("Found Package.swift, compiling Swift package plugin: \(pluginName)", subsystem: "plugins")
            let outputPath = pluginPath.appendingPathComponent("lib\(pluginName).\(ext)")
            try compileSwiftPackagePlugin(packageDir: pluginPath, output: outputPath, ext: ext)
            return outputPath
        }

        // Check for C source files (in src/ or plugin root)
        var cFiles = findSourceFiles(withExtension: "c")
        let srcDir = pluginPath.appendingPathComponent("src")
        if cFiles.isEmpty, FileManager.default.fileExists(atPath: srcDir.path) {
            let srcContents = (try? FileManager.default.contentsOfDirectory(
                at: srcDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )) ?? []
            cFiles = srcContents.filter { $0.pathExtension == "c" }
        }
        if !cFiles.isEmpty {
            let outputPath = pluginPath.appendingPathComponent("\(pluginName).\(ext)")
            try compileCPlugin(sources: cFiles, output: outputPath)
            return outputPath
        }

        // Check for Swift source files — try standalone swiftc first (fast, produces a simple
        // C-ABI .so that loads safely via dlopen on all platforms).
        let swiftFiles = findSourceFiles(withExtension: "swift")
        if !swiftFiles.isEmpty {
            AROLogger.debug("Found Swift files: \(swiftFiles.map { $0.lastPathComponent })", subsystem: "plugins")
            let outputPath = pluginPath.appendingPathComponent("lib\(pluginName).\(ext)")
            do {
                try compileSwiftPlugin(sources: swiftFiles, output: outputPath)
                return outputPath
            } catch {
                AROLogger.debug("Standalone swiftc failed (\(error)), trying Package.swift...", subsystem: "plugins")
                // Clean up partial output so SPM doesn't complain about unhandled files
                try? FileManager.default.removeItem(at: outputPath)
            }
        }

        // Fallback: check for Package.swift (Swift package plugin with SPM dependencies)
        let packageSwiftCandidates = [
            pluginPath.appendingPathComponent("Package.swift"),
            pluginPath.deletingLastPathComponent().appendingPathComponent("Package.swift"),
        ]

        if let packageSwift = packageSwiftCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            let packageDir = packageSwift.deletingLastPathComponent()
            AROLogger.debug("Found Package.swift at \(packageSwift.path), building Swift package plugin: \(pluginName)", subsystem: "plugins")
            return try compileSwiftPackagePlugin(packageDir: packageDir, ext: ext)
        }

        AROLogger.debug("No compilable sources found for plugin: \(pluginName)", subsystem: "plugins")
        return nil
    }

    /// Compile Swift source files to a dynamic library
    private func compileSwiftPlugin(sources: [URL], output: URL) throws {
        // Find swiftc
        // Check SWIFTC environment variable first
        var swiftcPath: String? = nil
        if let swiftcEnv = ProcessInfo.processInfo.environment["SWIFTC"],
           !swiftcEnv.isEmpty,
           FileManager.default.isExecutableFile(atPath: swiftcEnv) {
            swiftcPath = swiftcEnv
        }

        // Try 'which swiftc' to find swiftc in PATH
        if swiftcPath == nil {
            let whichProcess = Process()
            whichProcess.executableURL = URL(fileURLWithPath: "/usr/bin/which")
            whichProcess.arguments = ["swiftc"]
            let pipe = Pipe()
            whichProcess.standardOutput = pipe
            whichProcess.standardError = FileHandle.nullDevice
            if let _ = try? whichProcess.run() {
                whichProcess.waitUntilExit()
                if whichProcess.terminationStatus == 0,
                   let path = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                       .trimmingCharacters(in: .whitespacesAndNewlines),
                   !path.isEmpty {
                    swiftcPath = path
                }
            }
        }

        // Fall back to common installation paths
        if swiftcPath == nil {
            let commonPaths = [
                "/usr/bin/swiftc",
                "/usr/share/swift/usr/bin/swiftc",  // CI Docker image path
                "/opt/swift/usr/bin/swiftc",
                "/opt/homebrew/bin/swiftc",
                "/usr/local/bin/swiftc",
            ]
            swiftcPath = commonPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        }

        guard let swiftcPath = swiftcPath else {
            throw NativePluginError.compilationFailed(pluginName, message: "swiftc not found")
        }

        AROLogger.debug("Compiling Swift plugin with \(swiftcPath)", subsystem: "plugins")

        var args: [String] = []
        args.append(contentsOf: sources.map { $0.path })
        args.append("-emit-library")
        args.append("-o")
        args.append(output.path)

        // Add optimization for release, debug info for debug
        #if DEBUG
        args.append("-g")
        #else
        args.append("-O")
        #endif

        let process = Process()
        process.executableURL = URL(fileURLWithPath: swiftcPath)
        process.arguments = args

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        try process.run()
        process.waitUntilExit()

        if process.terminationStatus != 0 {
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let errorMessage = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            AROLogger.debug("Swift compilation failed: \(errorMessage)", subsystem: "plugins")
            throw NativePluginError.compilationFailed(pluginName, message: "swiftc failed: \(errorMessage)")
        }

        AROLogger.debug("Swift plugin compiled to: \(output.path)", subsystem: "plugins")
    }

    /// Compile Swift plugin using Package.swift (swift build)
    private func compileSwiftPackagePlugin(packageDir: URL, ext: String) throws -> URL? {
        // Find swift executable
        var swiftPath: String? = nil
        if let swiftEnv = ProcessInfo.processInfo.environment["SWIFT_PATH"],
           !swiftEnv.isEmpty,
           FileManager.default.isExecutableFile(atPath: swiftEnv) {
            swiftPath = swiftEnv
        }

        if swiftPath == nil {
            let whichProcess = Process()
            whichProcess.executableURL = URL(fileURLWithPath: "/usr/bin/which")
            whichProcess.arguments = ["swift"]
            let pipe = Pipe()
            whichProcess.standardOutput = pipe
            whichProcess.standardError = FileHandle.nullDevice
            if let _ = try? whichProcess.run() {
                whichProcess.waitUntilExit()
                if whichProcess.terminationStatus == 0,
                   let path = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                       .trimmingCharacters(in: .whitespacesAndNewlines),
                   !path.isEmpty {
                    swiftPath = path
                }
            }
        }

        if swiftPath == nil {
            let commonPaths = [
                "/usr/bin/swift",
                "/usr/share/swift/usr/bin/swift",
                "/opt/swift/usr/bin/swift",
                "/opt/homebrew/bin/swift",
                "/usr/local/bin/swift",
            ]
            swiftPath = commonPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        }

        guard let swiftPath = swiftPath else {
            throw NativePluginError.compilationFailed(pluginName, message: "swift not found")
        }

        AROLogger.debug("Building Swift package plugin with \(swiftPath) in \(packageDir.path)", subsystem: "plugins")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: swiftPath)
        process.arguments = ["build", "-c", "release"]
        process.currentDirectoryURL = packageDir

        // Capture both stdout and stderr so we can report the full error on failure.
        let outPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errorPipe

        // GitLab #826: compiling a plugin at load time can take minutes on a
        // first run (dependency resolution, network fetches). Say so.
        let progress = PluginBuildProgress.started(plugin: pluginName, command: "swift build -c release")
        try process.run()
        process.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()

        if process.terminationStatus != 0 {
            PluginBuildProgress.failed(progress)
            let stderrStr = String(data: errorData, encoding: .utf8) ?? ""
            let stdoutStr = String(data: outData, encoding: .utf8) ?? ""
            let combined = [stderrStr, stdoutStr].filter { !$0.isEmpty }.joined(separator: "\n")
            let errorMessage = combined.isEmpty ? "exit code \(process.terminationStatus), reason: \(process.terminationReason.rawValue)" : combined
            AROLogger.debug("Swift package build failed: \(errorMessage)", subsystem: "plugins")
            throw NativePluginError.compilationFailed(pluginName, message: "swift build failed: \(errorMessage)")
        }
        PluginBuildProgress.finished(progress)

        // Use `swift build --show-bin-path` to find the actual output directory
        // (on Linux this may be .build/x86_64-unknown-linux-gnu/release/ rather than .build/release/)
        var binDir: URL? = nil
        let binPathProcess = Process()
        binPathProcess.executableURL = URL(fileURLWithPath: swiftPath)
        binPathProcess.arguments = ["build", "-c", "release", "--show-bin-path"]
        binPathProcess.currentDirectoryURL = packageDir
        let binPathPipe = Pipe()
        binPathProcess.standardOutput = binPathPipe
        binPathProcess.standardError = FileHandle.nullDevice
        if let _ = try? binPathProcess.run() {
            binPathProcess.waitUntilExit()
            if binPathProcess.terminationStatus == 0,
               let path = String(data: binPathPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                   .trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty {
                binDir = URL(fileURLWithPath: path)
            }
        }

        // Fallback to .build/release/ if --show-bin-path didn't work
        let searchDirs = [
            binDir,
            packageDir.appendingPathComponent(".build/release"),
        ].compactMap { $0 }

        for releaseDir in searchDirs {
            guard let contents = try? FileManager.default.contentsOfDirectory(
                at: releaseDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            let libFiles = contents.filter { $0.pathExtension == ext }
            if let lib = libFiles.first(where: { $0.lastPathComponent.lowercased().contains(pluginName.lowercased().replacingOccurrences(of: "-", with: "")) }) ?? libFiles.first {
                // Return the library in-place from the build directory.
                // Do NOT copy it out — the RPATH in the .so references sibling
                // dependencies (e.g. AROPluginKit) that live in the same build dir.
                // Copying breaks those references and causes dlopen to crash.
                AROLogger.debug("Swift package plugin built: \(lib.path)", subsystem: "plugins")
                return lib
            }
        }

        AROLogger.debug("Swift package built but no dynamic library found", subsystem: "plugins")
        return nil
    }

    /// Compile Rust plugin using cargo
    private func compileRustPlugin(projectDir: URL, ext: String) throws -> URL? {
        // Find cargo executable
        let cargoPaths = [
            "\(FileManager.default.homeDirectoryForCurrentUser.path)/.cargo/bin/cargo",
            "/root/.cargo/bin/cargo",
            "/opt/homebrew/bin/cargo",  // Homebrew on Apple Silicon
            "/usr/local/bin/cargo",     // Homebrew on Intel Mac / Linux
            "/usr/bin/cargo",
        ]

        AROLogger.debug("Looking for cargo in: \(cargoPaths)", subsystem: "plugins")

        guard let cargoPath = cargoPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            AROLogger.debug("Cargo not found!", subsystem: "plugins")
            throw NativePluginError.compilationFailed(pluginName, message: "Cargo not found. Install Rust to compile this plugin.")
        }

        AROLogger.debug("Using cargo at: \(cargoPath)", subsystem: "plugins")
        AROLogger.debug("Building in: \(projectDir.path)", subsystem: "plugins")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: cargoPath)
        process.arguments = ["build", "--release"]
        process.currentDirectoryURL = projectDir
        // rustc brings its own LLVM; ours must not be forced on it.
        process.environment = ToolchainEnvironment.forExternalToolchain()

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let progress = PluginBuildProgress.started(plugin: pluginName, command: "cargo build --release")
        try process.run()
        process.waitUntilExit()

        if process.terminationStatus != 0 {
            PluginBuildProgress.failed(progress)
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let errorMessage = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            AROLogger.debug("Cargo build failed: \(errorMessage)", subsystem: "plugins")
            throw NativePluginError.compilationFailed(pluginName, message: "Cargo build failed: \(errorMessage)")
        }
        PluginBuildProgress.finished(progress)

        AROLogger.debug("Cargo build succeeded", subsystem: "plugins")

        // Find the built library in target/release
        let targetDir = projectDir.appendingPathComponent("target/release")
        AROLogger.debug("Looking for library in: \(targetDir.path) with extension: \(ext)", subsystem: "plugins")

        // Look for library file (lib*.dylib on macOS, lib*.so on Linux)
        if let contents = try? FileManager.default.contentsOfDirectory(at: targetDir, includingPropertiesForKeys: nil) {
            AROLogger.debug("Files in target/release: \(contents.map { $0.lastPathComponent })", subsystem: "plugins")
            // Find lib*.dylib or lib*.so
            if let lib = contents.first(where: { $0.pathExtension == ext && $0.lastPathComponent.hasPrefix("lib") }) {
                AROLogger.debug("Found library: \(lib.path)", subsystem: "plugins")
                return lib
            }
        }

        let errorMessage = "Library not found in '\(targetDir.path)' after successful cargo build"
        AROLogger.debug("\(errorMessage)", subsystem: "plugins")
        throw NativePluginError.compilationFailed(pluginName, message: errorMessage)
    }

    /// Find source files with a given extension in the plugin path
    private func findSourceFiles(withExtension ext: String) -> [URL] {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: pluginPath,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return contents.filter { $0.pathExtension == ext }
    }

    /// Compile a Swift Package plugin using `swift build`, copying the result to `output`.
    ///
    /// Delegates to the returning variant and copies the built library.
    private func compileSwiftPackagePlugin(packageDir: URL, output: URL, ext: String) throws {
        guard let builtLib = try compileSwiftPackagePlugin(packageDir: packageDir, ext: ext) else {
            let buildDir = packageDir.appendingPathComponent(".build")
            throw NativePluginError.compilationFailed(pluginName, message: "Built library not found in \(buildDir.path)")
        }
        if FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.removeItem(at: output)
        }
        try FileManager.default.copyItem(at: builtLib, to: output)
        AROLogger.debug("Swift package plugin copied to: \(output.path)", subsystem: "plugins")
    }

    /// Compile C source files to a dynamic library
    private func compileCPlugin(sources: [URL], output: URL) throws {
        // Find clang/gcc
        let compiler: String
        let clangCandidates = [
            "/usr/bin/clang",
            "/usr/share/swift/usr/bin/clang",
        ]
        if let found = clangCandidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            compiler = found
        } else if FileManager.default.fileExists(atPath: "/usr/bin/gcc") {
            compiler = "/usr/bin/gcc"
        } else {
            throw NativePluginError.compilationFailed(pluginName, message: "C compiler not found")
        }

        var args = [compiler]
        args.append(contentsOf: sources.map { $0.path })
        args.append("-shared")
        args.append("-fPIC")
        args.append("-o")
        args.append(output.path)

        // Add include paths: check for include/ directory in plugin root (parent of source path)
        let pluginRoot = pluginPath.deletingLastPathComponent()
        let includeDir = pluginRoot.appendingPathComponent("include")
        if FileManager.default.fileExists(atPath: includeDir.path) {
            args.append("-I\(includeDir.path)")
        }
        // Also check for include/ in the source directory itself
        let localIncludeDir = pluginPath.appendingPathComponent("include")
        if FileManager.default.fileExists(atPath: localIncludeDir.path) {
            args.append("-I\(localIncludeDir.path)")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())

        let errorPipe = Pipe()
        process.standardError = errorPipe

        // `firstRun: false` — one clang invocation, no dependency resolution,
        // no network. Announced anyway, because silence during any compile is
        // what made the SQLite case read as a hang (GitLab #826).
        let progress = PluginBuildProgress.started(
            plugin: pluginName, command: "cc -shared", firstRun: false)

        try process.run()
        process.waitUntilExit()

        if process.terminationStatus != 0 {
            PluginBuildProgress.failed(progress)
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let errorMessage = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            throw NativePluginError.compilationFailed(pluginName, message: errorMessage)
        }
        PluginBuildProgress.finished(progress)
    }

    /// Resolve a symbol from the loaded library handle
    private func resolveSymbol(_ name: String) -> UnsafeMutableRawPointer? {
        guard let handle = libraryHandle else { return nil }
        #if os(Windows)
        let hmodule = unsafeBitCast(handle, to: HMODULE.self)
        return GetProcAddress(hmodule, name).map { UnsafeMutableRawPointer($0) }
        #else
        return dlsym(handle, name)
        #endif
    }

    private func loadPluginInfo() throws {
        guard libraryHandle != nil else {
            throw NativePluginError.notLoaded(pluginName)
        }

        // --- Required: aro_plugin_info ---
        guard let infoSymbol = resolveSymbol("aro_plugin_info") else {
            throw NativePluginError.missingFunction(pluginName, function: "aro_plugin_info")
        }
        let infoFunc = unsafeBitCast(infoSymbol, to: PluginInfoFunc.self)

        // --- Required: aro_plugin_free ---
        if let freeSymbol = resolveSymbol("aro_plugin_free") {
            freeFunc = unsafeBitCast(freeSymbol, to: FreeFunc.self)
        }

        // --- Optional: aro_plugin_execute (only needed if plugin provides actions/services) ---
        if let execSymbol = resolveSymbol("aro_plugin_execute") {
            executeFunc = unsafeBitCast(execSymbol, to: ExecuteFunc.self)
        }

        // --- Optional: aro_plugin_qualifier ---
        if let qualifierSymbol = resolveSymbol("aro_plugin_qualifier") {
            qualifierFunc = unsafeBitCast(qualifierSymbol, to: QualifierFunc.self)
            AROLogger.debug("Found aro_plugin_qualifier in \(pluginName)", subsystem: "plugins")
        }

        // --- Optional: aro_plugin_init (lifecycle) ---
        if let initSymbol = resolveSymbol("aro_plugin_init") {
            initFunc = unsafeBitCast(initSymbol, to: InitFunc.self)
        }

        // --- Optional: aro_plugin_shutdown (lifecycle) ---
        if let shutdownSymbol = resolveSymbol("aro_plugin_shutdown") {
            shutdownFunc = unsafeBitCast(shutdownSymbol, to: ShutdownFunc.self)
        }

        // --- Optional: aro_plugin_on_event ---
        if let eventSymbol = resolveSymbol("aro_plugin_on_event") {
            onEventFunc = unsafeBitCast(eventSymbol, to: OnEventFunc.self)
            AROLogger.debug("Found aro_plugin_on_event in \(pluginName)", subsystem: "plugins")
        }

        // --- Optional: system object functions ---
        if let readSymbol = resolveSymbol("aro_object_read") {
            objectReadFunc = unsafeBitCast(readSymbol, to: ObjectReadFunc.self)
        }
        if let writeSymbol = resolveSymbol("aro_object_write") {
            objectWriteFunc = unsafeBitCast(writeSymbol, to: ObjectWriteFunc.self)
        }
        if let listSymbol = resolveSymbol("aro_object_list") {
            objectListFunc = unsafeBitCast(listSymbol, to: ObjectListFunc.self)
        }

        // --- Optional: aro_plugin_set_invoke (for plugin-to-runtime invocation) ---
        if let setInvokeSymbol = resolveSymbol("aro_plugin_set_invoke") {
            let setInvokeFn = unsafeBitCast(setInvokeSymbol, to: SetInvokeFunc.self)
            // Pass the invoke callback if one has been registered by the runtime
            if NativePluginHost.invokeCallback != nil {
                // Ownership: the returned strdup'd pointer is owned by the plugin.
                // The plugin MUST free it via aro_plugin_free() or free().
                // This follows the same convention as aro_plugin_execute return values.
                let callback: InvokeFunc = { featureSetPtr, inputPtr in
                    guard let invoke = NativePluginHost.invokeCallback else { return nil }
                    let featureSet = String(cString: featureSetPtr)
                    let inputJSON = String(cString: inputPtr)
                    let resultJSON = invoke(featureSet, inputJSON)
                    // strdup: ownership transfers to the plugin (caller must free)
                    return resultJSON.withCString { strdup($0) }
                }
                setInvokeFn(callback)
                AROLogger.debug("Passed invoke callback to \(pluginName)", subsystem: "plugins")
            }
        }

        // ARO-0087: Call aro_plugin_register (if exported) to trigger plugin's
        // file-scope initialization before querying aro_plugin_info.
        // Swift SDK plugins need this because file-scope let is lazy.
        if let registerSymbol = resolveSymbol("aro_plugin_register") {
            let registerFn = unsafeBitCast(registerSymbol, to: InitFunc.self)
            registerFn()
            AROLogger.debug("Called aro_plugin_register for \(pluginName)", subsystem: "plugins")
        }

        // Load and parse plugin info JSON
        if let infoPtr = infoFunc() {
            defer { freeFunc?(infoPtr) }
            let infoJSON = String(cString: infoPtr)
            parsePluginInfo(json: infoJSON)
        }

        // If no info was loaded, use defaults
        if pluginInfo == nil {
            pluginInfo = NativePluginInfo(
                name: pluginName,
                version: "1.0.0",
                language: "native",
                actions: []
            )
        }

        // Call init lifecycle hook after everything is loaded
        initFunc?()
    }

    private func parsePluginInfo(json: String) {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        let name = dict["name"] as? String ?? pluginName
        let version = dict["version"] as? String ?? "1.0.0"
        let language = dict["language"] as? String ?? "native"

        // Parse actions using shared helper (supports both flat and structured formats)
        // The metadata-aware variant also pulls role/prepositions/description so
        // the catalog can serve completion/hover for plugin verbs.
        let parsedActions = PluginInfoParser.parseActionListWithMetadata(from: dict)
        let actionNames = parsedActions.names
        let verbsMap = parsedActions.verbsMap
        let actionMetadata = parsedActions.metadataMap

        // Parse qualifiers using shared helper
        let qualifierDescriptors = Self.parseQualifierDescriptors(from: dict)

        // Parse services (declared in plugin info, routed through aro_plugin_execute)
        var serviceDescriptors: [NativeServiceDescriptor] = []
        if let serviceObjects = dict["services"] as? [[String: Any]] {
            for serviceObj in serviceObjects {
                if let serviceName = serviceObj["name"] as? String {
                    let methods = serviceObj["methods"] as? [String] ?? []
                    serviceDescriptors.append(NativeServiceDescriptor(
                        name: serviceName,
                        methods: methods
                    ))
                }
            }
        }

        // Parse event subscriptions
        if let events = dict["events"] as? [String: Any] {
            if let subscribes = events["subscribes"] as? [String] {
                eventSubscriptions = subscribes
            }
        }

        // Parse system objects (GitLab #556 — see parseSystemObjects for why
        // both `identifier` and `name` are accepted).
        systemObjects = PluginInfoParser.parseSystemObjects(from: dict)

        // Parse deprecations
        var deprecationList: [DeprecationDescriptor] = []
        if let deprecations = dict["deprecations"] as? [[String: Any]] {
            for dep in deprecations {
                if let feature = dep["feature"] as? String {
                    deprecationList.append(DeprecationDescriptor(
                        feature: feature,
                        message: dep["message"] as? String ?? "",
                        since: dep["since"] as? String,
                        removeIn: dep["remove_in"] as? String
                    ))
                }
            }
        }

        pluginInfo = NativePluginInfo(
            name: name,
            version: version,
            language: language,
            actions: actionNames,
            verbsMap: verbsMap,
            qualifiers: qualifierDescriptors,
            services: serviceDescriptors,
            deprecations: deprecationList,
            // Both spellings, because the SDKs disagree: the Python
            // decorator writes `handle`, the C macro writes `handler`.
            declaredHandle: (dict["handle"] as? String)
                ?? (dict["handler"] as? String)
        )

        // Create action descriptors. Stamp the namespace handle onto every entry
        // so `registerActions()` can register a uniform `PluginActionMetadata`
        // even though `parseActionListWithMetadata` itself doesn't know the
        // namespace (that comes from plugin.yaml, not aro_plugin_info JSON).
        for actionName in actionNames {
            let baseMeta = actionMetadata[actionName]
            let meta = baseMeta.map {
                ActionRegistry.PluginActionMetadata(
                    role: $0.role,
                    prepositions: $0.prepositions,
                    description: $0.description,
                    handle: qualifierNamespace,
                    since: $0.since
                )
            }
            actionDescriptors[actionName] = NativeActionDescriptor(
                name: actionName,
                inputSchema: nil,
                outputSchema: nil,
                metadata: meta
            )
            // Register with the shared registry (#324). Keep the verb list so
            // `execute` can pick the right Rust function name when the SDK
            // dispatch goes via function names instead of declared verbs — the
            // historical fallback is the lowercased action name, not the name.
            let verbsForAction = verbsMap[actionName] ?? [actionName.lowercased()]
            registry.registerAction(
                name: actionName,
                verbs: verbsForAction,
                metadata: meta
            )
        }

        // Register qualifiers with QualifierRegistry if plugin provides aro_plugin_qualifier
        AROLogger.debug("Plugin \(pluginName) has \(qualifierDescriptors.count) qualifiers declared, qualifierFunc=\(qualifierFunc != nil), namespace=\(qualifierNamespace ?? "none")", subsystem: "plugins")
        if qualifierFunc != nil {
            for descriptor in qualifierDescriptors {
                AROLogger.debug("Registering qualifier: \(qualifierNamespace ?? pluginName).\(descriptor.name)", subsystem: "plugins")
            }
            registerQualifiers(qualifierDescriptors)
        }

        // Subscribe to domain events if plugin has on_event function
        if onEventFunc != nil && !eventSubscriptions.isEmpty {
            AROLogger.debug("Subscribing \(pluginName) to events: \(eventSubscriptions)", subsystem: "plugins")
            EventBus.shared.subscribe(to: DomainEvent.self) { [weak self] event in
                guard let self = self else { return }
                // Check if this event matches any of the plugin's subscriptions
                let matches = self.eventSubscriptions.contains { pattern in
                    if pattern == "*" { return true }
                    if pattern.hasSuffix("*") {
                        let prefix = String(pattern.dropLast())
                        return event.domainEventType.hasPrefix(prefix)
                    }
                    return pattern == event.domainEventType
                }
                if matches {
                    self.deliverEvent(type: event.domainEventType, data: event.payload)
                }
            }
        }

        // Log deprecation warnings
        for dep in deprecationList {
            AROLogger.warning("Deprecation in \(pluginName): \(dep.feature) - \(dep.message)", subsystem: "plugins")
        }
    }

    // MARK: - Execution

    /// Execute an action
    public func execute(action: String, input: [String: any Sendable]) throws -> any Sendable {
        guard let execFunc = executeFunc else {
            throw NativePluginError.missingFunction(pluginName, function: "aro_plugin_execute")
        }

        // ARO-0087: SDK plugins read parameters from input["_with"] (see ActionInput.with
        // and Params in aro-plugin-sdk-swift). The legacy dlopen path enriches in
        // PluginLoader.callCPlugin; mirror it here so plugins loaded through
        // UnifiedPluginLoader see the same envelope. Without this, services like
        // <zip: compress> get the args at the top level but the SDK can't find them
        // and reports "Missing required argument: files".
        var envelope: [String: any Sendable] = input
        envelope["_with"] = input
        let inputData = try JSONSerialization.data(withJSONObject: envelope)
        let inputJSON = String(data: inputData, encoding: .utf8) ?? "{}"

        // Try the verb the runtime gave us first. If the plugin
        // answers with `Unknown action: <verb>`, that's a known
        // mis-dispatch in older `aro-plugin-sdk-rust` builds —
        // the macro generates the manifest with the declared
        // `name:` / `verbs:` but only registers the Rust function
        // name (snake_case of the action name) in the dispatch
        // table. Re-try with the snake_case form of every action
        // name the manifest advertises for this verb before
        // failing. Result is the same successful payload the
        // plugin would have returned for the correct dispatch.
        var candidates = [action]
        candidates.append(contentsOf: snakeCaseCandidates(for: action))
        candidates = Array(NSOrderedSet(array: candidates)) as! [String]

        var lastResultJSON: String = ""
        for candidate in candidates {
            let resultPtr = candidate.withCString { actionCStr in
                inputJSON.withCString { inputCStr in
                    execFunc(actionCStr, inputCStr)
                }
            }
            guard let resultPtr else {
                continue
            }
            let resultJSON = String(cString: resultPtr)
            freeFunc?(resultPtr)
            lastResultJSON = resultJSON
            // If the SDK returned its "Unknown action" sentinel,
            // keep trying. Otherwise we're done.
            if resultJSON.contains("Unknown action:") {
                continue
            }
            guard let resultData = resultJSON.data(using: .utf8),
                  let result = try JSONSerialization.jsonObject(with: resultData) as? [String: Any] else {
                return resultJSON
            }
            return convertToSendable(result)
        }

        // Every candidate returned "Unknown action" — surface the
        // last response so the user sees the real error.
        guard let resultData = lastResultJSON.data(using: .utf8),
              let result = try JSONSerialization.jsonObject(with: resultData) as? [String: Any] else {
            return lastResultJSON
        }
        return convertToSendable(result)
    }

    /// Candidate Rust function names for a given verb. Buggy
    /// versions of `aro-plugin-sdk-rust` only register the Rust
    /// function name in the plugin's `aro_plugin_execute`
    /// dispatch table, so when the runtime hands them a verb
    /// from the manifest (`parsecsv`) they answer with
    /// `Unknown action`. We try the snake_case derivative of the
    /// canonical action *name* whose verbs list contains the
    /// failing verb (`ParseCSV` → `parse_csv`), and only that —
    /// trying every action name would dispatch CSVToJSON
    /// requests into parse_csv.
    private func snakeCaseCandidates(for verb: String) -> [String] {
        var out: [String] = []
        let lowered = verb.lowercased()
        for (name, verbs) in registry.verbsByName {
            if name.lowercased() == lowered
                || verbs.contains(where: { $0.lowercased() == lowered }) {
                out.append(toSnakeCase(name))
            }
        }
        out.append(toSnakeCase(verb))
        return out
    }

    /// CamelCase → snake_case, matching the Rust convention
    /// `aro-plugin-sdk-rust` uses for function-name derivation:
    ///
    ///   ParseCSV   → parse_csv
    ///   CSVToJSON  → csv_to_json
    ///   FormatCSV  → format_csv
    ///
    /// Rule: insert `_` between (lowercase | digit) and uppercase
    /// (start of a new word), and between two uppercases when
    /// the second is followed by a lowercase (end of an acronym
    /// run). Otherwise consecutive uppercases stay together so
    /// CSV doesn't become c_s_v.
    private func toSnakeCase(_ s: String) -> String {
        let chars = Array(s)
        guard !chars.isEmpty else { return s }
        var out = ""
        for i in 0..<chars.count {
            let ch = chars[i]
            if i > 0, ch.isUppercase {
                let prev = chars[i - 1]
                let nextLower = i + 1 < chars.count
                    && chars[i + 1].isLowercase
                if prev.isLowercase || prev.isNumber
                    || (prev.isUppercase && nextLower) {
                    out.append("_")
                }
            }
            out.append(Character(ch.lowercased()))
        }
        return out
    }

    // MARK: - Action Registration

    /// Register actions with the global action registry
    public func registerActions() {
        var entries: [(
            verb: String,
            pluginName: String,
            metadata: ActionRegistry.PluginActionMetadata?,
            handler: @Sendable (ResultDescriptor, ObjectDescriptor, any ExecutionContext) async throws -> any Sendable
        )] = []

        for (name, descriptor) in actionDescriptors {
            // Get verbs for this action (or use the action name itself as a fallback).
            // NOTE: `registerActions` deliberately falls back to `[name]` (not the
            // lowercased name that `registry.verbsByName` stores for the execute
            // dispatch fallback), so read the manifest verbsMap directly here to
            // preserve the exact registered-verb set.
            let verbs: [String]
            if let mappedVerbs = pluginInfo?.verbsMap[name], !mappedVerbs.isEmpty {
                verbs = mappedVerbs
            } else {
                verbs = [name]
            }

            // Register with ActionRegistry under all verbs.
            // When a qualifier namespace is set (via handle: or handler:), register as both
            // "namespace.verb" (for Namespace.Verb style ARO code) and the plain verb.
            for verb in verbs {
                var registeredVerbs: [String] = [verb]
                if let ns = qualifierNamespace {
                    registeredVerbs.append("\(ns).\(verb)")
                }

                for registeredVerb in registeredVerbs {
                    let wrapper = NativePluginActionWrapper(
                        pluginName: pluginName,
                        actionName: name,
                        verb: registeredVerb,
                        pluginVerb: verb,
                        host: self,
                        descriptor: descriptor
                    )
                    entries.append((
                        verb: registeredVerb,
                        pluginName: pluginName,
                        metadata: descriptor.metadata,
                        handler: wrapper.handle
                    ))
                }
            }
        }

        syncRegisterActionsWithMetadata(entries)
    }

    // MARK: - Unload

    /// Unload the plugin
    public func unload() {
        guard let handle = libraryHandle else { return }

        // Call shutdown lifecycle hook before unloading
        shutdownFunc?()

        // Unregister from ActionRegistry and QualifierRegistry (shared logic)
        unloadFromRegistries()

        // Language-specific cleanup: close the dynamic library
        #if os(Windows)
        let hmodule = unsafeBitCast(handle, to: HMODULE.self)
        FreeLibrary(hmodule)
        #else
        dlclose(handle)
        #endif

        libraryHandle = nil
        executeFunc = nil
        freeFunc = nil
        qualifierFunc = nil
        initFunc = nil
        shutdownFunc = nil
        onEventFunc = nil
        objectReadFunc = nil
        objectWriteFunc = nil
        objectListFunc = nil
        eventSubscriptions.removeAll()
        systemObjects.removeAll()
        actionDescriptors.removeAll()
        registry.removeAll()
    }

    // MARK: - Event Delivery (ARO-0087)

    /// Deliver an event to this plugin
    public func deliverEvent(type: String, data: [String: any Sendable]) {
        guard let onEventFunc = onEventFunc else { return }

        var dataJSON = "{}"
        if let jsonData = try? JSONSerialization.data(withJSONObject: data),
           let json = String(data: jsonData, encoding: .utf8) {
            dataJSON = json
        }

        type.withCString { typeCStr in
            dataJSON.withCString { dataCStr in
                onEventFunc(typeCStr, dataCStr)
            }
        }
    }

    /// Check if plugin has event subscriptions
    public var hasEventSubscriptions: Bool { !eventSubscriptions.isEmpty }

    /// Get event types this plugin subscribes to
    public var subscribedEventTypes: [String] { eventSubscriptions }

    // MARK: - System Objects (ARO-0087)

    /// Read from a system object
    public func objectRead(identifier: String, qualifier: String) throws -> any Sendable {
        guard let readFunc = objectReadFunc else {
            throw NativePluginError.missingFunction(pluginName, function: "aro_object_read")
        }

        let resultPtr = identifier.withCString { idCStr in
            qualifier.withCString { qualCStr in
                readFunc(idCStr, qualCStr)
            }
        }

        defer { if let ptr = resultPtr { freeFunc?(ptr) } }

        guard let resultPtr = resultPtr else {
            return [String: any Sendable]()
        }

        let resultJSON = String(cString: resultPtr)
        guard let data = resultJSON.data(using: .utf8),
              let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return resultJSON
        }
        return convertToSendable(result)
    }

    /// Write to a system object
    public func objectWrite(identifier: String, qualifier: String, value: any Sendable) throws -> any Sendable {
        guard let writeFunc = objectWriteFunc else {
            throw NativePluginError.missingFunction(pluginName, function: "aro_object_write")
        }

        var valueJSON = "{}"
        if let dict = value as? [String: any Sendable] {
            if let data = try? JSONSerialization.data(withJSONObject: dict),
               let json = String(data: data, encoding: .utf8) {
                valueJSON = json
            }
        } else {
            valueJSON = "\(value)"
        }

        let resultPtr = identifier.withCString { idCStr in
            qualifier.withCString { qualCStr in
                valueJSON.withCString { valCStr in
                    writeFunc(idCStr, qualCStr, valCStr)
                }
            }
        }

        defer { if let ptr = resultPtr { freeFunc?(ptr) } }

        guard let resultPtr = resultPtr else {
            return [String: any Sendable]()
        }

        let resultJSON = String(cString: resultPtr)
        guard let data = resultJSON.data(using: .utf8),
              let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return resultJSON
        }
        return convertToSendable(result)
    }

    /// List from a system object
    public func objectList(pattern: String) throws -> any Sendable {
        guard let listFunc = objectListFunc else {
            throw NativePluginError.missingFunction(pluginName, function: "aro_object_list")
        }

        let resultPtr = pattern.withCString { patCStr in
            listFunc(patCStr)
        }

        defer { if let ptr = resultPtr { freeFunc?(ptr) } }

        guard let resultPtr = resultPtr else {
            return [any Sendable]()
        }

        let resultJSON = String(cString: resultPtr)
        guard let data = resultJSON.data(using: .utf8),
              let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return resultJSON
        }
        return convertToSendable(result)
    }

    /// Get system object descriptors
    public var systemObjectDescriptors: [SystemObjectDescriptor] { systemObjects }

    /// Check if plugin provides a specific system object
    public func providesSystemObject(_ identifier: String) -> Bool {
        systemObjects.contains { $0.identifier == identifier }
    }

    // MARK: - Plugin Invoke Callback (ARO-0087)

    /// Set the invoke callback so plugins can call ARO feature sets
    ///
    /// This should be called by the runtime after the execution engine is ready.
    /// The callback takes a feature set name and input JSON string, returns result JSON.
    public static func setInvokeCallback(_ callback: @escaping (_ featureSet: String, _ inputJSON: String) -> String) {
        invokeCallback = callback
    }

    /// Service names declared in aro_plugin_info (ARO-0087)
    public var declaredServiceNames: [String] {
        pluginInfo?.services.map { $0.name } ?? []
    }

    /// The namespace handle this plugin's own code declares, if any.
    ///
    /// For comparison against the manifest's, which is what actually
    /// takes effect (#825).
    public var declaredHandle: String? {
        pluginInfo?.declaredHandle
    }

    // MARK: - Helpers

    private func convertToSendable(_ value: Any) -> any Sendable {
        SendableConverter.fromJSON(value)
    }
}

// MARK: - Qualifier Execution

extension NativePluginHost {
    /// Execute a qualifier transformation via the native plugin (ARO-0087: with parameters)
    public func executeQualifier(_ qualifier: String, input: any Sendable, withParams: [String: any Sendable]? = nil) throws -> any Sendable {
        guard let qualifierFunc = qualifierFunc else {
            throw QualifierError.executionFailed(
                qualifier: qualifier,
                message: "Plugin '\(pluginName)' does not provide aro_plugin_qualifier function"
            )
        }

        // Create input JSON using QualifierInput (ARO-0087: includes _with params)
        let qualifierInput = QualifierInput(value: input, withParams: withParams)
        let inputData = try encoder.encode(qualifierInput)
        let inputJSON = String(data: inputData, encoding: .utf8) ?? "{}"

        // Language-specific: call the C ABI function
        let resultPtr = qualifier.withCString { qualifierCStr in
            inputJSON.withCString { inputCStr in
                qualifierFunc(qualifierCStr, inputCStr)
            }
        }

        defer {
            if let ptr = resultPtr {
                freeFunc?(ptr)
            }
        }

        guard let resultPtr = resultPtr else {
            throw QualifierError.executionFailed(
                qualifier: qualifier,
                message: "Plugin returned null"
            )
        }

        let resultJSON = String(cString: resultPtr)

        // Shared result decoding
        guard let resultData = resultJSON.data(using: .utf8) else {
            throw QualifierError.executionFailed(
                qualifier: qualifier,
                message: "Invalid UTF-8 in plugin response"
            )
        }

        return try decodeQualifierResult(from: resultData, qualifier: qualifier, decoder: decoder)
    }
}

// MARK: - Swift Types

/// Plugin info
struct NativePluginInfo: Sendable {
    let name: String
    let version: String
    let language: String
    let actions: [String]
    /// Maps action names to their verbs (e.g., "ParseCSV" -> ["parsecsv", "readcsv"])
    let verbsMap: [String: [String]]
    /// Qualifiers provided by this plugin
    let qualifiers: [PluginQualifierDescriptor]
    /// Services provided by this plugin (routed through aro_plugin_execute)
    let services: [NativeServiceDescriptor]
    /// Deprecated features
    let deprecations: [DeprecationDescriptor]
    /// The namespace handle the plugin's own code declares (#825).
    ///
    /// The effective handle comes from `plugin.yaml`, not from here —
    /// the manifest is what the loader reads and what `aro add` writes.
    /// This is carried so the two can be *compared*: a plugin whose code
    /// says `Collections` and whose manifest says `Stats` used to load
    /// silently under the manifest's name, and every qualifier it ships
    /// answered to a namespace its own source never mentions.
    ///
    /// Nil for a plugin that declares none, which is most of them.
    let declaredHandle: String?

    init(name: String, version: String, language: String, actions: [String], verbsMap: [String: [String]] = [:], qualifiers: [PluginQualifierDescriptor] = [], services: [NativeServiceDescriptor] = [], deprecations: [DeprecationDescriptor] = [], declaredHandle: String? = nil) {
        self.name = name
        self.version = version
        self.language = language
        self.actions = actions
        self.verbsMap = verbsMap
        self.qualifiers = qualifiers
        self.services = services
        self.deprecations = deprecations
        self.declaredHandle = declaredHandle
    }
}

/// Action descriptor
struct NativeActionDescriptor: Sendable {
    let name: String
    let inputSchema: String?
    let outputSchema: String?
    /// Optional metadata parsed from `aro_plugin_info()` for catalog/discovery.
    let metadata: ActionRegistry.PluginActionMetadata?

    init(name: String, inputSchema: String?, outputSchema: String?, metadata: ActionRegistry.PluginActionMetadata? = nil) {
        self.name = name
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.metadata = metadata
    }
}

/// Service descriptor (ARO-0087)
struct NativeServiceDescriptor: Sendable {
    let name: String
    let methods: [String]
}

/// System object descriptor (ARO-0087)
public struct SystemObjectDescriptor: Sendable {
    public let identifier: String
    public let capabilities: Set<String>
    public let description: String?
}

/// Deprecation descriptor (ARO-0087)
struct DeprecationDescriptor: Sendable {
    let feature: String
    let message: String
    let since: String?
    let removeIn: String?
}

// MARK: - Native Plugin Action Wrapper

/// Wrapper for native plugin action execution
///
/// Sendable-safety: every stored property is `let`, immutable after `init`. It
/// holds no mutable state of its own; `host` is a `NativePluginHost`, whose own
/// Sendable contract is documented on that type. `@unchecked` is needed only
/// because `host` and `descriptor` are not statically Sendable.
final class NativePluginActionWrapper: @unchecked Sendable {
    let pluginName: String
    let actionName: String
    /// The verb used to invoke this action (may differ from actionName)
    let verb: String
    /// The plain verb passed to the plugin's aro_plugin_execute (no namespace prefix, lowercase).
    /// Plugins declare verbs like "greet" / "hash" and handle them in aro_plugin_execute.
    /// The registered verb (verb) may carry a namespace prefix (e.g., "greeting.greet").
    let pluginVerb: String
    let host: NativePluginHost
    let descriptor: NativeActionDescriptor

    init(pluginName: String, actionName: String, verb: String, pluginVerb: String, host: NativePluginHost, descriptor: NativeActionDescriptor) {
        self.pluginName = pluginName
        self.actionName = actionName
        self.verb = verb
        self.pluginVerb = pluginVerb
        self.host = host
        self.descriptor = descriptor
    }

    func handle(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        // Gather input from context
        var input: [String: any Sendable] = [:]

        // Add object value if bound (use multiple keys for compatibility)
        if let objValue = context.resolveAny(object.base) {
            input["data"] = objValue
            input["object"] = objValue
            input[object.base] = objValue
        }

        // Add specifiers if present
        if let specifier = object.specifiers.first {
            input["qualifier"] = specifier
        }

        // ARO-0087: Add result and source descriptors
        input["result"] = [
            "base": result.base,
            "specifiers": result.specifiers,
        ] as [String: any Sendable]

        input["source"] = [
            "base": object.base,
            "specifiers": object.specifiers,
        ] as [String: any Sendable]

        // ARO-0087: Add preposition
        input["preposition"] = String(describing: object.preposition)

        // ARO-0087: Add execution context
        var contextInfo: [String: any Sendable] = [:]
        if let reqId = context.resolveAny("_requestId_") {
            contextInfo["requestId"] = reqId
        }
        if let fsName = context.resolveAny("_featureSet_") {
            contextInfo["featureSet"] = fsName
        }
        if let ba = context.resolveAny("_businessActivity_") {
            contextInfo["businessActivity"] = ba
        }
        if !contextInfo.isEmpty {
            input["_context"] = contextInfo
        }

        // ARO-0087: Add with-clause arguments as nested _with key
        if let withArgs = context.resolveAny("_with_") as? [String: any Sendable] {
            input["_with"] = withArgs
        }
        // Also merge expression args at top level for backward compat
        if let exprArgs = context.resolveAny("_expression_") as? [String: any Sendable] {
            input.merge(exprArgs) { _, new in new }
        }

        // Execute native action
        let output = try host.execute(action: pluginVerb, input: input)

        // ARO-0087: Parse _events from response and publish to EventBus
        if let outputDict = output as? [String: any Sendable],
           let events = outputDict["_events"] as? [[String: any Sendable]] {
            for event in events {
                if let eventType = event["type"] as? String {
                    let eventData = event["data"] as? [String: any Sendable] ?? [:]
                    EventBus.shared.publish(DomainEvent(eventType: eventType, payload: eventData))
                }
            }
            // Strip _events from the result before binding
            var cleanOutput = outputDict
            cleanOutput.removeValue(forKey: "_events")
            context.bind(result.base, value: cleanOutput)
            return cleanOutput
        }

        // Bind result
        context.bind(result.base, value: output)

        return output
    }
}

// MARK: - Native Plugin Errors

/// Errors for native plugin operations
public enum NativePluginError: Error, CustomStringConvertible {
    case libraryNotFound(String)
    case loadFailed(String, message: String)
    case notLoaded(String)
    case missingFunction(String, function: String)
    case executionFailed(String, message: String)
    case compilationFailed(String, message: String)
    /// This binary was not linked in a way that can load a plugin shared
    /// object (GitLab #618). The message explains it for this platform.
    case dynamicLoadingUnavailable(String, message: String)

    public var description: String {
        switch self {
        case .libraryNotFound(let name):
            return "Native library not found for plugin '\(name)'"
        case .loadFailed(let name, let message):
            return "Failed to load native plugin '\(name)': \(message)"
        case .notLoaded(let name):
            return "Native plugin '\(name)' is not loaded"
        case .missingFunction(let name, let function):
            return "Native plugin '\(name)' missing required function '\(function)'"
        case .executionFailed(let name, let message):
            return "Native plugin '\(name)' execution failed: \(message)"
        case .compilationFailed(let name, let message):
            return "Failed to compile native plugin '\(name)': \(message)"
        case .dynamicLoadingUnavailable(_, let message):
            return message
        }
    }
}
