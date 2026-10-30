// ============================================================
// ServedFormat.swift
// AROAsk - the request `aro ask` sends, as data the trainer can read
// ============================================================
//
// GitLab #919. A fine-tune learns a distribution over token sequences, and
// the sequence `aro ask` serves was one no training row had ever contained:
// the chat template's `# Tools … <tools>` block (built from the schemas
// below), tool calls in the template's `<tool_call>` shape, results as
// `role: tool`. The trainer rendered its own idea of all three by hand, and
// the hand-written tool list it trained on named arguments the registry does
// not have (`edit_file(path, old, new)` against `old_string`/`new_string`).
//
// So the served shape is exported from here, from the code that serves it,
// to `Train/data/served/ask_tools.json`, and the trainer renders every row
// from that file. `ServedFormatExportTests` regenerates it
// (`ARO_REGENERATE_SERVED_FORMAT=1`) and otherwise fails when the registry
// and the committed file disagree — a renamed tool, a new argument, a
// reworded description all turn the build red until the export is redone
// and the model retrained on what it will actually be sent.

import Foundation

public enum ServedFormat {

    /// Version of the export's shape. Bumped when a field changes meaning,
    /// so the trainer can refuse a file it does not understand.
    public static let exportVersion = 1

    /// A JSON value as the plain Foundation tree the MLX backend hands to
    /// the chat template (`NativeMLXBackend.convertToDict`): numbers are
    /// `Double`, objects are dictionaries.
    public static func plain(_ value: JSONValue) -> Any {
        switch value {
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .null: return NSNull()
        case .array(let a): return a.map(plain)
        case .object(let o): return o.mapValues(plain)
        }
    }

    /// One tool as the backends attach it to a request (OpenAI function
    /// shape), which is what the template's `tools` loop iterates.
    public static func toolSpec(_ tool: AskToolDescriptor) -> [String: Any] {
        [
            "type": "function",
            "function": [
                "name": tool.name,
                "description": tool.description,
                "parameters": plain(tool.parameters),
            ] as [String: Any],
        ]
    }

    /// The canonical text of a tool call's `arguments` in conversation
    /// history: keys sorted, `", "` and `": "` separators, non-ASCII and
    /// `/` left as they are — Python's `json.dumps(args, sort_keys=True,
    /// ensure_ascii=False)`, which is the form Qwen3 was tuned to emit.
    ///
    /// The template inserts a string `arguments` verbatim, so whatever puts
    /// the assistant's earlier calls back into the history (GitLab #921)
    /// must pass this string for round 2+ to match what was trained.
    public static func canonicalArguments(_ value: JSONValue) -> String {
        switch value {
        case .string(let s): return quote(s)
        case .number(let n):
            if n.isFinite, n == n.rounded(), abs(n) < 1e15 { return String(Int64(n)) }
            return String(n)
        case .bool(let b): return b ? "true" : "false"
        case .null: return "null"
        case .array(let a): return "[" + a.map(canonicalArguments).joined(separator: ", ") + "]"
        case .object(let o):
            let body = o.keys.sorted().map { quote($0) + ": " + canonicalArguments(o[$0]!) }
            return "{" + body.joined(separator: ", ") + "}"
        }
    }

    /// The template's rendering of one assistant tool call, without the
    /// separating newline it puts between a message's content and its calls.
    public static func renderedToolCall(name: String, arguments: JSONValue) -> String {
        "<tool_call>\n{\"name\": \"\(name)\", \"arguments\": \(canonicalArguments(arguments))}\n</tool_call>"
    }

    /// JSON string literal with Python's `json.dumps(..., ensure_ascii=False)`
    /// escapes.
    static func quote(_ s: String) -> String {
        var out = "\""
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
        return out + "\""
    }
}
