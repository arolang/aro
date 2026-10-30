// ============================================================
// ServedFormatExportTests.swift
// AROAskTests — the served request shape the trainer renders from (#919)
// ============================================================
//
// `Train/data/served/ask_tools.json` is the trainer's copy of what `aro ask`
// attaches to a request: every tool schema, each one as the chat template's
// `tojson` prints it, and the generated AVAILABLE TOOLS block. The trainer
// renders every chat row from it, so a training row and a served request
// carry the same tokens.
//
// These tests regenerate it and keep it honest:
//
//   ARO_REGENERATE_SERVED_FORMAT=1 swift test --build-system native \
//       --filter ServedFormatExportTests
//
// writes the export (with the `aro mcp` tools when ARO_BIN names a built
// `aro`, the way a real session bridges them) and the golden rendering
// `golden_render.txt`. Without the variable the tests compare the registry
// to the committed files and fail on any difference — the cue to regenerate,
// retrain, and accept that the model was trained on something else until then.
//
// The golden file is rendered here with swift-jinja, the engine the served
// path uses, from the committed Qwen3 template. `Train/lib/tests/
// test_served_format.py` renders the same conversation in Python and must
// produce the same bytes.

import Foundation
import Testing
@testable import AROAsk
#if canImport(Jinja)
import Jinja
#endif

@Suite("Served format export (#919)", .serialized)
struct ServedFormatExportTests {

    static var regenerate: Bool {
        ProcessInfo.processInfo.environment["ARO_REGENERATE_SERVED_FORMAT"] == "1"
    }

    /// `Train/data/served`, or nil in a checkout without `Train/`.
    static func servedDirectory() -> URL? {
        var dir = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 {
            dir = dir.deletingLastPathComponent()
            let candidate = dir.appendingPathComponent("Train/data/served")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// The tools a default (writable) session attaches, through the same
    /// registration and scoping `AskSession.ask` uses.
    static func attachedTools(bridgeMCP: Bool) async throws -> [AskToolDescriptor] {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("served-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = AskSession(config: AskSessionConfig(
            workingDirectory: root, skipMCP: !bridgeMCP))
        try await session.prepareRegistryOnly()
        let all = await session.registry.list()
        await session.shutdown()
        return ToolScope.apply(to: all, situation: ToolScope.Situation(readOnly: false)).attached
    }

    static func jsonData(_ object: Any) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    static func jsonValue(_ object: Any) throws -> JSONValue {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    #if canImport(Jinja)
    /// Each tool spec as `{{ tool | tojson }}` prints it in the template.
    static func tojsonLines(_ specs: [[String: Any]]) throws -> [String] {
        let template = try Template(
            "{% for tool in tools %}{{ tool | tojson }}\n{% endfor %}",
            with: .init(lstripBlocks: true, trimBlocks: true))
        let rendered = try template.render(["tools": try Value(any: specs)])
        return rendered.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// The fixed conversation both sides render: a stale tool section the
    /// substitution replaces, a round-2 history with the assistant's own
    /// call in it, and a tool result with non-ASCII in it.
    static func goldenConversation(block: String) -> [[String: String]] {
        let prompt = """
        You are a test prompt.

        AVAILABLE TOOLS (stale):
          read_file(path)

        ANSWERING
        - Be brief.
        """
        let call = ServedFormat.renderedToolCall(
            name: "aro_check", arguments: .object(["path": .string("./App/main.aro")]))
        return [
            ["role": "system", "content": ToolPromptCatalogue.substituted(
                into: prompt, tools: []).replacingOccurrences(
                of: ToolPromptCatalogue.render([]), with: block)],
            ["role": "user", "content": "Fix main.aro — it says “Expected '>'”."],
            ["role": "assistant", "content": "Let me check it.\n" + call],
            ["role": "tool", "content": "main.aro:3:38: error: Expected '>', but got +\nÄnderung nötig."],
        ]
    }

    /// What the served path renders for that conversation: the template with
    /// the tool specs, a generation prompt, messages as role/content strings
    /// (the shape `TokenizerBridge` passes).
    static func goldenRender(template source: String, specs: [[String: Any]],
                             block: String) throws -> String {
        let template = try Template(source, with: .init(lstripBlocks: true, trimBlocks: true))
        return try template.render([
            "messages": .array(goldenConversation(block: block).map { try Value(any: $0) }),
            "add_generation_prompt": .boolean(true),
            "tools": try Value(any: specs),
        ])
    }
    #endif

    @Test("The committed export is what the registry attaches")
    func exportMatchesRegistry() async throws {
        guard let dir = Self.servedDirectory() else { return }
        let exportURL = dir.appendingPathComponent("ask_tools.json")

        if Self.regenerate {
            let bridge = ProcessInfo.processInfo.environment["ARO_BIN"] != nil
            let tools = try await Self.attachedTools(bridgeMCP: bridge)
            let specs = tools.map(ServedFormat.toolSpec)
            var doc: [String: Any] = [
                "export_version": ServedFormat.exportVersion,
                "generated_by": "ARO_REGENERATE_SERVED_FORMAT=1 [ARO_BIN=…] swift test "
                    + "--build-system native --filter ServedFormatExportTests",
                "source": "AskSession.prepareRegistryOnly + ToolScope.apply(readOnly: false)",
                "mcp_bridged": tools.map(\.name).filter { $0.hasPrefix("aro_mcp_") },
                "tools": specs,
                "available_tools_block": ToolPromptCatalogue.render(tools),
            ]
            #if canImport(Jinja)
            doc["tools_json"] = try Self.tojsonLines(specs)
            #endif
            try Self.jsonData(doc).write(to: exportURL)
            return
        }

        guard let data = try? Data(contentsOf: exportURL),
              let doc = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Issue.record("missing \(exportURL.path) — regenerate it (see this file's header)")
            return
        }
        #expect(doc["export_version"] as? Int == ServedFormat.exportVersion)

        // MCP tools exist only while `aro mcp` runs, so they are taken from
        // the export; everything built in is rebuilt from the registry.
        let mcpNames = Set(doc["mcp_bridged"] as? [String] ?? [])
        let exported = doc["tools"] as? [[String: Any]] ?? []
        var tools = try await Self.attachedTools(bridgeMCP: false)
        for spec in exported {
            guard let fn = spec["function"] as? [String: Any],
                  let name = fn["name"] as? String, mcpNames.contains(name) else { continue }
            tools.append(AskToolDescriptor(
                name: name, description: fn["description"] as? String ?? "",
                parameters: try Self.jsonValue(fn["parameters"] ?? [:])) { _ in "" })
        }
        tools.sort { $0.name < $1.name }

        let regenerateHint = "Train/data/served/ask_tools.json is stale: regenerate it "
            + "(ARO_REGENERATE_SERVED_FORMAT=1 swift test --filter ServedFormatExportTests) "
            + "and retrain — the model was trained on a different tool set."
        let rebuilt = try Self.jsonData(tools.map(ServedFormat.toolSpec))
        let committed = try Self.jsonData(exported)
        #expect(rebuilt == committed, Comment(rawValue: regenerateHint))
        #expect(ToolPromptCatalogue.render(tools) == doc["available_tools_block"] as? String,
                Comment(rawValue: regenerateHint))
        #if canImport(Jinja)
        #expect(try Self.tojsonLines(tools.map(ServedFormat.toolSpec))
                == doc["tools_json"] as? [String], Comment(rawValue: regenerateHint))
        #endif
    }

