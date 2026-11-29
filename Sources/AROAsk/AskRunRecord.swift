// ============================================================
// AskRunRecord.swift
// AROAsk - one `aro ask` turn as data, for `aro ask --json` (GitLab #946)
// ============================================================
//
// The self-improving loop (GitLab #946) runs the real `aro ask` as its actor
// and judges what it did with the toolchain. It needs the run as data, not as
// a terminal transcript: the final reply, every message and tool call of the
// trajectory, the self-repair attempts kept apart from the first answer — so a
// failed first answer is a rejected sample and a repaired one a chosen sample
// — and what each generation cost.

import Foundation

/// One tool call the turn dispatched.
public struct AskToolCallRecord: Codable, Sendable, Equatable {
    public var round: Int
    public var id: String
    public var name: String
    public var arguments: String
    public var output: String
    public var failed: Bool
}

/// The self-repair a final answer went through, if it did.
public struct AskRepairRecord: Codable, Sendable, Equatable {
    public struct Attempt: Codable, Sendable, Equatable {
        /// The `aro check` diagnostic the attempt was asked to fix.
        public var error: String
        /// What the model answered, thinking stripped.
        public var reply: String
    }
    /// The answer that failed `aro check` — the first answer.
    public var original: String
    /// The diagnostic that rejected it.
    public var originalError: String
    public var attempts: [Attempt]
    /// Whether the returned answer checks clean.
    public var succeeded: Bool

    enum CodingKeys: String, CodingKey {
        case original, attempts, succeeded
        case originalError = "original_error"
    }
}

/// One step of the tool trajectory, in the shape the served-path evaluator
/// reads (`Train/lib/served_eval.py`).
public struct AskTrajectoryStep: Codable, Sendable, Equatable {
    public var round: Int
    public var tool: String
    /// The arguments as an object; a string the model wrote that is not JSON
    /// is kept as `{"raw": …}`.
    public var arguments: JSONValue
    public var ok: Bool
    public var result: String

    init(_ call: AskToolCallRecord) {
        round = call.round
        tool = call.name
        arguments = (try? JSONValue.decode(from: call.arguments)) ?? .object(["raw": .string(call.arguments)])
        ok = !call.failed
        result = call.output
    }
}

/// One self-repair attempt, in the evaluator's shape.
public struct AskRepairStep: Codable, Sendable, Equatable {
    public var attempt: Int
    public var diagnostic: String
    public var reply: String
}

/// The system prompt a turn was served.
public struct AskPromptIdentity: Codable, Sendable, Equatable {
    public var source: String
    /// SHA-256 of the prompt, hex.
    public var sha256: String
    /// `release_metadata.system_prompt_hash`: the first 16 hex digits.
    public var hash: String
}

/// Per-round telemetry and its totals, under one key.
public struct AskRunTelemetry: Codable, Sendable {
    public var backend: String
    public var promptTokens: Int
    public var completionTokens: Int
    /// Generations made, answer rounds, retries and repairs together.
    public var turns: Int
    public var seconds: Double
    public var rounds: [LMRoundTelemetry]
    public var totals: TelemetryTotals

    enum CodingKeys: String, CodingKey {
        case backend, turns, seconds, rounds, totals
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
    }

    init(backend: String, rounds: [LMRoundTelemetry]) {
        let totals = TelemetryTotals(rounds)
        self.backend = backend
        self.promptTokens = totals.promptTokens
        self.completionTokens = totals.generatedTokens
        self.turns = rounds.count
        self.seconds = totals.totalSeconds
        self.rounds = rounds
        self.totals = totals
    }
}

/// Everything `aro ask --json` prints for one turn.
public struct AskRunRecord: Codable, Sendable {
    public var schema = 1
    /// Echoed from a `--batch` request line.
    public var id: String?
    public var prompt: String
    public var model: String
    public var backend: String
    /// The seed every request of the turn was sampled from (GitLab #953);
    /// absent when the turn was sampled from the clock. With `prompt`,
    /// `model`, `backend` and `system_prompt` it is what replays the turn.
    public var seed: UInt64?
    public var systemPrompt: AskPromptIdentity
    /// The final answer, as `aro ask` would print it.
    public var reply: String?
    /// The answer before self-repair: equal to `reply` when no repair ran.
    public var firstAnswer: String?
    /// The turn's messages, from the user's request to the first final
    /// answer — assistant turns with their tool calls, tool results, the
    /// harness's corrective nudges. Repair turns are not here; they are in
    /// `selfRepair`.
    public var messages: [AskMessage]
    public var toolCalls: [AskToolCallRecord]
    /// `toolCalls` as the served-path evaluator reads them.
    public var trajectory: [AskTrajectoryStep]
    public var selfRepair: AskRepairRecord?
    /// `selfRepair`'s attempts as the evaluator reads them; empty when no
    /// repair ran.
    public var repairs: [AskRepairStep]
    /// The turn as the model's chat template rendered it (system prompt,
    /// tools block, history and the first final answer), when the backend
    /// renders prompts itself (native MLX). This is the served format the
    /// training pipeline should learn from.
    public var renderedTrajectory: String?
    /// Status lines the harness emitted, in order.
    public var events: [String]
    public var telemetry: AskRunTelemetry
    public var tally: SessionTally.Snapshot
    /// Set when the turn failed; `reply` is then nil.
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case schema, id, prompt, model, backend, seed, reply, messages, events, telemetry, tally, error
        case trajectory, repairs
        case systemPrompt = "system_prompt"
        case firstAnswer = "first_answer"
        case toolCalls = "tool_calls"
        case selfRepair = "self_repair"
        case renderedTrajectory = "rendered_trajectory"
    }
}
