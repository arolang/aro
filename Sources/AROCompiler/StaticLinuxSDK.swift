// ============================================================
// StaticLinuxSDK.swift
// AROCompiler — the musl target (GitLab #454, #457, #458)
// ============================================================
//
// #450's headline acceptance is one sentence: `ldd` on the output
// prints "not a dynamic executable", and the binary runs on
// `alpine` and `debian:bookworm-slim` with nothing installed.
// Neither `--static` nor `--dynamic` can produce that, because both
// link against glibc: even `--static`, which links Swift, Foundation
// and libgit2 in (GitLab #600), leaves libc, libm, libpthread, libdl
// and libcurl dynamic.
//
// The Swift Static Linux SDK is the way out. It ships a musl
// sysroot and static archives for the Swift runtime and full
// Foundation (GitLab #622), so the whole binary — libc included — is
// one file. That is `--target linux-musl`, and it cross-builds from
// macOS and from the other CPU (GitLab #615).
//
// ## What this does and does not decide
//
// It locates an SDK and produces the flags for it. It does not
// install one: `swift sdk install` is the supported path and
// re-implementing it here would be a worse copy. When no SDK is
// found the build fails with the exact command to run, because the
// alternative — silently producing a glibc-linked binary from
// `--target linux-musl` — is how "static" stopped meaning anything
// in the first place.
//
// ## #458, bundled archives
//
// An application CI box should not need a Swift toolchain. The
// release asset `aro-musl-sdk-linux.tar.gz` carries the link-only part
// of the SDK (`Scripts/package-musl-sdk.sh`) together with the musl
// `libARORuntime.a` and `libgit2.a`; unpacked over the aro install
// prefix, the SDK lands in `<prefix>/lib/aro/swift-sdk/<triple>/`,
// which is on the search path below. `ARO_SWIFT_SDK` names a copy
// anywhere else — the same lookup, one entry earlier.

import Foundation
import AROVersion

/// What `aro build --target` accepts.
///
/// `linux-musl` is the host's CPU; the two arch-qualified spellings pick
/// one explicitly (GitLab #614), which is also what makes a cross build
/// possible — from macOS, or from x86_64 to aarch64 (GitLab #615). The
/// object is emitted for the target's triple, not the host's, so nothing
/// about the host leaks into the link.
public enum BuildTarget: String, Sendable, CaseIterable {
    /// Link for the machine doing the build. The default.
    case native
    /// Fully static Linux via the Swift Static Linux SDK (musl), for the
    /// host CPU.
    case linuxMusl = "linux-musl"
    /// Fully static Linux, x86_64.
    case linuxMuslX86_64 = "x86_64-linux-musl"
    /// Fully static Linux, aarch64 (arm64).
    case linuxMuslAarch64 = "aarch64-linux-musl"

    public init?(rawValue: String) {
        switch rawValue {
        case "native": self = .native
        case "linux-musl": self = .linuxMusl
        case "x86_64-linux-musl", "amd64-linux-musl": self = .linuxMuslX86_64
        case "aarch64-linux-musl", "arm64-linux-musl": self = .linuxMuslAarch64
        default: return nil
        }
    }

    public var isMusl: Bool { self != .native }

    /// The CPU this target produces code for, or nil for `.native`.
    public var architecture: String? {
        switch self {
        case .native: return nil
        case .linuxMuslX86_64: return "x86_64"
        case .linuxMuslAarch64: return "aarch64"
        case .linuxMusl:
            #if arch(x86_64)
            return "x86_64"
            #else
            return "aarch64"
            #endif
        }
    }

    /// The Swift triple: the SDK's directory names and the runtime
    /// archive's `.build/<triple>/` directory use this spelling.
    public var triple: String? {
        architecture.map { "\($0)-swift-linux-musl" }
    }

    /// The triple LLVM emits for. Same target as `triple`, in the
    /// spelling every LLVM tool accepts (`llc -mtriple`, `clang -target`).
    public var llvmTriple: String? {
        architecture.map { "\($0)-unknown-linux-musl" }
    }

