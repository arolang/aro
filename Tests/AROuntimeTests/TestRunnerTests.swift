// ============================================================
// TestRunnerTests.swift
// ARO Runtime - `aro test` execution path (ARO-0015)
// ============================================================

import Foundation
import Testing
@testable import ARORuntime
@testable import AROParser

@Suite("Test Runner (ARO-0015)")
struct TestRunnerTests {

    /// Compile `source` and run its test feature sets the way `aro test` does.
    private func runTests(_ source: String) async throws -> TestSuiteResult {
        let result = Compiler().compile(source)
        let errors = result.diagnostics.filter { $0.severity == .error }
        #expect(errors.isEmpty, "Compilation produced errors: \(errors.map(\.message))")

        let allFeatureSets = result.analyzedProgram.featureSets
        return await TestRunner().run(
            tests: TestRunner.filterTests(allFeatureSets),
            allFeatureSets: allFeatureSets
        )
    }

    private func describe(_ results: TestSuiteResult) -> String {
        results.results.map { "\($0.name): \($0.status)" }.joined(separator: "; ")
    }

    /// GitLab #950: both lifecycle exit handlers share the name
    /// `Application-End`, which trapped the name index the runner builds.
    @Test("An application with both Application-End handlers can be tested")
    func bothApplicationEndHandlers() async throws {
        let source = """
        (Application-Start: Demo) {
            Return an <OK: status> for the <startup>.
        }
        (Application-End: Success) {
            Return an <OK: status> for the <shutdown>.
        }
        (Application-End: Error) {
            Return an <OK: status> for the <error-handling>.
        }
        (add-numbers: Calculator) {
            Compute the <sum> from <a> + <b>.
            Return an <OK: status> with <sum>.
        }
        (adds two numbers: Calculator Test) {
            Given the <a> with 5.
            Given the <b> with 3.
            When the <sum> from the <add-numbers>.
            Then the <sum> with 8.
        }
        """
        let results = try await runTests(source)
        #expect(results.results.count == 1)
        #expect(!results.hasFailures, "\(describe(results))")
    }

    /// GitLab #951: `Application.<Name>` inside a test feature set must call
    /// the ARO-0081 user-defined action, as it does under `aro run`.
    @Test("Application.<Name> inside a test calls the user-defined action")
    func userDefinedActionInsideTest() async throws {
        let source = """
        (TestRunnerDouble: Action takes <number>) {
            Extract the <n> from the <input: number>.
            Compute the <doubled> from <n> * 2.
            Return an <OK: status> with { doubled: <doubled> }.
        }
        (doubles a value: Demo Test) {
            Given the <n> with 21.
            Application.TestRunnerDouble the <r> from <n>.
            Extract the <doubled> from the <r: doubled>.
            Then the <doubled> with 42.
        }
        """
        let results = try await runTests(source)
        #expect(results.results.count == 1)
        #expect(!results.hasFailures, "\(describe(results))")

        // The run must not leave `Application.TestRunnerDouble` registered behind it.
        #expect(ActionRegistry.shared.dynamicHandler(for: "Application.TestRunnerDouble") == nil)
    }
}
