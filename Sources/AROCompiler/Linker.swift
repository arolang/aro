// ============================================================
// Linker.swift
// AROCompiler - LLVM Object Emission and Linking
// ============================================================

import Foundation
import AROToolchain
import AROVersion

/// Emits LLVM IR to object files using llc command-line tool
public final class LLVMEmitter {
    // MARK: - Properties

    /// Optimization level for llc (O0-O3 only)
    public enum OptimizationLevel: String {
        case none = "-O0"
        case o1 = "-O1"
        case o2 = "-O2"
        case o3 = "-O3"
        // Note: llc doesn't support -Os/-Oz, use -O2 for size optimization
        // (size optimization is applied during linking stage)
    }

    // MARK: - Initialization

    public init() {}

    // MARK: - Object Emission

    /// Emit LLVM IR to object file
    /// - Parameters:
    ///   - irPath: Path to LLVM IR file (.ll)
    ///   - outputPath: Path for output object file
    ///   - optimize: Optimization level
    public func emitObject(
        irPath: String,
        to outputPath: String,
        optimize: OptimizationLevel = .none,
        targetTriple: String? = nil
    ) throws {
        // A non-host target — the musl target, possibly another CPU — is
        // emitted with `llc -mtriple`, on any host (GitLab #606, #615). The
        // host branches below would hand back a Mach-O or a gnu object, which
        // an ELF musl link rejects somewhere unhelpful.
        if let targetTriple {
            let llcPath = try findLLC()
            try runProcess([
                llcPath,
                "-mtriple=\(targetTriple)",
                "-relocation-model=pic",
                "-function-sections",
                "-data-sections",
                "-filetype=obj",
                optimize.rawValue,
                "-o", outputPath,
                irPath,
            ])
            return
        }
        #if os(Windows)
        // On Windows, use clang to compile LLVM IR to object files
        // The standard LLVM Windows distribution doesn't include llc
        let clangPath = try findClang()
        var args = [clangPath]
        args.append("-c")  // Compile only, don't link
        args.append(optimize.rawValue)
        args.append("-o")
        args.append(outputPath)
        args.append(irPath)
        try runProcess(args)
        #elseif os(macOS)
        // Issue #231 — on macOS use `clang -c -g` so the resulting `.o`
        // is recognized by `ld` as a debug-info-bearing input. `llc`
        // emits valid DWARF segments but doesn't add the Apple-specific
        // stab structure ld needs to record OSO entries; without OSO,
        // `dsymutil` cannot extract our IR-level DI into a `.dSYM` and
        // lldb sees only addresses in backtraces. clang on the IR
        // produces an `.o` ld treats correctly.
        let clangPath = "/usr/bin/clang"
        var args = [clangPath]
        args.append("-c")
        args.append("-g")
        args.append(optimize.rawValue)
        args.append("-o")
        args.append(outputPath)
        args.append("-x")
        args.append("ir")
        args.append(irPath)
        try runProcess(args)
        #else
        let llcPath = try findLLC()

        var args = [llcPath]

        // Add -opaque-pointers flag only for LLVM 14-16
        // LLVM 14: Flag enables opaque pointers (typed pointers are default)
        // LLVM 15-16: Opaque pointers are default, flag is accepted but deprecated
        // LLVM 17+: Flag removed (opaque pointers are the only mode)
        if let version = getLLVMMajorVersion(llcPath), version >= 14 && version < 17 {
            args.append("-opaque-pointers")
        }

        // On Linux, generate position-independent code for PIE executables
        // Modern Linux distributions require PIE by default; without this flag,
        // x86_64 gets R_X86_64_32 relocations that are incompatible with PIE
        args.append("-relocation-model=pic")

        // GitLab #616: one section per function/datum, so the linker's
        // `--gc-sections` has something to drop. It is also what makes the
        // `llvm.used` anchor on the feature-set entry points lower to
        // SHF_GNU_RETAIN (`.text.aro_fs_x,"axR"`) — with a single monolithic
        // `.text` there is no per-function section to mark, and "retained"
        // degenerates to "all of it".
        args.append("-function-sections")
        args.append("-data-sections")

        args.append("-filetype=obj")
        args.append(optimize.rawValue)
        args.append("-o")
        args.append(outputPath)
        args.append(irPath)

        try runProcess(args)
        #endif
    }

    // MARK: - Private Methods

    /// Locate `llc`. The candidate list lives in `Toolchain` (GitLab #733) —
    /// this used to carry its own, which never looked in Homebrew's `llvm@20`
    /// prefix even though that is the formula the install instructions name.
    private func findLLC() throws -> String {
        #if os(Windows)
        // Windows has no `which` worth relying on, so a bare name the loader may
        // still resolve is better than failing the build here.
        return Toolchain.resolve("llc")
        #else
        if let llc = Toolchain.find("llc") { return llc }
        #if os(macOS)
        throw LinkerError.compilationFailed("llc not found. Please install LLVM: brew install llvm@20")
        #else
        throw LinkerError.compilationFailed("llc not found. Please install LLVM: apt-get install llvm-20")
        #endif
        #endif
    }

    /// Find clang executable (used on Windows for LLVM IR compilation)
    private func findClang() throws -> String {
        #if os(Windows)
        return Toolchain.resolve("clang")
        #else
        // On Unix, we use llc, not clang for IR compilation
        throw LinkerError.compilationFailed("clang lookup not implemented for this platform")
        #endif
    }

    /// Get LLVM major version from llc
    private func getLLVMMajorVersion(_ llcPath: String) -> Int? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: llcPath)
        process.arguments = ["--version"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let output = String(data: data, encoding: .utf8) {
                // Look for version pattern like "LLVM version 14.0.0" or "version 20.1.8"
                let pattern = #"version (\d+)\."#
                if let regex = try? NSRegularExpression(pattern: pattern, options: []),
                   let match = regex.firstMatch(in: output, options: [], range: NSRange(output.startIndex..., in: output)),
                   let range = Range(match.range(at: 1), in: output) {
                    return Int(output[range])
                }
            }
        } catch {}

        return nil
    }

    private func runProcess(_ args: [String]) throws {
        guard !args.isEmpty else {
            throw LinkerError.compilationFailed("No command specified")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw LinkerError.compilationFailed("Failed to run llc: \(error)")
        }

        if process.terminationStatus != 0 {
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let errorMessage = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            throw LinkerError.compilationFailed(errorMessage)
        }
    }
}

/// Compiles and links object files with the ARO runtime
public final class CCompiler {
    // MARK: - Properties

    /// Path to the ARO runtime library
    public let runtimeLibraryPath: String?

    /// Target platform (optional override)
    public let targetPlatform: String?

    /// Enable verbose logging output
    public let verbose: Bool

    // MARK: - Output Types

    public enum OutputType: String {
        case executable
        case object
        case sharedLibrary = "shared"
        case assembly
    }

    // MARK: - Initialization

    public init(runtimeLibraryPath: String? = nil, targetPlatform: String? = nil, verbose: Bool = false) {
        self.runtimeLibraryPath = runtimeLibraryPath
        self.targetPlatform = targetPlatform
        self.verbose = verbose
    }

    // MARK: - Compilation

    /// Linker options for size and stripping
    /// How the Swift runtime is bound to the produced binary.
    ///
    /// - `staticLink`: link Swift libraries as static archives (`.a`) so the
    ///   binary runs on machines without Swift installed. On Linux this maps to
    ///   `-Wl,-Bstatic -lswiftCore ... -Wl,-Bdynamic` against the toolchain's
    ///   `swift_static/linux/` directory; Foundation and libgit2 are linked in
    ///   too. (libc, libm, libpthread, libdl and libcurl stay dynamic — a
    ///   fully static binary is `--target linux-musl`, which links against
    ///   the Swift Static Linux SDK instead; see `StaticLinuxSDK.swift`.)
    /// - `dynamicLink`: link Swift libraries as shared objects (`.so`) and
    ///   embed `$ORIGIN` in the rpath so the loader looks next to the binary.
    ///   The build step then copies the required `.so`s alongside the
    ///   executable, producing a self-contained directory. (On macOS only
    ///   libgit2 is affected; its dylib is copied beside the binary and
    ///   referenced via `@executable_path`.)
    public enum LinkMode: String, Sendable {
        case staticLink
        case dynamicLink

        /// The name this mode is recorded under inside the produced binary
        /// (`aro_set_build_link_mode`, GitLab #618). Kept in step with
        /// `ARORuntime.AROLinkMode`'s raw values, which is what reads it back.
        public var recordedName: String {
            switch self {
            case .staticLink: return "static"
            case .dynamicLink: return "dynamic"
            }
        }
    }

    public struct LinkOptions {
        public var optimize: Bool = false
        public var optimizeForSize: Bool = false
        public var strip: Bool = false
        public var deadStrip: Bool = false
        public var linkMode: LinkMode = .staticLink

        /// Which platform the output runs on (GitLab #454). `.linuxMusl`
        /// links against the Swift Static Linux SDK, which is the only
        /// configuration that yields "not a dynamic executable".
        public var buildTarget: BuildTarget = .native

        public init(
            optimize: Bool = false,
            optimizeForSize: Bool = false,
            strip: Bool = false,
            deadStrip: Bool = false,
            linkMode: LinkMode = .staticLink,
            buildTarget: BuildTarget = .native
        ) {
            self.optimize = optimize
            self.optimizeForSize = optimizeForSize
            self.strip = strip
            self.deadStrip = deadStrip
            self.linkMode = linkMode
            self.buildTarget = buildTarget
        }
    }

    /// Link object files into an executable
    /// - Parameters:
    ///   - objectFiles: Paths to object files
    ///   - outputPath: Path for output executable
    ///   - optimize: Enable link-time optimizations (deprecated, use options)
    public func link(
        objectFiles: [String],
        outputPath: String,
        outputType: OutputType = .executable,
        optimize: Bool = false
    ) throws {
        try link(
            objectFiles: objectFiles,
            outputPath: outputPath,
            outputType: outputType,
            options: LinkOptions(optimize: optimize)
        )
    }

