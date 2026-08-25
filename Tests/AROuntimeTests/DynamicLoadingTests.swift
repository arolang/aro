// ============================================================
// DynamicLoadingTests.swift
// ARORuntime — the fully-static plugin contract (GitLab #459)
// ============================================================
//
// A fully static binary has no dynamic loader in it, so `dlopen`
// fails for every path it is handed — including paths that exist
// and libraries that are perfectly good. The loader's own message
// does not say that; it reads like a broken plugin.
//
// The cause is a build-mode decision the user made several commands
// earlier and has no reason to connect to a plugin failing. The
// error has to close that gap itself, which is the only thing these
// tests can check from a normally-linked test binary.

import Foundation
import Testing
@testable import ARORuntime

@Suite("Dynamic loading availability (#459)")
struct DynamicLoadingTests {

    @Test("The test binary can dlopen")
    func testBinaryHasALoader() {
        // Not a tautology: it pins that the probe answers *true* for a
        // normal build. A probe that returned false everywhere would
        // make every plugin failure claim to be a static-linking
        // problem, which is worse than the message it replaced.
        #expect(DynamicLoading.isAvailable)
    }

    @Test("Repeated probes agree")
    func probeIsStable() {
        // It is cached, so a plugin load failing in a loop does not
        // re-probe. Caching the wrong answer once would be permanent.
        #expect(DynamicLoading.isAvailable == DynamicLoading.isAvailable)
    }

    @Test("The explanation names the plugin")
    func explanationNamesPlugin() {
        let message = DynamicLoading.unavailableExplanation(pluginName: "markdown")
        #expect(message.contains("markdown"))
    }

    @Test("The explanation says the cause is the build, not the plugin")
    func explanationBlamesTheBuild() {
        // The whole point. A user reading this should stop debugging
        // their plugin.
        let message = DynamicLoading.unavailableExplanation(pluginName: "p")
        #expect(message.contains("fully static"))
        #expect(message.contains("no dynamic loader"))
    }

    @Test("The explanation gives both ways out")
    func explanationOffersBothFixes() {
        // Build differently, or install the plugin before building so
        // it is baked in. Naming only the first would read as "static
        // binaries cannot use plugins", which is not true.
        let message = DynamicLoading.unavailableExplanation(pluginName: "p")
        #expect(message.contains("--dynamic"))
        #expect(message.contains("before building"))
    }

    @Test("The explanation says baked-in plugins are unaffected")
    func explanationScopesTheLimitation() {
        // Plugins present at `aro build` time are linked into the
        // executable and work normally. Without this sentence the
        // message overstates the problem.
        let message = DynamicLoading.unavailableExplanation(pluginName: "p")
        #expect(message.contains("baked into the binary"))
    }
}
