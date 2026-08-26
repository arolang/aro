// ============================================================
// StaticLinuxSDK.swift
// AROCompiler — the musl target (GitLab #454, #457, #458)
// ============================================================
//
// #450's headline acceptance is one sentence: `ldd` on the output
// prints "not a dynamic executable", and the binary runs on
// `alpine` and `debian:bookworm-slim` with nothing installed.
// Neither `--static` nor `--dynamic` could ever produce that,
// because both link against glibc and against a Foundation that is
// dynamic-only on Linux.
//
// The Swift Static Linux SDK is the way out. It ships a musl
// sysroot and static Swift archives, so the whole binary — libc
// included — can be one file. `Linker.swift` has anticipated
// `--target linux-musl` in a comment since the static-linking work
// started; this is that flag.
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
// An application CI box should not need a Swift toolchain. If ARO
// ships its own copy of the SDK's static archives, `ARO_SWIFT_SDK`
// points at it and nothing else has to be installed. That is the
// same lookup, one entry earlier in the search order.

import Foundation

/// What `aro build --target` accepts.
public enum BuildTarget: String, Sendable, CaseIterable {
    /// Link for the machine doing the build. The default.
    case native
    /// Fully static Linux via the Swift Static Linux SDK (musl).
    case linuxMusl = "linux-musl"

    public var isMusl: Bool { self == .linuxMusl }

    /// The triple to hand the compiler, derived from the host CPU.
    ///
    /// Cross-*architecture* builds are out of scope: the SDK supports
    /// them, but ARO's object files come out of LLVM configured for
    /// the host, so claiming aarch64→x86_64 here would produce a link
    /// that fails in a confusing place.
    public var triple: String? {
        switch self {
        case .native:
            return nil
        case .linuxMusl:
            #if arch(x86_64)
            return "x86_64-swift-linux-musl"
            #else
            return "aarch64-swift-linux-musl"
            #endif
        }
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
        let url = "https://download.swift.org/swift-\(swiftVersion)-release/static-sdk/"
                + "swift-\(swiftVersion)-RELEASE/"
                + "swift-\(swiftVersion)-RELEASE_static-linux-0.0.1.artifactbundle.tar.gz"
        return """
        curl -LO \(url)
          swift sdk install swift-\(swiftVersion)-RELEASE_static-linux-0.0.1.artifactbundle.tar.gz
        """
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
            (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        }
    ) -> StaticLinuxSDKPaths? {
        var roots: [String] = []
        if let override = environment[overrideEnvVar], !override.isEmpty {
            roots.append(override)
        }
        roots.append(contentsOf: installedBundleRoots(
            environment: environment,
            directoryExists: directoryExists,
            contentsOfDirectory: contentsOfDirectory))

        for root in roots {
            if let paths = paths(inRoot: root, triple: triple, directoryExists: directoryExists) {
                return paths
            }
        }
        return nil
    }

    /// Artifact-bundle directories under the SwiftPM SDK root.
    static func installedBundleRoots(
        environment: [String: String],
        directoryExists: (String) -> Bool,
        contentsOfDirectory: (String) -> [String]
    ) -> [String] {
        let home = environment["HOME"] ?? NSHomeDirectory()
        let sdkRoot = "\(home)/.swiftpm/swift-sdks"
        guard directoryExists(sdkRoot) else { return [] }
        return contentsOfDirectory(sdkRoot)
            .filter { $0.contains("static-linux") }
            .sorted()
            .reversed()                       // newest bundle first
            .map { "\(sdkRoot)/\($0)" }
    }

    /// Resolve the sysroot and archive directory inside an SDK root.
    ///
    /// Two layouts are accepted: the artifact bundle as `swift sdk
    /// install` unpacks it, and a flattened directory as a bundled or
    /// hand-assembled SDK would look. Supporting both is what lets
    /// #458 ship archives without also shipping bundle metadata.
    static func paths(
        inRoot root: String,
        triple: String,
        directoryExists: (String) -> Bool
    ) -> StaticLinuxSDKPaths? {
        let expanded = (root as NSString).expandingTildeInPath
        let candidates = [
            // Artifact bundle: <root>/swift-linux-musl/musl-<v>.sdk/<triple>
            "\(expanded)/swift-linux-musl",
            // Flattened / bundled layout
            expanded,
        ]

        for base in candidates {
            let sysroot = "\(base)/\(triple)"
            let swiftLib = "\(sysroot)/usr/lib/swift_static/linux-static"
            if directoryExists(sysroot), directoryExists(swiftLib) {
                return StaticLinuxSDKPaths(
                    sysroot: sysroot, swiftStaticLibraryPath: swiftLib, triple: triple)
            }
            // Some bundle versions nest the sysroot one level deeper.
            let nested = "\(base)/musl-1.2.5.sdk/\(triple)"
            let nestedSwiftLib = "\(nested)/usr/lib/swift_static/linux-static"
            if directoryExists(nested), directoryExists(nestedSwiftLib) {
                return StaticLinuxSDKPaths(
                    sysroot: nested, swiftStaticLibraryPath: nestedSwiftLib, triple: triple)
            }
        }
        return nil
    }

    /// The link-line flags for a musl build.
    ///
    /// `-static` is the whole point and comes first: without it the
    /// sysroot still yields a dynamically-linked musl binary, which
    /// looks like success and fails the `ldd` check.
    ///
    /// `-nostdlib++` keeps the host's libstdc++ out — under musl the
    /// C++ runtime BoringSSL needs comes from the SDK, and picking up
    /// the host's is how a cross-link starts producing symbols that
    /// resolve at build time and crash at run time (GitLab #457).
    public static func linkerArguments(for sdk: StaticLinuxSDKPaths) -> [String] {
        [
            "-static",
            "--target=\(sdk.triple)",
            "--sysroot=\(sdk.sysroot)",
            "-resource-dir", "\(sdk.sysroot)/usr/lib/swift_static",
            "-L\(sdk.swiftStaticLibraryPath)",
            "-L\(sdk.sysroot)/usr/lib",
        ]
    }

    /// System libraries under musl, all resolved as static archives
    /// from the SDK because `-static` admits nothing else (GitLab
    /// #457).
    ///
    /// No `-ldl`: musl has no separate libdl, and naming it fails the
    /// link. That absence is also why a fully-static binary cannot
    /// `dlopen` a plugin — see GitLab #459.
    public static let systemLibraries = [
        "-lpthread", "-lm", "-lstdc++", "-lz",
    ]
}