    /// Link object files into an executable with full options
    /// - Parameters:
    ///   - objectFiles: Paths to object files
    ///   - outputPath: Path for output executable
    ///   - outputType: Type of output
    ///   - options: Link options for optimization, stripping, etc.
    public func link(
        objectFiles: [String],
        outputPath: String,
        outputType: OutputType = .executable,
        options: LinkOptions
    ) throws {
        // The musl target is a different link entirely — its own sysroot,
        // its own archives, `-static`, lld — and it is the same link on every
        // host, which is what makes a cross build from macOS possible
        // (GitLab #615). So it does not thread through the host's
        // `#if os(...)` branches below.
        if options.buildTarget.isMusl {
            try linkMusl(objectFiles: objectFiles, outputPath: outputPath,
                         outputType: outputType, options: options)
            return
        }

        #if os(Linux)
        debugLog("[LINKER] ===== ENTERED link() method =====")
        debugLog("[LINKER] link() called with objectFiles: \(objectFiles)")
        debugLog("[LINKER] outputPath: \(outputPath)")
        debugLog("[LINKER] Finding compiler...")
        #endif

        var args = [findCompiler()]

        #if os(Linux)
        debugLog("[LINKER] Array created with compiler: \(args[0])")
        debugLog("[LINKER] Building arguments...")
        #endif

        #if os(Linux)
        debugLog("[LINKER] 1. Handling output type...")
        #endif

        // Output type
        switch outputType {
        case .executable:
            break // default
        case .object:
            args.append("-c")
        case .sharedLibrary:
            args.append("-shared")
            #if os(macOS)
            args.append("-dynamiclib")
            #else
            args.append("-fPIC")
            #endif
        case .assembly:
            args.append("-S")
        }

        #if os(Linux)
        debugLog("[LINKER] 2. Adding object files...")

        // No `-rdynamic` (GitLab #607).
        //
        // It was here so `dlsym` could find `aro_fs_*` for HTTP route
        // dispatch. That lookup is gone: `main` registers every feature set
        // by name through `aro_register_feature_set`, which works in every
        // link mode — including the fully static one, where there is no
        // dynamic symbol table for `dlsym` to search and every route 500'd.
        //
        // Removing it is not just tidiness. `-rdynamic` exports every symbol,
        // which is what made `--gc-sections` below collect almost nothing.
        #endif

        // Object files
        args.append(contentsOf: objectFiles)

        #if os(Linux)
        debugLog("[LINKER] 3. Adding output path...")
        #endif

        // Issue #231 — `-g` on the link line tells clang's driver that
        // input .o files carry DWARF, which makes ld record OSO stab
        // entries pointing at each .o so `dsymutil` can later build
        // a .dSYM bundle. Without this the DWARF emitted by `llc` for
        // our IR is invisible to lldb in the final binary.
        if outputType == .executable {
            args.append("-g")
        }

        // Output
        args.append("-o")
        args.append(outputPath)

        #if os(Linux)
        debugLog("[LINKER] 4. Processing runtime library...")
        #endif

        // The libgit2 search path goes in *before* any other `-L`, and the
        // reason is a bug that only shows up in an installed ARO.
        //
        // `-lgit2` is autolinked, so it resolves against `-L` order. The
        // next block adds the runtime library's own directory — and for
        // anyone who installed ARO with Homebrew that directory *is*
        // `/opt/homebrew/lib`, which holds `libgit2.dylib` because the
        // formula depends on it. The vendored archive's `-L` came later
        // and lost: a Homebrew-installed `aro build` put the Homebrew
        // dylib back into `otool -L`, silently, with the archive still on
        // the link line and nothing reporting a problem.
        //
        // Search order is not link order: the archive itself stays where
        // it was, after the objects that reference `git_*`, because that
        // part does matter.
        #if !os(Windows)
        let libgit2Linkage = resolveLibgit2(linkMode: options.linkMode)
        args.append(contentsOf: Libgit2Locator.searchPathArguments(for: libgit2Linkage))
        #endif

        // Runtime library (ARORuntime contains C-callable bridge via @_cdecl)
        if let runtimePath = runtimeLibraryPath {
            #if os(Windows)
            // On Windows, use the full path to the library directly
            // -lARORuntime would look for ARORuntime.lib, but we have libARORuntime.a
            // Also, Windows linker doesn't support rpath
            args.append(runtimePath)
            #else
            let libDir = URL(fileURLWithPath: runtimePath).deletingLastPathComponent().path
            args.append("-L\(libDir)")
            args.append("-lARORuntime")

            // No rpath here, and there never should have been one
            // (GitLab #602). `runtimeLibraryPath` always names an
            // *archive* — `findARORuntimeLibrary` looks for
            // `libARORuntime.a` and nothing else — so the loader has
            // nothing to find in this directory at run time. What the
            // rpath did do is write the build machine's layout into
            // every shipped binary:
            //
            //   LC_RPATH /Users/<someone>/Projects/ARO/ARO-Lang/.build/debug
            //
            // which leaks the developer's paths and, when it points at
            // a user-writable directory, gives a planted dylib priority
            // over the system one for any `@rpath` reference the binary
            // carries. `-L` is the half that matters; it resolves at
            // link time and leaves no trace in the output.
            #endif
        }

        #if os(Linux)
        debugLog("[LINKER] 5. Checking platform-specific libraries...")
        #endif

        // Platform-specific libraries
        #if os(macOS)
        // Declare the minimum OS in LC_BUILD_VERSION so the contract is in the
        // binary rather than only in prose (ARO-0093 §macOS, GitLab #601).
        // `vtool -show-build` is what reads it back, and what
        // `check-dynamic-deps.sh` now records.
        args.append(MacOSDeploymentTarget.linkerFlag)

        // Link Swift runtime libraries needed by libARORuntime.a.
        //
        // These are Apple's, from `/usr/lib/swift` — there is no static Swift
        // runtime for macOS at all: `swift_static/macosx` in the Xcode 26
        // toolchain holds two `.swiftmodule` files and no archives. So the
        // macOS contract is "system-only dependencies, minimum macOS N", not
        // "the Swift runtime links statically" (GitLab #601).
        if let swiftLibPath = findSwiftLibPath() {
            args.append("-L\(swiftLibPath)")
            // `-L` resolves at link time and leaves no trace. The rpath
            // that used to accompany it named the *build machine's* Xcode:
            //
            //   LC_RPATH /Applications/Xcode.app/.../usr/lib/swift/macosx
            //
            // A directory the target does not have, and the thing the
            // macOS contract says the output carries none of (ARO-0093
            // §macOS, GitLab #602).
            //
            // `/usr/lib/swift` replaces it, and is not the same kind of
            // entry. The back-deployment compatibility shims — currently
            // `libswiftCompatibilitySpan.dylib` — are referenced as
            // `@rpath/…` by design, so a binary with no rpath at all
            // fails to launch with "Library not loaded: @rpath/
            // libswiftCompatibilitySpan.dylib · no LC_RPATH's found".
            // This is the path every Swift executable on macOS carries;
            // `swiftc` emits it, and SwiftPM puts it first in `aro`'s own
            // load commands. It names an OS directory, so it leaks
            // nothing about the build machine and — being SIP-protected —
            // is not a directory anything can plant a dylib in.
            args.append("-Wl,-rpath,/usr/lib/swift")

            // Explicitly link Swift libraries with -l flags
            // These must come after -lARORuntime so the linker can resolve symbols
            // Order matters: Core first, then platform libs, then others
            args.append("-lswiftCore")
            args.append("-lswift_Concurrency")
            args.append("-lswiftDarwin")          // Platform library (POSIX/Darwin)
            args.append("-lswiftDispatch")        // Grand Central Dispatch
            args.append("-lswiftFoundation")      // Foundation framework (macOS uses different name)
            args.append("-lswift_StringProcessing")
            args.append("-lswift_RegexParser")
            args.append("-lswiftSwiftOnoneSupport")
        }
        args.append("-lSystem")

        // libgit2. `libARORuntime.a` references git_* from GitService, and
        // `Clibgit2` autolinks `-lgit2` into every object that imports it,
        // so the dependency exists whether or not this code names it
        // (GitLab #455). What we control is which file it resolves to: a
        // search path holding a self-contained `libgit2.a` and no dylib
        // makes the same directive pull the archive, which is the
        // difference between meeting the ARO-0093 standalone contract and
        // shipping one Homebrew path in `otool -L`.
        //
        // Which is exactly what `--dynamic` asks for. libgit2 is the
        // only third-party library in a macOS link — the Swift runtime
        // is Apple's — so the link mode has nothing else to act on
        // here, and passing it on is what stops `--dynamic` from being
        // a flag that changes nothing.
        args.append(contentsOf: Libgit2Locator.linkerArguments(for: libgit2Linkage))
        args.append("-lgit2")

        // Dead code stripping (macOS specific)
        if options.deadStrip {
            args.append("-Wl,-dead_strip")
            // GitLab #616: identical-code folding. clang hands ld64
            // `-no_deduplicate` whenever it is driven without `-O`, which is
            // exactly how `aro build` drives it, so ICF never ran. Asking for
            // it back is worth more than the dead-strip itself: 3 453 880 B of
            // 39 184 088 on Examples/HelloWorld, against 1 815 112 B for
            // `-dead_strip` alone. Folding merges bodies, not names, so every
            // `aro_fs_*` symbol HTTP dispatch resolves by dlsym survives.
            args.append("-Wl,-deduplicate")
        }
        #elseif os(Linux)
        // GitLab #454: the musl target is a different link entirely —
        // its own sysroot, its own archives, and `-static`. Handling it
        // by patching the glibc path below would mean every flag there
        // needing a musl caveat; it gets its own branch instead.
        // Which Foundation C shims the link actually took, for the system
        // libraries they wrap (GitLab #600). Declared out here because the
        // `-lcurl` that `_CFURLSessionInterface` needs belongs *outside* the
        // `-Bstatic` bracket, which is past the end of the block that knows
        // the answer.
        var linkedFoundationArchives: [String] = []
        // Whether this is a `-Bstatic` link, for the C++ runtime and zlib
        // below (GitLab #626).
        var linkingStatically = false

        if let swiftLibPath = findSwiftLibPath() {
            // Check which compiler we're using
            let compiler = args[0]
            let usingSwiftc = compiler.contains("swiftc")

            debugLog("[LINKER] Swift lib path: \(swiftLibPath)")
            debugLog("[LINKER] Using compiler: \(usingSwiftc ? "swiftc" : "clang")")
            debugLog("[LINKER] Link mode: \(options.linkMode.rawValue)")

            // The toolchain ships static archives next to the .so directory:
            //   <swiftLibPath>/swift/linux       <- .so files (dynamic)
            //   <swiftLibPath>/swift_static/linux <- .a files (static)
            // `findSwiftLibPath` returns the dynamic dir; derive the static
            // sibling so `--static` links against the archives.
            let swiftStaticLibPath = swiftLibPath
                .replacingOccurrences(of: "/swift/linux", with: "/swift_static/linux")
            // The shipped archive and the host toolchain must be the same
            // Swift series (GitLab #624). Local builds record no version and
            // skip this; see `SwiftRuntimeVersionGuard`.
            if let refusal = SwiftRuntimeVersionGuard.mismatch(
                hostToolchainVersion: SwiftRuntimeVersionGuard.hostToolchainVersion()
            ) {
                throw LinkerError.linkFailed(refusal)
            }

            let staticAvailable = options.linkMode == .staticLink
                && FileManager.default.fileExists(atPath: swiftStaticLibPath)
                && FileManager.default.fileExists(atPath: "\(swiftStaticLibPath)/libswiftCore.a")

            // `--static` that cannot link statically is an error, not a
            // quieter build (GitLab #605).
            //
            // This printed a note, linked dynamically with an `$ORIGIN`
            // rpath, and exited 0 — and copied no bundle either, because
            // bundling keys off `effectiveLinkMode`, which was still
            // `.staticLink`. So the output was a dynamically-linked binary
            // with an rpath pointing at libraries nobody had put there: it
            // passed every check the developer ran and failed on the
            // container it was built for.
            //
            // The branch's own musl path already refuses in this situation
            // and says why. The glibc path did the opposite, which is the
            // worse half of an inconsistency — a flag whose meaning depends
            // on what happens to be installed is not a flag.
            if options.linkMode == .staticLink && !staticAvailable {
                throw LinkerError.linkFailed("""
                    --static requires the Swift static SDK, and \
                    \(swiftStaticLibPath)/libswiftCore.a is not there.

                    Install the static stdlib for this toolchain, or point \
                    SWIFT_LIB_PATH at a toolchain that has one — its \
                    swift_static/linux directory is what --static links \
                    against.

                    Use --dynamic if a binary that resolves Swift from the \
                    host is what you want; that is a different deployment \
                    unit, and saying so is the point of the two flags.
                    """)
            }
            let useStatic = staticAvailable
            linkingStatically = useStatic

            args.append("-L\(swiftLibPath)")
            if useStatic {
                args.append("-L\(swiftStaticLibPath)")
            }

            if usingSwiftc {
                // swiftc needs -Xlinker format for rpath.
                //
                // A static link carries **no rpath at all** (GitLab #600). The
                // toolchain path used to be emitted in both modes, justified by
                // "Foundation on Linux is dynamic regardless of --static" — which
                // is not true of the toolchain we build against: `swift_static/linux`
                // ships libFoundation.a and friends, and the ARO toolchain itself
                // is built `--static-swift-stdlib`. With the archives linked in,
                // an rpath into the build machine's toolchain is the one thing
                // standing between the output and running on a host with no Swift.
                //
                // `--dynamic` still carries it, deliberately (GitLab #602 asks
                // for `$ORIGIN` alone). That mode's deployment unit is the
                // binary *plus* the bundled `.so`s, and the bundle list is
                // still the stale Swift 5 one (GitLab #604) — dropping the
                // toolchain path before the bundle is complete would break
                // `--dynamic` on the build machine too, which is a worse
                // failure than a leaked path. It goes when #604 lands.
                if !useStatic {
                    args.append("-Xlinker")
                    args.append("-rpath")
                    args.append("-Xlinker")
                    args.append(swiftLibPath)
                    args.append("-Xlinker")
                    args.append("-rpath")
                    args.append("-Xlinker")
                    args.append("$ORIGIN")
                }

                if useStatic {
                    args.append("-Xlinker")
                    args.append("-Bstatic")
                    // Resolve the archives as a group (GitLab #600).
                    //
                    // A static linker resolves left to right and takes one
                    // pass, so an archive can only satisfy something named
                    // *before* it. These are mutually dependent — Foundation
                    // calls DispatchIO, swiftDispatch calls back into
                    // Foundation — and no single ordering satisfies both.
                    // Hand-ordering got it to 538 undefined references, all
                    // of them Synchronization, DispatchIO and CFURLSession:
                    // archives named too early to be seen by what needed
                    // them.
                    //
                    // `--start-group` makes the linker repeat the set until
                    // it stops resolving anything, which is the standard
                    // answer to circular static dependencies and removes the
                    // ordering question rather than answering it again.
                    args.append("-Xlinker")
                    args.append("--start-group")
                }
                args.append("-lswiftCore")
                args.append("-lswift_Concurrency")
                args.append("-lswiftGlibc")
                args.append("-lswiftDispatch")
                args.append("-ldispatch")             // libdispatch — libswiftDispatch references dispatch_group_async et al.
                args.append("-lBlocksRuntime")
                args.append("-lswift_StringProcessing")
                args.append("-lswift_RegexParser")
                args.append(contentsOf: Self.stdlibExtras(in: swiftStaticLibPath, static: useStatic))
                linkedFoundationArchives = Self.foundationArchives(in: swiftStaticLibPath, static: useStatic)
                args.append(contentsOf: linkedFoundationArchives)
                if useStatic {
                    args.append("-Xlinker")
                    args.append("--end-group")
                    args.append("-Xlinker")
                    args.append("-Bdynamic")
                }
            } else {
                // clang uses -Wl format for rpath. Same logic as the swiftc
                // branch above.
                if !useStatic {
                    // See the swiftc branch: a static link needs no toolchain
                    // rpath, and keeping one ties the binary to the build
                    // machine (GitLab #600).
                    args.append("-Wl,-rpath,\(swiftLibPath)")
                    args.append("-Wl,-rpath,$ORIGIN")
                }

                // CRITICAL: When using clang to link Swift code, we need swiftrt.o
                // This object file initializes the Swift runtime (metadata registration, etc.)
                // Without it, the binary will hang during Swift runtime bootstrap
                let swiftRTPath = findSwiftRuntimeObject(swiftLibPath: useStatic ? swiftStaticLibPath : swiftLibPath)
                    ?? findSwiftRuntimeObject(swiftLibPath: swiftLibPath)
                if let rtPath = swiftRTPath {
                    debugLog("[LINKER] Found swiftrt.o at: \(rtPath)")
                    // swiftrt.o must be linked FIRST to initialize Swift runtime before any Swift code runs
                    args.insert(rtPath, at: 1)  // Insert right after compiler, before object files
                } else {
                    // Also an error (GitLab #605). "Binary may hang" is not
                    // a warning anyone can act on after the fact, and a hang
                    // is the least debuggable failure there is: `swiftrt.o`
                    // initialises the Swift runtime before any Swift code
                    // runs, so without it the binary is not merely degraded.
                    throw LinkerError.linkFailed("""
                        swiftrt.o was not found under \(swiftLibPath).

                        It initialises the Swift runtime before main, and a \
                        binary linked without it hangs rather than failing, \
                        so this stops here instead.

                        Point SWIFT_LIB_PATH at a complete toolchain \
                        directory.
                        """)
                }

                if useStatic {
                    args.append("-Wl,-Bstatic")
                    // Same group as the swiftc branch above (GitLab #600):
                    // these archives are mutually dependent and a single
                    // left-to-right pass cannot satisfy them.
                    args.append("-Wl,--start-group")
                }
                args.append("-lswiftCore")
                args.append("-lswift_Concurrency")
                args.append("-lswiftGlibc")
                args.append("-lswiftDispatch")
                args.append("-ldispatch")             // libdispatch — libswiftDispatch references dispatch_group_async et al.
                args.append("-lBlocksRuntime")
                args.append("-lswift_StringProcessing")
                args.append("-lswift_RegexParser")
                args.append("-lswiftSwiftOnoneSupport")
                args.append(contentsOf: Self.stdlibExtras(in: swiftStaticLibPath, static: useStatic))
                linkedFoundationArchives = Self.foundationArchives(in: swiftStaticLibPath, static: useStatic)
                args.append(contentsOf: linkedFoundationArchives)
                if useStatic {
                    args.append("-Wl,--end-group")
                    args.append("-Wl,-Bdynamic")
                }
            }
        } else {
            FileHandle.standardError.write(Data("[LINKER] WARNING: Swift library path not found\n".utf8))
        }

        args.append("-lpthread")
        args.append("-ldl")
        args.append("-lm")
        // The C++ runtime (BoringSSL) and zlib. Under `--static` they are
        // linked as archives when the host has them (GitLab #626) — both
        // ship on the Swift images (`libstdc++.a` with GCC, `libz.a` with
        // zlib1g-dev) — which leaves libc, libm, libpthread, libdl and
        // libcurl as the whole dynamic remainder. Where an archive is
        // missing the shared library is used, as before, and `--verbose`
        // says which.
        let staticCxxAndZlib = linkingStatically
            ? Self.staticArchivesAvailable(["libstdc++.a", "libz.a"], compiler: args[0])
            : []
        for (flag, archive) in [("-lstdc++", "libstdc++.a"), ("-lz", "libz.a")] {
            if staticCxxAndZlib.contains(archive) {
                args.append(contentsOf: ["-Wl,-Bstatic", flag, "-Wl,-Bdynamic"])
            } else {
                if linkingStatically { debugLog("[LINKER] \(archive) not found; \(flag) links the shared library") }
                args.append(flag)
            }
        }
        // libstdc++.a needs libgcc_eh's unwinder rather than libgcc_s.so.
        if staticCxxAndZlib.contains("libstdc++.a") {
            args.append("-static-libgcc")
        }

        // What the Foundation C shims call into, when they were linked
        // (GitLab #600). `lib_CFURLSessionInterface.a` is a thin wrapper
        // over libcurl and `lib_CFXMLInterface.a` over libxml2, so naming
        // the archive without the library it wraps trades one set of
        // undefined references for another.
        //
        // Outside the `-Bstatic` bracket deliberately: these are the
        // host's, and a glibc `--static` build was never claiming
        // otherwise — ARO-0093 lists libc, libcurl and libz as the
        // dynamic remainder on Linux. `--target linux-musl` takes the
        // branch above instead and resolves them from the SDK.
        if linkedFoundationArchives.contains("-l_CFURLSessionInterface") {
            args.append("-lcurl")
        }
        // No `-lxml2`, even though `lib_CFXMLInterface.a` is named
        // above. The archive is offered so that a program reaching
        // FoundationXML links rather than fails; nothing in this tree
        // does — `grep -rn 'import FoundationXML' Sources/` is empty —
        // so naming libxml2 unconditionally put a dependency in every
        // produced binary that no produced binary calls. That is the
        // same mistake `-lxml2` made when it outlived the Kanna → SwiftSoup
        // migration (GitLab #456), and `static:deps:app` caught it the
        // second time within one pipeline.
        // No unconditional -lxml2: the Parse action moved from Kanna to pure-Swift
        // SwiftSoup, so nothing in the runtime links libxml2 any more
        // (GitLab #456). The flag survived the migration and was
        // making every produced binary depend on a system library it
        // never called — the opposite of what --static is for.
        // Same reasoning as the macOS branch (GitLab #455): the autolink
        // directive names `-lgit2` regardless, so the search path decides
        // whether it resolves to an archive or a shared object — and
        // under `--dynamic` the shared object is the answer the user
        // asked for.
        args.append(contentsOf: Libgit2Locator.linkerArguments(for: libgit2Linkage))
        args.append("-lgit2")    // libgit2 for Git actions

        // No `-rdynamic` here either (GitLab #607). The comment that used to
        // sit here said "the feature-set lookup uses the static registry
        // instead" — describing a registry that did not exist yet. It does
        // now, so the claim and the code agree.

        // Dead code stripping on Linux
        if options.deadStrip {
            args.append("-Xlinker")
            args.append("--gc-sections")
        }
        #elseif os(Windows)
        // Windows platform libraries
        // libARORuntime.a is a Swift static library. On Windows:
        // - At link time, we need import libraries (.lib) to resolve external symbols
        // - At runtime, the corresponding DLLs must be in PATH
        //
        // The Swift runtime DLLs should be in PATH from the Swift installation.
        // We add -L for the SDK's import libraries.

        if let swiftLibPath = findSwiftLibPath() {
            FileHandle.standardError.write(Data("[LINKER-WIN] Found Swift lib path: \(swiftLibPath)\n".utf8))
            args.append("-L\(swiftLibPath)")

            // CRITICAL: Link swiftrt.obj to initialize Swift runtime on Windows
            // Without this, the binary will crash with ACCESS_VIOLATION at startup
            if let swiftRTPath = findWindowsSwiftRuntimeObject(swiftLibPath: swiftLibPath) {
                FileHandle.standardError.write(Data("[LINKER-WIN] Found swiftrt at: \(swiftRTPath)\n".utf8))
                // Insert right after compiler, before object files
                args.insert(swiftRTPath, at: 1)
            } else {
                FileHandle.standardError.write(Data("[LINKER-WIN] WARNING: swiftrt not found - binary may crash at runtime\n".utf8))
            }

            // Also add the runtime lib path in case import libs are there
            // C:\Users\runneradmin\AppData\Local\Programs\Swift\Runtimes\VERSION\usr\lib
            if let runtimeLibPath = ProcessInfo.processInfo.environment["PATH"]?
                .components(separatedBy: ";")
                .first(where: { $0.contains("Swift\\Runtimes") && $0.contains("\\bin") }) {
                // Convert bin path to lib path
                let libPath = runtimeLibPath.replacingOccurrences(of: "\\bin", with: "\\lib")
                FileHandle.standardError.write(Data("[LINKER-WIN] Also checking runtime lib: \(libPath)\n".utf8))
                if FileManager.default.fileExists(atPath: libPath) {
                    args.append("-L\(libPath)")
                }
            }
        } else {
            FileHandle.standardError.write(Data("[LINKER-WIN] WARNING: Swift library path not found!\n".utf8))
        }

        // Windows CRT and system libraries
        // These resolve symbols like strdup (_strdup on Windows), _wassert, etc.
        // Note: On Windows, strdup is deprecated in favor of _strdup
        // The UCRT provides these via msvcrt.lib or ucrt.lib

        // Add UCRT library path from Windows SDK if available
        if let ucrtPath = findWindowsUCRTPath() {
            FileHandle.standardError.write(Data("[LINKER-WIN] Found UCRT path: \(ucrtPath)\n".utf8))
            args.append("-L\(ucrtPath)")
        }

        // Add VC runtime library path if available
        if let vcrtPath = findWindowsVCRuntimePath() {
            FileHandle.standardError.write(Data("[LINKER-WIN] Found VC runtime path: \(vcrtPath)\n".utf8))
            args.append("-L\(vcrtPath)")
        }

        // Add Windows UM (user mode) library path for kernel32.lib, user32.lib, etc.
        if let umPath = findWindowsUMPath() {
            FileHandle.standardError.write(Data("[LINKER-WIN] Found Windows UM path: \(umPath)\n".utf8))
            args.append("-L\(umPath)")
        }

        // The C runtime. GitLab #461 asks for the static CRT (`/MT`)
        // so the .exe does not need the VC redistributable installed.
        //
        // That is only half the promise, and the smaller half. The
        // Swift runtime on Windows ships as DLLs — the toolchain has no
        // `swift_static` equivalent — so the .exe still needs
        // swiftCore.dll and friends on PATH regardless of the CRT
        // choice. Linking the static CRT is worth doing anyway: it
        // removes one class of "works on my machine" for a flag we
        // already accept, and it is the piece that will still be
        // correct when the runtime side becomes possible.
        //
        // Fully-static Windows is therefore *not* claimed. See
        // ARO-0093 for what `--static` does and does not mean here.
        args.append(contentsOf: WindowsCRT.libraries(linkMode: options.linkMode))
        args.append("-lkernel32")           // Windows kernel functions
        args.append("-luser32")             // Windows user functions
        args.append("-lws2_32")             // Windows sockets (networking)
        args.append("-ladvapi32")           // Advanced Windows API
        args.append("-lshell32")            // Shell functions
        #endif

        // Optimizations
        if options.optimize || options.optimizeForSize {
            if options.optimizeForSize {
                args.append("-Os")
            } else {
                args.append("-O2")
            }
            args.append("-flto=thin")  // Thin LTO for faster linking
        }

        // Strip symbols
        if options.strip {
            #if os(macOS)
            args.append("-Wl,-S")  // Strip debug symbols
            args.append("-Wl,-x")  // Strip local symbols
            #else
            args.append("-s")  // Strip all symbols
            #endif
        }

        #if os(Linux)
        debugLog("[LINKER] Arguments built, calling runProcess...")
        debugLog("[LINKER] Total args: \(args.count)")
        #endif

        try runProcess(args)

        #if os(Linux)
        debugLog("[LINKER] runProcess completed successfully")
        #endif
    }

