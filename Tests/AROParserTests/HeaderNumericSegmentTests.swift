// ============================================================
// HeaderNumericSegmentTests.swift
// AROParser — a numeric segment in a hyphenated feature set name
// GitLab #952
// ============================================================
//
// `(double-test-2: Demo) { … }` failed with `Expected ':', but got int(2)`.
// The lexer is right to emit `2` as an integer — after `test` a `-` is the
// binary operator, which is what keeps `<a>-2` a subtraction — so the header
// has to accept an integer where a hyphenated name continues.

import Foundation
import Testing
@testable import AROParser

@Suite("Numeric segments in a feature set header (#952)")
struct HeaderNumericSegmentTests {

    private func errors(_ result: CompilationResult) -> [String] {
        result.diagnostics.filter { $0.severity == .error }.map(\.message)
    }

    static let names = ["double-test-2", "step-1-of-3", "phase-2", "v-10-final"]

    @Test("A hyphenated name with a numeric segment parses", arguments: names)
    func nameWithNumericSegmentParses(_ name: String) {
        let result = Compiler().compile("""
            (\(name): Demo) {
                Return an <OK: status> for the <d>.
            }
            """)
        #expect(errors(result).isEmpty, "\(name): \(errors(result))")
        #expect(result.program.featureSets.first?.name == name)
    }

    @Test("A test feature set named that way is still a test")
    func numberedTestName() {
        let result = Compiler().compile("""
            (double-test-2: Demo Test) {
                Given the <n> with 2.
                Then the <n> with 2.
            }
            """)
        #expect(errors(result).isEmpty, "\(errors(result))")
        let fs = result.program.featureSets.first
        #expect(fs?.name == "double-test-2")
        #expect(fs?.businessActivity == "Demo Test")
    }

    @Test("The business activity accepts a numeric segment too")
    func activityWithNumericSegment() {
        let result = Compiler().compile("""
            (Audit: Release-2 Handler) {
                Return an <OK: status> for the <e>.
            }
            """)
        #expect(errors(result).isEmpty, "\(errors(result))")
        #expect(result.program.featureSets.first?.businessActivity == "Release-2 Handler")
    }

    @Test("Subtraction, negative numbers and ranges in the body are unaffected")
    func bodyArithmeticUnaffected() {
        let result = Compiler().compile("""
            (Application-Start: Demo-2) {
                Create the <a> with 5.
                Compute the <b> from <a> - 2.
                Compute the <c> from <a>-2.
                Create the <d> with -3.
                Create the <r> with 1->10.
                Log <b> to the <console>.
                Log <c> to the <console>.
                Log <d> to the <console>.
                Log <r> to the <console>.
                Return an <OK: status> for the <startup>.
            }
            """)
        #expect(errors(result).isEmpty, "\(errors(result))")
        #expect(result.program.featureSets.first?.businessActivity == "Demo-2")
        #expect(result.program.featureSets.first?.statements.count == 10)
    }
}