    /// Whether this target's objects differ from the host's — a different
    /// OS, or a different CPU. Cross builds cannot use the host's `llc`
    /// defaults or the host's linker defaults.
    public var isCross: Bool {
        guard let arch = architecture else { return false }
        #if os(Linux)
        #if arch(x86_64)
        return arch != "x86_64"
        #else
        return arch != "aarch64"
        #endif
        #else
        return true
        #endif
    }
}

/// A located Static Linux SDK.
public struct StaticLinuxSDKPaths: Sendable, Equatable {
    /// The musl sysroot (`--sysroot`).
    public let sysroot: String
    /// Directory holding the static Swift archives (`libswiftCore.a`, …).
    public let swiftStaticLibraryPath: String
    /// The triple this SDK was located for.
    public let triple: String

    public init(sysroot: String, swiftStaticLibraryPath: String, triple: String) {
        self.sysroot = sysroot
        self.swiftStaticLibraryPath = swiftStaticLibraryPath
        self.triple = triple
    }

    /// `aarch64` / `x86_64` — the triple's first component.
    public var architecture: String { String(triple.prefix { $0 != "-" }) }

    /// The object that registers this image's Swift metadata sections.
    /// Without it the runtime finds no conformances and no type metadata,
    /// which shows up far from the link: a crash on the first `as?`.
    public var swiftrtObject: String { "\(swiftStaticLibraryPath)/\(architecture)/swiftrt.o" }

    /// The SDK's own compiler-rt (`crtbeginT.o`, builtins). Pointing clang
    /// here is what lets any clang — apt's, Homebrew's, the Swift
    /// toolchain's — link against the SDK without a GCC installation.
    public var clangResourceDirectory: String { "\(sysroot)/usr/lib/swift/clang" }

    /// The SDK's own list of what a static executable needs, as
    /// `swiftc -static-executable` reads it.
    public var staticExecutableArgsFile: String { "\(swiftStaticLibraryPath)/static-executable-args.lnk" }
}

public enum StaticLinuxSDK {

    /// Points at a bundled or preinstalled SDK root, so application CI
    /// needs no Swift toolchain (GitLab #458).
    public static let overrideEnvVar = "ARO_SWIFT_SDK"

    /// Where `swift sdk install` puts artifact bundles.
    public static let installedBundleRoot = "~/.swiftpm/swift-sdks"

    /// The commands that install one, quoted verbatim in errors so the
    /// fix is copy-pasteable rather than described.
    ///
    /// Download first, install from the file. `swift sdk install` refuses
    /// a remote URL without `--checksum`:
    ///
    ///     Error: Bundles installed from remote URLs require their
    ///     checksum passed via `--checksum` option.
    ///
    /// and that checksum is per-release, so a single copy-pasteable line
    /// naming a URL cannot be right for long. The first version of this
    /// message printed exactly that line — a documented form that does
    /// not work, which is the failure this project keeps finding in its
    /// own docs. A local bundle needs no checksum.
    public static func installCommand(swiftVersion: String) -> String {
        let file = bundleFileName(swiftVersion: swiftVersion)
        let url = "https://download.swift.org/swift-\(swiftVersion)-release/static-sdk/"
                + "swift-\(swiftVersion)-RELEASE/\(file)"
        return """
        curl -LO \(url)
          swift sdk install \(file)
        """
    }

    /// The artifact bundle's file name for a Swift release.
    ///
    /// The bundle carries a version of its own, and it is not always
    /// `0.0.1`: swift.org moved to `0.1.0` with Swift 6.2.4, and every 6.3
    /// and 6.4 SDK is published under that name only. Assuming `0.0.1` made
    /// the URL 404 for the whole 6.3 series, and CI concluded from the 404
    /// that no SDK had been published for it at all.
    public static func bundleFileName(swiftVersion: String) -> String {
        "swift-\(swiftVersion)-RELEASE_static-linux-\(bundleVersion(swiftVersion: swiftVersion)).artifactbundle.tar.gz"
    }

