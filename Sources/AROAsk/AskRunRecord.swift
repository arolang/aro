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

/// Everything `aro ask --json` prints for one turn.
public struct AskRunRecord: Codable, Sendable {
    public var schema = 1
    public var prompt: String
    public var model: String
    public var backend: String
    /// Where the system prompt came from, and its hash.
    public var systemPromptSource: String
    public var systemPromptHash: String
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
    public var selfRepair: AskRepairRecord?
    /// The turn as the model's chat template rendered it (system prompt,
    /// tools block, history and the first final answer), when the backend
    /// renders prompts itself (native MLX). This is the served format the
    /// training pipeline should learn from.
    public var renderedTrajectory: String?
    /// Status lines the harness emitted, in order.
    public var events: [String]
    public var telemetry: [LMRoundTelemetry]
    public var totals: TelemetryTotals
    public var tally: SessionTally.Snapshot
    /// Set when the turn failed; `reply` is then nil.
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case schema, prompt, model, backend, reply, messages, events, telemetry, totals, tally, error
        case systemPromptSource = "system_prompt_source"
        case systemPromptHash = "system_prompt_hash"
        case firstAnswer = "first_answer"
        case toolCalls = "tool_calls"
        case selfRepair = "self_repair"
        case renderedTrajectory = "rendered_trajectory"
    }
}
