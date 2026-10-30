// ============================================================
// OpenAIClient.swift
// AROAsk - shared HTTP client for OpenAI-compatible endpoints
// ============================================================

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class OpenAIClient: Sendable {
    let endpoint: URL
    let apiKey: String?
    private let session: URLSession

    init(endpoint: URL, apiKey: String? = nil, session: URLSession = .shared) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.session = session
    }

    /// The message, plus whatever the server said about token usage
    /// (GitLab #870). Servers that report none give `nil` and the caller
    /// falls back to its estimate.
    func chatWithUsage(_ request: LMChatRequest) async throws
        -> (message: LMChatResponse.Choice.Message, usage: LMUsage?) {
        let r = try await chatWithTimings(request)
        return (r.message, r.usage)
    }

    /// The message, the usage, and llama-server's timings (GitLab #942).
    func chatWithTimings(_ request: LMChatRequest) async throws
        -> (message: LMChatResponse.Choice.Message, usage: LMUsage?, timings: LMServerTimings?) {
        let url = endpoint.appendingPathComponent("v1/chat/completions")
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = apiKey {
            urlRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        urlRequest.httpBody = try Self.encoder().encode(request)

        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw LMBackendError.invalidResponse("non-HTTP response")
        }
        if http.statusCode < 200 || http.statusCode >= 300 {
            let body = String(data: data, encoding: .utf8) ?? "<binary>"
            throw LMBackendError.httpError(http.statusCode, body)
        }
        let decoded = try JSONDecoder().decode(LMChatResponse.self, from: data)
        guard let first = decoded.choices.first else {
            throw LMBackendError.invalidResponse("no choices in response")
        }
        return (first.message, decoded.usage, decoded.timings)
    }

    /// How a request body is written.
    ///
    /// Keys sorted (GitLab #921): Swift dictionaries have no order, so an
    /// unsorted encoder hands the server's template a tool schema whose keys
    /// come in a different order on every request. The template renders the
    /// schema near the start of the prompt, so that difference costs the
    /// server's prompt cache everything after it — and sorted is also the
    /// order the MLX backend and the training renderer use.
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return encoder
    }

    func chat(_ request: LMChatRequest) async throws -> LMChatResponse.Choice.Message {
        try await chatWithUsage(request).message
    }
}
