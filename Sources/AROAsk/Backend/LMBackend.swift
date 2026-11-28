// ============================================================
// LMBackend.swift
// AROAsk - backend abstraction for chat completions
// ============================================================

import Foundation

/// A tool the model is allowed to call during a chat turn.
public struct LMToolDefinition: Codable, Sendable, Equatable {
    public struct Function: Codable, Sendable, Equatable {
        public var name: String
        public var description: String
        public var parameters: JSONValue
        public init(name: String, description: String, parameters: JSONValue) {
            self.name = name
            self.description = description
            self.parameters = parameters
        }
    }
    public var type: String
    public var function: Function
    public init(function: Function) {
        self.type = "function"
        self.function = function
    }
}

/// A tool call returned by the assistant.
public struct LMToolCall: Codable, Sendable, Equatable {
    public struct FunctionCall: Codable, Sendable, Equatable {
        public var name: String
        public var arguments: String
        public init(name: String, arguments: String) {
            self.name = name
            self.arguments = arguments
        }
    }
    public var id: String
    public var type: String
    public var function: FunctionCall
    public init(id: String, function: FunctionCall) {
        self.id = id
        self.type = "function"
        self.function = function
    }
}

/// Request sent to `/v1/chat/completions`.
public struct LMChatRequest: Encodable, Sendable {
    public struct Message: Codable, Sendable {
        public var role: String
        public var content: String?
        public var name: String?
        public var toolCallId: String?
        public var toolCalls: [LMToolCall]?

        enum CodingKeys: String, CodingKey {
            case role, content, name
            case toolCallId = "tool_call_id"
            case toolCalls = "tool_calls"
        }
    }
    public var model: String
    public var messages: [Message]
    public var tools: [LMToolDefinition]?
    public var temperature: Double?
    public var stream: Bool?
    /// Ceiling on the tokens this reply may generate (GitLab #869).
    ///
    /// A reservation, not a target. When the prompt has grown, the
    /// reservation is what gives way — an answer written in 4 000 tokens
    /// instead of 16 384 is the same answer, and a request refused for
    /// exceeding the window is no answer at all. `nil` leaves each backend's
    /// own default in place.
    public var maxTokens: Int?
    /// Nucleus mass kept after truncation (GitLab #877). `nil` leaves the
    /// backend's own default.
    public var topP: Double?
    /// Top-k cutoff applied before sampling (GitLab #877).
    public var topK: Int?
    /// A tool this request must call (GitLab #873).
    ///
    /// Rendered as OpenAI's named `tool_choice`, which llama-server and
    /// vLLM both honour. It takes the third option away: the model may not
    /// answer instead. Backends that cannot express it ignore it and the
    /// prose instruction in the prompt stands, so this degrades rather than
    /// fails.
    public var forcedToolCall: String?
    /// The seed this request is sampled with (GitLab #953). `nil` leaves the
    /// backend's clock-seeded sampler, which is what every request did
    /// before. Rendered as OpenAI's `seed`, which llama-server and vLLM
    /// honour; the native MLX backend starts this request's sampler from it.
    /// Per request, so a request is reproducible on its own — see
    /// `SamplingSeed`.
    public var seed: UInt64? = nil

    enum CodingKeys: String, CodingKey {
        case model, messages, tools, temperature, stream, seed
        case maxTokens = "max_tokens"
        case topP = "top_p"
        case topK = "top_k"
        case toolChoice = "tool_choice"
    }

