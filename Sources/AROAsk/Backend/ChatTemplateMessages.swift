// ============================================================
// ChatTemplateMessages.swift
// AROAsk - the history as a chat template sees it (GitLab #921)
// ============================================================
//
// The native MLX backend renders the prompt itself, through the model's own
// `chat_template.jinja`; every other backend sends OpenAI JSON and lets the
// server render it. The two used to disagree about the most important part of
// an agent conversation: MLX built each message from `content` alone, so the
// assistant's tool calls — whose `<tool_call>` markup had already been
// stripped from the stored text — never reached the template. From round two
// on the model saw "Let me read the file." followed by a `<tool_response>`
// with no call that produced it, a shape no model was trained on, while
// llama-server saw the call.
//
// This file is the one place the conversion lives, and it is pure so the
// parity it promises can be tested without a model.

import Foundation

public enum ChatTemplateMessages {

    /// Message dictionaries for `applyChatTemplate`.
    ///
    /// An assistant message carries its `tool_calls`, which the Qwen template
    /// renders as `<tool_call>\n{"name": …, "arguments": …}\n</tool_call>`.
    /// The arguments are passed as the string the model generated: the
    /// template emits a string verbatim (its `is string` branch), so the
    /// history repeats the model's own bytes instead of a re-serialisation
    /// whose key order and spacing it never wrote.
    ///
    /// `content` is always a string. The template calls `.split`,
    /// `.startswith` and `in` on it, which a null does not survive.
    public static func dictionaries(from messages: [LMChatRequest.Message]) -> [[String: any Sendable]] {
        messages.map { msg in
            var out: [String: any Sendable] = [
                "role": normalisedRole(msg.role),
                "content": msg.content ?? "",
            ]
            if msg.role == "assistant", let calls = msg.toolCalls, !calls.isEmpty {
                out["tool_calls"] = calls.map { call -> [String: any Sendable] in
                    [
                        "id": call.id,
                        "type": "function",
                        "function": [
                            "name": call.function.name,
                            "arguments": call.function.arguments,
                        ] as [String: any Sendable],
                    ]
                }
            }
            if msg.role == "tool", let id = msg.toolCallId {
                out["tool_call_id"] = id
            }
            return out
        }
    }

    /// Roles the template knows. Anything else is rendered as a user turn,
    /// which is what the backend always did with an unknown role.
    private static func normalisedRole(_ role: String) -> String {
        switch role {
        case "system", "user", "assistant", "tool": return role
        default: return "user"
        }
    }

    // MARK: - Tool schemas

    /// The key a patched template reads a pre-rendered tool schema from.
    static let preRenderedToolKey = "aro_prerendered_json"

    /// The template fragment that serialises one tool schema.
    static let toolJSONFragment = "tool | tojson"

    /// The template with its tool serialisation replaced by a read of a
    /// pre-rendered string, and whether the fragment was found.
    ///
    /// swift-jinja's `tojson` writes compact JSON (`{"a":1}`); Python's
    /// `json.dumps`, which transformers and llama.cpp's minja both imitate,
    /// writes `{"a": 1}`. The tools block is the largest part of the first
    /// turn and it sits at the start of the prompt, so on MLX the model was
    /// served a byte sequence that no training row and no other backend
    /// contains. Rendering the schema here, the way Python does, is the only
    /// way to make the MLX prompt the same prompt.
    public static func patchTemplate(_ template: String) -> (template: String, patched: Bool) {
        guard template.contains(toolJSONFragment) else { return (template, false) }
        return (template.replacingOccurrences(
                    of: toolJSONFragment, with: "tool.\(preRenderedToolKey)"), true)
    }

    /// One tool definition as the OpenAI-shaped JSON tree the template expects.
    static func toolValue(_ def: LMToolDefinition) -> JSONValue {
        .object([
            "type": .string(def.type),
            "function": .object([
                "name": .string(def.function.name),
                "description": .string(def.function.description),
                "parameters": def.function.parameters,
            ]),
        ])
    }

