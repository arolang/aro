// ============================================================
// StreamFilterTests.swift
// AROAsk — what a reader sees while the answer streams (GitLab #935)
// ============================================================

import Testing
import Foundation
@testable import AROAsk

@Suite("Streaming the visible answer (#935)")
struct StreamFilterTests {

    /// Feed `text` in chunks of `size` characters and collect what is shown.
    private func stream(_ text: String, size: Int) -> String {
        var filter = VisibleTextFilter()
        var shown = ""
        var rest = Substring(text)
        while !rest.isEmpty {
            shown += filter.feed(String(rest.prefix(size)))
            rest = rest.dropFirst(size)
        }
        return shown + filter.finish()
    }

    private let reply = """
    <think>
    The user wants a greeter. I could <tool_call> but no.
    </think>

    Let me check it.
    <tool_call>
    {"name": "aro_check", "arguments": {"path": "."}}
    </tool_call>
    Done: `<greeting>` is logged.
    """

    @Test("Thinking and tool calls are hidden, at every chunk size")
    func hiddenSpans() {
        let expected = "\n\nLet me check it.\n\nDone: `<greeting>` is logged."
        for size in [1, 2, 3, 5, 7, 11, 64, 4096] {
            #expect(stream(reply, size: size) == expected, "chunk size \(size)")
        }
    }

    @Test("A '<' that is not a tag is shown, once it is clear it is not one")
    func angleBracketsPassThrough() {
        var filter = VisibleTextFilter()
        #expect(filter.feed("Return an <") == "Return an ")
        #expect(filter.feed("OK: status>.") == "<OK: status>.")
        #expect(filter.shown == "Return an <OK: status>.")
    }

    @Test("An unclosed thinking span shows nothing more")
    func unclosedThinking() {
        var filter = VisibleTextFilter()
        #expect(filter.feed("Hi <think> still thinking") == "Hi ")
        #expect(filter.finish() == "")
    }

    @Test("A partial tag at the end of the stream is shown on finish")
    func partialTagAtEnd() {
        var filter = VisibleTextFilter()
        #expect(filter.feed("a <thi") == "a ")
        #expect(filter.finish() == "<thi")
    }

    @Test("The printer notes the first visible character, not whitespace")
    func firstVisibleIgnoresWhitespace() {
        let collected = Collected()
        let printer = StreamPrinter(started: Date()) { collected.append($0) }
        printer.feed("<think>x</think>\n\n")
        #expect(printer.secondsToFirstVisible == nil)
        printer.feed("Hello")
        #expect(printer.secondsToFirstVisible != nil)
        #expect(printer.finish() == "\n\nHello")
        #expect(collected.text == "\n\nHello")
    }

    @Test("A session that streams reports the answer as already shown")
    func sessionKnowsWhatItStreamed() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let collected = Collected()
        let backend = StreamingScriptedBackend(reply: "<think>hm</think>\n\nARO is a DSL.")
        let session = AskSession(config: AskSessionConfig(
            workingDirectory: dir, autoApproveAll: true, skipMCP: true, quiet: true,
            streamOutput: true))
        await session.installBackend(backend)
        await session.setEventSink { event in
            if case .textDelta(let t) = event { collected.append(t) }
        }
        let answer = try await session.ask("what is ARO?")
        #expect(answer == "ARO is a DSL.")
        #expect(collected.text.contains("ARO is a DSL."))
        #expect(!collected.text.contains("hm"))
        #expect(await session.answerWasStreamed(answer))
        #expect(await session.telemetry().first?.timeToFirstVisibleTokenSeconds != nil)
    }
}

final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [String] = []
    func append(_ s: String) { lock.lock(); parts.append(s); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return parts.joined() }
}

/// Streams its one reply a few characters at a time.
actor StreamingScriptedBackend: LMBackend {
    nonisolated let name = "streaming-scripted"
    nonisolated let modelIdentifier = "test/stream"
    let reply: String
    init(reply: String) { self.reply = reply }
    func start() async throws {}
    func stop() async {}
    func chat(request: LMChatRequest) async throws -> LMChatResponse.Choice.Message {
        try await chat(request: request, onText: nil)
    }
    func chat(request: LMChatRequest,
              onText: (@Sendable (String) -> Void)?) async throws -> LMChatResponse.Choice.Message {
        var rest = Substring(reply)
        while !rest.isEmpty {
            onText?(String(rest.prefix(3)))
            rest = rest.dropFirst(3)
        }
        return LMChatResponse.Choice.Message(role: "assistant", content: reply, toolCalls: nil)
    }
}
