// ============================================================
// Libgit2Locator.swift
// AROCompiler — link libgit2 statically when we can (GitLab #455)
// ============================================================
//
// libgit2 was the last third-party dynamic dependency in a binary
// `aro build` produced. On macOS it was the *only* one — an
// otherwise system-only binary carrying a single Homebrew path:
//
//     /opt/homebrew/opt/libgit2/lib/libgit2.1.9.dylib
//
// That one line is the difference between the ARO-0093 standalone
// contract holding and not holding, which is why the #462 gate has
// been running `allow_failure: true` since it was written.
//
// ## Why a flag could not fix it
//
// `Clibgit2` is a SwiftPM `systemLibrary` target, so every object
// that imports it carries an autolink directive (`LC_LINKER_OPTION`
// on Mach-O, `.linker` section on ELF) that names `-lgit2`. The
// linker honours that whether or not `link()` passes the flag —
// removing the flag from the link line changed nothing at all, as
// the binary kept its libgit2 dependency.
//
// What the autolink directive does *not* control is which file
// `-lgit2` resolves to. It resolves by `-L` search order, so
// putting a directory that contains `libgit2.a` and no dylib ahead
// of Homebrew's makes the same directive pull the archive instead.
// That is the whole mechanism.
//
// ## Why Homebrew's own libgit2.a is not enough
//
// Homebrew ships one, but it is built against llhttp, libssh2 and
// OpenSSL, and Homebrew ships no `libllhttp.a`. Linking it trades a
// libgit2 dylib for an llhttp dylib — strictly worse, since the
// resulting binary still fails the contract and now fails it for a
// less obvious reason.
//
// `Scripts/build-static-libgit2.sh` builds one with bundled zlib,
// the bundled HTTP parser, SecureTransport for TLS on macOS, and no
// SSH — so its only remaining dependencies are system frameworks
// that are always present. That build is what this locator prefers.

import Foundation

/// How libgit2 will be linked, and what the link line needs for it.
public enum Libgit2Linkage: Sendable, Equatable {
    /// A self-contained static archive was found. `searchPath` must be
    /// placed ahead of any directory holding a libgit2 dylib so the
    /// autolinked `-lgit2` resolves to the archive.
    ///
    /// `systemLibraries` are the pieces the archive still needs from the
    /// platform. They cost the ARO-0093 contract nothing — every one
    /// lives in `/usr/lib` or `/System` and is present on any machine
    /// that can run the binary at all.
    case staticArchive(
        searchPath: String,
        archive: String,
        systemFrameworks: [String],
        systemLibraries: [String]
    )

    /// No usable archive; link the shared library as before. The binary
    /// will carry a libgit2 dynamic dependency and fail the ARO-0093
    /// standalone check — reported, not silently accepted.
    case dynamicLibrary(searchPath: String?)
}

public enum Libgit2Locator {

    /// Environment override, so CI and packagers can point at a
    /// prebuilt archive without touching the search order.
    public static let overrideEnvVar = "ARO_LIBGIT2_STATIC"

    /// Where `Scripts/build-static-libgit2.sh` installs by default,
    /// relative to the repository root.
    public static let vendoredRelativePath = "Vendor/libgit2/lib/libgit2.a"

    /// Frameworks a SecureTransport-backed static libgit2 needs on
    /// macOS. Both live in `/System`, so they cost the contract
    /// nothing — ARO-0093 permits system frameworks and only system
    /// frameworks.
    public static let macOSFrameworks = ["CoreFoundation", "Security"]

    /// libgit2 calls `iconv` for HFS+ path decomposition on Darwin.
    /// `/usr/lib/libiconv.2.dylib` is a system library, so this stays
    /// inside the contract — but it has to be named, because a static
    /// archive brings no dependencies of its own along.
    public static let macOSSystemLibraries = ["-liconv"]

    /// Where an installed `aro` keeps its vendored archive, relative to
    /// the directory holding the executable.
    public static let installedRelativePath = "../lib/aro/libgit2.a"