    /// Tool specs for `applyChatTemplate`: pre-rendered strings for a
    /// patched template, plain dictionaries otherwise.
    public static func toolSpecs(_ tools: [LMToolDefinition],
                                 preRendered: Bool) -> [[String: any Sendable]] {
        tools.map { def in
            let value = toolValue(def)
            if preRendered {
                return [preRenderedToolKey: CanonicalJSON.render(value)]
            }
            return (sendable(value) as? [String: any Sendable]) ?? [:]
        }
    }

    /// A JSON tree as the `any Sendable` dictionaries swift-transformers takes.
    static func sendable(_ value: JSONValue) -> any Sendable {
        switch value {
        case .string(let s): return s
        case .number(let n):
            // Integral numbers as integers, so a schema's `"minimum": 1`
            // does not come out as `1.0`.
            if n.rounded() == n, abs(n) < 1e15 { return Int(n) }
            return n
        case .bool(let b): return b
        case .null: return NSNull()
        case .array(let a): return a.map { sendable($0) }
        case .object(let o):
            var dict: [String: any Sendable] = [:]
            for (k, v) in o { dict[k] = sendable(v) }
            return dict
        }
    }

    // MARK: - Tool-call arguments

    /// The `arguments` value of a generated tool call, exactly as the model
    /// wrote it, when it is valid JSON.
    ///
    /// Re-serialising through `JSONSerialization` reorders the keys and drops
    /// the spaces after `:` and `,`, so the history would show the model a
    /// call it never made — and, on MLX, would stop the next round's prompt
    /// from sharing a prefix with the tokens that were actually generated.
    public static func rawArguments(inToolCallJSON json: String) -> String? {
        guard let key = json.range(of: "\"arguments\"") else { return nil }
        var i = key.upperBound
        func skipSpace() {
            while i < json.endIndex, json[i].isWhitespace { i = json.index(after: i) }
        }
        skipSpace()
        guard i < json.endIndex, json[i] == ":" else { return nil }
        i = json.index(after: i)
        skipSpace()
        guard i < json.endIndex, json[i] == "{" || json[i] == "[" else { return nil }

        let start = i
        var depth = 0
        var inString = false
        var escaped = false
        while i < json.endIndex {
            let c = json[i]
            if inString {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
            } else if c == "\"" {
                inString = true
            } else if c == "{" || c == "[" {
                depth += 1
            } else if c == "}" || c == "]" {
                depth -= 1
                if depth == 0 {
                    let slice = String(json[start...i])
                    guard (try? JSONSerialization.jsonObject(with: Data(slice.utf8))) != nil
                    else { return nil }
                    return slice
                }
            }
            i = json.index(after: i)
        }
        return nil
    }
}

/// JSON written the way Python's `json.dumps(value, ensure_ascii=False,
/// sort_keys=True)` writes it.
///
/// That is the serialisation the training pipeline's chat-template renderer
/// produces for a tool schema dumped from this registry, and the one
/// llama-server's template engine imitates. Keys are sorted because Swift
/// dictionaries have no order to preserve: an unsorted encoder would hand the
/// template a different byte sequence on every request, which no prompt cache
/// can reuse.
public enum CanonicalJSON {
    public static func render(_ value: JSONValue) -> String {
        var out = ""
        write(value, into: &out)
        return out
    }

    private static func write(_ value: JSONValue, into out: inout String) {
        switch value {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .number(let n): out += number(n)
        case .string(let s): string(s, into: &out)
        case .array(let a):
            out += "["
            for (i, v) in a.enumerated() {
                if i > 0 { out += ", " }
                write(v, into: &out)
            }
            out += "]"
        case .object(let o):
            out += "{"
            for (i, key) in o.keys.sorted().enumerated() {
                if i > 0 { out += ", " }
                string(key, into: &out)
                out += ": "
                write(o[key]!, into: &out)
            }
            out += "}"
        }
    }

    /// Integral values as integers (Python's `int`), the rest as Python's
    /// shortest round-trip `repr` — which Swift's `description` matches for
    /// the values a schema carries.
    private static func number(_ n: Double) -> String {
        if n.rounded() == n, abs(n) < 1e15 { return String(Int(n)) }
        return n.description
    }

    private static func string(_ s: String, into out: inout String) {
        out += "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }
}