    // MARK: - Private Methods

    /// Log a debug message (only when verbose is enabled)
    private func debugLog(_ message: String) {
        guard verbose else { return }
        FileHandle.standardError.write(Data("\(message)\n".utf8))
    }

    /// Cached results of the two toolchain lookups below (GitLab #717).
    ///
    /// Both spawn `which`, and both are called several times per build —
    /// `findSwiftLibPath()` from `link()` twice, from `compileAndLink`, and
    /// from `staticSwiftLibPath()`. The lookups answer a question about the
    /// machine, which cannot change during one `aro build`, so one answer per
    /// `CCompiler` is enough. `.some(nil)` records a lookup that found
    /// nothing, so a failed search is not repeated either.
    private var cachedCompiler: String?
    private var cachedSwiftLibPath: String??

    private func findCompiler() -> String {
        if let cached = cachedCompiler { return cached }
        let resolved = computeCompiler()
        cachedCompiler = resolved
        return resolved
    }

    private func findSwiftLibPath() -> String? {
        if let cached = cachedSwiftLibPath { return cached }
        let resolved = computeSwiftLibPath()
        cachedSwiftLibPath = resolved
        return resolved
    }

    /// The C compiler used to link.
    ///
    /// On Linux this is clang rather than swiftc: swiftc on GitHub Actions
    /// runners hangs intermittently, while clang works consistently when the
    /// Swift runtime libraries are named explicitly.
    ///
    /// The three per-platform candidate lists this used to carry are now one
    /// entry in `Toolchain` (GitLab #733). gcc stays a separate, later lookup
    /// because it is a different compiler rather than another place clang
    /// lives — the macOS list had `/usr/bin/gcc` sitting in the middle of the
    /// clang candidates.
    private func computeCompiler() -> String {
        if let clang = Toolchain.find("clang") {
            debugLog("[LINKER] Found clang at \(clang)")
            return clang
        }
        if let gcc = Toolchain.find("gcc") {
            debugLog("[LINKER] No clang; falling back to \(gcc)")
            return gcc
        }

        // Nothing found. A bare name may still resolve against a PATH this
        // process cannot see, so hand one over rather than failing here.
        #if os(Linux)
        FileHandle.standardError.write(Data("[LINKER] WARNING: No compiler found, returning clang-14\n".utf8))
        return "clang-14"
        #else
        FileHandle.standardError.write(Data("[LINKER] WARNING: No compiler found, returning clang\n".utf8))
        return Toolchain.resolve("clang")
        #endif
    }