    /// Decide how libgit2 gets linked.
    ///
    /// Under the default `.staticLink`, the order is: explicit
    /// override, then the vendored build, then the dylib. A Homebrew
    /// `libgit2.a` is deliberately *not* consulted — see the file
    /// comment; it is not self-contained and preferring it would swap
    /// one third-party dylib for another.
    ///
    /// Under `.dynamicLink` the order inverts, and that is what makes
    /// `--dynamic` mean something on macOS. libgit2 is the *only*
    /// third-party library in the link there — the Swift runtime is
    /// Apple's and comes from `/usr/lib/swift` either way — so a
    /// locator that always preferred the archive left `--dynamic`
    /// producing a byte-identical binary to the default. The flag was
    /// accepted, printed no warning, and did nothing.
    ///
    /// The archive is still the fallback when the host has no shared
    /// libgit2: on such a machine there is nothing to link *to*, and a
    /// build that fails with `library not found for -lgit2` teaches the
    /// user less than one that succeeds and says which library it used.
    ///
    /// `searchRoots` must be derived from the toolchain, not the
    /// working directory. `aro build` runs in the *application's*
    /// directory, which has no relationship to where ARO was built or
    /// installed — resolving from the CWD found nothing for every real
    /// invocation and silently fell back to the dylib, which is exactly
    /// the failure this locator exists to prevent.
    public static func resolve(
        linkMode: CCompiler.LinkMode = .staticLink,
        searchRoots: [String] = [],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Libgit2Linkage {
        if linkMode == .dynamicLink, let shared = dynamicSearchPath(fileExists: fileExists) {
            return .dynamicLibrary(searchPath: shared)
        }

        if let override = environment[overrideEnvVar], !override.isEmpty, fileExists(override) {
            return staticLinkage(forArchive: override)
        }

        for archive in candidateArchives(searchRoots: searchRoots) where fileExists(archive) {
            return staticLinkage(forArchive: archive)
        }

        return .dynamicLibrary(searchPath: dynamicSearchPath(fileExists: fileExists))
    }

    /// Environment override for the musl archive (`--target *-linux-musl`).
    public static let muslOverrideEnvVar = "ARO_LIBGIT2_STATIC_MUSL"

    /// The archive a musl link uses, or nil.
    ///
    /// There is no shared-library fallback here and no glibc fallback
    /// either: a musl `-static` link can use neither, and a glibc archive
    /// links against symbols musl does not define. The caller turns nil
    /// into an error naming `Scripts/build-static-libgit2.sh --musl`.
    public static func resolveMusl(
        architecture: String,
        searchRoots: [String] = [],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Libgit2Linkage? {
        if let override = environment[muslOverrideEnvVar], !override.isEmpty, fileExists(override) {
            return muslLinkage(forArchive: override)
        }
        let triple = "\(architecture)-swift-linux-musl"
        var seen = Set<String>()
        for root in searchRoots {
            for relative in [
                "Vendor/libgit2-musl/\(architecture)/lib/libgit2.a",   // build-static-libgit2.sh --musl
                "../lib/aro/\(triple)/libgit2.a",                      // installed toolchain
                "lib/aro/\(triple)/libgit2.a",
            ] {
                let path = URL(fileURLWithPath: "\(root)/\(relative)").standardized.path
                guard seen.insert(path).inserted else { continue }
                if fileExists(path) { return muslLinkage(forArchive: path) }
            }
        }
        return nil
    }

    private static func muslLinkage(forArchive archive: String) -> Libgit2Linkage {
        .staticArchive(
            searchPath: URL(fileURLWithPath: archive).deletingLastPathComponent().path,
            archive: archive, systemFrameworks: [], systemLibraries: [])
    }

    /// Every archive path worth trying, in order, for the given roots.
    static func candidateArchives(searchRoots: [String]) -> [String] {
        var paths: [String] = []
        for root in searchRoots {
            paths.append("\(root)/\(vendoredRelativePath)")
            paths.append("\(root)/\(installedRelativePath)")
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
            .map { URL(fileURLWithPath: $0).standardized.path }
    }

    private static func staticLinkage(forArchive archive: String) -> Libgit2Linkage {
        let dir = URL(fileURLWithPath: archive).deletingLastPathComponent().path
        #if os(macOS)
        return .staticArchive(
            searchPath: dir, archive: archive,
            systemFrameworks: macOSFrameworks, systemLibraries: macOSSystemLibraries)
        #else
        // On Linux the static build uses bundled zlib and **no TLS backend**
        // (`USE_HTTPS=OFF`, GitLab #612). No framework concept applies, and
        // glibc supplies iconv.
        //
        // It used to be built `USE_HTTPS=OpenSSL` and linked `-lssl
        // -lcrypto`, which made the "static" archive need two `.so` files
        // the Swift Static Linux SDK does not ship and whose sonames differ
        // across distributions — an archive that is not self-contained,
        // which is the failure vendoring libgit2 exists to avoid. libgit2
        // therefore cannot speak HTTPS itself here; `Clone` and `Fetch`
        // over https fall back to the `git` CLI that `Push` and `Pull`
        // already require.
        return .staticArchive(
            searchPath: dir, archive: archive,
            systemFrameworks: [], systemLibraries: [])
        #endif
    }

    /// Roots derived from the running toolchain.
    ///
    /// `runtimeLibraryPath` points into the build tree
    /// (`.build/<triple>/release/libARORuntime.a`) or into an install
    /// prefix; the executable path covers a packaged `aro`. Every
    /// ancestor of both is offered, because the layouts differ between
    /// a development checkout, a SwiftPM release build, and a tarball.
    public static func toolchainRoots(
        runtimeLibraryPath: String?,
        executablePath: String = CommandLine.arguments.first ?? "",
        depth: Int = 8
    ) -> [String] {
        var roots: [String] = []

        func addAncestors(of path: String) {
            guard !path.isEmpty else { return }
            var dir = URL(fileURLWithPath: path).deletingLastPathComponent()
            for _ in 0..<depth {
                roots.append(dir.path)
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }

        addAncestors(of: runtimeLibraryPath ?? "")
        addAncestors(of: executablePath)

        var seen = Set<String>()
        return roots.filter { seen.insert($0).inserted }
    }

    /// Directory holding a libgit2 shared library.
    ///
    /// The distribution directories are listed too, even though the
    /// linker would find `libgit2.so` there without a `-L`: under
    /// `--dynamic` the answer decides whether a shared library exists
    /// on this host at all, and "the default path would have found it"
    /// is not something the caller can observe.
    static func dynamicSearchPath(fileExists: (String) -> Bool) -> String? {
        let candidates = [
            "/opt/homebrew/lib",           // Apple Silicon Homebrew
            "/usr/local/lib",              // Intel Homebrew / manual install
            "/opt/local/lib",              // MacPorts
            "/usr/lib/x86_64-linux-gnu",   // Debian / Ubuntu multiarch
            "/usr/lib/aarch64-linux-gnu",  // Debian / Ubuntu multiarch, arm64
            "/usr/lib64",                  // Fedora / RHEL
            "/usr/lib",                    // everything else
        ]
        for dir in candidates {
            if fileExists("\(dir)/libgit2.dylib") || fileExists("\(dir)/libgit2.so") {
                return dir
            }
        }
        return nil
    }

    /// Where the autolinked `-lgit2` should look, and nothing else.
    ///
    /// This is separate from `linkerArguments` because the two halves
    /// belong in different places on the command line. `-L` order
    /// decides *which file* `-lgit2` resolves to, so this has to
    /// precede every other `-L` the linker adds — in particular the
    /// runtime library's own directory, which on a Homebrew install is
    /// `/opt/homebrew/lib` and holds a libgit2 dylib. The archive
    /// itself must stay after the objects that reference `git_*`,
    /// which is a different constraint entirely.
    public static func searchPathArguments(for linkage: Libgit2Linkage) -> [String] {
        switch linkage {
        case let .staticArchive(searchPath, _, _, _):
            return ["-L\(searchPath)"]
        case let .dynamicLibrary(searchPath):
            guard let searchPath else { return [] }
            return ["-L\(searchPath)"]
        }
    }

    /// The arguments this linkage contributes at the point libgit2 is
    /// linked, in order.
    ///
    /// The archive is passed by full path — the path is what pulls the
    /// objects in. The matching `-L` comes from `searchPathArguments`
    /// and is emitted earlier; without it the autolinked directive
    /// finds a dylib somewhere else on the search path and the binary
    /// ends up depending on both.
    public static func linkerArguments(for linkage: Libgit2Linkage) -> [String] {
        switch linkage {
        case let .staticArchive(searchPath, archive, frameworks, systemLibraries):
            var args = ["-L\(searchPath)", archive]
            for framework in frameworks {
                args.append(contentsOf: ["-framework", framework])
            }
            args.append(contentsOf: systemLibraries)
            return args
        case let .dynamicLibrary(searchPath):
            guard let searchPath else { return [] }
            // No rpath into the host's library directory (GitLab #602): the
            // `--dynamic` deployment unit is the binary plus the libraries
            // bundled beside it — `$ORIGIN` on Linux, `@executable_path` on
            // macOS (GitLab #603) — and an rpath into `/opt/homebrew/lib` is
            // both a leak and a load-order surface.
            return ["-L\(searchPath)"]
        }
    }
}
