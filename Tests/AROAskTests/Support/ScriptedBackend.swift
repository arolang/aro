// ============================================================
// ScriptedBackend.swift
// AROAsk tests — a backend that answers from a script
// ============================================================
//
// Drives `AskSession` end to end without a model: each `chat` returns the
// next scripted reply (the last one again once the script runs out) and
// records the request it was given, so a test can assert both what the
// session did with an answer and what it sent to get it.

import Foundation
@testable import AROAsk

actor ScriptedBackend: LMBackend {
    nonisolated let name = "scripted"
    nonisolated let modelIdentifier = "test/scripted"

    private var replies: [LMChatResponse.Choice.Message]
    private(set) var requests: [LMChatRequest] = []

    init(_ replies: [String]) {
        self.replies = replies.map {
            LMChatResponse.Choice.Message(role: "assistant", content: $0, toolCalls: nil)
        }
    }

    init(messages: [LMChatResponse.Choice.Message]) {
        self.replies = messages
    }

    func start() async throws {}
    func stop() async {}

    func chat(request: LMChatRequest) async throws -> LMChatResponse.Choice.Message {
        requests.append(request)
        guard !replies.isEmpty else {
            return LMChatResponse.Choice.Message(role: "assistant", content: nil, toolCalls: nil)
        }
        return replies.count > 1 ? replies.removeFirst() : replies[0]
    }

    func recordedRequests() -> [LMChatRequest] { requests }
}

/// The in-process checker, for sessions that must not shell out to `aro`.
let inProcessChecker: @Sendable (String) -> (Bool, String) = { code in
    switch RepairLogExport.checksClean("```aro\n\(code)\n```") {
    case .some(true): return (true, "")
    case .some(false): return (false, "main.aro: error: 'Hash' is not a verb of any action")
    case .none: return (false, "error: no ARO in the answer")
    }
}

/// A fresh, empty working directory for one test.
func makeScratchDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("aro-ask-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}
