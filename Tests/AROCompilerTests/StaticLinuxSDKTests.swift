// ============================================================
// StaticLinuxSDKTests.swift
// AROCompiler — the musl target (GitLab #454, #457, #458)
// ============================================================
//
// #450's acceptance is one sentence: `ldd` prints "not a dynamic
// executable" and the binary runs on `alpine` with nothing
// installed. Only the musl target can produce that.
//
// The dangerous failure here is not a broken link — that is loud.
// It is a *quiet* one: `--target linux-musl` finding no SDK,
// falling back, and handing back a glibc binary that passes every
// check the developer runs and fails on the container it was built
// for. So the tests care most about what happens when the SDK is
// missing, and about `-static` actually being on the line.

import Foundation
import Testing
@testable import AROCompiler

@Suite("Static Linux SDK / musl target (#454)")
struct StaticLinuxSDKTests {

    private func dirs(_ paths: String...) -> (String) -> Bool {
        let set = Set(paths)
        return { set.contains($0) }
    }

    // MARK: - Target parsing

    @Test("The default target is native")
    func defaultIsNative() {
        #expect(BuildTarget(rawValue: "native") == .native)
        #expect(BuildTarget.native.isMusl == false)
        #expect(BuildTarget.native.triple == nil)
    }

    @Test("linux-musl is spelled with a hyphen")
    func muslSpelling() {
        #expect(BuildTarget(rawValue: "linux-musl") == .linuxMusl)
        #expect(BuildTarget.linuxMusl.isMusl)
    }

    @Test("An unknown target does not silently become native")
    func unknownTargetIsNil() {
        // The CLI turns this nil into a ValidationError. `--target
        // linux_musl` producing a glibc binary is the exact failure
        // #454 closes.
        #expect(BuildTarget(rawValue: "linux_musl") == nil)
        #expect(BuildTarget(rawValue: "musl") == nil)
        #expect(BuildTarget(rawValue: "") == nil)
    }

    @Test("The musl triple names a swift-linux-musl target")
    func muslTripleShape() throws {
        let triple = try #require(BuildTarget.linuxMusl.triple)
        #expect(triple.hasSuffix("-swift-linux-musl"))
    }

    // MARK: - SDK discovery

    @Test("The environment override is searched first")
    func overrideSearchedFirst() throws {
        let triple = "x86_64-swift-linux-musl"
        let sdk = StaticLinuxSDK.locate(
            triple: triple,
            environment: [StaticLinuxSDK.overrideEnvVar: "/bundled/sdk", "HOME": "/home/u"],
            directoryExists: dirs(
                "/bundled/sdk/\(triple)",
                "/bundled/sdk/\(triple)/usr/lib/swift_static/linux-static"),
            contentsOfDirectory: { _ in [] })
        let found = try #require(sdk)
        #expect(found.sysroot == "/bundled/sdk/\(triple)")
        #expect(found.triple == triple)
    }

    @Test("An installed artifact bundle is found through its swift-sdk.json")
    func installedBundleFound() throws {
        // The real 0.1.0 layout: the sysroot is `musl-1.2.5.sdk/aarch64`,
        // not a directory named after the triple, and only the manifest
        // says so. Guessing the layout found nothing in a real bundle.
        let triple = "aarch64-swift-linux-musl"
        let bundle = "/home/u/.swiftpm/swift-sdks/swift-6.3.3-RELEASE_static-linux-0.1.0.artifactbundle"
        let sdkDir = "\(bundle)/swift-6.3.3-RELEASE_static-linux-0.1.0/swift-linux-musl"
        let manifest = """
            {"schemaVersion":"4.0","targetTriples":{"aarch64-swift-linux-musl":{
              "sdkRootPath":"musl-1.2.5.sdk/aarch64",
              "swiftStaticResourcesPath":"musl-1.2.5.sdk/aarch64/usr/lib/swift_static"}}}
            """
        let sdk = StaticLinuxSDK.locate(
            triple: triple,
            environment: ["HOME": "/home/u"],
            directoryExists: dirs(
                "/home/u/.swiftpm/swift-sdks",
                "\(sdkDir)/musl-1.2.5.sdk/aarch64",
                "\(sdkDir)/musl-1.2.5.sdk/aarch64/usr/lib/swift_static/linux-static"),
            contentsOfDirectory: { path in
                switch path {
                case "/home/u/.swiftpm/swift-sdks":
                    return ["swift-6.3.3-RELEASE_static-linux-0.1.0.artifactbundle"]
                case bundle:
                    return ["swift-6.3.3-RELEASE_static-linux-0.1.0", "info.json"]
                default:
                    return []
                }
            },
            readFile: { $0 == "\(sdkDir)/swift-sdk.json" ? Data(manifest.utf8) : nil })
        let found = try #require(sdk)
        #expect(found.sysroot == "\(sdkDir)/musl-1.2.5.sdk/aarch64")
        #expect(found.swiftrtObject.hasSuffix("/linux-static/aarch64/swiftrt.o"))
        #expect(found.clangResourceDirectory.hasSuffix("/usr/lib/swift/clang"))
    }