    #if canImport(Jinja)
    @Test("The golden rendering is what swift-jinja renders today")
    func goldenRenderIsCurrent() throws {
        guard let dir = Self.servedDirectory() else { return }
        let exportURL = dir.appendingPathComponent("ask_tools.json")
        guard let data = try? Data(contentsOf: exportURL),
              let doc = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let specs = doc["tools"] as? [[String: Any]],
              let block = doc["available_tools_block"] as? String else { return }
        let source = try String(contentsOf: dir.appendingPathComponent("qwen3_chat_template.jinja"),
                                encoding: .utf8)
        let rendered = try Self.goldenRender(template: source, specs: specs, block: block)
        let goldenURL = dir.appendingPathComponent("golden_render.txt")
        if Self.regenerate {
            try rendered.write(to: goldenURL, atomically: true, encoding: .utf8)
            return
        }
        let golden = try String(contentsOf: goldenURL, encoding: .utf8)
        #expect(rendered == golden,
                "golden_render.txt is stale — regenerate it with ARO_REGENERATE_SERVED_FORMAT=1")
    }
    #endif

    @Test("Canonical arguments are Python's json.dumps(sort_keys=True, ensure_ascii=False)")
    func canonicalArguments() {
        let args: JSONValue = .object([
            "path": .string("./a/b.aro"), "n": .number(3), "x": .number(0.5),
            "flag": .bool(true), "list": .array([.string("é"), .null]),
            "q": .string("say \"hi\"\n"),
        ])
        #expect(ServedFormat.canonicalArguments(args)
                == #"{"flag": true, "list": ["é", null], "n": 3, "path": "./a/b.aro", "q": "say \"hi\"\n", "x": 0.5}"#)
        #expect(ServedFormat.renderedToolCall(name: "aro_check", arguments: .object([:]))
                == "<tool_call>\n{\"name\": \"aro_check\", \"arguments\": {}}\n</tool_call>")
    }
}
