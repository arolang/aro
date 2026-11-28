// ============================================================
// Libgit2LocatorTests.swift
// AROCompiler — how libgit2 gets linked (GitLab #455)
// ============================================================
//
// libgit2 was the only third-party dynamic dependency in a binary
// `aro build` produced, and the single reason the ARO-0093
// standalone gate ran `allow_failure: true`.
//
// Two things here are easy to get wrong and expensive to notice:
// the search roots, and the search *order*.
//
// Roots first. `aro build` runs in the application's directory,
// which has no relationship to where ARO was built or installed.
// Resolving from the working directory found the vendored archive
// exactly once — in a test — and silently fell back to the dylib
// for every real invocation.
//
// Order second. The autolinked `-lgit2` resolves by `-L` search
// order, so a directory holding a libgit2 dylib ahead of the
// archive undoes the whole thing without any error to notice.

import Foundation
import Testing
@testable import AROCompiler

@Suite("libgit2 linkage (#455)")
struct Libgit2LocatorTests {

    /// A `fileExists` stub over an explicit set of paths.
    private func exists(_ paths: String...) -> (String) -> Bool {
        let set = Set(paths)
        return { set.contains($0) }
    }

    private func isStatic(_ linkage: Libgit2Linkage) -> Bool {
        if case .staticArchive = linkage { return true }
        return false
    }

    // MARK: - Search order

    @Test("The environment override wins over everything")
    func overrideWins() {
        let linkage = Libgit2Locator.resolve(
            searchRoots: ["/repo"],
            environment: [Libgit2Locator.overrideEnvVar: "/custom/libgit2.a"],
            fileExists: exists("/custom/libgit2.a", "/repo/Vendor/libgit2/lib/libgit2.a"))
        // Asserted by part, not by whole equality: what the archive drags
        // in with it is platform-specific (frameworks on Darwin, OpenSSL
        // archives elsewhere), and pinning the macOS shape here failed the
        // Linux runner for a reason that had nothing to do with search
        // order — which is all this test is about.
        guard case let .staticArchive(searchPath, archive, _, _) = linkage else {
            Issue.record("expected a static archive, got \(linkage)")
            return
        }
        #expect(searchPath == "/custom")
        #expect(archive == "/custom/libgit2.a")
    }

    #if os(macOS)
    @Test("On macOS the archive brings the system frameworks it needs")
    func macOSStaticLinkageCarriesFrameworks() {
        // A SecureTransport-backed libgit2.a needs CoreFoundation and
        // Security, and libiconv for HFS+ path decomposition. All three
        // are system, so they cost the ARO-0093 contract nothing — but a
        // static archive brings no dependencies of its own, so they have
        // to be named or the link fails on `_iconv`.
        let linkage = Libgit2Locator.resolve(
            searchRoots: [],
            environment: [Libgit2Locator.overrideEnvVar: "/custom/libgit2.a"],
            fileExists: exists("/custom/libgit2.a"))
        guard case let .staticArchive(_, _, frameworks, systemLibraries) = linkage else {
            Issue.record("expected a static archive, got \(linkage)")
            return
        }
        #expect(frameworks == Libgit2Locator.macOSFrameworks)
        #expect(systemLibraries == Libgit2Locator.macOSSystemLibraries)
    }
    #else
    @Test("Off Darwin the archive brings no TLS libraries at all")
    func nonDarwinStaticLinkageCarriesNoTLS() {
        // This used to assert `-lssl` and `-lcrypto`, because the Linux
        // archive was built `USE_HTTPS=OpenSSL`. That made the *static*
        // libgit2 need two `.so` files the Swift Static Linux SDK does not
        // ship, whose sonames differ across distributions
        // (libssl.so.3 vs .1.1), and which the `standalone` profile forbids
        // — an archive that is not self-contained, which is the failure
        // vendoring libgit2 exists to avoid (GitLab #612).
        //
        // It is built `USE_HTTPS=OFF` now, so it links nothing extra.
        // libgit2 cannot speak HTTPS itself on Linux as a result, and
        // `Clone`/`Fetch` over https fall back to the `git` CLI that
        // `Push`/`Pull` already require — a boundary the Git actions
        // already live with rather than a new one.
        //
        // No framework concept off Darwin; glibc supplies iconv.
        let linkage = Libgit2Locator.resolve(
            searchRoots: [],
            environment: [Libgit2Locator.overrideEnvVar: "/custom/libgit2.a"],
            fileExists: exists("/custom/libgit2.a"))
        guard case let .staticArchive(_, _, frameworks, systemLibraries) = linkage else {
            Issue.record("expected a static archive, got \(linkage)")
            return
        }
        #expect(frameworks.isEmpty)
        #expect(systemLibraries.isEmpty)
    }
    #endif

