// ============================================================
// WindowsHTTPServer.swift
// ARO Runtime - HTTP Server for Windows (FlyingFox)
// ============================================================
//
// Windows-specific HTTP server implementation using FlyingFox.
// FlyingFox uses BSD sockets with Swift Concurrency, providing
// experimental Windows support via a polling-based socket pool.

#if os(Windows)

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import FlyingFox

/// HTTP Server implementation for Windows using FlyingFox
///
/// Provides HTTP server functionality on Windows platform where
/// SwiftNIO is not available.
public final class WindowsHTTPServer: HTTPServerService, @unchecked Sendable {
    // MARK: - Properties

    private let eventBus: EventBus
    private var server: HTTPServer?
    private var serverTask: Task<Void, Error>?
    private let lock = AROLock()

    /// Request handler for processing requests through feature sets
    private var requestHandler: HTTPRequestHandler?

    /// Per-route body policy (GitLab #477). Same contract as the NIO server;
    /// see `setBodyPolicyResolver`.
    private var bodyPolicyResolver: BodyPolicyResolver?

    /// Current port the server is listening on
    public private(set) var port: Int = 0

    /// Whether the server is running
    public var isRunning: Bool {
        withLock { server != nil }
    }

    // MARK: - Thread-safe helpers

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Initialization

    public init(eventBus: EventBus = .shared) {
        self.eventBus = eventBus
    }

    // MARK: - Request Handler Configuration

    /// Set the request handler for processing incoming HTTP requests
    public func setRequestHandler(_ handler: @escaping HTTPRequestHandler) {
        withLock {
            self.requestHandler = handler
        }
    }

    /// Set the per-route body policy resolver (GitLab #477).
    public func setBodyPolicyResolver(_ resolver: @escaping BodyPolicyResolver) {
        lock.lock()
        defer { lock.unlock() }
        self.bodyPolicyResolver = resolver
    }

    // MARK: - HTTPServerService

    public func start(port: Int) async throws {
        let handler = withLock { requestHandler }

        // Create FlyingFox server
        let foxServer = HTTPServer(port: UInt16(port))

        // Configure catch-all route handler
        await foxServer.appendRoute("*") { [weak self] foxRequest in
            guard let self = self else {
                return FlyingFox.HTTPResponse(statusCode: .internalServerError)
            }
            return await self.handleRequest(foxRequest, with: handler)
        }

        // Store server reference (using withLock for async-safe access)
        withLock {
            self.server = foxServer
            self.port = port
        }

        // Start the server in a task
        serverTask = Task {
            try await foxServer.run()
        }

        // Wait briefly for server to start
        try await Task.sleep(nanoseconds: 100_000_000) // 100ms

        eventBus.publish(HTTPServerStartedEvent(port: port))

        print("HTTP Server started on port \(port) (Windows/FlyingFox)")
    }

    public func stop() async throws {
        // Get current state atomically
        let (foxServer, task) = withLock {
            let s = server
            let t = serverTask
            server = nil
            serverTask = nil
            return (s, t)
        }

        if let foxServer = foxServer {
            await foxServer.stop()
            task?.cancel()

            eventBus.publish(HTTPServerStoppedEvent())
            print("HTTP Server stopped (Windows/FlyingFox)")
        }
    }

