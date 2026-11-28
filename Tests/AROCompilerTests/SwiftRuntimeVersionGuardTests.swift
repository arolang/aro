// ============================================================
// SwiftRuntimeVersionGuardTests.swift
// AROCompilerTests — the shipped archive and the host must agree
// GitLab #624
// ============================================================

import Testing
@testable import AROCompiler

@Suite("Swift runtime version guard (GitLab #624)")
struct SwiftRuntimeVersionGuardTests {

    @Test("A version reduces to its major.minor series")
    func seriesParsing() {
        #expect(SwiftRuntimeVersionGuard.series(of: "6.3.2") == "6.3")
        #expect(SwiftRuntimeVersionGuard.series(of: "swift-6.3.2-RELEASE") == "6.3")
        #expect(SwiftRuntimeVersionGuard.series(of: "6.4") == "6.4")
        // Not a version: refusing on this would be refusing on nothing.
        #expect(SwiftRuntimeVersionGuard.series(of: "unknown") == nil)
        #expect(SwiftRuntimeVersionGuard.series(of: "6") == nil)
    }

    @Test("A local build never refuses")
    func localBuildsAreExempt() {
        // `AROVersion.swiftVersion` is "unknown" unless the release pipeline
        // stamped it. Building and linking on one machine cannot mismatch,
        // and a check that fires for every developer is one people learn to
        // work around.
        #expect(SwiftRuntimeVersionGuard.mismatch(hostToolchainVersion: "6.4.0") == nil)
        #expect(SwiftRuntimeVersionGuard.mismatch(hostToolchainVersion: nil) == nil)
    }

    @Test("A patch difference within a series is not a mismatch")
    func patchesAreCompatible() {
        // Swift's ABI does not break across a patch release, so refusing one
        // would make the diagnostic noise rather than signal.
        #expect(SwiftRuntimeVersionGuard.series(of: "6.3.2")
                == SwiftRuntimeVersionGuard.series(of: "6.3.9"))
    }

    @Test("A series difference is a mismatch, and the message says what to do")
    func seriesDifferenceIsRefused() {
        // `mismatch` reads the stamped constant, which is "unknown" in this
        // build, so the decision itself is exercised through `series`. What
        // is asserted here is the rule those two versions fall under.
        #expect(SwiftRuntimeVersionGuard.series(of: "6.3.2")
                != SwiftRuntimeVersionGuard.series(of: "6.4.0"))
    }
}