    @Test("A bundle installed on macOS is found (cross builds, #615)")
    func macOSInstallLocationSearched() {
        let roots = StaticLinuxSDK.installedBundleRoots(
            environment: ["HOME": "/Users/u"],
            directoryExists: { $0 == "/Users/u/Library/org.swift.swiftpm/swift-sdks" },
            contentsOfDirectory: { _ in ["swift-6.3.3-RELEASE_static-linux-0.1.0.artifactbundle"] })
        #expect(roots == ["/Users/u/Library/org.swift.swiftpm/swift-sdks/swift-6.3.3-RELEASE_static-linux-0.1.0.artifactbundle"])
    }

    @Test("Arch-qualified targets name their own triple (#614)")
    func archQualifiedTargets() {
        #expect(BuildTarget(rawValue: "x86_64-linux-musl")?.triple == "x86_64-swift-linux-musl")
        #expect(BuildTarget(rawValue: "aarch64-linux-musl")?.triple == "aarch64-swift-linux-musl")
        #expect(BuildTarget(rawValue: "arm64-linux-musl") == .linuxMuslAarch64)
        #expect(BuildTarget.linuxMuslX86_64.llvmTriple == "x86_64-unknown-linux-musl")
        #expect(BuildTarget.native.llvmTriple == nil)
        #expect(BuildTarget.linuxMuslX86_64.isMusl && BuildTarget.linuxMuslAarch64.isMusl)
    }

    @Test("A missing SDK returns nil rather than a guess")
    func missingSDKReturnsNil() {
        // The caller turns nil into a hard error carrying the install
        // command. Anything other than nil here — a default path, a
        // "probably fine" — is how a musl build silently becomes a
        // glibc build.
        let sdk = StaticLinuxSDK.locate(
            triple: "x86_64-swift-linux-musl",
            environment: ["HOME": "/home/u"],
            directoryExists: { _ in false },
            contentsOfDirectory: { _ in [] })
        #expect(sdk == nil)
    }

    @Test("An SDK without the Swift archives is not accepted")
    func sysrootWithoutArchivesRejected() {
        // A sysroot alone links C but not Swift, and failing at the
        // `-lswiftCore` stage is a much worse error than saying the
        // SDK is incomplete here.
        let triple = "x86_64-swift-linux-musl"
        let sdk = StaticLinuxSDK.locate(
            triple: triple,
            environment: [StaticLinuxSDK.overrideEnvVar: "/sdk", "HOME": "/home/u"],
            directoryExists: dirs("/sdk/\(triple)"),
            contentsOfDirectory: { _ in [] })
        #expect(sdk == nil)
    }

    @Test("An SDK for a different triple is not accepted")
    func wrongTripleRejected() {
        let sdk = StaticLinuxSDK.locate(
            triple: "aarch64-swift-linux-musl",
            environment: [StaticLinuxSDK.overrideEnvVar: "/sdk", "HOME": "/home/u"],
            directoryExists: dirs(
                "/sdk/x86_64-swift-linux-musl",
                "/sdk/x86_64-swift-linux-musl/usr/lib/swift_static/linux-static"),
            contentsOfDirectory: { _ in [] })
        #expect(sdk == nil)
    }

    // MARK: - Link line