    /// `0.1.0` from Swift 6.2.4 on, `0.0.1` before (swift.org's
    /// `api/v1/install/releases.json` is the authority).
    public static func bundleVersion(swiftVersion: String) -> String {
        let parts = swiftVersion.split(separator: ".").map { Int($0) ?? 0 }
        let major = parts.count > 0 ? parts[0] : 0
        let minor = parts.count > 1 ? parts[1] : 0
        let patch = parts.count > 2 ? parts[2] : 0
        let newScheme = (major, minor, patch) >= (6, 2, 4)
        return newScheme ? "0.1.0" : "0.0.1"
    }

    /// The Swift release to name in the install command: the toolchain on
    /// PATH, since the SDK must come from the same compiler — else the
    /// release this aro was built with, else a known-good default.
    public static func suggestedSwiftVersion(host: String?) -> String {
        if let host, host.first?.isNumber == true { return host }
        if AROVersion.swiftVersion.first?.isNumber == true { return AROVersion.swiftVersion }
        return "6.3.2"
    }

    /// Find an SDK for `triple`.
    ///
    /// Order: the explicit override, then installed artifact bundles.
    /// Returns nil rather than guessing — the caller turns that into a
    /// hard error naming `installCommand`.
    public static func locate(
        triple: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        directoryExists: (String) -> Bool = { path in
            var isDir: ObjCBool = false
            let ok = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
            return ok && isDir.boolValue
        },
        contentsOfDirectory: (String) -> [String] = { path in
            // An unreadable directory is one with no SDK in it.
            (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        },
        readFile: (String) -> Data? = { path in
            FileManager.default.contents(atPath: path)
        },
        executablePath: String? = nil
    ) -> StaticLinuxSDKPaths? {
        var roots: [String] = []
        if let override = environment[overrideEnvVar], !override.isEmpty {
            roots.append(override)
        }
        // The link-only SDK a release ships beside `aro` (GitLab #458): with
        // it, an application CI box needs `aro`, `clang`, `ld.lld` and `llc`,
        // and no Swift toolchain.
        roots.append(contentsOf: bundledRoots(executablePath: executablePath))
        roots.append(contentsOf: installedBundleRoots(
            environment: environment,
            directoryExists: directoryExists,
            contentsOfDirectory: contentsOfDirectory))

        for root in roots {
            if let paths = paths(inRoot: root, triple: triple,
                                 directoryExists: directoryExists,
                                 contentsOfDirectory: contentsOfDirectory,
                                 readFile: readFile) {
                return paths
            }
        }
        return nil
    }

    /// Where a release keeps its bundled link-only SDK, relative to `aro`:
    /// `<prefix>/lib/aro/swift-sdk/<triple>/usr/lib/…` — the flattened
    /// layout `paths(inRoot:)` accepts, as `Scripts/package-musl-sdk.sh`
    /// writes it.
    public static let bundledRelativePath = "../lib/aro/swift-sdk"

    static func bundledRoots(executablePath: String?) -> [String] {
        guard let executablePath, !executablePath.isEmpty else { return [] }
        let exeDir = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
            .deletingLastPathComponent()
        return [
            exeDir.appendingPathComponent(bundledRelativePath).standardized.path,
            exeDir.appendingPathComponent("lib/aro/swift-sdk").standardized.path,
        ]
    }

    /// Where `swift sdk install` puts bundles. It is not one place:
    /// `~/.swiftpm/swift-sdks` on Linux, `~/Library/org.swift.swiftpm/
    /// swift-sdks` on macOS, and `~/.config/swiftpm/swift-sdks` where
    /// XDG applies. A locator that knew only the first could never find
    /// an SDK installed on a Mac, which is the cross-build case.
    static func installedBundleRoots(
        environment: [String: String],
        directoryExists: (String) -> Bool,
        contentsOfDirectory: (String) -> [String]
    ) -> [String] {
        let home = environment["HOME"] ?? NSHomeDirectory()
        var sdkRoots = [
            "\(home)/.swiftpm/swift-sdks",
            "\(home)/Library/org.swift.swiftpm/swift-sdks",
            "\(home)/.config/swiftpm/swift-sdks",
        ]
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            sdkRoots.append("\(xdg)/swiftpm/swift-sdks")
        }
        var bundles: [String] = []
        for sdkRoot in sdkRoots where directoryExists(sdkRoot) {
            bundles.append(contentsOf: contentsOfDirectory(sdkRoot)
                .filter { $0.contains("static-linux") }
                .sorted()
                .reversed()                       // newest bundle first
                .map { "\(sdkRoot)/\($0)" })
        }
        return bundles
    }

