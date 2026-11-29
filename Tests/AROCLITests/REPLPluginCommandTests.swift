// ============================================================
// REPLPluginCommandTests.swift
// AROCLI — :plugin meta-command plumbing
// ============================================================
//
// The full install path (git clone + build + load) is exercised by
// the package-manager tests and the manual REPL flow; what belongs
// here is the name→directory resolution the update/remove
// subcommands depend on, and the directory override that keeps
// tests and sandboxed CI out of the real home directory.
//
// The override is resolved against an explicit environment, and the
// resolution against an explicit directory. These tests used to point
// ARO_REPL_PLUGINS_DIR at a scratch directory with `setenv`, which
// reallocates glibc's unlocked `environ` while other suites read it in
// parallel — a segfault, not a test failure, on Linux (GitLab #916).

import Testing
import Foundation
@testable import AROCLI

@Suite("REPL :plugin command")
struct REPLPluginCommandTests {

    /// A scratch REPL plugins root for the duration of one test body.
    private func withPluginsDir<T>(
        _ body: (URL) throws -> T
    ) throws -> T {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aro-repl-plugins-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("Plugins"),
            withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        return try body(dir)
    }

    private func writePlugin(
        in pluginsDir: URL, directory: String, manifestName: String
    ) throws {
        let dir = pluginsDir.appendingPathComponent(directory)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        try """
        name: \(manifestName)
        version: 1.0.0
        provides:
          - type: aro-files
            path: features/
        """.write(to: dir.appendingPathComponent("plugin.yaml"),
                  atomically: true, encoding: .utf8)
    }

    @Test("ARO_REPL_PLUGINS_DIR overrides the home-directory default")
    func directoryOverride() {
        let dir = "/tmp/aro-repl-plugins-override"
        #expect(PluginCommand.replPluginsDirectory(
            environment: ["ARO_REPL_PLUGINS_DIR": dir]).path == dir)
        // Unset or empty: the home default.
        #expect(PluginCommand.replPluginsDirectory(environment: [:])
            .path.contains(".aro/repl-plugins"))
        #expect(PluginCommand.replPluginsDirectory(
            environment: ["ARO_REPL_PLUGINS_DIR": ""]).path.contains(".aro/repl-plugins"))
    }

    @Test("Directory resolution finds a plugin by its directory name")
    func resolvesByDirectoryName() throws {
        try withPluginsDir { dir in
            let pluginsDir = dir.appendingPathComponent("Plugins")
            try writePlugin(in: pluginsDir, directory: "simple", manifestName: "simple")
            let found = PluginCommand.installedPluginDirectory(named: "simple", in: dir)
            #expect(found?.lastPathComponent == "simple")
        }
    }

    @Test("Directory resolution falls back to a manifest scan for legacy installs")
    func resolvesByManifestScan() throws {
        try withPluginsDir { dir in
            let pluginsDir = dir.appendingPathComponent("Plugins")
            // Pre-fix install: directory named after the repository.
            try writePlugin(in: pluginsDir,
                            directory: "stats-src",
                            manifestName: "plugin-collection")
            let found = PluginCommand.installedPluginDirectory(named: "plugin-collection", in: dir)
            #expect(found?.lastPathComponent == "stats-src")
            // And an unknown name stays unknown.
            #expect(PluginCommand.installedPluginDirectory(named: "nope", in: dir) == nil)
        }
    }
}
