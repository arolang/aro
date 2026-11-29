// ============================================================
// NoEnvironmentWritesInTestsTests.swift
// ARO Runtime — no test may write the process environment
// GitLab #916
// ============================================================
//
// The Linux `test` job segfaulted — the whole `.xctest` process, not one
// test — inside `ProcessInfo.environment`. `setenv`/`unsetenv` reallocate
// `environ`, glibc reads and writes it without a lock, and the suite runs
// `--parallel`, so one suite's `setenv` could free the array another suite
// was walking. `.serialized` does not help: the race is between suites.
// macOS takes a lock in its `environ` accessors, so it never reproduced there.
//
// Every writer under Tests/ was replaced with a seam that does not touch the
// process environment:
//
//   * `CompiledTestHarness.filter` / `shouldRun(_:filter:)` — the harness filter
//   * `RuntimeEnvironment.withProgramVariables` — what an ARO program reads
//     through `Require … from the <environment>`, `<env: NAME>` and `env`
//   * `PluginCommand.replPluginsDirectory(environment:)` and
//     `installedPluginDirectory(named:in:)` — the REPL plugin root
//   * `ModelManager(cacheDirectory:)` / `defaultCacheDirectory(environment:)`
//
// This test keeps it that way. A child process's environment
// (`Process.environment = …`) is not the test process's and is fine.

import Foundation
import Testing

@Suite("No test writes the process environment (GitLab #916)")
struct NoEnvironmentWritesInTestsTests {

    /// Files allowed to contain a call. Empty is the goal; a writer that truly
    /// cannot be avoided goes here with a comment saying which readers it is
    /// serialized against, and how.
    private static let allowlist: Set<String> = [
        "NoEnvironmentWritesInTestsTests.swift",   // this file: the pattern itself
    ]

    private static let testsRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // AROuntimeTests
        .deletingLastPathComponent()   // Tests

    @Test("No Swift test calls setenv, unsetenv or putenv")
    func noEnvironmentWriters() throws {
        let pattern = try NSRegularExpression(pattern: #"\b(setenv|unsetenv|_?putenv)\s*\("#)
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: Self.testsRoot, includingPropertiesForKeys: nil) else {
            Issue.record("Could not enumerate \(Self.testsRoot.path)")
            return
        }

        var scanned = 0
        var offenders: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            guard !Self.allowlist.contains(url.lastPathComponent) else { continue }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            scanned += 1
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                let range = NSRange(trimmed.startIndex..., in: trimmed)
                if pattern.firstMatch(in: trimmed, range: range) != nil {
                    let relative = url.path.replacingOccurrences(of: Self.testsRoot.path + "/", with: "")
                    offenders.append("\(relative):\(index + 1): \(trimmed)")
                }
            }
        }

        // Guard against the scan silently finding nothing (a moved file).
        #expect(scanned > 100, "scanned only \(scanned) Swift files under \(Self.testsRoot.path)")
        #expect(offenders.isEmpty, """
            These tests write the process environment, which races other suites' \
            reads of `environ` and segfaults the Linux test process (GitLab #916). \
            Inject the environment into the code under test instead:
            \(offenders.joined(separator: "\n"))
            """)
    }
}
