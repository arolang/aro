// ============================================================
// LinkModeTests.swift
// AROCompiler — what --static and --dynamic decide (GitLab #450)
// ============================================================
//
// Two claims are under test, and the second is the one that broke.
//
// First: `aro build` links statically unless told otherwise, and the
// flag combinations that cannot both be honoured are refused rather
// than resolved by precedence. A binary that came out static because
// `--static` happened to win an argument is a binary nobody chose.
//
// Second: `--dynamic` actually produces a dynamic link. On macOS the
// Swift runtime is Apple's and arrives from `/usr/lib/swift` in either
// mode, so libgit2 is the *only* library the link mode can act on
// there — and the locator preferred the vendored archive
// unconditionally, which made `--dynamic` a flag that parsed, printed
// nothing, and changed no byte of the output. These tests pin the
// preference to the mode in both directions, including the fallback
// when the host has no shared libgit2 to link against.

import Foundation
import Testing
@testable import AROCompiler

@Suite("Link mode selection (#450)")
struct LinkModeTests {

    // MARK: - The flags

    @Test("No flag means static")
    func defaultIsStatic() throws {
        // The headline of the standalone-binaries epic: one file that
        // runs on a machine with nothing installed, without asking.
        let mode = try CCompiler.LinkMode.resolve(
            staticRequested: false, dynamicRequested: false)
        #expect(mode == .staticLink)
    }

    @Test("--static means static")
    func explicitStatic() throws {
        let mode = try CCompiler.LinkMode.resolve(
            staticRequested: true, dynamicRequested: false)
        #expect(mode == .staticLink)
    }

    @Test("--dynamic means dynamic")
    func explicitDynamic() throws {
        let mode = try CCompiler.LinkMode.resolve(
            staticRequested: false, dynamicRequested: true)
        #expect(mode == .dynamicLink)
    }