    // `tool_choice` is OpenAI's nested object rather than a bare string, so
    // the encoding is written out instead of synthesised.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(model, forKey: .model)
        try c.encode(messages, forKey: .messages)
        try c.encodeIfPresent(tools, forKey: .tools)
        try c.encodeIfPresent(temperature, forKey: .temperature)
        try c.encodeIfPresent(stream, forKey: .stream)
        try c.encodeIfPresent(maxTokens, forKey: .maxTokens)
        try c.encodeIfPresent(topP, forKey: .topP)
        try c.encodeIfPresent(topK, forKey: .topK)
        try c.encodeIfPresent(seed, forKey: .seed)
        if let forced = forcedToolCall {
            var choice = c.nestedContainer(keyedBy: ToolChoiceKeys.self, forKey: .toolChoice)
            try choice.encode("function", forKey: .type)
            var function = choice.nestedContainer(keyedBy: ToolChoiceFunctionKeys.self,
                                                  forKey: .function)
            try function.encode(forced, forKey: .name)
        }
    }

    private enum ToolChoiceKeys: String, CodingKey { case type, function }
    private enum ToolChoiceFunctionKeys: String, CodingKey { case name }
}

/// Response from `/v1/chat/completions`.
public struct LMChatResponse: Codable, Sendable {
    public struct Choice: Codable, Sendable {
        public struct Message: Codable, Sendable {
            public var role: String
            public var content: String?
            public var toolCalls: [LMToolCall]?
            enum CodingKeys: String, CodingKey {
                case role, content
                case toolCalls = "tool_calls"
            }
        }
        public var index: Int?
        public var message: Message
        public var finishReason: String?
        enum CodingKeys: String, CodingKey {
            case index, message
            case finishReason = "finish_reason"
        }
    }
    public var choices: [Choice]
    /// The server's own token accounting for this exchange, where it
    /// reports one (GitLab #870).
    public var usage: LMUsage?
    /// llama-server's own timings, when the server is llama.cpp (GitLab #942).
    public var timings: LMServerTimings?
}

/// What a backend counted for one exchange.
///
/// `promptTokens` is the number that matters here: it is the tokenizer's
/// count of the very body that was sent, which is the only honest answer to
/// "how big is this conversation" and the one a character-based estimate is
/// guessing at.
public struct LMUsage: Codable, Sendable, Equatable {
    public var promptTokens: Int?
    public var completionTokens: Int?

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
    }

    public init(promptTokens: Int? = nil, completionTokens: Int? = nil) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
    }
}

/// What one generation cost, measured where it ran (GitLab #942).
///
/// Every inference change worth making — a prompt cache, streaming, a
/// resident model, a shorter prefix — needs a number before and after, and
/// the only latency signal there was, was the whole request's wall time.
/// Fields a backend cannot measure are nil rather than guessed.
public struct LMRoundTelemetry: Codable, Sendable, Equatable {
    /// What the session sent this request for: `answer`, `retry:no-think`,
    /// `repair`, `summary`, `fix`, … Set by the session.
    public var kind: String?
    /// The tool-call round within the turn, from 0. Set by the session.
    public var round: Int?
    public var backend: String
    public var model: String
    /// The model's revision, where the backend knows it (the HuggingFace
    /// commit the model directory was downloaded at).
    public var modelRevision: String?
    public var promptTokens: Int?
    /// Prompt tokens served from a prompt cache rather than prefilled.
    public var cachedTokens: Int?
    /// Seconds spent reading the prompt, up to the first generated token.
    public var prefillSeconds: Double?
    /// Request start to first generated token.
    public var timeToFirstTokenSeconds: Double?
    /// Request start to the first token a reader can see — after `<think>`
    /// and `<tool_call>` spans, which are not shown (GitLab #935).
    public var timeToFirstVisibleTokenSeconds: Double?
    public var generatedTokens: Int?
    public var decodeTokensPerSecond: Double?
    /// Request start to the reply, as the session saw it.
    public var totalSeconds: Double

    enum CodingKeys: String, CodingKey {
        case kind, round, backend, model
        case modelRevision = "model_revision"
        case promptTokens = "prompt_tokens"
        case cachedTokens = "cached_tokens"
        case prefillSeconds = "prefill_s"
        case timeToFirstTokenSeconds = "ttft_s"
        case timeToFirstVisibleTokenSeconds = "ttfvt_s"
        case generatedTokens = "generated_tokens"
        case decodeTokensPerSecond = "decode_tok_s"
        case totalSeconds = "total_s"
    }