    @Test("An override pointing at a missing file falls through")
    func missingOverrideFallsThrough() {
        // Silently ignoring a bad override would be worse than
        // failing, but so would refusing to build; falling through to
        // the normal search is the middle path, and it needs to be
        // deliberate rather than accidental.
        let linkage = Libgit2Locator.resolve(
            searchRoots: ["/repo"],
            environment: [Libgit2Locator.overrideEnvVar: "/gone/libgit2.a"],
            fileExists: exists("/repo/Vendor/libgit2/lib/libgit2.a"))
        #expect(isStatic(linkage))
        if case let .staticArchive(_, archive, _, _) = linkage {
            #expect(archive == "/repo/Vendor/libgit2/lib/libgit2.a")
        }
    }

    @Test("The vendored archive is found under a search root")
    func vendoredArchiveFound() {
        let linkage = Libgit2Locator.resolve(
            searchRoots: ["/nope", "/repo"],
            environment: [:],
            fileExists: exists("/repo/Vendor/libgit2/lib/libgit2.a"))
        #expect(isStatic(linkage))
    }

    @Test("An installed layout is found too")
    func installedArchiveFound() {
        // A packaged `aro` keeps the archive next to its own libs
        // rather than in a source-tree Vendor/ directory.
        let linkage = Libgit2Locator.resolve(
            searchRoots: ["/usr/local/bin"],
            environment: [:],
            fileExists: exists("/usr/local/lib/aro/libgit2.a"))
        #expect(isStatic(linkage))
    }

    @Test("With no archive anywhere, it falls back to the shared library")
    func fallsBackToDynamic() {
        let linkage = Libgit2Locator.resolve(
            searchRoots: ["/repo"],
            environment: [:],
            fileExists: exists("/opt/homebrew/lib/libgit2.dylib"))
        #expect(linkage == .dynamicLibrary(searchPath: "/opt/homebrew/lib"))
    }

    @Test("Homebrew's own libgit2.a is never preferred")
    func homebrewArchiveIgnored() {
        // It is built against llhttp, libssh2 and OpenSSL, and
        // Homebrew ships no libllhttp.a — linking it trades a libgit2
        // dylib for an llhttp dylib, which fails the same contract for
        // a less obvious reason.
        let linkage = Libgit2Locator.resolve(
            searchRoots: ["/repo"],
            environment: [:],
            fileExists: exists(
                "/opt/homebrew/lib/libgit2.a",
                "/opt/homebrew/lib/libgit2.dylib"))
        #expect(!isStatic(linkage))
    }

    // MARK: - Search roots

    @Test("Roots come from the toolchain, not the working directory")
    func rootsComeFromToolchain() {
        // The regression this encodes: resolving from the CWD meant
        // `aro build ./MyApp` searched MyApp's parents, found nothing,
        // and linked the dylib.
        let roots = Libgit2Locator.toolchainRoots(
            runtimeLibraryPath: "/src/aro/.build/arm64-apple-macosx/release/libARORuntime.a",
            executablePath: "/usr/local/bin/aro")
        #expect(roots.contains("/src/aro"))
        #expect(roots.contains("/usr/local/bin"))
    }

    @Test("Both the build tree and an install prefix are searched")
    func rootsCoverBothLayouts() {
        let roots = Libgit2Locator.toolchainRoots(
            runtimeLibraryPath: "/opt/aro/lib/libARORuntime.a",
            executablePath: "/opt/aro/bin/aro")
        #expect(roots.contains("/opt/aro/lib"))
        #expect(roots.contains("/opt/aro/bin"))
        #expect(roots.contains("/opt/aro"))
    }

    @Test("A missing runtime path does not lose the executable's roots")
    func nilRuntimePathTolerated() {
        let roots = Libgit2Locator.toolchainRoots(
            runtimeLibraryPath: nil,
            executablePath: "/usr/local/bin/aro")
        #expect(roots.contains("/usr/local/bin"))
    }

    // MARK: - Link line