    /// Resolve the sysroot and archive directory inside an SDK root.
    ///
    /// The bundle's own `swift-sdk.json` is the authority: it maps each
    /// triple to a sysroot whose directory name is *not* the triple
    /// (`musl-1.2.5.sdk/aarch64`), and the musl version in that name
    /// changes between releases. Guessing the layout found nothing in a
    /// real 0.1.0 bundle. A flattened directory — `<root>/<triple>` or
    /// `<root>/<arch>`, as a bundled copy would look (GitLab #458) — is
    /// accepted as well.
    static func paths(
        inRoot root: String,
        triple: String,
        directoryExists: (String) -> Bool,
        contentsOfDirectory: (String) -> [String] = { _ in [] },
        readFile: (String) -> Data? = { _ in nil }
    ) -> StaticLinuxSDKPaths? {
        let expanded = (root as NSString).expandingTildeInPath
        let arch = String(triple.prefix { $0 != "-" })

        // Manifests: the root itself, `swift-linux-musl` under it, and the
        // same one level down (an installed bundle holds one directory
        // per SDK, named after the release).
        var manifestDirs = [expanded, "\(expanded)/swift-linux-musl"]
        for child in contentsOfDirectory(expanded).sorted() {
            manifestDirs.append("\(expanded)/\(child)/swift-linux-musl")
        }
        for dir in manifestDirs {
            guard let data = readFile("\(dir)/swift-sdk.json"),
                  let entry = manifestEntry(data, triple: triple) else { continue }
            let sysroot = "\(dir)/\(entry.sdkRoot)"
            let swiftLib = "\(dir)/\(entry.staticResources)/linux-static"
            if directoryExists(sysroot), directoryExists(swiftLib) {
                return StaticLinuxSDKPaths(
                    sysroot: sysroot, swiftStaticLibraryPath: swiftLib, triple: triple)
            }
        }

        for name in [triple, arch] {
            let sysroot = "\(expanded)/\(name)"
            let swiftLib = "\(sysroot)/usr/lib/swift_static/linux-static"
            if directoryExists(sysroot), directoryExists(swiftLib) {
                return StaticLinuxSDKPaths(
                    sysroot: sysroot, swiftStaticLibraryPath: swiftLib, triple: triple)
            }
        }
        return nil
    }

