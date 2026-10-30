// ============================================================
// PromptCacheTests.swift
// AROAsk — what a prompt cache can reuse, and what keeps it reusable (GitLab #934)
// ============================================================

import Testing
import Foundation
@testable import AROAsk

@Suite("Prompt cache reuse (#934)")
struct PromptCacheTests {

    @Test("The next round reuses everything up to where it differs")
    func commonPrefix() {
        // Round one: prompt 1…5, generated 6 7 8. Round two re-renders the
        // assistant turn differently from token 7 on.
        let held = PromptCachePlan.heldAfter(prompt: [1, 2, 3, 4, 5], returned: [6, 7, 8])
        #expect(held == [1, 2, 3, 4, 5, 6, 7, 8])
        #expect(PromptCachePlan.reusable(cached: held, prompt: [1, 2, 3, 4, 5, 6, 9, 10]) == 6)
    }

    @Test("A prompt the cache holds entirely still feeds one token")
    func identicalPromptFeedsOne() {
        #expect(PromptCachePlan.reusable(cached: [1, 2, 3, 4], prompt: [1, 2, 3]) == 2)
        #expect(PromptCachePlan.reusable(cached: [1, 2, 3], prompt: [1, 2, 3]) == 2)
    }

    @Test("Nothing in common, nothing reused")
    func disjoint() {
        #expect(PromptCachePlan.reusable(cached: [9, 9], prompt: [1, 2, 3]) == 0)
        #expect(PromptCachePlan.reusable(cached: [], prompt: [1]) == 0)
    }

    @Test("A new conversation reuses the shared system prompt and tools")
    func newConversationSharesTheHead() {
        let head = Array(0..<500)
        let previous = head + [900, 901, 902]
        #expect(PromptCachePlan.reusable(cached: previous, prompt: head + [700, 701]) == 500)
    }

    @Test("The open file goes after the history, before the latest user turn")
    func volatileBlocksComeLate() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("main.aro")
        try "(Application-Start: Demo) {\n}\n".write(to: file, atomically: true, encoding: .utf8)

        var context = AskContext(model: "test/none")
        context.messages += [AskMessage(role: "user", content: "first question"),
                             AskMessage(role: "assistant", content: "first answer")]
        try ContextStore(workingDirectory: dir).save(context)

        let session = AskSession(config: AskSessionConfig(
            workingDirectory: dir, autoApproveAll: true, skipMCP: true,
            focusFile: file, quiet: true))
        let request = try await session.firstRequest(for: "second question")
        let roles = request.messages.map(\.role)
        #expect(roles == ["system", "user", "assistant", "system", "user"])
        #expect(request.messages[3].content?.hasPrefix("OPEN FILE") == true)
        #expect(request.messages[0].content == TrainedSystemPrompt.text)
    }
}
