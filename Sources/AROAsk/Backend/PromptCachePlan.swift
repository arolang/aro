// ============================================================
// PromptCachePlan.swift
// AROAsk - how much of a prompt the KV cache already holds (GitLab #934)
// ============================================================
//
// Every tool round, retry and repair used to re-prefill the whole prompt —
// system prompt, tool schemas and history, ~7k tokens — from scratch: 12 s
// cold on an M5 Max against 0.59 s for the same round with its prefix reused.
// A request can take 25 rounds.
//
// The native MLX backend keeps the KV cache of its last generation and the
// tokens it holds. A new prompt that starts with those tokens — the next
// round, which is the last prompt plus an assistant turn and a tool result;
// or a new conversation, which shares the system prompt and the tools block —
// is fed only from where it differs. This is the arithmetic of that, kept
// pure so it can be tested without a model.

import Foundation

public enum PromptCachePlan {

    /// How many leading tokens of `prompt` can be served from a cache that
    /// holds `cached`.
    ///
    /// The common prefix, less one when it would cover the whole prompt: the
    /// model has to be fed at least one token to produce the logits the
    /// first generated token is sampled from.
    public static func reusable(cached: [Int], prompt: [Int]) -> Int {
        var n = 0
        let limit = min(cached.count, prompt.count)
        while n < limit, cached[n] == prompt[n] { n += 1 }
        return min(n, max(0, prompt.count - 1))
    }

    /// The tokens a cache holds after a generation: the prompt, then every
    /// token the iterator returned — each of which it fed back into the
    /// model to produce the next, the stop token included.
    public static func heldAfter(prompt: [Int], returned: [Int]) -> [Int] {
        prompt + returned
    }
}