    /// Public accessor for Swift library path (for debugging)
    public func getSwiftLibPath() -> String? {
        return findSwiftLibPath()
    }

    /// Decide how libgit2 links, and say so when it cannot be static.
    ///
    /// A dynamic fallback is a real outcome, not a detail: the binary
    /// will carry a third-party dependency and fail the ARO-0093 check.
    /// Naming the fix at build time beats letting the gate report it
    /// later with no context (GitLab #455).
    /// Link a fully static Linux executable against the Swift Static Linux
    /// SDK (GitLab #454, #606).
    ///
    /// Fails rather than falling back. `--target *-linux-musl` is a request
    /// for a binary with no dynamic dependencies; quietly producing a
    /// glibc-linked one — or linking a glibc runtime archive or a glibc
    /// libgit2 into it — hands back something that passes every local check
    /// and fails on the `alpine` container it was built for. Every missing
    /// piece is an error naming the fix.
    ///
    /// The line mirrors `swiftc -static-executable` with the same SDK:
    /// `swiftrt.o`, the objects, the runtime archive, then every Swift,
    /// Foundation and C archive as one group — full Foundation, because the
    /// SDK ships it (GitLab #622).
    private func linkMusl(
        objectFiles: [String],
        outputPath: String,
        outputType: OutputType,
        options: LinkOptions
    ) throws {
        guard outputType == .executable else {
            throw LinkerError.linkFailed("--target \(options.buildTarget.rawValue) produces executables only")
        }
        guard let triple = options.buildTarget.triple,
              let arch = options.buildTarget.architecture else {
            throw LinkerError.linkFailed("--target \(options.buildTarget.rawValue) has no triple")
        }
        guard let sdk = StaticLinuxSDK.locate(triple: triple, executablePath: CommandLine.arguments.first) else {
            throw LinkerError.linkFailed("""
                --target \(options.buildTarget.rawValue) needs the Swift Static Linux SDK, and no \
                SDK for \(triple) was found.

                Install it (the SDK must match the Swift release the runtime was built with):
                  \(StaticLinuxSDK.installCommand(swiftVersion: StaticLinuxSDK.suggestedSwiftVersion(host: SwiftRuntimeVersionGuard.hostToolchainVersion())))

                Or point at an existing one:
                  export \(StaticLinuxSDK.overrideEnvVar)=/path/to/sdk
                """)
        }
        debugLog("[LINKER] musl SDK: \(sdk.sysroot)")
        guard FileManager.default.fileExists(atPath: sdk.swiftrtObject) else {
            throw LinkerError.linkFailed("""
                The Static Linux SDK at \(sdk.sysroot) has no \(sdk.swiftrtObject). \
                Without it the binary carries no Swift metadata registration and \
                crashes on first use; reinstall the SDK.
                """)
        }
        guard let runtimePath = runtimeLibraryPath else {
            throw LinkerError.linkFailed("--target \(options.buildTarget.rawValue): no musl libARORuntime.a")
        }
        guard let libgit2 = Libgit2Locator.resolveMusl(
            architecture: arch,
            searchRoots: Libgit2Locator.toolchainRoots(runtimeLibraryPath: runtimePath)
                + [FileManager.default.currentDirectoryPath]) else {
            throw LinkerError.linkFailed("""
                --target \(options.buildTarget.rawValue) needs libgit2 built for musl, and none was found.

                Build it:
                  Scripts/build-static-libgit2.sh --musl --arch \(arch)

                Or point at one:
                  export \(Libgit2Locator.muslOverrideEnvVar)=/path/to/libgit2.a
                """)
        }
        let linker = try Self.muslLinker()

        var args = [linker.clang]
        args.append(contentsOf: StaticLinuxSDK.linkerArguments(for: sdk))
        if let ldPath = linker.ldPath {
            args.append("--ld-path=\(ldPath)")
        }
        args.append(sdk.swiftrtObject)
        args.append(contentsOf: objectFiles)
        args.append(contentsOf: ["-o", outputPath])

        // The runtime by path: `-lARORuntime` would search `-L` order, and
        // the glibc archive sitting in a neighbouring directory must not be
        // the one it finds.
        args.append(runtimePath)
        args.append(contentsOf: Libgit2Locator.linkerArguments(for: libgit2))
        args.append(contentsOf: StaticLinuxSDK.libraryArguments(for: sdk))

        if options.deadStrip || options.optimizeForSize || options.strip {
            args.append(contentsOf: ["-Xlinker", "--gc-sections"])
        }
        if options.strip {
            args.append("-s")
        }
        try runProcess(args)
    }