    /// `targetTriples[triple]` from a `swift-sdk.json`.
    static func manifestEntry(_ data: Data, triple: String) -> (sdkRoot: String, staticResources: String)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let triples = object["targetTriples"] as? [String: Any],
              let entry = triples[triple] as? [String: Any],
              let sdkRoot = entry["sdkRootPath"] as? String else { return nil }
        let resources = (entry["swiftStaticResourcesPath"] as? String)
            ?? (entry["swiftResourcesPath"] as? String)
            ?? "\(sdkRoot)/usr/lib/swift_static"
        return (sdkRoot, resources)
    }

    /// The link-line flags for a musl build, mirroring what
    /// `swiftc -static-executable` does with the same SDK.
    ///
    /// `-static` is the whole point and comes first: without it the
    /// sysroot still yields a dynamically-linked musl binary, which
    /// looks like success and fails the `ldd` check.
    ///
    /// `--rtlib=compiler-rt` with the SDK's resource directory, and
    /// `-fuse-ld=lld`: a distribution clang defaults to libgcc and to the
    /// host's `ld`, neither of which the SDK carries — and on macOS the
    /// default linker cannot write ELF at all (GitLab #615).
    public static func linkerArguments(for sdk: StaticLinuxSDKPaths) -> [String] {
        [
            "-static",
            "--target=\(sdk.triple)",
            "--sysroot=\(sdk.sysroot)",
            "-resource-dir", sdk.clangResourceDirectory,
            "--rtlib=compiler-rt",
            "-fuse-ld=lld",
            "-L\(sdk.swiftStaticLibraryPath)",
            "-L\(sdk.swiftStaticLibraryPath)/\(sdk.architecture)",
            "-L\(sdk.sysroot)/usr/lib",
            "-Xlinker", "--build-id",
        ]
    }

    /// The Swift and Foundation archives a musl link offers, in the
    /// SDK's `linux-static` directory.
    ///
    /// **Full Foundation, not just FoundationEssentials** (GitLab #622).
    /// The SDK ships every Foundation archive — Networking and XML
    /// included — with static `libcurl.a`, `libxml2.a`, `libssl.a` and
    /// `libcrypto.a` in its sysroot to back them. The runtime imports
    /// Foundation, so linking Essentials alone left every
    /// `JSONSerialization`, `URLSession` and `Process` reference
    /// unresolved; the FoundationEssentials migration was never what
    /// stood between the runtime and a musl binary.
    ///
    /// Offered inside one `--start-group`, so order does not matter and an
    /// archive nothing references contributes nothing.
    public static let swiftArchives = [
        "swiftCore", "swift_Concurrency", "swiftSynchronization",
        "swift_StringProcessing", "swift_RegexParser", "swift_Builtin_float",
        "swiftMusl", "swiftDispatch", "swiftSwiftOnoneSupport", "swiftObservation",
        "swiftRegexBuilder", "swiftDistributed", "swift_Volatile",
        "dispatch", "BlocksRuntime",
        "Foundation", "FoundationEssentials", "FoundationInternationalization",
        "FoundationNetworking", "FoundationXML",
        "_FoundationICU", "_FoundationCShims", "_FoundationCollections",
        "CoreFoundation", "_CFURLSessionInterface", "_CFXMLInterface",
    ]

    /// C libraries under musl, all static archives from the SDK's
    /// sysroot, because `-static` admits nothing else (GitLab #457).
    ///
    /// The C++ runtime is libc++ — the SDK ships no libstdc++, and naming
    /// it failed the link. `libdl.a` is musl's stub: present, so linking
    /// it is harmless, and it is why `dlopen` in a static binary fails at
    /// run time rather than at link time (GitLab #459).
    public static let systemLibraries = [
        "-lcurl", "-lxml2", "-lssl", "-lcrypto", "-lz", "-llzma",
        "-lfts", "-lresolv", "-lc++", "-lm", "-lpthread", "-ldl",
    ]

    /// The library half of a musl link: everything the runtime archive
    /// can reach, as one group, filtered to what this SDK actually ships.
    public static func libraryArguments(
        for sdk: StaticLinuxSDKPaths,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [String] {
        var args = ["-Wl,--start-group"]
        for name in swiftArchives where fileExists("\(sdk.swiftStaticLibraryPath)/lib\(name).a") {
            args.append("-l\(name)")
        }
        for flag in systemLibraries {
            let name = String(flag.dropFirst(2))
            if fileExists("\(sdk.sysroot)/usr/lib/lib\(name).a")
                || fileExists("\(sdk.swiftStaticLibraryPath)/lib\(name).a") {
                args.append(flag)
            }
        }
        args.append("-Wl,--end-group")
        // The SDK's own static-executable list carries the `-undefined=`
        // anchors for the pthread symbols libdispatch looks up weakly.
        if fileExists(sdk.staticExecutableArgsFile) {
            args.append("@\(sdk.staticExecutableArgsFile)")
        }
        return args
    }
}