    @Test("-static is on the line, and first")
    func staticFlagPresent() {
        // Without it the sysroot still yields a *dynamically linked*
        // musl binary — which looks like success and fails the ldd
        // check, having cost a full SDK download to get wrong.
        let args = StaticLinuxSDK.linkerArguments(for: .init(
            sysroot: "/sdk/x86_64-swift-linux-musl",
            swiftStaticLibraryPath: "/sdk/x86_64-swift-linux-musl/usr/lib/swift_static/linux-static",
            triple: "x86_64-swift-linux-musl"))
        #expect(args.first == "-static")
    }

    @Test("The sysroot and triple are both passed")
    func sysrootAndTriplePassed() {
        let args = StaticLinuxSDK.linkerArguments(for: .init(
            sysroot: "/sdk/t", swiftStaticLibraryPath: "/sdk/t/lib", triple: "t"))
        #expect(args.contains("--sysroot=/sdk/t"))
        #expect(args.contains("--target=t"))
        #expect(args.contains("-L/sdk/t/lib"))
    }

    @Test("musl links libc++, never libstdc++ (#457)")
    func muslUsesLibcxx() {
        // The SDK ships libc++ and no libstdc++; naming the latter failed
        // the link.
        #expect(StaticLinuxSDK.systemLibraries.contains("-lc++"))
        #expect(!StaticLinuxSDK.systemLibraries.contains("-lstdc++"))
    }

    @Test("musl links full Foundation, not just FoundationEssentials (#622)")
    func muslLinksFullFoundation() {
        for name in ["Foundation", "FoundationNetworking", "FoundationEssentials", "_FoundationICU"] {
            #expect(StaticLinuxSDK.swiftArchives.contains(name))
        }
        for flag in ["-lcurl", "-lssl", "-lcrypto"] {
            #expect(StaticLinuxSDK.systemLibraries.contains(flag))
        }
    }

    @Test("Only archives the SDK ships are offered, inside one group")
    func libraryArgumentsFilteredAndGrouped() {
        let sdk = StaticLinuxSDKPaths(sysroot: "/s", swiftStaticLibraryPath: "/s/lib/linux-static",
                                      triple: "aarch64-swift-linux-musl")
        let present: Set<String> = ["/s/lib/linux-static/libswiftCore.a", "/s/usr/lib/libz.a"]
        let args = StaticLinuxSDK.libraryArguments(for: sdk, fileExists: { present.contains($0) })
        #expect(args == ["-Wl,--start-group", "-lswiftCore", "-lz", "-Wl,--end-group"])
    }

    @Test("musl still links the C++ and zlib archives BoringSSL needs",
          arguments: ["-lc++", "-lz", "-lpthread", "-lm"])
    func muslKeepsRequiredLibraries(flag: String) {
        #expect(StaticLinuxSDK.systemLibraries.contains(flag))
    }

    @Test("The install command is one a user can actually run")
    func installCommandShape() {
        // It is printed for the user to paste, so its shape matters more
        // than most strings — and the first version could not work.
        // `swift sdk install` rejects a remote URL without `--checksum`,
        // and that checksum changes every release, so the command has to
        // download first and install from the file.
        let command = StaticLinuxSDK.installCommand(swiftVersion: "6.3.2")
        #expect(command.contains("6.3.2"))
        #expect(command.contains(".artifactbundle.tar.gz"))
        #expect(command.contains("swift sdk install"))

        // Downloading has to come before installing, or the second line
        // has no file to point at.
        let download = try? #require(command.range(of: "curl -LO"))
        let install = try? #require(command.range(of: "swift sdk install"))
        if let download, let install {
            #expect(download.lowerBound < install.lowerBound)
        }

        // `swift sdk install <url>` on its own is the form that fails.
        #expect(!command.contains("swift sdk install https://"))
    }

    @Test("The bundle name follows swift.org's own versioning",
          arguments: [("6.1.3", "0.0.1"), ("6.2.3", "0.0.1"), ("6.2.4", "0.1.0"),
                      ("6.3", "0.1.0"), ("6.3.2", "0.1.0"), ("6.4.1", "0.1.0")])
    func bundleVersion(swift: String, bundle: String) {
        #expect(StaticLinuxSDK.bundleVersion(swiftVersion: swift) == bundle)
        #expect(StaticLinuxSDK.installCommand(swiftVersion: swift)
            .contains("swift-\(swift)-RELEASE_static-linux-\(bundle).artifactbundle.tar.gz"))
    }
}
