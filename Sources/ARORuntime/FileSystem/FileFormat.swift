// FileFormat.swift - ARO-0040: Format-Aware File I/O
// Automatic format detection based on file extensions

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// Supported file formats for automatic serialization/deserialization
public enum FileFormat: String, Sendable, CaseIterable {
    case json
    case jsonl  // JSON Lines - one JSON object per line
    case yaml
    case xml
    case toml
    case csv
    case tsv
    case markdown
    case html
    case text
    case sql
    case log    // Log files - date-prefixed entries
    case env    // Environment files - KEY=VALUE format
    case binary

    /// Detect file format from path extension
    /// - Parameter path: File path to analyze
    /// - Returns: Detected format (defaults to .binary for unknown extensions)
    public static func detect(from path: String) -> FileFormat {
        let url = URL(fileURLWithPath: path)
        var ext = url.pathExtension.lowercased()

        // Handle hidden files like ".env" where pathExtension is empty
        // but the filename itself indicates the format
        if ext.isEmpty {
            let filename = url.lastPathComponent.lowercased()
            if filename == ".env" || filename.hasSuffix(".env") {
                ext = "env"
            }
        }

        switch ext {
        case "json":
            return .json
        case "jsonl", "ndjson":  // JSON Lines / Newline Delimited JSON
            return .jsonl
        case "yaml", "yml":
            return .yaml
        case "xml":
            return .xml
        case "toml":
            return .toml
        case "csv":
            return .csv
        case "tsv":
            return .tsv
        case "md", "markdown":
            return .markdown
        case "html", "htm":
            return .html
        case "txt":
            return .text
        case "sql":
            return .sql
        case "log":
            return .log
        case "env":
            return .env
        case "obj", "bin", "dat":
            return .binary
        default:
            return .binary  // Unknown extensions default to binary
        }
    }

    /// Resolve an explicit format qualifier (e.g. `<data: json>`, `<text: raw>`)
    /// to a `FileFormat`. Returns `nil` if the qualifier is not a recognised
    /// format name. The special `raw` qualifier is handled by callers and is
    /// NOT returned here — use `isRawQualifier(_:)` for that.
    /// - Parameter qualifier: A qualifier string from `result.specifiers`.
    /// - Returns: Matching `FileFormat`, or `nil` if unrecognised.
    public static func fromQualifier(_ qualifier: String) -> FileFormat? {
        switch qualifier.lowercased() {
        case "json": return .json
        case "jsonl", "ndjson", "json-lines": return .jsonl
        case "yaml", "yml": return .yaml
        case "xml": return .xml
        case "toml": return .toml
        case "csv": return .csv
        case "tsv": return .tsv
        case "md", "markdown": return .markdown
        case "html", "htm": return .html
        case "txt", "text": return .text
        case "sql": return .sql
        case "log": return .log
        case "env": return .env
        case "binary", "bin": return .binary
        default: return nil
        }
    }

    /// Whether the given qualifier requests raw (unparsed) string content.
    /// Recognises `raw`, `string`, and the legacy `as string` form.
    public static func isRawQualifier(_ qualifier: String) -> Bool {
        let lower = qualifier.lowercased()
        return lower == "raw" || lower == "string" || lower == "as string"
    }

    /// Whether this format supports deserialization (parsing back to structured data)
    public var supportsDeserialization: Bool {
        switch self {
        case .json, .jsonl, .yaml, .xml, .toml, .csv, .tsv, .text, .env:
            return true
        case .markdown, .html, .sql, .log, .binary:
            return false  // These are write-only formats or pass-through
        }
    }

    /// Human-readable format name
    public var displayName: String {
        switch self {
        case .json: return "JSON"
        case .jsonl: return "JSON Lines"
        case .yaml: return "YAML"
        case .xml: return "XML"
        case .toml: return "TOML"
        case .csv: return "CSV"
        case .tsv: return "TSV"
        case .markdown: return "Markdown"
        case .html: return "HTML"
        case .text: return "Plain Text"
        case .sql: return "SQL"
        case .log: return "Log"
        case .env: return "Environment"
        case .binary: return "Binary"
        }
    }
}
