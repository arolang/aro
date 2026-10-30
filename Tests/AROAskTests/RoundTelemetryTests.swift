// ============================================================
// RoundTelemetryTests.swift
// AROAsk — what each generation cost (GitLab #942)
// ============================================================

import Testing
import Foundation
@testable import AROAsk

@Suite("Per-round telemetry (#942)")
struct RoundTelemetryTests {

    private func row(prompt: Int, cached: Int = 0, prefill: Double, ttft: Double,
                     generated: Int, rate: Double, total: Double) -> LMRoundTelemetry {
        LMRoundTelemetry(backend: "b", model: "m", promptTokens: prompt, cachedTokens: cached,
                         prefillSeconds: prefill, timeToFirstTokenSeconds: ttft,
                         generatedTokens: generated, decodeTokensPerSecond: rate,
                         totalSeconds: total)
    }

    @Test("Totals add up, and decode speed is weighted by tokens")
    func totals() {
        let t = TelemetryTotals([
            row(prompt: 7000, prefill: 12.0, ttft: 12.1, generated: 101, rate: 10, total: 22.2),
            row(prompt: 7300, cached: 7000, prefill: 0.6, ttft: 0.7, generated: 21, rate: 20, total: 1.7),
            row(prompt: 7400, cached: 7300, prefill: 0.3, ttft: 0.4, generated: 1, rate: 0, total: 0.4),
        ])
        #expect(t.rounds == 3)
        #expect(t.promptTokens == 21_700)
        #expect(t.cachedTokens == 14_300)
        #expect(abs(t.prefillSeconds - 12.9) < 1e-9)
        #expect(t.generatedTokens == 123)
        // 100 tokens in 10 s and 20 in 1 s: 120 / 11 s.
        #expect(abs((t.decodeTokensPerSecond ?? 0) - 120.0 / 11.0) < 1e-9)
        #expect(t.firstTimeToFirstTokenSeconds == 12.1)
        #expect(t.medianTimeToFirstTokenSeconds == 0.7)
        #expect(t.summary.contains("cached 14300 tok"))
        #expect(t.summary.contains("TTFT 12.10s"))
    }

    @Test("No rounds is a summary, not a crash")
    func empty() {
        #expect(TelemetryTotals([]).summary == "no generations")
    }

    @Test("llama-server's timings become a row")
    func serverTimings() throws {
        let body = #"""
        {"choices":[{"message":{"role":"assistant","content":"hi"}}],
         "usage":{"prompt_tokens":7000,"completion_tokens":40},
         "timings":{"cache_n":6800,"prompt_n":200,"prompt_ms":350.0,
                    "predicted_n":40,"predicted_ms":2000.0,"predicted_per_second":20.0}}
        """#
        let decoded = try JSONDecoder().decode(LMChatResponse.self, from: Data(body.utf8))
        let t = LMRoundTelemetry.fromServer(backend: "llama.cpp", model: "m", revision: "abc",
                                            usage: decoded.usage, timings: decoded.timings,
                                            totalSeconds: 2.5)
        #expect(t.promptTokens == 7000)
        #expect(t.cachedTokens == 6800)
        #expect(t.prefillSeconds == 0.35)
        #expect(t.generatedTokens == 40)
        #expect(t.decodeTokensPerSecond == 20)
        #expect(t.modelRevision == "abc")
    }

    @Test("A server without timings still gives its usage")
    func serverWithoutTimings() {
        let t = LMRoundTelemetry.fromServer(backend: "remote", model: "m", revision: nil,
                                            usage: LMUsage(promptTokens: 10, completionTokens: 2),
                                            timings: nil, totalSeconds: 1)
        #expect(t.promptTokens == 10 && t.generatedTokens == 2 && t.prefillSeconds == nil)
    }

    @Test("The session records every generation, by kind and round")
    func sessionRecordsRounds() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("telemetry.jsonl")
        let broken = "```aro\n(Demo: Example) {\n    Hash the <d> from the <p>.\n    Return an <OK: status> with <d>.\n}\n```"
        let fixed = "```aro\n(Demo: Example) {\n    Compute the <d: hash> from the <p>.\n    Return an <OK: status> with <d>.\n}\n```"
        let session = AskSession(config: AskSessionConfig(
            workingDirectory: dir, autoApproveAll: true, skipMCP: true, quiet: true,
            telemetryLog: log))
        await session.installBackend(ScriptedBackend([broken, fixed]))
        await session.setCodeChecker(inProcessChecker)
        _ = try await session.ask("hash a password")

        let rows = await session.telemetry()
        #expect(rows.map(\.kind) == ["answer", "repair"])
        #expect(rows[0].round == 0)
        #expect(rows.allSatisfy { $0.backend == "scripted" && $0.totalSeconds >= 0 })

        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].contains(#""kind":"answer""#))
        #expect(await session.statisticsSummary().contains("rounds 2"))
    }
}
