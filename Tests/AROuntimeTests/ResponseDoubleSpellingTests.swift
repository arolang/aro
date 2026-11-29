// ============================================================
// ResponseDoubleSpellingTests.swift
// ARO Runtime — HTTP bodies spell a Double the way files do
// GitLab #908
// ============================================================
//
// A route returning `{ score: 99.95 }` answered `{"score":99.950000000000003}`
// on a Mac, `{"score":99.95}` on Linux, while `Write` put `99.95` in a file on
// both. `jsonBody` and `jsonText` are what the interpreter's HTTP server and
// the compiled binary's both call, so pinning their bytes pins both modes.
// The expected strings below are literal, not computed by the code under
// test, so this suite fails the same way on Darwin and corelibs Foundation.

import Foundation
import Testing
@testable import ARORuntime

@Suite("HTTP bodies spell doubles with renderDouble (#908)")
struct ResponseDoubleSpellingTests {

    private func body(_ payload: [String: any Sendable]) throws -> String {
        String(decoding: try ResponsePayload.jsonBody(payload), as: UTF8.self)
    }

    @Test("The issue's body: 99.95 is 99.95")
    func scoreIsShortest() throws {
        #expect(try body(["score": 99.95]) == #"{"score":99.95}"#)
    }

    @Test("Every double in a body matches the file writers' spelling",
          arguments: [0.1, 0.2, 1.0 / 3.0, 99.95, 2.5, -2.5, 3.0, 0.0, -0.0,
                      1e-7, 1e16, 1e21, 123456789.123456789, .pi,
                      .greatestFiniteMagnitude, 5e-324])
    func matchesRenderDouble(_ value: Double) throws {
        let rendered = FormatSerializer.renderDouble(value)
        #expect(try body(["v": value]) == "{\"v\":\(rendered)}")
        #expect(try body(["data": [value] as [any Sendable]]) == "{\"data\":[\(rendered)]}")
        // And the body parses back to the same value.
        let parsed = try JSONSerialization.jsonObject(
            with: Data(try body(["v": value]).utf8)) as? [String: Any]
        #expect((parsed?["v"] as? NSNumber)?.doubleValue == value)
    }

    @Test("A whole Double keeps its .0, an Int does not")
    func wholeDoubleKeepsItsPoint() throws {
        #expect(try body(["d": 3.0, "i": 3]) == #"{"d":3.0,"i":3}"#)
    }

    @Test("Doubles inside records, lists and records in lists")
    func nestedDoubles() throws {
        let rows: [any Sendable] = [
            ["id": 1, "score": 0.1, "active": true] as [String: any Sendable],
            ["id": 2, "score": 99.95, "active": false] as [String: any Sendable],
        ]
        #expect(try body(["data": rows]) ==
                #"{"data":[{"active":true,"id":1,"score":0.1},{"active":false,"id":2,"score":99.95}]}"#)
        #expect(try body(["order": ["total": 19.99, "qty": 2] as [String: any Sendable]]) ==
                #"{"order.qty":2,"order.total":19.99}"#)
    }

    @Test("A string that is JSON text has its doubles respelled too")
    func inlinedJSONText() throws {
        #expect(try body(["body": #"{"a":0.1,"b":[2,2.5,true]}"#]) ==
                #"{"body":{"a":0.1,"b":[2,2.5,true]}}"#)
    }

    @Test("Strings, keys and key order are untouched")
    func everythingElseUnchanged() throws {
        // `.sortedKeys` still collates (item2 before item10); a string that
        // looks like a number stays a string.
        #expect(try body(["item10": 0.5, "item2": "0.1", "B": 1.5, "a": true]) ==
                #"{"a":true,"B":1.5,"item2":"0.1","item10":0.5}"#)
    }

    @Test("A string spelling a placeholder without the nonce stays a string")
    func placeholderLookalikeIsInert() throws {
        let open = ResponsePayload.DoubleSpelling.noncharacter(0xFDD0)
        let close = ResponsePayload.DoubleSpelling.noncharacter(0xFDD1)
        let lookalike = open + "x-0" + close
        #expect(try body(["s": lookalike, "d": 0.1]) ==
                "{\"d\":0.1,\"s\":\"\(lookalike)\"}")
    }

    /// `JSONSerialization` on Darwin raised an Objective-C exception for
    /// these — the process died — where corelibs threw. The file writers
    /// write `null`, and so does the body now.
    @Test("A non-finite Double is null, as in a file, rather than a crash")
    func nonFiniteIsNull() throws {
        #expect(try body(["v": Double.nan, "w": Double.infinity, "n": 1]) ==
                #"{"n":1,"v":null,"w":null}"#)
        #expect(ResponsePayload.jsonText(for: [-Double.infinity] as [any Sendable]) == "[null]")
    }

    @Test("A collection returned alone is spelled the same way")
    func soleCollectionText() {
        #expect(ResponsePayload.jsonText(for: [99.95, 3.0, 1] as [any Sendable]) == "[99.95,3.0,1]")
    }

    @Test("A money body and a Double body agree on the Double")
    func exactRouteAgrees() throws {
        let amount = try #require(AROCurrency(decimalString: "7.20"))
        #expect(try body(["amount": amount, "rate": 0.1]) == #"{"amount":7.20,"rate":0.1}"#)
    }
}
