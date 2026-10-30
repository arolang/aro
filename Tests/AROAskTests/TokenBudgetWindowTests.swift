// ============================================================
// TokenBudgetWindowTests.swift
// AROAsk — every request has a ceiling, and the window is the limit (GitLab #941)
// ============================================================
//
// The budget misbehaved in four places: round one ignored the tool schemas,
// a nearly full window turned the allowance into `nil` — which MLX read as its
// own 16 384 — retries and repairs set no ceiling at all, and MLX enforced no
// window. These pin the replacements.

import Testing
import Foundation
@testable import AROAsk

@Suite("Token budget against the window (#941)")
struct TokenBudgetWindowTests {

    private func messages(chars: Int) -> [AskMessage] {
        [AskMessage(role: "user", content: String(repeating: "x", count: chars))]
    }

    @Test("Round one prices the tool schemas in")
    func toolSchemasCountFromTheStart() async {
        let budget = TokenBudget(window: 8192)
        let bare = await budget.tokens(in: messages(chars: 400))
        await budget.setOverhead(characters: 24_000)   // ~30 tool schemas
        let withTools = await budget.tokens(in: messages(chars: 400))
        #expect(withTools - bare == 6000)
    }

    @Test("A later request is the measurement plus what was added")
    func measurementAnchorsTheEstimate() async {
        let budget = TokenBudget(window: 8192)
        await budget.observe(usage: LMUsage(promptTokens: 7000), promptCharacters: 28_000)
        // 400 more characters at the measured 4.0 chars/token.
        #expect(await budget.promptTokens(forCharacters: 28_400) == 7100)
        // Smaller than what was measured — it was compacted — so the ratio.
        #expect(await budget.promptTokens(forCharacters: 4000) == 1000)
    }

    @Test("A full window is .full, never an absent ceiling")
    func fullWindowIsExplicit() async {
        let budget = TokenBudget(window: 8192)
        await budget.observe(usage: LMUsage(promptTokens: 7800), promptCharacters: 31_200)
        let allowance = await budget.allowance(forPromptCharacters: 31_200, requested: 16_384)
        guard case .full(let prompt, let room) = allowance else {
            Issue.record("expected .full, got \(allowance)")
            return
        }
        #expect(prompt == 7800)
        #expect(room < 512)
    }

    @Test("The request is counted as sent, tool schemas included")
    func requestCharactersIncludeTools() {
        let tool = LMToolDefinition(function: .init(
            name: "aro_check", description: "Check ARO code.",
            parameters: .object(["type": .string("object")])))
        let bare = LMChatRequest(model: "m", messages: [.init(role: "user", content: "hi")])
        var withTools = bare
        withTools.tools = [tool]
        #expect(TokenBudget.characters(in: withTools) - TokenBudget.characters(in: bare)
                == TokenBudget.toolCharacters([tool]))
        #expect(TokenBudget.toolCharacters([tool]) > 40)
    }

    private let broken = """
    ```aro
    (Demo: Example) {
        Hash the <digest> from the <password>.
        Return an <OK: status> with <digest>.
    }
    ```
    """

    @Test("Every request the session sends carries a ceiling inside the window")
    func everyRequestHasMaxTokens() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = ScriptedBackend([broken])   // every repair attempt fails too
        let session = AskSession(config: AskSessionConfig(
            workingDirectory: dir, autoApproveAll: true, skipMCP: true, quiet: true))
        await session.installBackend(backend, contextLength: 8192)
        await session.setCodeChecker(inProcessChecker)
        _ = try await session.ask("write a feature set that hashes a password")

        let requests = await backend.recordedRequests()
        #expect(requests.count == 4)   // the answer and three repair attempts
        for request in requests {
            let ceiling = try #require(request.maxTokens)
            #expect(ceiling > 0 && ceiling < 8192)
        }
    }

    @Test("A prompt the window cannot hold is refused with the numbers")
    func overfullConversationThrows() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = ScriptedBackend(["never sent"])
        let session = AskSession(config: AskSessionConfig(
            workingDirectory: dir, autoApproveAll: true, skipMCP: true, quiet: true))
        await session.installBackend(backend, contextLength: 1024)

        await #expect(throws: AskSessionError.self) {
            _ = try await session.ask(String(repeating: "word ", count: 2000))
        }
        #expect(await backend.recordedRequests().isEmpty,
                "an oversized request must not be sent with no ceiling")
    }
}
