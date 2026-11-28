// ============================================================
// DeadStripAnchorTests.swift
// AROCompiler Tests - feature sets survive link-time DCE (#616)
// ============================================================

import XCTest
@testable import AROCompiler
@testable import AROParser

#if !os(Windows)

/// `aro build` dead-strips and folds by default (GitLab #616), which is safe
/// only because the compiled feature sets are anchored in `llvm.used`.
///
/// Nothing in a compiled binary *calls* a route handler: HTTP dispatch looks it
/// up with `dlsym(dlopen(nil), "aro_fs_<operationId>")`, a reference no linker
/// can see. Without the anchor `-dead_strip` deleted three of the four feature
/// sets in `Examples/HTTPServer` and every route answered 501. These tests fail
/// if the anchor stops being emitted, rather than leaving that to be discovered
/// by curling a release build.
final class DeadStripAnchorTests: XCTestCase {

    private func generateIR(_ source: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let compiler = Compiler()
        let result = compiler.compile(source)

        let errors = result.diagnostics.filter { $0.severity == .error }
        guard errors.isEmpty else {
            XCTFail("Compilation failed: \(errors.map(\.message).joined(separator: "; "))", file: file, line: line)
            return ""
        }

        let generator = LLVMCodeGenerator()
        return try generator.generate(program: result.analyzedProgram).irText
    }

    func testEveryFeatureSetIsAnchored() throws {
        let source = """
        (Application-Start: Test App) {
            Log "up" to the <console>.
            Return an <OK: status> for the <startup>.
        }

        (handleRoot: Test API) {
            Return an <OK: status> for the <root>.
        }

        (checkHealth: Test API) {
            Return an <OK: status> for the <health>.
        }
        """
        let ir = try generateIR(source)

        guard let anchor = ir.split(separator: "\n").first(where: { $0.hasPrefix("@llvm.used") }) else {
            XCTFail("No llvm.used anchor emitted; link-time dead-stripping would delete the route handlers")
            return
        }

        // The entry point is reachable from `main`; the route handlers are the
        // ones that are only ever named by dlsym, so they are the real subject.
        XCTAssertTrue(anchor.contains("@aro_fs_application_start_test_app"), "entry point not anchored: \(anchor)")
        XCTAssertTrue(anchor.contains("@aro_fs_handleroot"), "handleRoot not anchored: \(anchor)")
        XCTAssertTrue(anchor.contains("@aro_fs_checkhealth"), "checkHealth not anchored: \(anchor)")
        XCTAssertTrue(anchor.contains("appending global"), "llvm.used must have appending linkage: \(anchor)")
    }

    /// A second pass over the same generator must not carry the first run's
    /// names into the second module's anchor.
    func testAnchorDoesNotLeakBetweenRuns() throws {
        let first = try generateIR("""
        (Application-Start: First App) {
            Return an <OK: status> for the <startup>.
        }
        """)
        let second = try generateIR("""
        (Application-Start: Second App) {
            Return an <OK: status> for the <startup>.
        }
        """)

        XCTAssertTrue(first.contains("@aro_fs_application_start_first_app"))
        XCTAssertTrue(second.contains("@aro_fs_application_start_second_app"))
        XCTAssertFalse(second.contains("first_app"), "second module anchored a name from the first")
    }
}

#endif