    /// 413 with the message the NIO path uses, so the two servers answer an
    /// oversized body identically.
    private func oversizedBodyResponse(
        method: String,
        path: String,
        limit: Int,
        observed: Int
    ) -> FlyingFox.HTTPResponse {
        let message = "Cannot read the request body for \(method) \(path): "
            + "it is \(ByteSize.describe(observed)), above this route's \(ByteSize.describe(limit)) limit. "
            + "Raise x-aro-max-body for this operation, or stream the body instead of reading it."
        MetricsCollector.shared.recordBodyRejected(method: method, path: path)
        let payload = "{\"error\":\"\(message.replacingOccurrences(of: "\"", with: "\\\""))\"}"
        var foxHeaders = HTTPHeaders()
        foxHeaders[HTTPHeader("Content-Type")] = "application/json"
        foxHeaders[HTTPHeader("Connection")] = "close"
        return FlyingFox.HTTPResponse(
            statusCode: statusCodeToHTTPStatusCode(413),
            headers: foxHeaders,
            body: Data(payload.utf8)
        )
    }

    // MARK: - Request Handling

    private func handleRequest(
        _ foxRequest: FlyingFox.HTTPRequest,
        with handler: HTTPRequestHandler?
    ) async -> FlyingFox.HTTPResponse {
        let requestId = UUID().uuidString

        // Parse query parameters from path
        var queryParams: [String: String] = [:]
        var rawQueryString = ""
        var path = foxRequest.path
        if let questionMark = path.firstIndex(of: "?") {
            rawQueryString = String(path[path.index(after: questionMark)...])
            path = String(path[..<questionMark])
            for pair in rawQueryString.split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    let key = decodeQueryComponent(String(parts[0]))
                    let value = decodeQueryComponent(String(parts[1]))
                    queryParams[key] = value
                }
            }
        }

        // Convert FlyingFox headers to dictionary
        var headers: [String: String] = [:]
        for (header, value) in foxRequest.headers {
            headers[header.rawValue] = value
        }

        // Body limit (GitLab #477). FlyingFox hands the body over as one
        // `Data`, so the honest enforcement point here is the declared length:
        // an oversized `Content-Length` is refused before the body is touched.
        // A chunked body without a declared length is still read whole by
        // FlyingFox before this runs, so it is checked afterwards and refused
        // — bounded by FlyingFox rather than by ARO, which is the residual gap
        // recorded in the Platform Support table.
        let policy = withLock { bodyPolicyResolver }?(foxRequest.method.rawValue, path) ?? .default
        if let limit = policy.limit,
           let declared = headers.first(where: { $0.key.lowercased() == "content-length" })?.value,
           let declaredBytes = Int(declared),
           declaredBytes > limit {
            return oversizedBodyResponse(method: foxRequest.method.rawValue, path: path, limit: limit, observed: declaredBytes)
        }

        // Create ARO request
        let bodyData = try? await foxRequest.bodyData
        if let limit = policy.limit, let bodyData, bodyData.count > limit {
            return oversizedBodyResponse(method: foxRequest.method.rawValue, path: path, limit: limit, observed: bodyData.count)
        }
        let aroRequest = HTTPRequest(
            id: requestId,
            method: foxRequest.method.rawValue,
            path: path,
            headers: headers,
            body: bodyData,
            queryParameters: queryParams,
            rawQueryString: rawQueryString
        )

        // Emit request received event
        eventBus.publish(HTTPRequestReceivedEvent(
            requestId: requestId,
            method: aroRequest.method,
            path: aroRequest.path,
            headers: aroRequest.headers,
            body: aroRequest.body
        ))

        // Handle the request
        let aroResponse: HTTPResponse
        if let handler = handler {
            aroResponse = await handler(aroRequest)
        } else {
            aroResponse = HTTPResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json", "X-Request-ID": requestId],
                body: """
                    {"status":"ok","message":"Request received","requestId":"\(requestId)"}
                    """.data(using: .utf8)
            )
        }

        // Emit response sent event
        eventBus.publish(HTTPResponseSentEvent(
            requestId: requestId,
            statusCode: aroResponse.statusCode,
            durationMs: 0 // TODO: Track duration
        ))

        // Convert ARO response to FlyingFox response
        var foxHeaders = HTTPHeaders()
        for (name, value) in aroResponse.headers {
            foxHeaders[HTTPHeader(name)] = value
        }

        // Convert status code to FlyingFox status
        let statusCode = statusCodeToHTTPStatusCode(aroResponse.statusCode)

        return FlyingFox.HTTPResponse(
            statusCode: statusCode,
            headers: foxHeaders,
            body: aroResponse.body ?? Data()
        )
    }


    // MARK: - Helpers

    /// Convert integer status code to FlyingFox HTTPStatusCode
    private func statusCodeToHTTPStatusCode(_ code: Int) -> HTTPStatusCode {
        switch code {
        case 200: return .ok
        case 201: return .created
        case 202: return .accepted
        case 204: return .noContent
        case 301: return .movedPermanently
        case 302: return .found
        case 304: return .notModified
        case 400: return .badRequest
        case 401: return .unauthorized
        case 403: return .forbidden
        case 404: return .notFound
        case 405: return .methodNotAllowed
        case 409: return .conflict
        case 413: return HTTPStatusCode(413, phrase: "Payload Too Large")
        case 500: return .internalServerError
        case 501: return .notImplemented
        case 502: return .badGateway
        case 503: return .serviceUnavailable
        default:
            // For uncommon status codes, create a custom one
            return HTTPStatusCode(code, phrase: "Status \(code)")
        }
    }
}

#endif  // os(Windows)