    @Test("The archive path and its search path are both emitted")
    func staticLinkLineCarriesBoth() {
        // The path pulls the objects in; the -L is what the autolinked
        // `-lgit2` resolves against. Drop the second and the directive
        // finds the Homebrew dylib, so the binary depends on both.
        let args = Libgit2Locator.linkerArguments(for: .staticArchive(
            searchPath: "/v/lib", archive: "/v/lib/libgit2.a",
            systemFrameworks: ["Security"], systemLibraries: ["-liconv"]))
        #expect(args.first == "-L/v/lib")
        #expect(args.contains("/v/lib/libgit2.a"))
        #expect(args.contains("-framework"))
        #expect(args.contains("Security"))
        #expect(args.contains("-liconv"))
    }

    @Test("A static link line names no rpath")
    func staticLinkLineHasNoRpath() {
        // An rpath entry for a directory the binary no longer needs is
        // how a "static" build quietly keeps a search path to
        // /opt/homebrew in it.
        let args = Libgit2Locator.linkerArguments(for: .staticArchive(
            searchPath: "/v/lib", archive: "/v/lib/libgit2.a",
            systemFrameworks: [], systemLibraries: []))
        #expect(!args.contains { $0.contains("rpath") })
    }

    @Test("A dynamic link searches the host's directory but embeds no rpath into it (#602, #603)")
    func dynamicLinkLineCarriesNoHostRpath() {
        // The `--dynamic` unit is the binary plus what is bundled beside it;
        // an rpath into /opt/homebrew/lib is a leak and a load-order surface.
        let args = Libgit2Locator.linkerArguments(
            for: .dynamicLibrary(searchPath: "/opt/homebrew/lib"))
        #expect(args.contains("-L/opt/homebrew/lib"))
        #expect(!args.contains { $0.contains("rpath") })
    }

    @Test("A dynamic fallback with nothing to point at emits nothing")
    func dynamicWithoutPathIsEmpty() {
        // libgit2 on the default search path needs no flags; the
        // autolink directive alone finds it.
        #expect(Libgit2Locator.linkerArguments(for: .dynamicLibrary(searchPath: nil)).isEmpty)
    }

    // MARK: - The real thing

    @Test("The vendored archive, when built, is alone in its directory")
    func vendoredArchiveIsUnaccompanied() throws {
        // `-lgit2` resolves by search order. A dylib beside the archive
        // would win and undo the whole change with no error anywhere.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AROCompilerTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
        let libDir = root.appendingPathComponent("Vendor/libgit2/lib")
        guard FileManager.default.fileExists(atPath: libDir.path) else {
            // Not built in this checkout — Scripts/build-static-libgit2.sh
            // has not been run. Nothing to assert.
            return
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: libDir.path)
        let shared = entries.filter {
            $0.hasPrefix("libgit2") && ($0.contains(".dylib") || $0.contains(".so"))
        }
        #expect(shared.isEmpty, "a libgit2 shared library sits beside the archive: \(shared)")
        #expect(entries.contains("libgit2.a"))
    }
}

// MARK: - Foundation archive list (GitLab #600)

@Suite("Static Foundation archives come from the toolchain (#600)")
struct StaticStdlibArgsTests {

