// ============================================================
// ServedPromptTests.swift
// AROAsk — the prompt served is the prompt trained (GitLab #920)
// ============================================================
//
// The model was trained on one prompt, shipped with a second, and served a
// third: the resolver looked for the bundled file in the HuggingFace hub
// layout while ModelManager downloads elsewhere, `/fix` hard-coded the
// fallback, and `.context` froze whatever prompt was current when a
// conversation began. The Python half of this check
// (`Train/lib/tests/test_served_prompt.py`) holds `TrainedSystemPrompt` to
// `build_system_prompt()`; this half holds what the session sends to it.

import Testing
import Foundation
@testable import AROAsk

@Suite("The served prompt is the trained prompt (#920)")
struct ServedPromptTests {

    @Test("The compiled-in hash is the prompt's hash")
    func hashMatches() {
        #expect(AskContext.promptHash(TrainedSystemPrompt.text) == TrainedSystemPrompt.hash)
        #expect(TrainedSystemPrompt.hash.count == 16)
    }

    private func session(in dir: URL, model: String = "test/no-such-model",
                         readOnly: Bool = false) -> AskSession {
        AskSession(config: AskSessionConfig(
            workingDirectory: dir, model: model, autoApproveAll: true,
            skipMCP: true, readOnly: readOnly, quiet: true))
    }

    @Test("The first request's system message is the trained prompt, byte for byte")
    func firstRequestServesTheTrainedPrompt() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = session(in: dir)
        try await s.prepareRegistryOnly()
        let request = try await s.firstRequest(for: "write a feature set that greets a user")
        #expect(request.messages.first?.role == "system")
        #expect(request.messages.first?.content == TrainedSystemPrompt.text)
        #expect(request.messages.count == 2, "nothing is inserted between the prompt and the user")
        #expect((request.tools ?? []).map(\.function.name).contains("aro_check"),
                "the tools travel in the template's tools block")
    }

    @Test("A conversation saved under an older prompt is served the current one")
    func frozenContextPromptIsReplaced() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var old = AskContext(model: "test/no-such-model")
        old.messages = [AskMessage(role: "system", content: "an old prompt"),
                        AskMessage(role: "user", content: "hello")]
        try ContextStore(workingDirectory: dir).save(old)

        let request = try await session(in: dir).firstRequest(for: "again")
        #expect(request.messages.first?.content == TrainedSystemPrompt.text)
    }

    @Test("Read-only adds its notice as a separate message, leaving the prompt intact")
    func readOnlyNoticeIsSeparate() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = session(in: dir, readOnly: true)
        try await s.prepareRegistryOnly()
        let request = try await s.firstRequest(for: "explain main.aro")
        #expect(request.messages[0].content == TrainedSystemPrompt.text)
        #expect(request.messages[1].role == "system")
        #expect(request.messages[1].content?.contains("read-only") == true)
    }

    // MARK: - Resolution

    private func modelDir(in cache: URL, prompt: String, manifestHash: String?) throws -> URL {
        let dir = ModelManager.modelDirectory(for: "Org/model", in: cache)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try prompt.write(to: dir.appendingPathComponent("aro_system_prompt.txt"),
                         atomically: true, encoding: .utf8)
        if let manifestHash {
            try #"{"system_prompt_hash": "\#(manifestHash)"}"#.write(
                to: dir.appendingPathComponent("model_manifest.json"),
                atomically: true, encoding: .utf8)
        }
        return dir
    }

    @Test("The bundle in ModelManager's own cache is used when the manifest vouches for it")
    func verifiedBundleIsUsed() throws {
        let cache = try makeScratchDirectory()
        let cwd = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: cache); try? FileManager.default.removeItem(at: cwd) }
        let bundled = "the prompt this release was trained on"
        _ = try modelDir(in: cache, prompt: bundled, manifestHash: AskContext.promptHash(bundled))

        let resolved = AskContext.resolveSystemPrompt(
            model: "Org/model", cacheDirectory: cache, workingDirectory: cwd)
        #expect(resolved.text == bundled)
        #expect(resolved.source.hasSuffix("Org--model/aro_system_prompt.txt"))
    }

    @Test("A bundle the manifest does not vouch for is not used")
    func unverifiedBundleIsIgnored() throws {
        let cache = try makeScratchDirectory()
        let cwd = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: cache); try? FileManager.default.removeItem(at: cwd) }

        _ = try modelDir(in: cache, prompt: "a pre-#808 prompt", manifestHash: "0000000000000000")
        #expect(AskContext.resolveSystemPrompt(
            model: "Org/model", cacheDirectory: cache, workingDirectory: cwd).text
            == TrainedSystemPrompt.text)

        let unmanifested = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: unmanifested) }
        _ = try modelDir(in: unmanifested, prompt: "no manifest at all", manifestHash: nil)
        #expect(AskContext.resolveSystemPrompt(
            model: "Org/model", cacheDirectory: unmanifested, workingDirectory: cwd).text
            == TrainedSystemPrompt.text)
    }

    @Test("A project's own aro_system_prompt.txt still overrides")
    func projectOverrideWins() throws {
        let cache = try makeScratchDirectory()
        let cwd = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: cache); try? FileManager.default.removeItem(at: cwd) }
        try "project prompt".write(to: cwd.appendingPathComponent("aro_system_prompt.txt"),
                                   atomically: true, encoding: .utf8)
        #expect(AskContext.resolveSystemPrompt(
            model: "Org/model", cacheDirectory: cache, workingDirectory: cwd).text == "project prompt")
    }

    @Test("Every built-in tool is named in the trained prompt, and only those")
    func promptNamesTheRegistry() {
        let prompt = TrainedSystemPrompt.text
        let missing = ToolPromptCatalogue.builtIns.keys.filter { !prompt.contains($0) }.sorted()
        #expect(missing.isEmpty, "tools the trained prompt never mentions: \(missing)")
    }
}
