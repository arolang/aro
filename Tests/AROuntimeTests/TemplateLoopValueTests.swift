// ============================================================
// TemplateLoopValueTests.swift
// ARO Runtime - a template loop variable is the item's value
// ============================================================
//
// `{{ for each <x> in <xs> { }}` bound every item wrapped in
// AnySendableWrapper. Interpolation unwrapped it, so `{{ <x> }}` looked
// right and hid the problem; everything else saw the wrapper:
//
//   {{ Compute the <id> from <x> ++ ":" ++ <y>. }}
//       → "AnySendableWrapper(value: 0):AnySendableWrapper(value: 0)"
//   {{ Print "#" to the <template> when <id> in <ids>. }}   → never printed
//   {{ Compute the <c> from <cell: x>. }}                   → ExpressionError

import Foundation
import Testing
@testable import ARORuntime
import AROParser

@Suite("Template loop variables are values, not wrappers")
struct TemplateLoopValueTests {

    private func render(_ page: String, bindings: [String: any Sendable]) async throws -> String {
        let parsed = try TemplateParser().parse(page, path: "page.screen")
        let eventBus = EventBus()
        let context = RuntimeContext(featureSetName: "Test", eventBus: eventBus)
        for (name, value) in bindings {
            context.bind(name, value: value)
        }
        let service = AROTemplateService(templatesDirectory: FileManager.default.temporaryDirectory.path)
        context.register(service as any TemplateService)
        let executor = TemplateExecutor(actionRegistry: .shared, eventBus: eventBus)
        service.setExecutor(executor)
        return try await executor.render(template: parsed, context: context, templateService: service)
    }

    @Test("an Int loop variable concatenates as a number")
    func intConcatenates() async throws {
        let out = try await render(
            "{{ for each <x> in <xs> { }}{{ Compute the <id> from <x> ++ \":\". }}{{ <id> }}{{ } }}",
            bindings: ["xs": [0, 1, 2] as [any Sendable]])
        #expect(out == "0:1:2:")
    }

    @Test("a computed id from nested loops is found with `in`")
    func membershipInNestedLoops() async throws {
        let page = """
        {{ for each <y> in <rows> { }}{{ for each <x> in <cols> { }}\
        {{ Compute the <cid> from <x> ++ ":" ++ <y>. }}\
        {{ Print "#" to the <template> when <cid> in <filled>. }}\
        {{ Print "." to the <template> when <cid> not in <filled>. }}\
        {{ } }}|{{ } }}
        """
        let out = try await render(page, bindings: [
            "rows": [0, 1] as [any Sendable],
            "cols": [0, 1, 2] as [any Sendable],
            "filled": ["1:0", "2:1"] as [any Sendable],
        ])
        #expect(out == ".#.|..#|")
    }

    @Test("a record loop variable gives field access")
    func recordFieldAccess() async throws {
        let out = try await render(
            "{{ for each <cell> in <cells> { }}{{ Compute the <n> from <cell: x> * 10. }}{{ <n> }},{{ } }}",
            bindings: ["cells": [["x": 1], ["x": 2]] as [any Sendable]])
        #expect(out == "10,20,")
    }

    @Test("interpolation still prints the plain value")
    func interpolationUnchanged() async throws {
        let out = try await render(
            "{{ for each <s> in <xs> { }}[{{ <s> }}]{{ } }}",
            bindings: ["xs": ["a", "b"] as [any Sendable]])
        #expect(out == "[a][b]")
    }
}
