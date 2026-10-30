// ============================================================
// RepairLogWriteTests.swift
// AROAsk — what a self-repair writes to the repair log (GitLab #930)
// ============================================================
//
// `.context.repairs.jsonl` is the only on-policy signal the training pipeline
// has: the shipped model's real mistakes on real requests. The log took its
// "broken" side from the first *repair attempt* rather than from the answer
// that failed, and a repair that worked first time — the common case — was
// never written at all. These drive a real `AskSession` with a scripted
// backend and read back what it wrote.

import Testing
import Foundation
@testable import AROAsk

@Suite("Self-repair writes the answer that failed (#930)")
struct RepairLogWriteTests {

    private let broken = """
    Here it is:

    ```aro
    (Demo: Example) {
        Hash the <digest> from the <password>.
        Return an <OK: status> with <digest>.
    }
    ```
    """

    private let fixed = """
    ```aro
    (Demo: Example) {
        Compute the <digest: hash> from the <password>.
        Return an <OK: status> with <digest>.
    }
    ```
    """

    private func logLines(in dir: URL) throws -> [RepairLogEntry] {
        let url = dir.appendingPathComponent(RepairLogExport.logFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONDecoder().decode(RepairLogEntry.self, from: Data($0.utf8)) }
    }

    private func session(in dir: URL, replies: [String]) async -> AskSession {
        let session = AskSession(config: AskSessionConfig(
            workingDirectory: dir, autoApproveAll: true, skipMCP: true, quiet: true))
        await session.installBackend(ScriptedBackend(replies))
        await session.setCodeChecker(inProcessChecker)
        return session
    }

    @Test("A repair that works first time is logged, original on the rejected side")
    func firstTryRepairIsLogged() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let s = await session(in: dir, replies: [broken, fixed])
        let answer = try await s.ask("write a feature set that hashes a password")
        #expect(answer.contains("Compute the <digest: hash>"))

        let lines = try logLines(in: dir)
        try #require(lines.count == 1)
        #expect(lines[0].brokenOutput == broken)
        #expect(lines[0].fixedOutput == fixed)
        #expect(lines[0].attempts == 1)
        #expect(lines[0].errorPrompt.contains("is not a verb"))

        // And the export, which is what the pipeline actually reads, keeps it
        // with the original answer as the rejected side.
        var summary = RepairExportSummary()
        let seeds = RepairLogExport.collect(
            from: [dir.appendingPathComponent(RepairLogExport.logFileName)], summary: &summary)
        try #require(seeds.count == 1)
        #expect(seeds[0].rejected.contains("Hash the <digest>"))
        #expect(seeds[0].chosen.contains("Compute the <digest: hash>"))
        #expect(seeds[0].diagnosticClass == "unknown_verb")
    }

    @Test("A repair that needs two attempts still logs the ORIGINAL as broken")
    func secondAttemptKeepsTheOriginal() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let stillBroken = broken.replacingOccurrences(of: "Here it is:", with: "Fixed:")
        let s = await session(in: dir, replies: [broken, stillBroken, fixed])
        _ = try await s.ask("write a feature set that hashes a password")

        let lines = try logLines(in: dir)
        try #require(lines.count == 1)
        #expect(lines[0].brokenOutput == broken, "the first repair attempt is not the answer that failed")
        #expect(lines[0].fixedOutput == fixed)
        #expect(lines[0].attempts == 2)
    }

    @Test("An answer that checks clean writes nothing")
    func cleanAnswerIsNotLogged() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let s = await session(in: dir, replies: [fixed])
        _ = try await s.ask("write a feature set that hashes a password")
        #expect(try logLines(in: dir).isEmpty)
    }

    @Test("A repair that gives up writes nothing")
    func failedRepairIsNotLogged() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Every attempt comes back broken: there is no fixed side to record.
        let s = await session(in: dir, replies: [broken])
        _ = try await s.ask("write a feature set that hashes a password")
        #expect(try logLines(in: dir).isEmpty)
    }

    @Test("No entry for a pair whose sides are the same answer")
    func identicalSidesAreNotAnEntry() {
        #expect(AskSession.repairLogEntry(original: broken, error: "e", fixed: broken + "\n",
                                          attempts: 1) == nil)
        #expect(AskSession.repairLogEntry(original: broken, error: "e", fixed: fixed,
                                          attempts: 1) != nil)
    }
}
