// ============================================================
// SamplingSeed.swift
// AROAsk - a run that can be sampled again (GitLab #953)
// ============================================================
//
// The MLX samplers `aro ask` decodes with each create a `RandomState` seeded
// from the uptime clock, so two runs of the same prompt on the same model with
// the same settings sampled different tokens and nothing could be reproduced.
// The forge's k-sample attempts (GitLab #946) and the served-path evaluation
// (GitLab #931) leaned on the generation cache instead.
//
// `--seed N` (or `ARO_ASK_SEED=N`; the flag wins) fixes it. The seed is a
// property of the *request*, not of the process: every chat request carries
// it, and the backend starts that request's sampler from it. A request's
// tokens therefore depend on nothing that ran before it in the same process —
// no counter, no shared random state — which is what lets one line of a batch
// or one request to a resident server be replayed on its own. Varying the seed
// between attempts is the caller's choice (seed, seed+1, …), not something the
// harness does behind its back.
//
// Without a seed nothing changes: the request carries none, and every backend
// samples exactly as it did before.

import Foundation

public enum SamplingSeed {

    /// The environment variable read when `--seed` is not given.
    public static let environmentVariable = "ARO_ASK_SEED"

    /// The seeds every backend can honour as a fixed seed.
    ///
    /// MLX takes any `UInt64`, but llama.cpp's sampler seed is a `uint32_t`
    /// whose top value, `0xFFFFFFFF` (`LLAMA_DEFAULT_SEED`), means "pick one
    /// from the clock". A seed above that would be truncated, and that one
    /// would silently be no seed at all — so both are refused rather than
    /// meaning different things on macOS and Linux.
    public static let range: ClosedRange<UInt64> = 0...(UInt64(UInt32.max) - 1)

    public struct InvalidSeed: Error, CustomStringConvertible, Equatable {
        public let source: String
        public let value: String
        public var description: String {
            "\(source) must be an integer from \(SamplingSeed.range.lowerBound) to "
                + "\(SamplingSeed.range.upperBound), got '\(value)'"
        }
    }

    /// The seed this invocation samples with, or `nil` for the clock.
    ///
    /// The flag wins over the environment. An empty or blank
    /// `ARO_ASK_SEED` is unset; anything else that is not an integer in
    /// `range` is an error rather than an unseeded run, because a run the
    /// user asked to be reproducible and quietly is not is the bug this
    /// exists to fix.
    public static func resolve(flag: UInt64?, environment: [String: String]) throws -> UInt64? {
        if let flag {
            guard range.contains(flag) else {
                throw InvalidSeed(source: "--seed", value: String(flag))
            }
            return flag
        }
        guard let raw = environment[environmentVariable] else { return nil }
        let text = raw.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return nil }
        guard let value = UInt64(text), range.contains(value) else {
            throw InvalidSeed(source: environmentVariable, value: raw)
        }
        return value
    }

    /// The seed a `--batch` request line states, if it states one.
    ///
    /// `nil` when the line has no `"seed"` (or `null`): the batch's own seed,
    /// if any, applies. Anything but an integer in `range` throws, so a line
    /// that asked to be reproducible is answered with an error rather than an
    /// unseeded sample — the same rule as the flag and the environment.
    public static func resolve(line value: JSONValue?) throws -> UInt64? {
        switch value {
        case .none, .some(.null):
            return nil
        case .some(.number(let n)):
            guard n >= 0, n.rounded() == n, n <= Double(range.upperBound) else {
                throw InvalidSeed(source: "seed", value: CanonicalJSON.render(.number(n)))
            }
            return UInt64(n)
        case .some(let other):
            throw InvalidSeed(source: "seed", value: CanonicalJSON.render(other))
        }
    }

    /// `backend`, seeded with `seed` — or unseeded when `seed` is `nil`.
    ///
    /// An already-seeded backend is unwrapped first, so the seed given here is
    /// the one that applies: a batch hands one loaded backend to every line,
    /// and a line with its own seed must not inherit the previous line's.
    public static func backend(_ backend: any LMBackend, seededWith seed: UInt64?) -> any LMBackend {
        let base = (backend as? SeededBackend)?.base ?? backend
        guard let seed else { return base }
        return SeededBackend(base: base, seed: seed)
    }

    /// `request` with `seed` filled in, unless it already carries one.
    ///
    /// A request that states its own seed keeps it, so a caller can still
    /// pin one request differently from the session's default.
    public static func apply(_ seed: UInt64?, to request: LMChatRequest) -> LMChatRequest {
        guard let seed, request.seed == nil else { return request }
        var seeded = request
        seeded.seed = seed
        return seeded
    }
}

/// Stamps the session's seed onto every request before it reaches the
/// backend underneath.
///
/// A decorator rather than an argument at each of the session's call sites:
/// the turn loop, the self-repair retries, the directives, the nudges and the
/// compaction summary all build their own `LMChatRequest`, and a new one
/// added later would otherwise have to remember. Here it cannot forget.
public struct SeededBackend: LMBackend {
    public let base: any LMBackend
    public let seed: UInt64

    public init(base: any LMBackend, seed: UInt64) {
        self.base = base
        self.seed = seed
    }

    public var name: String { base.name }
    public var modelIdentifier: String { base.modelIdentifier }
    public func start() async throws { try await base.start() }
    public func stop() async { await base.stop() }

    public func chat(request: LMChatRequest) async throws -> LMChatResponse.Choice.Message {
        try await base.chat(request: SamplingSeed.apply(seed, to: request))
    }

    public func chat(request: LMChatRequest,
                     onText: (@Sendable (String) -> Void)?) async throws -> LMChatResponse.Choice.Message {
        try await base.chat(request: SamplingSeed.apply(seed, to: request), onText: onText)
    }

    // Everything else is the base's. A requirement left to the protocol's
    // default here would silently switch that feature off for seeded runs —
    // no streaming, no telemetry, no context window.
    public func usageOfLastChat() async -> LMUsage? { await base.usageOfLastChat() }
    public func setContextWindow(_ tokens: Int) async { await base.setContextWindow(tokens) }
    public func telemetryOfLastChat() async -> LMRoundTelemetry? { await base.telemetryOfLastChat() }
    public func renderedPrompt(for request: LMChatRequest, addGenerationPrompt: Bool) async -> String? {
        await base.renderedPrompt(for: SamplingSeed.apply(seed, to: request),
                                  addGenerationPrompt: addGenerationPrompt)
    }
    public func dropCaches() async { await base.dropCaches() }
}