    public init(kind: String? = nil, round: Int? = nil, backend: String, model: String,
                modelRevision: String? = nil, promptTokens: Int? = nil,
                cachedTokens: Int? = nil, prefillSeconds: Double? = nil,
                timeToFirstTokenSeconds: Double? = nil,
                timeToFirstVisibleTokenSeconds: Double? = nil,
                generatedTokens: Int? = nil, decodeTokensPerSecond: Double? = nil,
                totalSeconds: Double) {
        self.kind = kind
        self.round = round
        self.backend = backend
        self.model = model
        self.modelRevision = modelRevision
        self.promptTokens = promptTokens
        self.cachedTokens = cachedTokens
        self.prefillSeconds = prefillSeconds
        self.timeToFirstTokenSeconds = timeToFirstTokenSeconds
        self.timeToFirstVisibleTokenSeconds = timeToFirstVisibleTokenSeconds
        self.generatedTokens = generatedTokens
        self.decodeTokensPerSecond = decodeTokensPerSecond
        self.totalSeconds = totalSeconds
    }
}

/// The server-side timings llama-server adds to a completion response.
public struct LMServerTimings: Codable, Sendable, Equatable {
    public var cacheN: Int?
    public var promptN: Int?
    public var promptMs: Double?
    public var predictedN: Int?
    public var predictedMs: Double?
    public var predictedPerSecond: Double?

    enum CodingKeys: String, CodingKey {
        case cacheN = "cache_n"
        case promptN = "prompt_n"
        case promptMs = "prompt_ms"
        case predictedN = "predicted_n"
        case predictedMs = "predicted_ms"
        case predictedPerSecond = "predicted_per_second"
    }
}

/// A chat-completion backend.
public protocol LMBackend: Sendable {
    var name: String { get }
    var modelIdentifier: String { get }
    func start() async throws
    func stop() async
    func chat(request: LMChatRequest) async throws -> LMChatResponse.Choice.Message

    /// Token accounting for the most recent `chat`, when this backend knows
    /// it (GitLab #870).
    ///
    /// A separate call rather than a changed return type: the message is what
    /// every caller wants and threading a tuple through four backends and
    /// every call site would be a large change for a number only the budget
    /// reads. Backends that cannot count return `nil` and the budget keeps
    /// using its estimate, so this is additive.
    func usageOfLastChat() async -> LMUsage?

    /// The model's context window, from the model manifest (GitLab #941).
    ///
    /// Called before `start()`. A backend that renders the prompt itself
    /// enforces it — the window is a property of the model, not of a
    /// server that happens to check it — and one that starts a server
    /// starts it with this size.
    func setContextWindow(_ tokens: Int) async

    /// What the most recent `chat` cost (GitLab #942). nil from a backend
    /// that measures nothing; the session then records wall time and usage.
    func telemetryOfLastChat() async -> LMRoundTelemetry?

    /// `chat`, reporting the generated text as it arrives (GitLab #935).
    ///
    /// `onText` receives the raw deltas, thinking and tool-call markup
    /// included; the caller decides what to show. The returned message is
    /// exactly what `chat(request:)` returns. A backend that cannot stream
    /// returns the whole reply and never calls `onText`.
    func chat(request: LMChatRequest,
              onText: (@Sendable (String) -> Void)?) async throws -> LMChatResponse.Choice.Message

    /// The prompt as the model's chat template renders `request`, for a
    /// backend that renders it itself (GitLab #946). nil from the others:
    /// a server renders its prompt where the client cannot see it.
    func renderedPrompt(for request: LMChatRequest, addGenerationPrompt: Bool) async -> String?

    /// Release what can be rebuilt — a prompt cache — under memory pressure
    /// (GitLab #936).
    func dropCaches() async
}

public extension LMBackend {
    func dropCaches() async {}