    @Test("--static --dynamic is refused, not ranked")
    func bothFlagsIsAnError() {
        #expect(throws: LinkModeConflict.bothStaticAndDynamic) {
            try CCompiler.LinkMode.resolve(
                staticRequested: true, dynamicRequested: true)
        }
    }

    @Test("--target linux-musl --dynamic is refused")
    func muslWithDynamicIsAnError() {
        // The Static Linux SDK ships archives and no shared objects,
        // so the SDK would silently win and the user would get the
        // opposite of the flag they passed (GitLab #454).
        #expect(throws: LinkModeConflict.dynamicWithStaticTarget(target: .linuxMusl)) {
            try CCompiler.LinkMode.resolve(
                staticRequested: false, dynamicRequested: true, target: .linuxMusl)
        }
    }

    @Test("--target linux-musl on its own is static")
    func muslIsStatic() throws {
        let mode = try CCompiler.LinkMode.resolve(
            staticRequested: false, dynamicRequested: false, target: .linuxMusl)
        #expect(mode == .staticLink)
    }

    @Test("Both refusals name the flags the user typed")
    func conflictsExplainThemselves() {
        // These strings are the entire diagnostic; `aro build` prints
        // them and exits.
        #expect(LinkModeConflict.bothStaticAndDynamic.description.contains("--static"))
        #expect(LinkModeConflict.bothStaticAndDynamic.description.contains("--dynamic"))
        let musl = LinkModeConflict.dynamicWithStaticTarget(target: .linuxMusl)
        #expect(musl.description.contains("linux-musl"))
        #expect(musl.description.contains("--dynamic"))
    }

    @Test("A caller who passes no link mode gets the static one")
    func linkOptionsDefaultsToStatic() {
        // The default lives in two places — the flag resolution and
        // `LinkOptions` — and only one of them is on the `aro build`
        // path. The other is what every other caller of `link()` gets.
        #expect(CCompiler.LinkOptions().linkMode == .staticLink)
    }

    // MARK: - What the mode actually changes

    /// A `fileExists` stub over an explicit set of paths.
    private func exists(_ paths: String...) -> (String) -> Bool {
        let set = Set(paths)
        return { set.contains($0) }
    }

    @Test("--dynamic prefers the host's libgit2 over the vendored archive")
    func dynamicPrefersSharedLibgit2() {
        // The regression: with the archive present — which is the
        // normal state of a development checkout and of every release
        // build — the locator returned it whatever the mode was, so
        // `--dynamic` and the default produced identical binaries.
        let linkage = Libgit2Locator.resolve(
            linkMode: .dynamicLink,
            searchRoots: ["/repo"],
            environment: [:],
            fileExists: exists(
                "/repo/Vendor/libgit2/lib/libgit2.a",
                "/opt/homebrew/lib/libgit2.dylib"))
        #expect(linkage == .dynamicLibrary(searchPath: "/opt/homebrew/lib"))
    }

    @Test("--dynamic beats even the environment override")
    func dynamicBeatsOverride() {
        // ARO_LIBGIT2_STATIC points at an archive. It says which
        // archive to use when one is used — not that one must be.
        let linkage = Libgit2Locator.resolve(
            linkMode: .dynamicLink,
            searchRoots: [],
            environment: [Libgit2Locator.overrideEnvVar: "/custom/libgit2.a"],
            fileExists: exists("/custom/libgit2.a", "/usr/lib/x86_64-linux-gnu/libgit2.so"))
        #expect(linkage == .dynamicLibrary(searchPath: "/usr/lib/x86_64-linux-gnu"))
    }

    @Test("--dynamic falls back to the archive when the host has no libgit2")
    func dynamicFallsBackToArchive() {
        // There is nothing to link *to* on such a host. Failing the
        // build with `library not found for -lgit2` would tell the user
        // less than building and saying which library was used, which
        // is what the linker does on this path.
        let linkage = Libgit2Locator.resolve(
            linkMode: .dynamicLink,
            searchRoots: ["/repo"],
            environment: [:],
            fileExists: exists("/repo/Vendor/libgit2/lib/libgit2.a"))
        guard case let .staticArchive(_, archive, _, _) = linkage else {
            Issue.record("expected the archive fallback, got \(linkage)")
            return
        }
        #expect(archive == "/repo/Vendor/libgit2/lib/libgit2.a")
    }

    @Test("The default mode still ignores a present dylib")
    func staticStillPrefersTheArchive() {
        // The other direction of the same preference, and the claim
        // ARO-0093 makes about a default `aro build` on macOS: no
        // Homebrew path in `otool -L`.
        let linkage = Libgit2Locator.resolve(
            linkMode: .staticLink,
            searchRoots: ["/repo"],
            environment: [:],
            fileExists: exists(
                "/repo/Vendor/libgit2/lib/libgit2.a",
                "/opt/homebrew/lib/libgit2.dylib"))
        guard case let .staticArchive(_, archive, _, _) = linkage else {
            Issue.record("expected a static archive, got \(linkage)")
            return
        }
        #expect(archive == "/repo/Vendor/libgit2/lib/libgit2.a")
    }

    @Test("A distribution's multiarch directory counts as a shared library")
    func linuxMultiarchIsFound() {
        // Debian and Ubuntu put libgit2.so under /usr/lib/<triple>,
        // which the locator did not look in — so `--dynamic` on the
        // most common Linux target found nothing and fell back.
        for dir in ["/usr/lib/x86_64-linux-gnu", "/usr/lib/aarch64-linux-gnu",
                    "/usr/lib64", "/usr/lib"] {
            let linkage = Libgit2Locator.resolve(
                linkMode: .dynamicLink,
                searchRoots: [],
                environment: [:],
                fileExists: exists("\(dir)/libgit2.so"))
            #expect(linkage == .dynamicLibrary(searchPath: dir))
        }
    }

    @Test("The dynamic link line names a search path and no archive")
    func dynamicLinkerArguments() {
        let args = Libgit2Locator.linkerArguments(
            for: .dynamicLibrary(searchPath: "/opt/homebrew/lib"))
        #expect(args.contains("-L/opt/homebrew/lib"))
        #expect(!args.contains { $0.hasSuffix(".a") })
    }

    @Test("The search path is separable from the archive")
    func searchPathIsEmittedOnItsOwn() {
        // Because the two halves go in different places: `-L` order
        // decides which file the autolinked `-lgit2` resolves to and
        // has to lead, while the archive has to trail the objects that
        // reference `git_*`. A Homebrew-installed `aro` linked
        // `-L/opt/homebrew/lib` for its own runtime archive before the
        // vendored `-L` — and /opt/homebrew/lib holds libgit2.dylib,
        // so the dylib came back with the archive still on the line.
        let linkage = Libgit2Linkage.staticArchive(
            searchPath: "/repo/Vendor/libgit2/lib",
            archive: "/repo/Vendor/libgit2/lib/libgit2.a",
            systemFrameworks: [], systemLibraries: [])
        let searchPath = Libgit2Locator.searchPathArguments(for: linkage)
        #expect(searchPath == ["-L/repo/Vendor/libgit2/lib"])
        #expect(!searchPath.contains { $0.hasSuffix(".a") })
    }
}
