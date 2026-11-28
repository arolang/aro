// ============================================================
// RoundTelemetry.swift
// AROAsk - what each generation cost, and the run's totals (GitLab #942)
// ============================================================
//
// `SessionTally` counts turns, tool calls, retries and repairs; nothing
// recorded time or tokens. The only latency signal anywhere was a whole
// request's elapsed seconds, with no breakdown — so a prefix cache, streaming,
// a resident model or a shorter prompt could not be shown to have helped.
//
// One row per backend call. `--stats` prints the totals; `--json` carries the
// rows; `--telemetry-log` (or `$ARO_ASK_TELEMETRY_LOG`) appends them to a
// JSONL file the training pipeline's served-path gate can read.

import Foundation

/// The run's totals over its rounds.
public struct TelemetryTotals: Sendable, Equatable, Codable {
    public var rounds = 0
    public var promptTokens = 0
    public var cachedTokens = 0
    public var prefillSeconds = 0.0
    public var generatedTokens = 0
    /// Generated tokens over the time spent decoding them.
    public var decodeTokensPerSecond: Double?
    /// Time to first token of the first round — what a user waits before
    /// anything happens.
    public var firstTimeToFirstTokenSeconds: Double?
    public var medianTimeToFirstTokenSeconds: Double?
    /// Request start to first visible token, first round (GitLab #935).
    public var firstTimeToFirstVisibleTokenSeconds: Double?
    public var totalSeconds = 0.0

    enum CodingKeys: String, CodingKey {
        case rounds
        case promptTokens = "prompt_tokens"
        case cachedTokens = "cached_tokens"
        case prefillSeconds = "prefill_s"
        case generatedTokens = "generated_tokens"
        case decodeTokensPerSecond = "decode_tok_s"
        case firstTimeToFirstTokenSeconds = "first_ttft_s"
        case medianTimeToFirstTokenSeconds = "median_ttft_s"
        case firstTimeToFirstVisibleTokenSeconds = "first_ttfvt_s"
        case totalSeconds = "total_s"
    }

    public init() {}

    public init(_ rows: [LMRoundTelemetry]) {
        rounds = rows.count
        var decodeSeconds = 0.0
        var decodedTokens = 0
        var ttfts: [Double] = []
        for row in rows {
            promptTokens += row.promptTokens ?? 0
            cachedTokens += row.cachedTokens ?? 0
            prefillSeconds += row.prefillSeconds ?? 0
            generatedTokens += row.generatedTokens ?? 0
            totalSeconds += row.totalSeconds
            if let n = row.generatedTokens, let rate = row.decodeTokensPerSecond, rate > 0 {
                decodeSeconds += Double(max(0, n - 1)) / rate
                decodedTokens += max(0, n - 1)
            }
            if let t = row.timeToFirstTokenSeconds { ttfts.append(t) }
        }
        decodeTokensPerSecond = decodeSeconds > 0 ? Double(decodedTokens) / decodeSeconds : nil
        firstTimeToFirstTokenSeconds = rows.first?.timeToFirstTokenSeconds
        firstTimeToFirstVisibleTokenSeconds = rows.first?.timeToFirstVisibleTokenSeconds
        if !ttfts.isEmpty {
            let sorted = ttfts.sorted()
            let mid = sorted.count / 2
            medianTimeToFirstTokenSeconds = sorted.count % 2 == 1
                ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
        }
    }

    /// One line for `--stats`.
    public var summary: String {
        guard rounds > 0 else { return "no generations" }
        var parts = ["rounds \(rounds)", "prompt \(promptTokens) tok"]
        if cachedTokens > 0 { parts.append("cached \(cachedTokens) tok") }
        parts.append(String(format: "prefill %.1fs", prefillSeconds))
        if let t = firstTimeToFirstTokenSeconds { parts.append(String(format: "TTFT %.2fs", t)) }
        if let t = medianTimeToFirstTokenSeconds, rounds > 1 {
            parts.append(String(format: "median TTFT %.2fs", t))
        }
        if let t = firstTimeToFirstVisibleTokenSeconds {
            parts.append(String(format: "first visible %.2fs", t))
        }
        parts.append("generated \(generatedTokens) tok")
        if let r = decodeTokensPerSecond { parts.append(String(format: "decode %.1f tok/s", r)) }
        parts.append(String(format: "wall %.1fs", totalSeconds))
        return parts.joined(separator: " · ")
    }
}

/// Appends rounds to an opt-in JSONL file.
struct TelemetryLog: Sendable {
    let url: URL
    let session: String

    /// The file named by `--telemetry-log` or `$ARO_ASK_TELEMETRY_LOG`.
    static func fromEnvironment(override: URL?) -> TelemetryLog? {
        let path = override?.path ?? ProcessInfo.processInfo.environment["ARO_ASK_TELEMETRY_LOG"]
        guard let path, !path.isEmpty else { return nil }
        return TelemetryLog(url: URL(fileURLWithPath: path), session: UUID().uuidString)
    }

    func append(_ row: LMRoundTelemetry) {
        struct Line: Encodable {
            let session: String
            let timestamp: String
            let round: LMRoundTelemetry
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(Line(
                session: session,
                timestamp: ISO8601DateFormatter().string(from: Date()),
                round: row)) + Data("\n".utf8)
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            } else {
                try data.write(to: url)
            }
        } catch {
            // Telemetry is opt-in measurement; failing to write it must not
            // fail the request it measured.
            FileHandle.standardError.write(Data(
                "[aro ask] Warning: could not append telemetry to \(url.path): \(error)\n".utf8))
        }
    }
}
