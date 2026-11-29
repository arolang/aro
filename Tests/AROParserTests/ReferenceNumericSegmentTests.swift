// ============================================================
// ReferenceNumericSegmentTests.swift
// AROParser — a numeric segment in a name inside `<…>`
// GitLab #954
// ============================================================
//
// GitLab #952 let a header say `(step-2: Demo)`, but nothing could refer to
// that name: `<step-2>` failed with `Expected identifier after '-'`, because
// the lexer emits the `2` as an integer (after a name a `-` is the binary
// operator). Inside angle brackets the integer can only be the rest of the
// name; outside them `<a>-2` and `<a> - 2` must stay subtractions.

import Foundation
import Testing
@testable import AROParser

@Suite("Numeric segments in a reference (#954)")
struct ReferenceNumericSegmentTests {

    private func errors(_ result: CompilationResult) -> [String] {
        result.diagnostics.filter { $0.severity == .error }.map(\.message)
    }

    private func statements(_ body: String) throws -> [AROStatement] {
        let program = try Parser.parse("""
            (Demo: Demo) {
            \(body)
            }
            """)
        return program.featureSets[0].statements.compactMap { $0 as? AROStatement }
    }

    @Test("A test can name a feature set whose name ends in a number")
    func whenNamesNumberedFeatureSet() {
        let result = Compiler().compile("""
            (step-2: Demo) {
                Create the <x> with 2.
                Return an <OK: status> with <x>.
            }

            (step-2-test: Demo Test) {
                When the <x> from the <step-2>.
                Then the <x> with 2.
            }
            """)
        #expect(errors(result).isEmpty, "\(errors(result))")
        let test = result.program.featureSets.first { $0.name == "step-2-test" }
        let when = test?.statements.first as? AROStatement
        #expect(when?.object.noun.base == "step-2")
    }

    static let names = ["step-2", "step-1-of-3", "v-10-final", "phase-2"]

    @Test("A numbered name parses as a result, an object and an expression operand",
          arguments: names)
    func numberedNameInEveryReferencePosition(_ name: String) throws {
        let stmts = try statements("""
                Create the <\(name)> with 1.
                Compute the <copy> from the <\(name)>.
                Compute the <next> from <\(name)> + 1.
            """)
        #expect(stmts[0].result.base == name)
        #expect(stmts[1].object.noun.base == name)
        let sum = try #require(stmts[2].valueSource.asExpression as? BinaryExpression)
        #expect(sum.op == .add)
        #expect((sum.left as? VariableRefExpression)?.noun.base == name)
    }

    @Test("A numbered name keeps its qualifier")
    func numberedNameWithQualifier() throws {
        let stmts = try statements("""
                Extract the <total-2: amount> from the <order-2: totals>.
            """)
        #expect(stmts[0].result.base == "total-2")
        #expect(stmts[0].result.specifiers == ["amount"])
        #expect(stmts[0].object.noun.base == "order-2")
        #expect(stmts[0].object.noun.specifiers == ["totals"])
    }

    @Test("Subtraction outside the brackets is still subtraction",
          arguments: ["<a> - 2", "<a>-2", "<a>- 2", "<a> -2"])
    func subtractionUnaffected(_ source: String) throws {
        let stmts = try statements("""
                Create the <a> with 5.
                Compute the <b> from \(source).
            """)
        let diff = try #require(stmts[1].valueSource.asExpression as? BinaryExpression,
                                "\(source) is not a binary expression")
        #expect(diff.op == .subtract, "\(source)")
        #expect((diff.left as? VariableRefExpression)?.noun.base == "a")
    }

    @Test("A numbered name and a subtraction in one expression")
    func numberedNameMinusNumber() throws {
        let stmts = try statements("""
                Create the <step-2> with 5.
                Compute the <b> from <step-2>-2.
            """)
        let diff = try #require(stmts[1].valueSource.asExpression as? BinaryExpression)
        #expect(diff.op == .subtract)
        #expect((diff.left as? VariableRefExpression)?.noun.base == "step-2")
    }

    @Test("Bare names outside a reference keep the old rule")
    func objectKeyUnchanged() {
        // An object key is not inside `<…>`, so `step-2` there is still an
        // error rather than a new, silently accepted spelling.
        let result = Compiler().compile("""
            (Demo: Demo) {
                Create the <o> with { step-2: 1 }.
                Return an <OK: status> with <o>.
            }
            """)
        #expect(!errors(result).isEmpty)
    }
}
