// ============================================================
// AskRunRecordTests.swift
// AROAsk — `aro ask --json`: one turn as data (GitLab #946)
// ============================================================

import Testing
import Foundation
@testable import AROAsk

@Suite("The turn as data for --json (#946)")
struct AskRunRecordTests {

    private let broken = "```aro\n(Demo: Example) {\n    Hash the <d> from the <p>.\n    Return an <OK: status> with <d>.\n}\n```"
    private let fixed = "```aro\n(Demo: Example) {\n    Compute the <d: hash> from the <p>.\n    Return an <OK: status> with <d>.\n}\n```"

    @Test("A tool round and a self-repair are recorded apart")
    func trajectoryAndRepairAreSeparate() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "(Application-Start: Demo) {\n}\n".write(
            to: dir.appendingPathComponent("main.aro"), atomically: true, encoding: .utf8)

        let readCall = LMChatResponse.Choice.Message(
            role: "assistant", content: "Let me read it.",
            toolCalls: [LMToolCall(id: "call_0", function: .init(
                name: "read_file", arguments: #"{"path": "main.aro"}"#))])
        let answer = LMChatResponse.Choice.Message(role: "assistant", content: broken, toolCalls: nil)
        let repair = LMChatResponse.Choice.Message(role: "assistant", content: fixed, toolCalls: nil)
        let session = AskSession(config: AskSessionConfig(
            workingDirectory: dir, autoApproveAll: true, skipMCP: true, quiet: true))
        // One read-only tool, so no check is owed and no bail-out nudge
        // fires between the answer and its repair.
        await session.registry.register([AskToolDescriptor(
            name: "read_file", description: "Read a file.", parameters: .object([:]),
            riskLevel: .readonly) { _ in "1\t(Application-Start: Demo) {" }])
        await session.installBackend(ScriptedBackend(messages: [readCall, answer, repair]))
        await session.setCodeChecker(inProcessChecker)

        let record = await session.askRecorded("hash the password in main.aro")
        #expect(record.error == nil)
        #expect(record.reply?.contains("Compute the <d: hash>") == true)
        #expect(record.firstAnswer == broken)

        // The trajectory: request, the call, its result, the first answer.
        #expect(record.messages.map(\.role) == ["user", "assistant", "tool", "assistant"])
        #expect(record.messages[1].toolCalls?.contains("read_file") == true)
        #expect(record.messages[3].content == broken)

        #expect(record.toolCalls.count == 1)
        #expect(record.toolCalls[0].name == "read_file")
        #expect(record.toolCalls[0].round == 0)
        #expect(record.toolCalls[0].output.contains("Application-Start"))
        #expect(!record.toolCalls[0].failed)

        let repairRecord = try #require(record.selfRepair)
        #expect(repairRecord.original == broken)
        #expect(repairRecord.succeeded)
        #expect(repairRecord.attempts.count == 1)
        #expect(repairRecord.attempts[0].reply == fixed)

        #expect(record.telemetry.rounds.map(\.kind) == ["answer", "answer", "repair"])
        #expect(record.telemetry.totals.rounds == 3)
        #expect(record.telemetry.turns == 3)
        #expect(record.systemPrompt.hash == TrainedSystemPrompt.hash)
        #expect(record.systemPrompt.sha256.hasPrefix(TrainedSystemPrompt.hash))

        // The served-path evaluator's view of the same turn.
        #expect(record.trajectory.count == 1)
        #expect(record.trajectory[0].tool == "read_file")
        #expect(record.trajectory[0].arguments == .object(["path": .string("main.aro")]))
        #expect(record.trajectory[0].ok)
        #expect(record.repairs.count == 1)
        #expect(record.repairs[0].attempt == 1)
        #expect(record.repairs[0].diagnostic.contains("not a verb"))
        // A scripted backend renders nothing; MLX would.
        #expect(record.renderedTrajectory == nil)
    }

    @Test("A turn without a repair has no repair record and its answer is the first")
    func noRepair() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = AskSession(config: AskSessionConfig(
            workingDirectory: dir, autoApproveAll: true, skipMCP: true, quiet: true))
        await session.installBackend(ScriptedBackend(["ARO is a DSL."]))
        let record = await session.askRecorded("what is ARO?")
        #expect(record.selfRepair == nil)
        #expect(record.reply == "ARO is a DSL.")
        #expect(record.firstAnswer == "ARO is a DSL.")
        #expect(record.messages.map(\.role) == ["user", "assistant"])
    }

    @Test("A failed turn is an error in the record, not a crash")
    func failureIsRecorded() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = AskSession(config: AskSessionConfig(
            workingDirectory: dir, autoApproveAll: true, skipMCP: true, quiet: true))
        await session.installBackend(ScriptedBackend(["x"]), contextLength: 512)
        let record = await session.askRecorded(String(repeating: "word ", count: 2000))
        #expect(record.reply == nil)
        #expect(record.error?.contains("context window") == true)
    }

    @Test("The record encodes with the documented keys")
    func encodes() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = AskSession(config: AskSessionConfig(
            workingDirectory: dir, autoApproveAll: true, skipMCP: true, quiet: true))
        await session.installBackend(ScriptedBackend(["ok"]))
        let record = await session.askRecorded("hi")
        let json = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(record)) as? [String: Any]
        for key in ["schema", "reply", "first_answer", "messages", "tool_calls", "trajectory",
                    "repairs", "telemetry", "tally", "system_prompt", "events"] {
            #expect(json?[key] != nil, "missing \(key)")
        }
        let telemetry = json?["telemetry"] as? [String: Any]
        for key in ["backend", "prompt_tokens", "completion_tokens", "turns", "seconds",
                    "rounds", "totals"] {
            #expect(telemetry?[key] != nil, "missing telemetry.\(key)")
        }
        #expect((json?["system_prompt"] as? [String: Any])?["sha256"] is String)
    }
}