    /// The clang that drives a musl link, and `ld.lld` when it is not where
    /// clang would look for it.
    ///
    /// `ARO_MUSL_CC` wins. Otherwise the clang beside `swift` — the Swift
    /// toolchain's own, the same one `swift build --swift-sdk` uses and the
    /// release the SDK was built for — then any clang. A Swift toolchain on
    /// Linux ships `ld.lld`; on macOS it comes from Homebrew (`brew install
    /// lld`, or `llvm`), and Apple's linker cannot write ELF, so a missing
    /// `ld.lld` is an error rather than a link that fails cryptically.
    /// The clang a musl link is driven by, without asking about lld.
    public static func muslClang() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let override = env["ARO_MUSL_CC"], !override.isEmpty { return override }
        if let swift = ToolResolver.searchPATH("swift") {
            let sibling = URL(fileURLWithPath: swift).resolvingSymlinksInPath()
                .deletingLastPathComponent().appendingPathComponent("clang").path
            if FileManager.default.isExecutableFile(atPath: sibling) { return sibling }
        }
        return Toolchain.find("clang")
    }

    public static func muslLinker() throws -> (clang: String, ldPath: String?) {
        let env = ProcessInfo.processInfo.environment
        guard let clang = muslClang() else {
            throw LinkerError.linkFailed("--target linux-musl needs clang to link; none was found")
        }

        let clangDir = URL(fileURLWithPath: clang).resolvingSymlinksInPath().deletingLastPathComponent().path
        if FileManager.default.isExecutableFile(atPath: "\(clangDir)/ld.lld") {
            return (clang, nil)
        }
        let candidates = [
            env["ARO_LLD"],
            ToolResolver.searchPATH("ld.lld"),
            "/opt/homebrew/opt/lld/bin/ld.lld",
            "/opt/homebrew/opt/llvm@20/bin/ld.lld",
            "/opt/homebrew/opt/llvm/bin/ld.lld",
            "/usr/local/opt/lld/bin/ld.lld",
            "/usr/local/opt/llvm/bin/ld.lld",
            "/usr/bin/ld.lld",
        ].compactMap { $0 }
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            return (clang, candidate)
        }
        throw LinkerError.linkFailed("""
            --target linux-musl links with ld.lld, and none was found.
            \(isDarwinHost ? "On macOS: brew install lld" : "Install lld (apt-get install lld), or the Swift toolchain, which ships it.")
            Or point ARO_LLD at one.
            """)
    }

    /// Which of `archives` the link compiler can find, by asking it
    /// (`-print-file-name` answers with a path when the file is on its
    /// search path, and with the bare name when it is not).
    static func staticArchivesAvailable(_ archives: [String], compiler: String) -> Set<String> {
        var found = Set<String>()
        for archive in archives {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: compiler)
            process.arguments = ["-print-file-name=\(archive)"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            // A compiler that cannot be asked is one whose archives we do not
            // know about: the shared library is then the safe answer.
            guard (try? process.run()) != nil else { continue }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let answer = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if answer.hasPrefix("/"), FileManager.default.fileExists(atPath: answer) {
                found.insert(archive)
            }
        }
        return found
    }

    private static var isDarwinHost: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    private func resolveLibgit2(linkMode: LinkMode) -> Libgit2Linkage {
        let linkage = Libgit2Locator.resolve(
            linkMode: linkMode,
            searchRoots: Libgit2Locator.toolchainRoots(runtimeLibraryPath: runtimeLibraryPath))
        switch (linkMode, linkage) {
        case (.dynamicLink, .dynamicLibrary):
            debugLog("[LINKER] libgit2: linking the shared library (--dynamic). "
                   + "The binary will need libgit2 installed on the host.")
        case (.dynamicLink, .staticArchive):
            // Asked for dynamic, got static. Say so at normal verbosity:
            // the user picked the flag to get a smaller binary that
            // resolves libgit2 from the host, and this one will not.
            let warning = "[aro build] --dynamic: no libgit2 shared library on this host; "
                        + "linking the static archive instead.\n"
            FileHandle.standardError.write(Data(warning.utf8))
        case (.staticLink, .dynamicLibrary):
            // Normal verbosity, not debugLog (GitLab #611). This is the
            // default link mode failing to keep its own promise: nothing
            // ships `lib/aro/libgit2.a` yet, so on an installed `aro` this
            // branch is the *common* case, and the output carries a
            // libgit2 dylib — a third-party dynamic dependency the
            // standalone contract says it has none of. A build that
            // quietly produces a binary the gate would reject teaches the
            // user nothing until the target machine does.
            let warning = "[aro build] --static: no static libgit2 found; linking the shared library. "
                        + "The binary will depend on libgit2 being installed on the target. "
                        + "Run Scripts/build-static-libgit2.sh, or set "
                        + "\(Libgit2Locator.overrideEnvVar)=/path/to/libgit2.a\n"
            FileHandle.standardError.write(Data(warning.utf8))
        case (.staticLink, .staticArchive):
            debugLog("[LINKER] libgit2: linking the static archive")
        }
        return linkage
    }



    // MARK: - Foundation on Linux (GitLab #600)

    /// The Foundation libraries to name on a Linux link, in dependency order.
    ///
    /// These used to be emitted *after* `-Wl,-Bdynamic`, with the comment that
    /// "Foundation on Linux is dynamic-only … not shipped in swift_static".
    /// That is false for the toolchain ARO builds against:
    ///
    /// ```
    /// $ docker run --rm swift:6.3-jammy ls /usr/lib/swift_static/linux
    /// libFoundation.a  libFoundationEssentials.a  libFoundationInternationalization.a
    /// libFoundationNetworking.a  libFoundationXML.a  lib_FoundationICU.a …
    /// ```
    ///
    /// The ARO toolchain is itself built `--static-swift-stdlib` and imports
    /// Foundation everywhere, which is direct proof the archives link. The
    /// claim was the stated reason a glibc `--static` build could not be
    /// standalone, and it was repeated into the proposal, the README and two
    /// CI jobs.
    ///
    /// `swift_static/linux/static-stdlib-args.lnk` is the toolchain's own
    /// authority for this list. Each name here is checked against the
    /// directory before it is emitted, so a toolchain that ships a different
    /// subset links with what it has rather than failing on a missing archive.
    ///
    /// In dynamic mode the list is the three shared objects it always was.
    static func foundationArchives(in staticLibPath: String, static useStatic: Bool) -> [String] {
        guard useStatic else {
            return ["-lFoundation", "-lFoundationEssentials", "-lFoundationNetworking"]
        }

        // Ask the toolchain first (GitLab #600).
        //
        // `static-stdlib-args.lnk` is what `swiftc --static-stdlib` itself
        // reads, so it names every archive in the order the toolchain wants
        // them — including the ones a hand-kept list forgets. The list below
        // forgot `CFURLSessionInterface`, `swiftSynchronization` and the
        // Dispatch archives, which is 546 undefined references at link time:
        //
        //     undefined reference to 'CFURLSessionEasyCodeCOULDNT_CONNECT'
        //     undefined reference to '$s15Synchronization12_MutexHandleV…'
        //     undefined reference to '$s8Dispatch0A2IOC4read…'
        //
        // Only `-l` entries naming an archive that is actually present are
        // taken. The file also names system libraries (`-lcurl`, `-licuuc`)
        // which are not in `swift_static` and must stay outside the
        // `-Bstatic` bracket; they are filtered out there.
        //
        // **Added to the Foundation list, not substituted for it.** The file
        // is the *stdlib* argument list and does not name `-lFoundation` at
        // all; using it alone traded 546 undefined references for 2184, now
        // for `FileHandle` and `NSCondition` themselves. The two lists cover
        // different halves and the link needs both.

        // Dependency order, most dependent first: the umbrella modules, then
        // what they rest on. A static linker resolves left to right, so
        // `-lFoundation` has to precede `-l_FoundationICU`.
        let candidates = [
            "FoundationNetworking",
            "FoundationXML",
            "Foundation",
            "FoundationInternationalization",
            "FoundationEssentials",
            "_FoundationICU",
            "_FoundationCollections",
            "_FoundationCShims",
            "CoreFoundation",

            // The C shims the two umbrella modules above rest on, by the
            // names the toolchain actually files them under (GitLab #600).
            //
            // This is what the remaining 368 undefined references were.
            // `CFURLSessionEasyHandleInit` and the rest live in
            // `lib_CFURLSessionInterface.a` — with a **leading underscore**,
            // which is why a list spelling it `CFURLSessionInterface` found
            // nothing and why the symbols did not move when the archives were
            // reordered or wrapped in `--start-group`. The `ls` in
            // `static:deps:app` settles it: the image ships
            // `lib_CFURLSessionInterface.a`, `lib_CFXMLInterface.a` and
            // `libswiftSynchronization.a`. They were never missing; they were
            // never named.
            //
            // The other half of the earlier inference was that
            // `static-stdlib-args.lnk` would supply them. It does when the
            // toolchain ships it, and `swift:6.3-jammy` does not — so naming
            // them here is what makes the link work on the image CI runs.
            "_CFURLSessionInterface",
            "_CFXMLInterface"
        ]
        let available = candidates.filter {
            FileManager.default.fileExists(atPath: "\(staticLibPath)/lib\($0).a")
        }
        // A toolchain with none of them is one where the old claim was true;
        // fall back rather than link nothing.
        guard !available.isEmpty else {
            return ["-lFoundation", "-lFoundationEssentials", "-lFoundationNetworking"]
        }

        var out = available.map { "-l\($0)" }

        // Then whatever else the toolchain says it needs and this list does
        // not already name: `CFURLSessionInterface` (Foundation's curl shim),
        // `swiftSynchronization`, Dispatch's archives. Those three were 546
        // undefined references before the file was consulted at all.
        if let fromToolchain = archivesFromStaticStdlibArgs(in: staticLibPath) {
            let already = Set(out)
            out.append(contentsOf: fromToolchain.filter { !already.contains($0) })
        }
        return out
    }

    /// Standard-library archives beyond the fixed set above, when the
    /// toolchain ships them.
    ///
    /// `libswiftSynchronization.a` is the one that matters (GitLab #600):
    /// `Synchronization.Mutex` is referenced from Foundation and from ARO's
    /// own runtime, and it was in the 368 undefined references purely because
    /// nothing named it. Guarded by existence rather than appended blindly —
    /// the module is new enough that an older toolchain has no archive for it
    /// and `-lswiftSynchronization` would fail the link outright.
    ///
    /// Empty in dynamic mode: the shared libraries come from the toolchain's
    /// rpath and need no naming.
    static func stdlibExtras(in staticLibPath: String, static useStatic: Bool) -> [String] {
        guard useStatic else { return [] }
        return ["swiftSynchronization", "swiftObservation"]
            .filter { FileManager.default.fileExists(atPath: "\(staticLibPath)/lib\($0).a") }
            .map { "-l\($0)" }
    }

    /// The `-l` entries of `static-stdlib-args.lnk` that name an archive
    /// present in `staticLibPath`, in the file's own order.
    ///
    /// Returns nil when the file is absent or unreadable, so the caller
    /// falls back to its own list rather than linking nothing.
    static func archivesFromStaticStdlibArgs(in staticLibPath: String) -> [String]? {
        let path = "\(staticLibPath)/static-stdlib-args.lnk"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }

        var seen = Set<String>()
        var out: [String] = []
        for token in text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }) {
            guard token.hasPrefix("-l") else { continue }
            let name = String(token.dropFirst(2))
            guard !name.isEmpty else { continue }
            // Present as an archive here, or it belongs to the dynamic side.
            guard FileManager.default.fileExists(atPath: "\(staticLibPath)/lib\(name).a") else { continue }
            guard seen.insert(name).inserted else { continue }
            out.append("-l\(name)")
        }
        return out
    }

    private func computeSwiftLibPath() -> String? {
        // Check environment variable first (allows CI/CD to override)
        if let envPath = ProcessInfo.processInfo.environment["SWIFT_LIB_PATH"] {
            debugLog("[LINKER] SWIFT_LIB_PATH env: \(envPath)")
            if FileManager.default.fileExists(atPath: envPath) {
                debugLog("[LINKER] Using SWIFT_LIB_PATH: \(envPath)")
                return envPath
            } else {
                debugLog("[LINKER] SWIFT_LIB_PATH does not exist!")
            }
        } else {
            debugLog("[LINKER] SWIFT_LIB_PATH not set")
        }

        #if os(Windows)
        // Windows: Find Swift library path for import libraries (.lib files)
        // Import libs are in: toolchain\usr\lib\swift\windows\x86_64\

        FileHandle.standardError.write(Data("[LINKER-WIN] Searching for Swift library path...\n".utf8))

        // Try to find swift.exe and derive library path from it
        do {
            let whereProcess = Process()
            whereProcess.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\where.exe")
            whereProcess.arguments = ["swift"]

            let wherePipe = Pipe()
            whereProcess.standardOutput = wherePipe
            whereProcess.standardError = FileHandle.nullDevice

            try whereProcess.run()
            whereProcess.waitUntilExit()

            FileHandle.standardError.write(Data("[LINKER-WIN] where swift exit status: \(whereProcess.terminationStatus)\n".utf8))

            if whereProcess.terminationStatus == 0 {
                let data = wherePipe.fileHandleForReading.readDataToEndOfFile()
                if let output = String(data: data, encoding: .utf8) {
                    FileHandle.standardError.write(Data("[LINKER-WIN] where swift output: \(output.trimmingCharacters(in: .whitespacesAndNewlines))\n".utf8))
                    let paths = output.components(separatedBy: .newlines).filter { !$0.isEmpty }
                    if let swiftPath = paths.first?.trimmingCharacters(in: .whitespaces) {
                        FileHandle.standardError.write(Data("[LINKER-WIN] Swift path: \(swiftPath)\n".utf8))
                        // Swift is at: C:\path\to\toolchain\usr\bin\swift.exe
                        // Import libs are at: C:\path\to\toolchain\usr\lib\swift\windows\x86_64\
                        if let binRange = swiftPath.range(of: "\\bin\\", options: .backwards) {
                            let usrPath = String(swiftPath[..<binRange.lowerBound])
                            FileHandle.standardError.write(Data("[LINKER-WIN] usr path: \(usrPath)\n".utf8))
                            // Try architecture-specific path first (contains .lib import libraries)
                            let archLibPath = usrPath + "\\lib\\swift\\windows\\x86_64"
                            FileHandle.standardError.write(Data("[LINKER-WIN] Checking arch path: \(archLibPath)\n".utf8))
                            if FileManager.default.fileExists(atPath: archLibPath) {
                                FileHandle.standardError.write(Data("[LINKER-WIN] Found at arch path!\n".utf8))
                                return archLibPath
                            }
                            // Fall back to platform path
                            let libPath = usrPath + "\\lib\\swift\\windows"
                            FileHandle.standardError.write(Data("[LINKER-WIN] Checking platform path: \(libPath)\n".utf8))
                            if FileManager.default.fileExists(atPath: libPath) {
                                FileHandle.standardError.write(Data("[LINKER-WIN] Found at platform path!\n".utf8))
                                return libPath
                            }
                        } else {
                            FileHandle.standardError.write(Data("[LINKER-WIN] Could not find \\bin\\ in path\n".utf8))
                        }
                    }
                }
            }
        } catch {
            FileHandle.standardError.write(Data("[LINKER-WIN] Error running where: \(error)\n".utf8))
        }

        // Check SDKROOT environment variable - Swift import libs are in the SDK, not the toolchain
        if let sdkRoot = ProcessInfo.processInfo.environment["SDKROOT"] {
            FileHandle.standardError.write(Data("[LINKER-WIN] SDKROOT: \(sdkRoot)\n".utf8))
            // Import libs are at: SDKROOT\usr\lib\swift\windows\x86_64
            // Handle trailing backslash in SDKROOT
            let cleanSdkRoot = sdkRoot.hasSuffix("\\") ? String(sdkRoot.dropLast()) : sdkRoot
            let sdkLibPath = cleanSdkRoot + "\\usr\\lib\\swift\\windows\\x86_64"
            let sdkLibPathAlt = cleanSdkRoot + "\\usr\\lib\\swift\\windows"  // Without arch suffix
            FileHandle.standardError.write(Data("[LINKER-WIN] Checking SDK path: \(sdkLibPath)\n".utf8))
            if FileManager.default.fileExists(atPath: sdkLibPath) {
                FileHandle.standardError.write(Data("[LINKER-WIN] Found at SDK path!\n".utf8))
                return sdkLibPath
            }
            if FileManager.default.fileExists(atPath: sdkLibPathAlt) {
                FileHandle.standardError.write(Data("[LINKER-WIN] Found at SDK alt path!\n".utf8))
                return sdkLibPathAlt
            }
        }

        // Check common installation locations (GitHub Actions Windows runner)
        FileHandle.standardError.write(Data("[LINKER-WIN] Checking common paths...\n".utf8))
        let commonPaths = [
            // SDK paths (where import libs actually live)
            "C:\\Users\\runneradmin\\AppData\\Local\\Programs\\Swift\\Platforms\\6.3.2\\Windows.platform\\Developer\\SDKs\\Windows.sdk\\usr\\lib\\swift\\windows\\x86_64",
            "C:\\Users\\runneradmin\\AppData\\Local\\Programs\\Swift\\Platforms\\6.3.2\\Windows.platform\\Developer\\SDKs\\Windows.sdk\\usr\\lib\\swift\\windows",
            // Toolchain paths (fallback)
            "C:\\Users\\runneradmin\\AppData\\Local\\Programs\\Swift\\Toolchains\\6.3.2+Asserts\\usr\\lib\\swift\\windows\\x86_64",
            "C:\\Users\\runneradmin\\AppData\\Local\\Programs\\Swift\\Toolchains\\6.3.2+Asserts\\usr\\lib\\swift\\windows",
            "C:\\Library\\Developer\\Toolchains\\unknown-Asserts-development.xctoolchain\\usr\\lib\\swift\\windows\\x86_64",
            "C:\\Swift\\Toolchains\\0.0.0+Asserts\\usr\\lib\\swift\\windows\\x86_64"
        ]

        for path in commonPaths {
            FileHandle.standardError.write(Data("[LINKER-WIN] Checking: \(path)\n".utf8))
            if FileManager.default.fileExists(atPath: path) {
                FileHandle.standardError.write(Data("[LINKER-WIN] Found!\n".utf8))
                return path
            }
        }

        FileHandle.standardError.write(Data("[LINKER-WIN] No Swift lib path found\n".utf8))
        return nil
        #else
        // The Swift library path is derived from the `swift` *on PATH*, and
        // deliberately not from `Toolchain.find("swift")`: this has to be the
        // toolchain the developer (or swift-actions/setup-swift) has activated,
        // not whichever one happens to sit in /usr/bin. `searchPATH` is the same
        // lookup the hand-rolled `which` subprocess here used to do (GitLab #733).
        if let swiftPath = ToolResolver.searchPATH("swift") {
            // Swift is at: /path/to/toolchain/usr/bin/swift (standard)
            //          or: /path/to/toolchain/bin/swift (swiftly)
            // Libraries at: /path/to/toolchain/usr/lib/swift/macosx
            let swiftURL = URL(fileURLWithPath: swiftPath)
            let baseDir = swiftURL
                .deletingLastPathComponent()  // Remove 'swift' → /path/bin
                .deletingLastPathComponent()  // Remove 'bin' → /path

            #if os(macOS)
            let platformSuffix = "macosx"
            #else
            let platformSuffix = "linux"
            #endif

            // Try two possible structures:
            // 1. Standard toolchain: /path/usr/bin/swift → /path/usr/lib/swift/platform
            //    (baseDir is already at /path/usr, just add lib/swift)
            // 2. Swiftly: /path/bin/swift → /path/usr/lib/swift/platform
            //    (baseDir is at /path, need to add usr/lib/swift)
            let pathsToTry = [
                baseDir.appendingPathComponent("lib/swift/\(platformSuffix)").path,
                baseDir.appendingPathComponent("usr/lib/swift/\(platformSuffix)").path
            ]

            #if os(macOS)
            debugLog("[LINKER-MAC] swift on PATH: \(swiftPath)")
            debugLog("[LINKER-MAC] baseDir: \(baseDir.path)")
            #endif

            if let found = ToolResolver.firstExistingPath(pathsToTry) {
                return found
            }
        }
        #endif

        // Fallback to standard paths
        #if os(macOS)
        debugLog("[LINKER-MAC] Primary path discovery failed, trying fallbacks...")

        // The duplicate `which swift` block that used to sit here has been
        // removed (GitLab #717). It re-ran the exact command the primary
        // discovery above already ran, against the same two candidate
        // directories — so it could only ever succeed where the primary had
        // already returned, and otherwise cost a second process spawn per
        // call. What follows are the fallbacks that actually look somewhere
        // else.

        // Check swiftly toolchain location (~/.swiftly/toolchains/)
        // swiftly stores full toolchains here, unlike the temporary symlink directory
        let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
        let swiftlyToolchains = "\(homeDir)/.swiftly/toolchains"
        debugLog("[LINKER-MAC] Checking swiftly toolchains: \(swiftlyToolchains)")
        if let contents = try? FileManager.default.contentsOfDirectory(atPath: swiftlyToolchains) {
            // Find Swift 6.x toolchain (prefer newest)
            let swift6Toolchains = contents.filter { $0.hasPrefix("swift-6.") }.sorted().reversed()
            for toolchain in swift6Toolchains {
                let libPath = "\(swiftlyToolchains)/\(toolchain)/usr/lib/swift/macosx"
                debugLog("[LINKER-MAC] Checking swiftly: \(libPath) exists=\(FileManager.default.fileExists(atPath: libPath))")
                if FileManager.default.fileExists(atPath: libPath) {
                    return libPath
                }
            }
        }

        // Check GitHub Actions hostedtoolcache (swift-actions/setup-swift)
        let toolcache = "/Users/runner/hostedtoolcache/swift"
        debugLog("[LINKER-MAC] Checking hostedtoolcache: \(toolcache)")
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: toolcache) {
            for version in versions.filter({ $0.hasPrefix("6.") }).sorted().reversed() {
                let versionPath = "\(toolcache)/\(version)"
                if let archs = try? FileManager.default.contentsOfDirectory(atPath: versionPath) {
                    for arch in archs {
                        let libPath = "\(versionPath)/\(arch)/usr/lib/swift/macosx"
                        debugLog("[LINKER-MAC] Checking toolcache: \(libPath) exists=\(FileManager.default.fileExists(atPath: libPath))")
                        if FileManager.default.fileExists(atPath: libPath) {
                            return libPath
                        }
                    }
                }
            }
        }

        // Check Xcode toolchain (WARNING: may be incompatible Swift version)
        let xcodeLib = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/macosx"
        debugLog("[LINKER-MAC] Checking Xcode: \(xcodeLib) exists=\(FileManager.default.fileExists(atPath: xcodeLib))")
        if FileManager.default.fileExists(atPath: xcodeLib) {
            debugLog("[LINKER-MAC] WARNING: Using Xcode toolchain - may have ABI mismatch with Swift 6.3!")
            return xcodeLib
        }

        // Check usr/lib/swift
        let usrLib = "/usr/lib/swift"
        debugLog("[LINKER-MAC] Checking usrLib: \(usrLib) exists=\(FileManager.default.fileExists(atPath: usrLib))")
        if FileManager.default.fileExists(atPath: usrLib) {
            return usrLib
        }

        // Check Homebrew Swift installation
        let homebrewLib = "/opt/homebrew/opt/swift/lib/swift/macosx"
        debugLog("[LINKER-MAC] Checking Homebrew: \(homebrewLib) exists=\(FileManager.default.fileExists(atPath: homebrewLib))")
        if FileManager.default.fileExists(atPath: homebrewLib) {
            return homebrewLib
        }

        debugLog("[LINKER-MAC] WARNING: No Swift library path found!")
        #elseif os(Linux)
        // Check standard system location
        let swiftLib = "/usr/lib/swift/linux"
        if FileManager.default.fileExists(atPath: swiftLib) {
            return swiftLib
        }

        // Check GitHub Actions / common Swift installation location
        let shareSwiftLib = "/usr/share/swift/usr/lib/swift/linux"
        if FileManager.default.fileExists(atPath: shareSwiftLib) {
            return shareSwiftLib
        }

        FileHandle.standardError.write(Data("[LINKER] WARNING: Could not find Swift library path\n".utf8))
        #endif

        return nil
    }

    /// Find Windows Universal CRT library path
    /// The UCRT is part of the Windows SDK
    private func findWindowsUCRTPath() -> String? {
        #if os(Windows)
        // Common Windows SDK UCRT paths for x64
        // The UCRT is typically at: C:\Program Files (x86)\Windows Kits\10\Lib\<version>\ucrt\x64
        let windowsKitsBase = "C:\\Program Files (x86)\\Windows Kits\\10\\Lib"

        FileHandle.standardError.write(Data("[LINKER-WIN] Looking for UCRT in Windows Kits...\n".utf8))

        // Find the latest SDK version
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: windowsKitsBase) {
            // Sort versions in descending order to get the latest
            let sortedVersions = versions.filter { $0.hasPrefix("10.") }.sorted().reversed()
            for version in sortedVersions {
                let ucrtPath = "\(windowsKitsBase)\\\(version)\\ucrt\\x64"
                if FileManager.default.fileExists(atPath: ucrtPath) {
                    FileHandle.standardError.write(Data("[LINKER-WIN] Found UCRT at: \(ucrtPath)\n".utf8))
                    return ucrtPath
                }
            }
        }

        // Try hardcoded common versions
        let commonVersions = [
            "10.0.22621.0",  // Windows 11 SDK
            "10.0.22000.0",  // Windows 11 SDK
            "10.0.19041.0",  // Windows 10 SDK 2004
            "10.0.18362.0",  // Windows 10 SDK 1903
            "10.0.17763.0"   // Windows 10 SDK 1809
        ]

        for version in commonVersions {
            let ucrtPath = "\(windowsKitsBase)\\\(version)\\ucrt\\x64"
            if FileManager.default.fileExists(atPath: ucrtPath) {
                return ucrtPath
            }
        }

        FileHandle.standardError.write(Data("[LINKER-WIN] UCRT not found in Windows Kits\n".utf8))
        #endif
        return nil
    }

    /// Find Windows VC runtime library path
    /// The VC runtime is part of Visual Studio or Build Tools
    private func findWindowsVCRuntimePath() -> String? {
        #if os(Windows)
        // Common VC runtime paths for x64
        // Located at: C:\Program Files\Microsoft Visual Studio\<year>\<edition>\VC\Tools\MSVC\<version>\lib\x64
        // Or: C:\Program Files (x86)\Microsoft Visual Studio\<year>\<edition>\VC\Tools\MSVC\<version>\lib\x64

        FileHandle.standardError.write(Data("[LINKER-WIN] Looking for VC runtime...\n".utf8))

        let vsBasePaths = [
            "C:\\Program Files\\Microsoft Visual Studio",
            "C:\\Program Files (x86)\\Microsoft Visual Studio"
        ]

        let vsYears = ["2022", "2019", "2017"]
        let vsEditions = ["Enterprise", "Professional", "Community", "BuildTools"]

        for basePath in vsBasePaths {
            for year in vsYears {
                for edition in vsEditions {
                    let vcToolsPath = "\(basePath)\\\(year)\\\(edition)\\VC\\Tools\\MSVC"
                    if let versions = try? FileManager.default.contentsOfDirectory(atPath: vcToolsPath) {
                        // Get the latest version
                        if let latestVersion = versions.sorted().last {
                            let libPath = "\(vcToolsPath)\\\(latestVersion)\\lib\\x64"
                            if FileManager.default.fileExists(atPath: libPath) {
                                FileHandle.standardError.write(Data("[LINKER-WIN] Found VC runtime at: \(libPath)\n".utf8))
                                return libPath
                            }
                        }
                    }
                }
            }
        }

        FileHandle.standardError.write(Data("[LINKER-WIN] VC runtime not found\n".utf8))
        #endif
        return nil
    }

    /// Find Windows Swift runtime initialization object
    /// This is required to properly initialize the Swift runtime on Windows
    private func findWindowsSwiftRuntimeObject(swiftLibPath: String) -> String? {
        #if os(Windows)
        // On Windows, the Swift runtime initialization object is named swiftrt.obj
        // It's typically in the same directory as the Swift libraries

        let potentialPaths = [
            "\(swiftLibPath)\\swiftrt.obj",
            "\(swiftLibPath)\\..\\swiftrt.obj",  // One level up
        ]

        for path in potentialPaths {
            if FileManager.default.fileExists(atPath: path) {
                return path
            }
        }

        // Also check the toolchain path if swiftLibPath is the SDK
        // Toolchain: C:\...\Toolchains\6.3.2+Asserts\usr\lib\swift\windows\x86_64\swiftrt.obj
        if let sdkRoot = ProcessInfo.processInfo.environment["SDKROOT"],
           let toolchainRoot = sdkRoot.range(of: "Platforms") {
            let basePath = String(sdkRoot[..<toolchainRoot.lowerBound])
            let toolchainPaths = [
                "\(basePath)Toolchains\\6.3.2+Asserts\\usr\\lib\\swift\\windows\\x86_64\\swiftrt.obj",
                "\(basePath)Toolchains\\6.3.2-RELEASE\\usr\\lib\\swift\\windows\\x86_64\\swiftrt.obj"
            ]
            for path in toolchainPaths {
                let cleanPath = path.replacingOccurrences(of: "\\\\", with: "\\")
                if FileManager.default.fileExists(atPath: cleanPath) {
                    return cleanPath
                }
            }
        }

        // Try to find via swift.exe location
        do {
            let whereProcess = Process()
            whereProcess.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\where.exe")
            whereProcess.arguments = ["swift"]

            let wherePipe = Pipe()
            whereProcess.standardOutput = wherePipe
            whereProcess.standardError = FileHandle.nullDevice

            try whereProcess.run()
            whereProcess.waitUntilExit()

            if whereProcess.terminationStatus == 0 {
                let data = wherePipe.fileHandleForReading.readDataToEndOfFile()
                if let output = String(data: data, encoding: .utf8),
                   let swiftPath = output.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespaces),
                   let binRange = swiftPath.range(of: "\\bin\\", options: .backwards) {
                    let usrPath = String(swiftPath[..<binRange.lowerBound])
                    let rtPath = "\(usrPath)\\lib\\swift\\windows\\x86_64\\swiftrt.obj"
                    if FileManager.default.fileExists(atPath: rtPath) {
                        return rtPath
                    }
                }
            }
        } catch {}

        FileHandle.standardError.write(Data("[LINKER-WIN] Could not find swiftrt.obj\n".utf8))
        #endif
        return nil
    }

    /// Find Windows UM (user mode) library path for Windows API libraries
    /// Contains kernel32.lib, user32.lib, ws2_32.lib, etc.
    private func findWindowsUMPath() -> String? {
        #if os(Windows)
        let windowsKitsBase = "C:\\Program Files (x86)\\Windows Kits\\10\\Lib"

        FileHandle.standardError.write(Data("[LINKER-WIN] Looking for Windows UM libs...\n".utf8))

        if let versions = try? FileManager.default.contentsOfDirectory(atPath: windowsKitsBase) {
            let sortedVersions = versions.filter { $0.hasPrefix("10.") }.sorted().reversed()
            for version in sortedVersions {
                let umPath = "\(windowsKitsBase)\\\(version)\\um\\x64"
                if FileManager.default.fileExists(atPath: umPath) {
                    FileHandle.standardError.write(Data("[LINKER-WIN] Found Windows UM libs at: \(umPath)\n".utf8))
                    return umPath
                }
            }
        }

        // Try hardcoded common versions
        let commonVersions = [
            "10.0.22621.0",  // Windows 11 SDK
            "10.0.22000.0",  // Windows 11 SDK
            "10.0.19041.0",  // Windows 10 SDK 2004
            "10.0.18362.0",  // Windows 10 SDK 1903
            "10.0.17763.0"   // Windows 10 SDK 1809
        ]

        for version in commonVersions {
            let umPath = "\(windowsKitsBase)\\\(version)\\um\\x64"
            if FileManager.default.fileExists(atPath: umPath) {
                return umPath
            }
        }

        FileHandle.standardError.write(Data("[LINKER-WIN] Windows UM libs not found\n".utf8))
        #endif
        return nil
    }

    /// Find the Swift runtime initialization object (swiftrt.o)
    /// This object is required when linking Swift code with clang instead of swiftc
    private func findSwiftRuntimeObject(swiftLibPath: String) -> String? {
        #if os(Linux)
        // On Linux, swiftrt.o is in the architecture-specific subdirectory
        // e.g., /usr/share/swift/usr/lib/swift/linux/x86_64/swiftrt.o

        // Determine architecture
        #if arch(x86_64)
        let arch = "x86_64"
        #elseif arch(arm64)
        let arch = "aarch64"
        #else
        let arch = "x86_64"  // Default fallback
        #endif

        // Build potential paths
        let potentialPaths = [
            "\(swiftLibPath)/\(arch)/swiftrt.o",
            "\(swiftLibPath)/swiftrt.o",
            // Alternative paths based on common Swift installations
            "/usr/lib/swift/linux/\(arch)/swiftrt.o",
            "/usr/share/swift/usr/lib/swift/linux/\(arch)/swiftrt.o"
        ]

        for path in potentialPaths {
            if FileManager.default.fileExists(atPath: path) {
                return path
            }
        }

        debugLog("[LINKER] Searched for swiftrt.o in: \(potentialPaths)")
        #endif

        return nil
    }

    private func runProcess(_ args: [String]) throws {
        guard !args.isEmpty else {
            throw LinkerError.compilationFailed("No command specified")
        }

        #if os(Linux)
        debugLog("[LINKER] runProcess() called with \(args.count) args")
        #endif

        // Debug: Print command being run (only in verbose mode)
        let command = args.joined(separator: " ")
        if verbose {
            print("Running: \(command)")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        #if os(Linux)
        debugLog("[LINKER] Starting process...")
        #endif

        // Thread-safe data storage
        final class DataBox: @unchecked Sendable {
            var data = Data()
            let lock = NSLock()

            func append(_ newData: Data) {
                lock.lock()
                defer { lock.unlock() }
                data.append(newData)
            }

            func get() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return data
            }
        }

        let outputBox = DataBox()
        let errorBox = DataBox()

        do {
            try process.run()
            #if os(Linux)
            debugLog("[LINKER] Process started, waiting for exit...")
            #endif

            // Read pipes in background to prevent deadlock
            let outputHandle = outputPipe.fileHandleForReading
            let errorHandle = errorPipe.fileHandleForReading

            // Wait for the readers, do not guess at how long they need
            // (GitLab #668). This used to be two detached reads and a
            // `Thread.sleep(0.1)`, which is a race with no upper bound: a
            // large linker error — exactly the case where the output is
            // worth having — could still be arriving when the sleep ended,
            // and the `LinkerError` then carried a truncated message or an
            // empty one. Losing the diagnostic at the moment it matters most
            // is the worst available failure.
            //
            // `readDataToEndOfFile` returns when the child closes its end,
            // so the group is satisfied by the child exiting; the two reads
            // still run concurrently, which is what keeps a child that fills
            // one pipe from deadlocking on the other.
            let readers = DispatchGroup()

            DispatchQueue.global().async(group: readers) {
                let data = outputHandle.readDataToEndOfFile()
                outputBox.append(data)
            }

            DispatchQueue.global().async(group: readers) {
                let data = errorHandle.readDataToEndOfFile()
                errorBox.append(data)
            }

            process.waitUntilExit()
            readers.wait()

            #if os(Linux)
            debugLog("[LINKER] Process exited with status: \(process.terminationStatus)")
            #endif
        } catch {
            throw LinkerError.compilationFailed("Failed to run compiler: \(error)")
        }

        // Convert captured data to strings
        let errorMessage = String(data: errorBox.get(), encoding: .utf8) ?? ""
        let outputMessage = String(data: outputBox.get(), encoding: .utf8) ?? ""

        // The compiler's own chatter, on demand. This used to print on every
        // Linux build "for debugging" — on stdout, so it landed in anything
        // piping `aro build`. A failing link still reports all of it: the
        // throw below carries both streams (GitLab #672).
        if !errorMessage.isEmpty {
            debugLog("[LINKER] stderr: \(errorMessage)")
        }
        if !outputMessage.isEmpty {
            debugLog("[LINKER] stdout: \(outputMessage)")
        }

        if process.terminationStatus != 0 {
            let combined = [errorMessage, outputMessage].filter { !$0.isEmpty }.joined(separator: "\n")
            throw LinkerError.compilationFailed(combined.isEmpty ? "Unknown error" : combined)
        }
    }
}

