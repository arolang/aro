// ============================================================
// FirstTurnPrefixTests.swift
// AROAsk — what the first turn costs before the user says anything (GitLab #937)
// ============================================================
//
// The first served turn was ~6–7k tokens: the prompt, a generated tool list,
// and the schemas of 19 built-in tools plus 11 `aro_mcp_*` tools bridged from
// `aro mcp`, six of which duplicate built-ins. These pin the two cuts that
// need no retraining: duplicates are not bridged, and tools a request does
// not name are not attached.

import Testing
import Foundation
@testable import AROAsk

@Suite("First-turn prefix (#937)")
struct FirstTurnPrefixTests {

    private func tool(_ name: String) -> AskToolDescriptor {
        AskToolDescriptor(name: name, description: "x.", parameters: .object([:]),
                          riskLevel: .readonly) { _ in "" }
    }

    @Test("aro mcp tools that duplicate a built-in are not bridged")
    func duplicatesAreDropped() {
        let bridged = ["aro_mcp_aro_check", "aro_mcp_aro_run", "aro_mcp_aro_test",
                       "aro_mcp_aro_compile", "aro_mcp_aro_parse", "aro_mcp_aro_actions",
                       "aro_mcp_aro_syntax", "aro_mcp_aro_graph_diff", "aro_mcp_aro_plugins",
                       "aro_mcp_aro_examples", "aro_mcp_aro_qualifiers"].map(tool)
        let builtIns = Set(ToolPromptCatalogue.builtIns.keys)
        let kept = MCPClientBridge.withoutDuplicates(bridged, of: builtIns).map(\.name)
        #expect(kept.sorted() == ["aro_mcp_aro_examples", "aro_mcp_aro_graph_diff",
                                  "aro_mcp_aro_plugins", "aro_mcp_aro_qualifiers"])
    }

    @Test("A duplicate is kept when its built-in twin is not registered")
    func duplicateWithoutTwinIsKept() {
        let kept = MCPClientBridge.withoutDuplicates([tool("aro_mcp_aro_check")], of: [])
        #expect(kept.map(\.name) == ["aro_mcp_aro_check"])
    }

    @Test("Every duplicate names a real built-in")
    func duplicateTableIsTrue() {
        for twin in MCPClientBridge.duplicatesOfBuiltIns.values {
            #expect(ToolPromptCatalogue.builtIns[twin] != nil, "\(twin) is not a built-in")
        }
    }

    private let all = ["read_file", "aro_check", "create_plugin", "write_openapi",
                       "generate_docs", "run_shell", "aro_mcp_aro_graph_diff"]

    @Test("A question is not given the scaffolding tools")
    func questionGetsNoScaffolding() {
        let names = ToolScope.relevant(all.map(tool),
                                       to: ["how do I compute a hash in ARO?"]).map(\.name)
        #expect(names == ["read_file", "aro_check", "run_shell"])
    }

    @Test("A request that names a tool's subject gets that tool")
    func namedSubjectAttaches() {
        #expect(ToolScope.relevant(all.map(tool), to: ["scaffold a Swift plugin"])
            .map(\.name).contains("create_plugin"))
        #expect(ToolScope.relevant(all.map(tool), to: ["write the OpenAPI contract"])
            .map(\.name).contains("write_openapi"))
        #expect(ToolScope.relevant(all.map(tool), to: ["generate a README"])
            .map(\.name).contains("generate_docs"))
        #expect(ToolScope.relevant(all.map(tool), to: ["what changed on this branch?"])
            .map(\.name).contains("aro_mcp_aro_graph_diff"))
    }

    @Test("Once attached, a tool stays for the conversation")
    func relevanceIsSticky() {
        let names = ToolScope.relevant(all.map(tool),
                                       to: ["create a plugin", "now rename it"]).map(\.name)
        #expect(names.contains("create_plugin"))
    }

    @Test("Tools with no subject are always attached")
    func unscopedToolsStay() {
        #expect(ToolScope.relevant([tool("search_project"), tool("aro_mcp_weather")], to: ["hi"])
            .count == 2)
    }

    @Test("The session's first request leaves the scaffolding out of a question")
    func sessionScopesTheFirstRequest() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = AskSession(config: AskSessionConfig(
            workingDirectory: dir, autoApproveAll: true, skipMCP: true, quiet: true))
        try await session.prepareRegistryOnly()
        let question = try await session.firstRequest(for: "what does Emit do?")
        let names = Set((question.tools ?? []).map(\.function.name))
        #expect(!names.contains("create_plugin"))
        #expect(!names.contains("write_openapi"))
        #expect(names.contains("aro_check"))
        let plugin = try await session.firstRequest(for: "create a plugin named stats")
        #expect((plugin.tools ?? []).map(\.function.name).contains("create_plugin"))
    }
}
