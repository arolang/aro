// ============================================================
// ChatTemplateParityTests.swift
// AROAsk — MLX renders the prompt every other backend renders (GitLab #921)
// ============================================================
//
// The native MLX backend renders the prompt itself; llama-server, a remote
// endpoint and the training pipeline render it in Python-compatible template
// engines. One multi-round conversation must come out as the same bytes on
// both sides — and the round-two prompt must contain the call the assistant
// made, which the MLX backend used to drop.
//
// The reference is `Fixtures/qwen3_parity_expected.txt`, produced by
// `Fixtures/make_parity_fixture.py` with jinja2 and transformers' `tojson`.
// The template is the shipped model's own `chat_template.jinja`.

import Testing
import Foundation
@testable import AROAsk
#if canImport(Jinja)
import Jinja
#endif

@Suite("Chat-template parity across backends (#921)")
struct ChatTemplateParityTests {

    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Fixtures")

    /// The conversation `make_parity_fixture.py` renders. Keep them identical.
    static let tools: [LMToolDefinition] = [
        LMToolDefinition(function: .init(
            name: "read_file",
            description: "Read a file — with line numbers.\nUse offset for long files.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string"),
                                     "description": .string("Workspace-relative path")]),
                    "offset": .object(["type": .string("integer"), "minimum": .number(1)]),
                ]),
                "required": .array([.string("path")]),
            ]))),
        LMToolDefinition(function: .init(
            name: "aro_check",
            description: "Check ARO code.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object(["path": .object(["type": .string("string")])]),
                "required": .array([.string("path")]),
            ]))),
    ]

    static let messages: [LMChatRequest.Message] = [
        .init(role: "system", content: "You are a test assistant."),
        .init(role: "user", content: "Fix main.aro"),
        .init(role: "assistant", content: "Let me read the file.",
              toolCalls: [LMToolCall(id: "call_0", function: .init(
                name: "read_file", arguments: #"{"path": "main.aro"}"#))]),
        .init(role: "tool", content: "1\t(Demo: Example) {", toolCallId: "call_0"),
    ]

    @Test("The assistant's tool call reaches the template")
    func toolCallsArePassedThrough() throws {
        let dicts = ChatTemplateMessages.dictionaries(from: Self.messages)
        let calls = try #require(dicts[2]["tool_calls"] as? [[String: any Sendable]])
        let function = try #require(calls.first?["function"] as? [String: any Sendable])
        #expect(function["name"] as? String == "read_file")
        // The string the model wrote, not a re-serialisation of it.
        #expect(function["arguments"] as? String == #"{"path": "main.aro"}"#)
        #expect(dicts[3]["tool_call_id"] as? String == "call_0")
    }

    @Test("A nil content is an empty string, which the template can split")
    func nilContentIsEmpty() {
        let dicts = ChatTemplateMessages.dictionaries(from: [
            .init(role: "assistant", content: nil,
                  toolCalls: [LMToolCall(id: "c", function: .init(name: "aro_check", arguments: "{}"))]),
        ])
        #expect(dicts[0]["content"] as? String == "")
    }

    @Test("Tool schemas serialise the way Python's json.dumps does")
    func canonicalJSONMatchesPython() {
        let rendered = CanonicalJSON.render(ChatTemplateMessages.toolValue(Self.tools[0]))
        // Python: json.dumps(tool, ensure_ascii=False, sort_keys=True)
        #expect(rendered == #"{"function": {"description": "Read a file — with line numbers.\nUse offset for long files.", "name": "read_file", "parameters": {"properties": {"offset": {"minimum": 1, "type": "integer"}, "path": {"description": "Workspace-relative path", "type": "string"}}, "required": ["path"], "type": "object"}}, "type": "function"}"#)
    }

    @Test("The generated arguments are kept byte for byte")
    func rawArgumentsAreExtracted() {
        #expect(ChatTemplateMessages.rawArguments(
            inToolCallJSON: #"{"name": "read_file", "arguments": {"path": "a}b.aro", "n": [1, {"x": 2}]}}"#)
            == #"{"path": "a}b.aro", "n": [1, {"x": 2}]}"#)
        #expect(ChatTemplateMessages.rawArguments(inToolCallJSON: #"{"name": "x"}"#) == nil)
        #expect(ChatTemplateMessages.rawArguments(
            inToolCallJSON: #"{"name": "x", "arguments": {'path': 1}}"#) == nil)
    }

    @Test("Only the tool-serialising fragment of the template is patched")
    func templatePatch() throws {
        let template = try String(contentsOf: Self.fixtures.appendingPathComponent(
            "qwen3_chat_template.jinja"), encoding: .utf8)
        let patched = ChatTemplateMessages.patchTemplate(template)
        #expect(patched.patched)
        #expect(!patched.template.contains("tool | tojson"))
        // The tool-call arguments branch still uses tojson for objects.
        #expect(patched.template.contains("tool_call.arguments | tojson"))
        #expect(!ChatTemplateMessages.patchTemplate("{{ messages }}").patched)
    }

    @Test("llama-server receives the same calls and sorted tool schemas")
    func openAIBodyCarriesTheCalls() throws {
        let request = LMChatRequest(model: "m", messages: Self.messages, tools: Self.tools)
        let body = try OpenAIClient.encoder().encode(request)
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains(#""tool_calls":[{"function":{"arguments":"{\"path\": \"main.aro\"}","name":"read_file"}"#))
        // Sorted keys: the schema arrives in one order, every request.
        let a = try OpenAIClient.encoder().encode(request)
        #expect(a == body)
        let toolsPart = text[try #require(text.range(of: #""tools":"#)).upperBound...]
        #expect(toolsPart.range(of: #""description":"Read a file"#)!.lowerBound
                < toolsPart.range(of: #""name":"read_file""#)!.lowerBound)
    }

    #if canImport(Jinja)
    @Test("MLX renders the multi-round prompt byte-identically to the Python reference")
    func mlxRenderMatchesPythonReference() throws {
        let raw = try String(contentsOf: Self.fixtures.appendingPathComponent(
            "qwen3_chat_template.jinja"), encoding: .utf8)
        let expected = try String(contentsOf: Self.fixtures.appendingPathComponent(
            "qwen3_parity_expected.txt"), encoding: .utf8)

        // Exactly what the backend hands swift-transformers.
        let patched = ChatTemplateMessages.patchTemplate(raw)
        let template = try Template(patched.template,
                                    with: .init(lstripBlocks: true, trimBlocks: true))
        let messages = ChatTemplateMessages.dictionaries(from: Self.messages)
        let tools = ChatTemplateMessages.toolSpecs(Self.tools, preRendered: patched.patched)
        let rendered = try template.render([
            "messages": .array(messages.map { try Value(any: $0) }),
            "add_generation_prompt": .boolean(true),
            "tools": .array(tools.map { try Value(any: $0) }),
        ])

        #expect(rendered == expected)
        #expect(rendered.contains("<tool_call>\n{\"name\": \"read_file\""),
                "round two must show the call that produced the tool response")
    }
    #endif
}