    func renderedPrompt(for request: LMChatRequest, addGenerationPrompt: Bool) async -> String? {
        nil
    }

    func chat(request: LMChatRequest,
              onText: (@Sendable (String) -> Void)?) async throws -> LMChatResponse.Choice.Message {
        try await chat(request: request)
    }

    func usageOfLastChat() async -> LMUsage? { nil }
    func setContextWindow(_ tokens: Int) async {}
    func telemetryOfLastChat() async -> LMRoundTelemetry? { nil }
}

extension LMRoundTelemetry {
    /// Telemetry for an OpenAI-compatible reply: llama-server's timings when
    /// it sent them, the usage counts otherwise.
    static func fromServer(backend: String, model: String, revision: String?,
                           usage: LMUsage?, timings: LMServerTimings?,
                           totalSeconds: Double) -> LMRoundTelemetry {
        var t = LMRoundTelemetry(backend: backend, model: model, modelRevision: revision,
                                 promptTokens: usage?.promptTokens,
                                 generatedTokens: usage?.completionTokens,
                                 totalSeconds: totalSeconds)
        if let timings {
            if let n = timings.promptN, let cached = timings.cacheN {
                t.promptTokens = n + cached
                t.cachedTokens = cached
            }
            t.prefillSeconds = timings.promptMs.map { $0 / 1000 }
            // Not streamed: the first token is ready when the prompt is read.
            t.timeToFirstTokenSeconds = t.prefillSeconds
            t.generatedTokens = timings.predictedN ?? t.generatedTokens
            t.decodeTokensPerSecond = timings.predictedPerSecond
                ?? zip2(timings.predictedN, timings.predictedMs).map { n, ms in
                    ms > 0 ? Double(n) / (ms / 1000) : 0
                }
        }
        return t
    }
}

private func zip2<A, B>(_ a: A?, _ b: B?) -> (A, B)? {
    guard let a, let b else { return nil }
    return (a, b)
}

/// The revision a model directory was downloaded at, if recorded.
func modelRevision(in directory: URL) -> String? {
    // Absent for a model that did not come from ModelManager; not an error.
    (try? String(contentsOf: directory.appendingPathComponent(".commit_sha"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

public enum LMBackendError: Error, CustomStringConvertible {
    case noBackendAvailable
    case runnerNotFound(String)
    case httpError(Int, String)
    case invalidResponse(String)
    case notStarted
    /// The rendered prompt leaves no room for an answer (GitLab #941).
    case contextOverflow(promptTokens: Int, window: Int)

    public var description: String {
        switch self {
        case .noBackendAvailable:
            #if os(macOS)
            return """
            No LM backend available. On macOS the native MLX backend
            should start automatically. If it fails, install one of:

              brew install llama.cpp       # llama-server (GGUF models)
              ARO_ASK_ENDPOINT=http://...  # remote OpenAI-compatible server
            """
            #else
            return """
            No LM backend available. Install one of:

              llama-server                 # llama.cpp with CUDA (apt/build from source)
              ARO_ASK_ENDPOINT=http://...  # remote OpenAI-compatible server

            On Linux with CUDA, install llama.cpp:
              git clone https://github.com/ggerganov/llama.cpp && cd llama.cpp
              cmake -B build -DGGML_CUDA=ON && cmake --build build --target llama-server
              sudo cp build/bin/llama-server /usr/local/bin/
            """
            #endif
        case .runnerNotFound(let name):
            return "Runner '\(name)' not found on PATH"
        case .httpError(let code, let body):
            return "LM backend HTTP \(code): \(body)"
        case .invalidResponse(let msg):
            return "Invalid LM backend response: \(msg)"
        case .notStarted:
            return "LM backend was used before start() was called"
        case .contextOverflow(let prompt, let window):
            return "The prompt is \(prompt) tokens and the model's window is \(window): "
                 + "there is no room left for an answer"
        }
    }
}