// MARK: - Static Plugin Symbol Renaming

/// Handles symbol renaming for statically-linked plugins using llvm-objcopy.
///
/// Each plugin exports the same C ABI symbols (aro_plugin_info, aro_plugin_execute, etc.).
/// To avoid collisions when linking multiple plugins into one binary, we rename each plugin's
/// symbols with a unique prefix: `aro_static_<pluginName>__<originalSymbol>`.
public final class PluginSymbolRenamer {

    /// The 12 C ABI symbols that every ARO plugin may export
    public static let pluginSymbols = [
        "aro_plugin_info",
        "aro_plugin_execute",
        "aro_plugin_free",
        "aro_plugin_qualifier",
        "aro_plugin_init",
        "aro_plugin_shutdown",
        "aro_plugin_on_event",
        "aro_plugin_register",
        "aro_plugin_set_invoke",
        "aro_object_read",
        "aro_object_write",
        "aro_object_list",
    ]

    /// Compute the renamed symbol for a given plugin
    public static func renamedSymbol(plugin: String, original: String) -> String {
        "aro_static_\(plugin)__\(original)"
    }

    /// Enable verbose logging
    public let verbose: Bool

    public init(verbose: Bool = false) {
        self.verbose = verbose
    }

    /// Inputs above this count are renamed through an archive round-trip rather
    /// than one `llvm-objcopy` per file.
    ///
    /// GitLab #716: the per-file loop forks `llvm-objcopy` once per object, and a
    /// Rust plugin's staticlib carries ~400 members — the same ~400 fork+execs that
    /// made `discoverSymbols` time out on a slow CI runner before it was batched.
    /// The round-trip costs a fixed three processes (`llvm-ar` in, one
    /// `llvm-objcopy` over the whole archive, `llvm-ar` out) no matter how many
    /// objects there are; below this threshold those three cost more than the
    /// forks they save.
    public static let archiveBatchThreshold = 8

