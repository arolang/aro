// ============================================================
// ComputeCountBoundsTests.swift
// ARO Runtime — take and clip with a negative count
// ============================================================
//
// `Compute the <s: take> from <text> with -1.` reached Swift's `prefix`,
// which traps on a negative length. The process died with "Can't take a
// prefix of negative length from a collection" instead of the statement
// failing, so the error carried no statement, no feature set, and ran no
// Application-End handler. `clip` had the same path. `random` and `fixed`
// already reported a bad argument as an ordinary statement error; these
// now do the same.

import Foundation
import Testing
@testable import ARORuntime
@testable import AROParser

@Suite("take and clip reject a negative count")
struct ComputeCountBoundsTests {

    private func compute(_ qualifier: String, on input: any Sendable, with count: Int) async throws -> any Sendable {
        let span = SourceSpan(at: SourceLocation())
        let context = RuntimeContext(featureSetName: "Test")
        context.bind("input", value: input)
        context.bind("_with_", value: count)
        return try await ComputeAction().execute(
            result: ResultDescriptor(base: "out", specifiers: [qualifier], span: span),
            object: ObjectDescriptor(preposition: .from, base: "input", specifiers: [], span: span),
            context: context)
    }

    @Test("take of a negative count on a string is a statement error")
    func takeStringNegative() async {
        await #expect(throws: ActionError.self) {
            _ = try await compute("take", on: "abc", with: -1)
        }
    }

    @Test("take of a negative count on a list is a statement error")
    func takeListNegative() async {
        await #expect(throws: ActionError.self) {
            _ = try await compute("take", on: [1, 2, 3] as [any Sendable], with: -14)
        }
    }

    @Test("clip to a negative width is a statement error")
    func clipNegative() async {
        await #expect(throws: ActionError.self) {
            _ = try await compute("clip", on: "abc", with: -1)
        }
    }

    @Test("zero is a count, not an error")
    func zeroIsFine() async throws {
        #expect(try await compute("take", on: "abc", with: 0) as? String == "")
        #expect(try await compute("take", on: [1, 2] as [any Sendable], with: 0) as? [any Sendable] != nil)
        #expect(try await compute("clip", on: "abc", with: 0) as? String == "")
    }

    @Test("a positive count still takes a prefix")
    func positiveUnchanged() async throws {
        #expect(try await compute("take", on: "abcdef", with: 3) as? String == "abc")
        #expect(try await compute("clip", on: "abcdef", with: 4) as? String == "abcd")
        #expect(try await compute("take", on: "ab", with: 10) as? String == "ab")
    }
}