    private func withTempDir(_ body: (String) throws -> Void) rethrows {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aro-lnk-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir.path)
    }

    @Test("The toolchain's entries are added to the Foundation list, not substituted")
    func toolchainEntriesAreAdditive() throws {
        // `static-stdlib-args.lnk` is the *stdlib* argument list and does not
        // name `-lFoundation`. Using it alone traded 546 undefined references
        // for 2184 — now `FileHandle` and `NSCondition` themselves. The two
        // lists cover different halves of the link.
        try withTempDir { dir in
            let fm = FileManager.default
            for name in ["Foundation", "FoundationEssentials", "CFURLSessionInterface"] {
                fm.createFile(atPath: "\(dir)/lib\(name).a", contents: Data())
            }
            try "-lswiftCore -lCFURLSessionInterface"
                .write(toFile: "\(dir)/static-stdlib-args.lnk", atomically: true, encoding: .utf8)

            let archives = CCompiler.foundationArchives(in: dir, static: true)
            #expect(archives.contains("-lFoundation"))
            #expect(archives.contains("-lFoundationEssentials"))
            #expect(archives.contains("-lCFURLSessionInterface"))
            // Foundation first: a static linker resolves left to right.
            let foundation = archives.firstIndex(of: "-lFoundation")!
            let shim = archives.firstIndex(of: "-lCFURLSessionInterface")!
            #expect(foundation < shim)
            // `swiftCore` has no archive here, so it is not emitted.
            #expect(!archives.contains("-lswiftCore"))
            // Nothing is named twice.
            #expect(Set(archives).count == archives.count)
        }
    }

    @Test("Only `-l` entries with a matching archive are taken, in file order")
    func readsTheToolchainList() throws {
        // The hand-kept list this replaces forgot `CFURLSessionInterface`,
        // `swiftSynchronization` and the Dispatch archives, which is 546
        // undefined references at link time. The toolchain's own file names
        // them; reading it is how the list stops going stale.
        try withTempDir { dir in
            let fm = FileManager.default
            for name in ["Foundation", "CFURLSessionInterface", "swiftSynchronization"] {
                fm.createFile(atPath: "\(dir)/lib\(name).a", contents: Data())
            }
            // `curl` and `icuuc` are named by the file but live in /usr/lib,
            // not here: they must not enter the `-Bstatic` bracket.
            try "-lFoundation -lcurl -lCFURLSessionInterface -licuuc -lswiftSynchronization"
                .write(toFile: "\(dir)/static-stdlib-args.lnk", atomically: true, encoding: .utf8)

            let archives = CCompiler.archivesFromStaticStdlibArgs(in: dir)
            #expect(archives == ["-lFoundation", "-lCFURLSessionInterface", "-lswiftSynchronization"])
        }
    }

    @Test("A missing file falls back rather than linking nothing")
    func missingFileFallsBack() throws {
        try withTempDir { dir in
            #expect(CCompiler.archivesFromStaticStdlibArgs(in: dir) == nil)
            // The caller's own candidate list still produces something.
            #expect(!CCompiler.foundationArchives(in: dir, static: true).isEmpty)
        }
    }

    @Test("The archives the toolchain files under a leading underscore are named",
          arguments: ["_CFURLSessionInterface", "_CFXMLInterface"])
    func underscoredShimsAreNamed(archive: String) throws {
        // This is what the last 368 undefined references were (GitLab #600).
        // `swift:6.3-jammy` ships `lib_CFURLSessionInterface.a` — with the
        // underscore — and ships no `static-stdlib-args.lnk` to fall back on,
        // so a list spelling it `CFURLSessionInterface` found nothing and
        // `CFURLSessionEasyHandleInit` stayed undefined through three
        // interventions that all assumed the archive was absent.
        try withTempDir { dir in
            FileManager.default.createFile(atPath: "\(dir)/lib\(archive).a", contents: Data())
            FileManager.default.createFile(atPath: "\(dir)/libFoundation.a", contents: Data())
            let archives = CCompiler.foundationArchives(in: dir, static: true)
            #expect(archives.contains("-l\(archive)"),
                    Comment(rawValue: "\(archive) is shipped and not linked — the"
                            + " symbols it defines stay undefined (#600)"))
        }
    }

    @Test("A shim the toolchain does not ship is not named")
    func absentShimIsNotNamed() throws {
        // The whole list is existence-filtered, so an older toolchain links
        // with what it has rather than failing on a missing archive.
        try withTempDir { dir in
            FileManager.default.createFile(atPath: "\(dir)/libFoundation.a", contents: Data())
            let archives = CCompiler.foundationArchives(in: dir, static: true)
            #expect(!archives.contains("-l_CFURLSessionInterface"))
            #expect(!archives.contains("-l_CFXMLInterface"))
        }
    }

    @Test("Synchronization is linked when shipped, and only then")
    func synchronizationIsNamedWhenShipped() throws {
        try withTempDir { dir in
            #expect(CCompiler.stdlibExtras(in: dir, static: true).isEmpty)
            FileManager.default.createFile(
                atPath: "\(dir)/libswiftSynchronization.a", contents: Data())
            #expect(CCompiler.stdlibExtras(in: dir, static: true)
                    == ["-lswiftSynchronization"])
            // Dynamic mode names none of them: the .so files come from the
            // toolchain's rpath.
            #expect(CCompiler.stdlibExtras(in: dir, static: false).isEmpty)
        }
    }

    @Test("Dynamic mode is unchanged")
    func dynamicModeUnchanged() throws {
        try withTempDir { dir in
            #expect(CCompiler.foundationArchives(in: dir, static: false)
                    == ["-lFoundation", "-lFoundationEssentials", "-lFoundationNetworking"])
        }
    }
}