    /// The `old new` pairs handed to `llvm-objcopy --redefine-syms`.
    ///
    /// One line per symbol. On Mach-O the symbols carry a leading underscore; the
    /// plain (ELF) spelling is listed on every platform as a no-op safety net,
    /// since llvm-objcopy ignores map entries for symbols the object does not
    /// define.
    public static func redefineSymsMap(pluginName: String) -> String {
        var lines: [String] = []
        for sym in pluginSymbols {
            let renamed = renamedSymbol(plugin: pluginName, original: sym)
            #if os(macOS)
            lines.append("_\(sym) _\(renamed)")
            #endif
            lines.append("\(sym) \(renamed)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Rename plugin symbols in object files so they can be statically linked without collision.
    ///
    /// - Parameters:
    ///   - objectFiles: Paths to .o files (or a single .a archive)
    ///   - pluginName: Unique plugin name used as the symbol prefix
    ///   - outputDir: Directory for renamed output files
    /// - Returns: Paths to the renamed object files
    public func renamePluginSymbols(
        objectFiles: [String],
        pluginName: String,
        outputDir: String
    ) throws -> [String] {
        guard !objectFiles.isEmpty else { return [] }

        let objcopyPath = try findLLVMObjcopy()

        // The 12 redefinitions go in a file rather than on the command line
        // (GitLab #716): 24 `--redefine-sym` arguments is a long argv to rebuild
        // for every single object, and the file is written once for all of them.
        let mapFile = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aro-redefine-\(pluginName)-\(UUID().uuidString).txt")
        try Self.redefineSymsMap(pluginName: pluginName).write(to: mapFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: mapFile) }

        if objectFiles.count > Self.archiveBatchThreshold {
            do {
                return try renameViaArchive(
                    objectFiles: objectFiles,
                    pluginName: pluginName,
                    outputDir: outputDir,
                    objcopyPath: objcopyPath,
                    mapFile: mapFile.path
                )
            } catch {
                // Fall back to the per-file loop rather than failing the build.
                // The batched path leans on llvm-ar and on llvm-objcopy's archive
                // support; a toolchain missing either must still produce a binary,
                // just more slowly. The reason is printed so that a silent
                // slowdown doesn't look like the batching simply not helping.
                FileHandle.standardError.write(Data(
                    "[Linker] Warning: batched symbol renaming failed for '\(pluginName)' (\(error)); falling back to one llvm-objcopy per object file.\n".utf8))
            }
        }

        return try renameEachObjectFile(
            objectFiles: objectFiles,
            pluginName: pluginName,
            outputDir: outputDir,
            objcopyPath: objcopyPath,
            mapFile: mapFile.path
        )
    }

    /// One `llvm-objcopy` per object file. Correct for any input, but O(N) processes.
    private func renameEachObjectFile(
        objectFiles: [String],
        pluginName: String,
        outputDir: String,
        objcopyPath: String,
        mapFile: String
    ) throws -> [String] {
        var renamedFiles: [String] = []
        for (index, inputFile) in objectFiles.enumerated() {
            let outputFile = "\(outputDir)/\(Self.renamedObjectName(pluginName: pluginName, index: index, inputFile: inputFile))"
            try runProcess([objcopyPath, "--redefine-syms=\(mapFile)", inputFile, outputFile])
            renamedFiles.append(outputFile)
        }
        return renamedFiles
    }

    /// Rename every object in one `llvm-objcopy` invocation by bundling them into
    /// a throwaway archive first (GitLab #716).
    ///
    /// `llvm-objcopy` applies `--redefine-syms` to every member of an archive and
    /// writes an archive back, so N objects cost three processes instead of N.
    /// Members are staged under the same unique names the per-file path produces,
    /// so two inputs sharing a basename can't collide on extraction and the
    /// returned paths are identical whichever path ran.
    private func renameViaArchive(
        objectFiles: [String],
        pluginName: String,
        outputDir: String,
        objcopyPath: String,
        mapFile: String
    ) throws -> [String] {
        let arPath = findArchiver()
        let fm = FileManager.default

        let staging = URL(fileURLWithPath: outputDir)
            .appendingPathComponent(".batch-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        var memberNames: [String] = []
        for (index, inputFile) in objectFiles.enumerated() {
            let member = Self.renamedObjectName(pluginName: pluginName, index: index, inputFile: inputFile)
            try fm.copyItem(at: URL(fileURLWithPath: inputFile), to: staging.appendingPathComponent(member))
            memberNames.append(member)
        }

        // `rcS` skips the symbol index: llvm-objcopy rewrites the archive anyway
        // and nothing ever links this intermediate.
        let inputArchive = staging.appendingPathComponent("batch-in.a")
        try runProcess([arPath, "rcS", inputArchive.path] + memberNames, workingDirectory: staging.path)

        let outputArchive = staging.appendingPathComponent("batch-out.a")
        try runProcess([objcopyPath, "--redefine-syms=\(mapFile)", inputArchive.path, outputArchive.path])

        try runProcess([arPath, "x", outputArchive.path], workingDirectory: outputDir)

        // BSD `ar` can exit 0 having extracted nothing (see extractObjectFiles),
        // so verify rather than hand the linker paths that don't exist — that
        // would surface much later as an unexplained missing-symbol link error.
        let renamedFiles = memberNames.map { "\(outputDir)/\($0)" }
        for path in renamedFiles where !fm.fileExists(atPath: path) {
            throw LinkerError.compilationFailed("archive extraction produced no \(path)")
        }
        return renamedFiles
    }

    /// Name of the renamed object for an input — identical in both rename paths.
    private static func renamedObjectName(pluginName: String, index: Int, inputFile: String) -> String {
        "\(pluginName)_\(index)_\(URL(fileURLWithPath: inputFile).lastPathComponent)"
    }

    /// Discover which of the 12 standard plugin symbols actually exist in the given object files.
    ///
    /// - Parameters:
    ///   - objectFiles: Renamed .o files (symbols already have the `aro_static_<name>__` prefix)
    ///   - pluginName: The plugin name used in the prefix
    /// - Returns: Set of original symbol names that exist (e.g., ["aro_plugin_info", "aro_plugin_execute"])
    public func discoverSymbols(in objectFiles: [String], pluginName: String) throws -> Set<String> {
        guard !objectFiles.isEmpty else { return [] }

        // Single nm invocation across every input file. The previous
        // implementation forked nm per .o file — for a Rust plugin's
        // ~400-file archive that's 400 fork+execs of /usr/bin/nm taking
        // long enough on a slow CI runner that the test harness's per-build
        // timeout fires mid-loop and SIGTERMs the build.
        //
        // Route nm's stdout to a temp file rather than a Pipe: the combined
        // output for ~400 files is tens of MB of text, far bigger than a
        // pipe's 64 KB kernel buffer, and `process.waitUntilExit()` won't
        // drain the pipe — nm blocks waiting for a reader, aro blocks
        // waiting for nm. Classic SIGPIPE-style deadlock.
        let tmpFile = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aro-nm-\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: tmpFile.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        guard let outHandle = FileHandle(forWritingAtPath: tmpFile.path) else {
            return []
        }
        defer { try? outHandle.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nm")
        #if os(macOS)
        process.arguments = ["-gU"] + objectFiles  // global, defined-only (macOS)
        #else
        process.arguments = ["-g", "--defined-only"] + objectFiles  // global, defined-only (Linux)
        #endif
        process.standardOutput = outHandle
        process.standardError = FileHandle.nullDevice

        try process.run()
        process.waitUntilExit()
        try? outHandle.close()

        // nm prints whatever symbols it could read; non-zero status often
        // just means one of the files failed to parse. Read what we have.
        guard let data = try? Data(contentsOf: tmpFile),
              let output = String(data: data, encoding: .utf8) else {
            return []
        }

        var found: Set<String> = []
        for sym in Self.pluginSymbols {
            let renamed = Self.renamedSymbol(plugin: pluginName, original: sym)
            // nm output format: "address T symbolName" (macOS prepends _)
            #if os(macOS)
            if output.contains("_\(renamed)") {
                found.insert(sym)
            }
            #else
            if output.contains(renamed) {
                found.insert(sym)
            }
            #endif
        }
        return found
    }

    /// Extract .o files from a static archive (.a)
    ///
    /// Prefer `llvm-ar` over `/usr/bin/ar`. cargo's static archives use the GNU/SysV
    /// extended-filename format; macOS BSD `ar` silently extracts zero files (exit 0)
    /// from those, which the caller then misreports as "No object files found".
    public func extractObjectFiles(from archivePath: String, to outputDir: String) throws -> [String] {
        let arPath = findArchiver()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: arPath)
        process.arguments = ["x", archivePath]
        process.currentDirectoryURL = URL(fileURLWithPath: outputDir)

        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe

        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let msg = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            throw LinkerError.compilationFailed("ar x failed: \(msg)")
        }

        // List extracted .o files
        let contents = try FileManager.default.contentsOfDirectory(atPath: outputDir)
        return contents
            .filter { $0.hasSuffix(".o") }
            .map { "\(outputDir)/\($0)" }
    }

    private func findArchiver() -> String {
        // Fall back to BSD ar — fine for archives without GNU extended filenames.
        Toolchain.find("llvm-ar") ?? Toolchain.resolve("ar")
    }

    // MARK: - Private

    private func findLLVMObjcopy() throws -> String {
        if let objcopy = Toolchain.find("llvm-objcopy") { return objcopy }
        #if os(macOS)
        throw LinkerError.compilationFailed("llvm-objcopy not found. Please install LLVM: brew install llvm@20")
        #else
        throw LinkerError.compilationFailed("llvm-objcopy not found. Please install LLVM: apt-get install llvm-20")
        #endif
    }

    private func runProcess(_ args: [String], workingDirectory: String? = nil) throws {
        guard !args.isEmpty else {
            throw LinkerError.compilationFailed("No command specified")
        }

        if verbose {
            print("Running: \(args.joined(separator: " "))")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())
        if let workingDirectory {
            // `ar` writes/extracts relative to the cwd; member names must stay
            // basenames so the archive records them without directory prefixes.
            process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        }

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw LinkerError.compilationFailed("Failed to run \(args[0]): \(error)")
        }

        if process.terminationStatus != 0 {
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let errorMessage = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            throw LinkerError.compilationFailed("\(URL(fileURLWithPath: args[0]).lastPathComponent) failed: \(errorMessage)")
        }
    }
}

// MARK: - Python Library Discovery

/// Finds the Python library and include paths for linking.
public final class PythonLibraryFinder {

    public let verbose: Bool

    public init(verbose: Bool = false) {
        self.verbose = verbose
    }

    /// Result of finding Python on the build machine
    public struct PythonPaths {
        /// Path to libpython (dylib or framework)
        public let libraryPath: String
        /// Linker flags (e.g., "-lpython3.12")
        public let linkerFlags: [String]
        /// Path to Python stdlib directory
        public let stdlibPath: String
        /// Python version string (e.g., "3.12")
        public let version: String
        /// Path to python3 executable
        public let executable: String
    }

    /// Find Python installation on the build machine.
    /// Uses python3-config to discover paths.
    public func findPython() -> PythonPaths? {
        // Find python3 executable
        guard let python3 = findPython3() else { return nil }

        // Get version
        guard let version = runPython(python3, code: "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')") else { return nil }

        // Get prefix
        guard let prefix = runPython(python3, code: "import sys; print(sys.prefix)") else { return nil }

        // Get linker flags via python3-config
        let ldflags = runCommand(python3 + "-config", args: ["--ldflags", "--embed"])
            ?? runCommand(python3 + "-config", args: ["--ldflags"])

        // Determine library path and linker flags
        var linkerFlags: [String] = []
        var libraryPath = ""

        #if os(macOS)
        // On macOS, use the framework
        let frameworkBinary = "\(prefix)/Python"
        if FileManager.default.fileExists(atPath: frameworkBinary) {
            libraryPath = frameworkBinary
            linkerFlags = [frameworkBinary]
        } else if let flags = ldflags {
            linkerFlags = flags.split(separator: " ").map(String.init)
            libraryPath = "\(prefix)/lib/libpython\(version).dylib"
        }
        #else
        // On Linux, use the shared library
        let libDir = "\(prefix)/lib"
        let soPath = "\(libDir)/libpython\(version).so"
        let aPath = "\(libDir)/python\(version)/config-\(version)-\(machineArch())-linux-gnu/libpython\(version).a"

        if FileManager.default.fileExists(atPath: aPath) {
            // Prefer static library on Linux
            libraryPath = aPath
            linkerFlags = [aPath, "-ldl", "-lm", "-lutil", "-lpthread"]
        } else if FileManager.default.fileExists(atPath: soPath) {
            libraryPath = soPath
            linkerFlags = ["-L\(libDir)", "-lpython\(version)"]
        } else if let flags = ldflags {
            linkerFlags = flags.split(separator: " ").map(String.init)
            libraryPath = soPath
        }
        #endif

        // Find stdlib
        let stdlibPath = "\(prefix)/lib/python\(version)"

        guard !linkerFlags.isEmpty else {
            if verbose { print("[PythonFinder] Could not determine linker flags for Python") }
            return nil
        }

        if verbose {
            print("[PythonFinder] Python \(version) at \(python3)")
            print("[PythonFinder] Library: \(libraryPath)")
            print("[PythonFinder] Stdlib: \(stdlibPath)")
        }

        return PythonPaths(
            libraryPath: libraryPath,
            linkerFlags: linkerFlags,
            stdlibPath: stdlibPath,
            version: version,
            executable: python3
        )
    }

    // MARK: - Private

    /// The interpreter to link against, from `Toolchain`'s table (GitLab #733).
    ///
    /// The system interpreters there outrank `PATH` deliberately: a `python3` on
    /// `PATH` is frequently a virtualenv's, and a binary linked against a venv's
    /// `libpython` depends on a directory that will be deleted.
    private func findPython3() -> String? {
        Toolchain.find("python3")
    }

    private func runPython(_ python: String, code: String) -> String? {
        return runCommand(python, args: ["-c", code])
    }

    private func runCommand(_ executable: String, args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }

    private func machineArch() -> String {
        #if arch(x86_64)
        return "x86_64"
        #elseif arch(arm64)
        return "aarch64"
        #else
        return "x86_64"
        #endif
    }
}

/// Metadata about a plugin prepared for static linking
public struct StaticPluginInfo {
    /// Plugin name (matches directory name)
    public let name: String
    /// Content of plugin.yaml
    public let yaml: String
    /// Paths to renamed .o files ready for linking
    public let objectFiles: [String]
    /// Which of the 12 standard ABI symbols this plugin actually exports
    public let availableSymbols: Set<String>

    public init(name: String, yaml: String, objectFiles: [String], availableSymbols: Set<String>) {
        self.name = name
        self.yaml = yaml
        self.objectFiles = objectFiles
        self.availableSymbols = availableSymbols
    }
}

// MARK: - Linker Errors

public enum LinkerError: Error, CustomStringConvertible {
    case compilationFailed(String)
    case linkFailed(String)
    case runtimeNotFound(String)

    public var description: String {
        switch self {
        case .compilationFailed(let message):
            return "Compilation failed: \(message)"
        case .linkFailed(let message):
            return "Linking failed: \(message)"
        case .runtimeNotFound(let path):
            return "Runtime library not found: \(path)"
        }
    }
}
