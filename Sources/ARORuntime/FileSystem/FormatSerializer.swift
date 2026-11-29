// FormatSerializer.swift - ARO-0040: Format-Aware File I/O
// Serialization of ARO values to various file formats

import Foundation

/// Serializes ARO values to string representations based on file format
public struct FormatSerializer: Sendable {

    /// Serialize a value to the specified format
    /// - Parameters:
    ///   - value: The value to serialize
    ///   - format: Target file format
    ///   - variableName: Variable name (used as root element for XML/SQL)
    ///   - options: Optional format-specific options (delimiter, header, quote, encoding)
    /// - Returns: Serialized string representation
    public static func serialize(
        _ value: any Sendable,
        format: FileFormat,
        variableName: String,
        options: [String: any Sendable] = [:]
    ) -> String {
        switch format {
        case .json:
            return serializeJSON(value)
        case .jsonl:
            return serializeJSONL(value)
        case .yaml:
            return serializeYAML(value)
        case .xml:
            return serializeXML(value, rootName: variableName)
        case .toml:
            return serializeTOML(value, tableName: variableName)
        case .csv:
            let delimiter = (options["delimiter"] as? String) ?? ","
            let includeHeader = (options["header"] as? Bool) ?? true
            let quoteChar = (options["quote"] as? String) ?? "\""
            return serializeCSV(value, delimiter: delimiter, includeHeader: includeHeader, quoteChar: quoteChar)
        case .tsv:
            let delimiter = (options["delimiter"] as? String) ?? "\t"
            let includeHeader = (options["header"] as? Bool) ?? true
            let quoteChar = (options["quote"] as? String) ?? "\""
            return serializeCSV(value, delimiter: delimiter, includeHeader: includeHeader, quoteChar: quoteChar)
        case .markdown:
            return serializeMarkdown(value)
        case .html:
            return serializeHTML(value)
        case .text:
            return serializeText(value)
        case .sql:
            return serializeSQL(value, tableName: variableName)
        case .log:
            return serializeLog(value)
        case .env:
            return serializeEnv(value)
        case .binary:
            // Binary format: convert to string representation
            if let str = value as? String {
                return str
            }
            return String(describing: value)
        }
    }


    /// Compact JSON for a payload holding an exact `Currency` amount
    /// (GitLab #906).
    ///
    /// `JSONSerialization` cannot carry one, and widening it to `Double`
    /// first loses exactly the precision the format exists to keep. This is
    /// the same writer the `.json` file path uses, so an amount is spelled
    /// identically whether it leaves over HTTP or into a file.
    public static func serializeExactJSON(_ value: Any) -> String {
        writeJSON(convertAnyToJSONSerializable(value), pretty: false)
    }

    // MARK: - Number rendering (GitLab #517 follow-up)

    /// Renders a Double the way Swift prints it: the shortest decimal that
    /// round-trips back to the same value.
    ///
    /// `JSONSerialization` on Darwin prints 17 significant digits instead,
    /// so a literal `99.95` was written to JSON as `99.950000000000003`
    /// while the CSV writer — which uses `String(double)` — wrote `99.95`.
    /// The same value was honest in one format and noisy in the other, and
    /// the noise is what a reader sees, since these files are the output of
    /// data pipelines.
    ///
    /// Whole values keep a `.0` so a Double stays distinguishable from an
    /// Int, matching Swift's own printing.
    static func renderDouble(_ value: Double) -> String {
        if value.isNaN { return "null" }        // JSON has no NaN
        if value.isInfinite { return "null" }   // nor infinities
        return String(value)
    }

    /// Serializes a JSON value without going through `JSONSerialization`,
    /// so `renderDouble` decides how numbers look. Key order matches the
    /// `.sortedKeys` option this replaces.
    private static func writeJSON(
        _ value: Any,
        pretty: Bool,
        indent: Int = 0
    ) -> String {
        let pad = pretty ? String(repeating: "  ", count: indent) : ""
        let childPad = pretty ? String(repeating: "  ", count: indent + 1) : ""
        let newline = pretty ? "\n" : ""
        let colon = pretty ? " : " : ":"

        switch value {
        case is NSNull:
            return "null"
        case let number as NSNumber:
            // NSNumber erases Bool/Int/Double, and it must be asked BEFORE
            // the Swift casts below: `NSNumber(1) as? Bool` succeeds, so a
            // bridged integer 1 would otherwise be written as `true`.
            switch numberKind(of: number) {
            case .boolean:
                // A char-coded value outside 0/1 is an Int8, not a Bool —
                // writing `true` for 7 would be a silent corruption.
                let raw = number.intValue
                guard raw == 0 || raw == 1 else { return number.stringValue }
                return raw == 1 ? "true" : "false"
            case .floating: return renderDouble(number.doubleValue)
            case .integer:  return number.stringValue
            }
        case let bool as Bool:
            return bool ? "true" : "false"
        case let int as Int:
            return String(int)
        case let double as Double:
            return renderDouble(double)
        case let float as Float:
            return renderDouble(Double(float))
        case let exact as AROCurrency:
            // GitLab #906. An exact amount is a JSON *number*, written at its
            // own scale. Falling through to the `default` below would quote
            // it, and ARO-0019 §3.2.1 already settled that a rendered string
            // "would print correctly and then quote itself into a JSON data
            // product, which is a different wrong answer".
            return exact.description
        case let str as String:
            return "\"\(escapeJSON(str))\""
        case let array as [Any]:
            if array.isEmpty { return "[]" }
            let items = array.map { childPad + writeJSON($0, pretty: pretty, indent: indent + 1) }
            return "[" + newline + items.joined(separator: "," + newline) + newline + pad + "]"
        case let dict as [String: Any]:
            if dict.isEmpty { return "{}" }
            let items = dict.keys.sorted().map { key in
                childPad + "\"\(escapeJSON(key))\"" + colon
                    + writeJSON(dict[key]!, pretty: pretty, indent: indent + 1)
            }
            return "{" + newline + items.joined(separator: "," + newline) + newline + pad + "}"
        default:
            return "\"\(escapeJSON(String(describing: value)))\""
        }
    }

    private enum NumberKind { case boolean, integer, floating }

    /// Whether an `NSNumber` holds a floating-point value, by the same
    /// `objCType` reading the JSON writer uses (GitLab #908).
    static func isFloatingPoint(_ number: NSNumber) -> Bool {
        numberKind(of: number) == .floating
    }

    /// Which of the three JSON number-ish shapes an `NSNumber` holds.
    ///
    /// `objCType` is the portable answer: `CFBooleanGetTypeID` exists only
    /// on Darwin, and this runtime builds on Linux too. The `"c"`/`"C"`
    /// codes are shared by Bool and Int8 — ARO never stores an Int8, so
    /// reading them as Bool is the right trade here, and it is the only
    /// way `true` survives the round trip through NSNumber at all.
    private static func numberKind(of number: NSNumber) -> NumberKind {
        switch UnicodeScalar(UInt8(number.objCType.pointee)) {
        case "B", "c", "C": return .boolean
        case "f", "d":      return .floating
        default:            return .integer
        }
    }

    // MARK: - JSON Serialization

    private static func serializeJSON(_ value: any Sendable) -> String {
        // Not JSONSerialization: it renders Doubles at 17 significant
        // digits on Darwin (GitLab #517 follow-up), and it rejects an exact
        // `Currency` amount outright (GitLab #906). `writeJSON` handles
        // scalars and containers alike and never throws, so the
        // `isValidJSONObject` gate — which asked a question about a type
        // system this writer no longer uses — is gone. Same shape as
        // `serializeJSONCompact`.
        return writeJSON(convertToJSONSerializable(value), pretty: true)
    }

    /// Build JSON string manually for types that JSONSerialization can't handle
    private static func buildJSONManually(_ value: any Sendable) -> String {
        switch value {
        case let str as String:
            return "\"\(escapeJSON(str))\""
        case let int as Int:
            return String(int)
        case let double as Double:
            return String(double)
        case let exact as AROCurrency:
            // A JSON number, at its own scale (GitLab #906).
            return exact.description
        case let bool as Bool:
            return bool ? "true" : "false"
        case let array as [any Sendable]:
            let elements = array.map { buildJSONManually($0) }
            return "[\(elements.joined(separator: ", "))]"
        case let dict as [String: any Sendable]:
            let pairs = dict.keys.sorted().map { key in
                "\"\(escapeJSON(key))\": \(buildJSONManually(dict[key]!))"
            }
            return "{\(pairs.joined(separator: ", "))}"
        case let dict as [String: Any]:
            let pairs = dict.keys.sorted().map { key in
                "\"\(escapeJSON(key))\": \(buildJSONManuallyAny(dict[key]!))"
            }
            return "{\(pairs.joined(separator: ", "))}"
        case let array as [Any]:
            let elements = array.map { buildJSONManuallyAny($0) }
            return "[\(elements.joined(separator: ", "))]"
        default:
            return "\"\(escapeJSON(String(describing: value)))\""
        }
    }

    /// Build JSON string manually for Any types
    private static func buildJSONManuallyAny(_ value: Any) -> String {
        switch value {
        case let str as String:
            return "\"\(escapeJSON(str))\""
        case let int as Int:
            return String(int)
        case let double as Double:
            return String(double)
        case let exact as AROCurrency:
            return exact.description
        case let bool as Bool:
            return bool ? "true" : "false"
        case let array as [Any]:
            let elements = array.map { buildJSONManuallyAny($0) }
            return "[\(elements.joined(separator: ", "))]"
        case let dict as [String: Any]:
            let pairs = dict.keys.sorted().map { key in
                "\"\(escapeJSON(key))\": \(buildJSONManuallyAny(dict[key]!))"
            }
            return "{\(pairs.joined(separator: ", "))}"
        case let sendable as (any Sendable):
            return buildJSONManually(sendable)
        default:
            return "\"\(escapeJSON(String(describing: value)))\""
        }
    }

    // MARK: - JSONL Serialization (JSON Lines)

    private static func serializeJSONL(_ value: any Sendable) -> String {
        switch value {
        case let array as [any Sendable]:
            // Each array element on its own line as compact JSON
            return array.map { item in
                serializeJSONCompact(item)
            }.joined(separator: "\n")
        default:
            // Single value - output as single line
            return serializeJSONCompact(value)
        }
    }

    private static func serializeJSONCompact(_ value: any Sendable) -> String {
        // A JSONL line may legitimately be a scalar, which
        // `isValidJSONObject` rejects — writeJSON handles both, and it
        // never throws, so the old catch-and-describe fallback is gone.
        return writeJSON(convertToJSONSerializable(value), pretty: false)
    }

    // MARK: - YAML Serialization

    private static func serializeYAML(_ value: any Sendable) -> String {
        return serializeYAMLValue(value, indent: 0)
    }

    private static func serializeYAMLValue(_ value: any Sendable, indent: Int) -> String {
        let indentStr = String(repeating: "  ", count: indent)

        switch value {
        case let str as String:
            return yamlScalar(str)
        case let int as Int:
            return String(int)
        case let double as Double:
            return String(double)
        case let exact as AROCurrency:
            // A YAML number, at its own scale (GitLab #906).
            return exact.description
        case let bool as Bool:
            return bool ? "true" : "false"
        case let array as [any Sendable]:
            if array.isEmpty { return "[]" }
            return array.map { item in
                let itemYaml = serializeYAMLValue(item, indent: indent + 1)
                if item is [String: any Sendable] {
                    // Object in array - format with proper indentation
                    let lines = itemYaml.split(separator: "\n", omittingEmptySubsequences: false)
                    if let first = lines.first {
                        // Trim leading whitespace from first line since it follows "- "
                        let trimmedFirst = String(first).trimmingCharacters(in: .whitespaces)
                        let rest = lines.dropFirst().map { String($0) }.joined(separator: "\n")
                        return indentStr + "- " + trimmedFirst + (rest.isEmpty ? "" : "\n" + rest)
                    }
                }
                return indentStr + "- " + itemYaml
            }.joined(separator: "\n")
        case let dict as [String: any Sendable]:
            if dict.isEmpty { return "{}" }
            return dict.keys.sorted().map { key in
                let val = dict[key]!
                let valYaml = serializeYAMLValue(val, indent: indent + 1)
                if val is [any Sendable] || val is [String: any Sendable] {
                    return indentStr + key + ":\n" + valYaml
                }
                return indentStr + key + ": " + valYaml
            }.joined(separator: "\n")
        default:
            return String(describing: value)
        }
    }

    /// A YAML scalar that reads back as exactly this string.
    ///
    /// A string containing `:` or `#` used to be emitted as a literal block
    /// scalar (`|`). That is valid YAML, but the block form *implies* a
    /// trailing newline — clip chomping — so every such value came back one
    /// `\n` longer than it went out. A writable `.store` file therefore grew
    /// a newline on every string on every restart: `url: http://a` became
    /// `url: |\n    http://a`, which reloads as `"http://a\n"`, gets written
    /// as a block again, and so on (GitLab #582).
    ///
    /// Double-quoted style has no chomping semantics and round-trips exactly,
    /// and `FormatDeserializer.unescapeDoubleQuotedYAML` already reads the
    /// escapes. A newline stays a newline because it is written `\n`, not as
    /// an actual line break.
    ///
    /// Plain style is kept where it is unambiguous, so a hand-seeded store
    /// stays as readable as the author wrote it.
    static func yamlScalar(_ str: String) -> String {
        guard needsQuoting(str) else { return str }

        var out = "\""
        for ch in str.unicodeScalars {
            switch ch {
            case "\\": out += "\\\\"
            case "\"":  out += "\\\""
            case "\n":  out += "\\n"
            case "\t":  out += "\\t"
            case "\r":  out += "\\r"
            default:
                if ch.value < 0x20 {
                    out += String(format: "\\x%02x", ch.value)
                } else {
                    out.unicodeScalars.append(ch)
                }
            }
        }
        return out + "\""
    }

    /// Whether a plain (unquoted) YAML scalar would read back as something
    /// other than this string.
    private static func needsQuoting(_ str: String) -> Bool {
        if str.isEmpty { return true }

        // Leading/trailing space is stripped by every plain-scalar reader.
        if str != str.trimmingCharacters(in: .whitespaces) { return true }

        // Anything a reader would take for structure, a comment, or a
        // different type.
        if str.rangeOfCharacter(from: CharacterSet(charactersIn: ":#\n\r\t")) != nil { return true }
        if let first = str.first,
           "-?:,[]{}#&*!|>'\"%@`".contains(first) { return true }

        // A string that would come back as a number, a bool or null.
        if Int(str) != nil || Double(str) != nil { return true }
        let lower = str.lowercased()
        if ["true", "false", "null", "~", "yes", "no", "on", "off"].contains(lower) { return true }

        return false
    }

    // MARK: - XML Serialization

    private static func serializeXML(_ value: any Sendable, rootName: String) -> String {
        var result = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        result += serializeXMLElement(value, name: rootName, indent: 0)
        return result
    }

    private static func serializeXMLElement(_ value: any Sendable, name: String, indent: Int) -> String {
        let indentStr = String(repeating: "  ", count: indent)

        switch value {
        case let str as String:
            return indentStr + "<\(name)>\(escapeXML(str))</\(name)>"
        case let int as Int:
            return indentStr + "<\(name)>\(int)</\(name)>"
        case let double as Double:
            return indentStr + "<\(name)>\(double)</\(name)>"
        case let bool as Bool:
            return indentStr + "<\(name)>\(bool)</\(name)>"
        case let array as [any Sendable]:
            var lines: [String] = []
            lines.append(indentStr + "<\(name)>")
            for item in array {
                lines.append(serializeXMLElement(item, name: "item", indent: indent + 1))
            }
            lines.append(indentStr + "</\(name)>")
            return lines.joined(separator: "\n")
        case let dict as [String: any Sendable]:
            var lines: [String] = []
            lines.append(indentStr + "<\(name)>")
            for key in dict.keys.sorted() {
                lines.append(serializeXMLElement(dict[key]!, name: key, indent: indent + 1))
            }
            lines.append(indentStr + "</\(name)>")
            return lines.joined(separator: "\n")
        default:
            return indentStr + "<\(name)>\(escapeXML(String(describing: value)))</\(name)>"
        }
    }

    // MARK: - TOML Serialization

    private static func serializeTOML(_ value: any Sendable, tableName: String) -> String {
        switch value {
        case let array as [any Sendable]:
            // Array of objects -> array of tables
            return array.compactMap { item -> String? in
                guard let dict = item as? [String: any Sendable] else { return nil }
                var lines = ["[[\(tableName)]]"]
                for key in dict.keys.sorted() {
                    lines.append(serializeTOMLKeyValue(key: key, value: dict[key]!))
                }
                return lines.joined(separator: "\n")
            }.joined(separator: "\n\n")
        case let dict as [String: any Sendable]:
            // Single object -> key-value pairs
            return dict.keys.sorted().map { key in
                serializeTOMLKeyValue(key: key, value: dict[key]!)
            }.joined(separator: "\n")
        default:
            return String(describing: value)
        }
    }

    private static func serializeTOMLKeyValue(key: String, value: any Sendable) -> String {
        switch value {
        case let str as String:
            return "\(key) = \"\(escapeTOML(str))\""
        case let int as Int:
            return "\(key) = \(int)"
        case let double as Double:
            return "\(key) = \(double)"
        case let bool as Bool:
            return "\(key) = \(bool)"
        case let array as [any Sendable]:
            let items = array.map { serializeTOMLValue($0) }.joined(separator: ", ")
            return "\(key) = [\(items)]"
        case let dict as [String: any Sendable]:
            let items = dict.keys.sorted().map { k in
                "\(k) = \(serializeTOMLValue(dict[k]!))"
            }.joined(separator: ", ")
            return "\(key) = { \(items) }"
        default:
            return "\(key) = \"\(String(describing: value))\""
        }
    }

    private static func serializeTOMLValue(_ value: any Sendable) -> String {
        switch value {
        case let str as String:
            return "\"\(escapeTOML(str))\""
        case let int as Int:
            return String(int)
        case let double as Double:
            return String(double)
        case let bool as Bool:
            return String(bool)
        default:
            return "\"\(String(describing: value))\""
        }
    }

    // MARK: - CSV/TSV Serialization

    private static func serializeCSV(
        _ value: any Sendable,
        delimiter: String,
        includeHeader: Bool = true,
        quoteChar: String = "\""
    ) -> String {
        switch value {
        case let array as [any Sendable]:
            guard let firstDict = array.first as? [String: any Sendable] else {
                // Not array of objects - serialize as single column
                return array.map { escapeCSV(String(describing: $0), delimiter: delimiter, quoteChar: quoteChar) }
                    .joined(separator: "\n")
            }
            // Array of objects - header row + data rows
            let headers = firstDict.keys.sorted()
            var lines: [String] = []
            if includeHeader {
                lines.append(headers.map { escapeCSV($0, delimiter: delimiter, quoteChar: quoteChar) }.joined(separator: delimiter))
            }
            for item in array {
                if let dict = item as? [String: any Sendable] {
                    let row = headers.map { key -> String in
                        if let val = dict[key] {
                            return escapeCSV(stringValue(val), delimiter: delimiter, quoteChar: quoteChar)
                        }
                        return ""
                    }
                    lines.append(row.joined(separator: delimiter))
                }
            }
            return lines.joined(separator: "\n")
        case let dict as [String: any Sendable]:
            // Single object - key,value format
            var lines: [String] = []
            if includeHeader {
                lines.append("key\(delimiter)value")
            }
            for key in dict.keys.sorted() {
                let val = escapeCSV(stringValue(dict[key]!), delimiter: delimiter, quoteChar: quoteChar)
                lines.append("\(escapeCSV(key, delimiter: delimiter, quoteChar: quoteChar))\(delimiter)\(val)")
            }
            return lines.joined(separator: "\n")
        default:
            return String(describing: value)
        }
    }

    // MARK: - Markdown Serialization

    private static func serializeMarkdown(_ value: any Sendable) -> String {
        switch value {
        case let array as [any Sendable]:
            guard let firstDict = array.first as? [String: any Sendable] else {
                // Not array of objects - simple list
                return array.map { "- \(String(describing: $0))" }.joined(separator: "\n")
            }
            // Array of objects - table
            let headers = firstDict.keys.sorted()
            var lines: [String] = []
            lines.append("| " + headers.joined(separator: " | ") + " |")
            lines.append("|" + headers.map { _ in "---" }.joined(separator: "|") + "|")
            for item in array {
                if let dict = item as? [String: any Sendable] {
                    let row = headers.map { key -> String in
                        if let val = dict[key] {
                            return escapeMarkdown(stringValue(val))
                        }
                        return ""
                    }
                    lines.append("| " + row.joined(separator: " | ") + " |")
                }
            }
            return lines.joined(separator: "\n")
        case let dict as [String: any Sendable]:
            // Single object - key-value table
            var lines: [String] = []
            lines.append("| Key | Value |")
            lines.append("|-----|-------|")
            for key in dict.keys.sorted() {
                let val = escapeMarkdown(stringValue(dict[key]!))
                lines.append("| \(key) | \(val) |")
            }
            return lines.joined(separator: "\n")
        default:
            return String(describing: value)
        }
    }

    // MARK: - HTML Serialization

    private static func serializeHTML(_ value: any Sendable) -> String {
        switch value {
        case let array as [any Sendable]:
            guard let firstDict = array.first as? [String: any Sendable] else {
                // Not array of objects - simple list
                return "<ul>\n" + array.map { "  <li>\(escapeHTML(String(describing: $0)))</li>" }
                    .joined(separator: "\n") + "\n</ul>"
            }
            // Array of objects - table
            let headers = firstDict.keys.sorted()
            var lines: [String] = []
            lines.append("<table>")
            lines.append("  <thead>")
            lines.append("    <tr>" + headers.map { "<th>\(escapeHTML($0))</th>" }.joined() + "</tr>")
            lines.append("  </thead>")
            lines.append("  <tbody>")
            for item in array {
                if let dict = item as? [String: any Sendable] {
                    let cells = headers.map { key -> String in
                        if let val = dict[key] {
                            return "<td>\(escapeHTML(stringValue(val)))</td>"
                        }
                        return "<td></td>"
                    }
                    lines.append("    <tr>" + cells.joined() + "</tr>")
                }
            }
            lines.append("  </tbody>")
            lines.append("</table>")
            return lines.joined(separator: "\n")
        case let dict as [String: any Sendable]:
            // Single object - key-value table
            var lines: [String] = []
            lines.append("<table>")
            lines.append("  <thead>")
            lines.append("    <tr><th>Key</th><th>Value</th></tr>")
            lines.append("  </thead>")
            lines.append("  <tbody>")
            for key in dict.keys.sorted() {
                let val = escapeHTML(stringValue(dict[key]!))
                lines.append("    <tr><td>\(escapeHTML(key))</td><td>\(val)</td></tr>")
            }
            lines.append("  </tbody>")
            lines.append("</table>")
            return lines.joined(separator: "\n")
        default:
            return escapeHTML(String(describing: value))
        }
    }

    // MARK: - Plain Text Serialization

    private static func serializeText(_ value: any Sendable) -> String {
        return serializeTextValue(value, prefix: "")
    }

    private static func serializeTextValue(_ value: any Sendable, prefix: String) -> String {
        switch value {
        case let str as String:
            return str
        case let int as Int:
            return String(int)
        case let double as Double:
            return String(double)
        case let bool as Bool:
            return String(bool)
        case let array as [any Sendable]:
            return array.enumerated().map { index, item in
                let itemPrefix = prefix.isEmpty ? "[\(index)]" : "\(prefix)[\(index)]"
                if let dict = item as? [String: any Sendable] {
                    return dict.keys.sorted().map { key in
                        "\(itemPrefix).\(key)=\(stringValue(dict[key]!))"
                    }.joined(separator: "\n")
                }
                return "\(itemPrefix)=\(stringValue(item))"
            }.joined(separator: "\n")
        case let dict as [String: any Sendable]:
            return dict.keys.sorted().map { key in
                let val = dict[key]!
                let keyPath = prefix.isEmpty ? key : "\(prefix).\(key)"
                if let nestedDict = val as? [String: any Sendable] {
                    return serializeTextValue(nestedDict, prefix: keyPath)
                }
                return "\(keyPath)=\(stringValue(val))"
            }.joined(separator: "\n")
        default:
            return String(describing: value)
        }
    }

    // MARK: - SQL Serialization

    private static func serializeSQL(_ value: any Sendable, tableName: String) -> String {
        switch value {
        case let array as [any Sendable]:
            return array.compactMap { item -> String? in
                guard let dict = item as? [String: any Sendable] else { return nil }
                return serializeSQLInsert(dict, tableName: tableName)
            }.joined(separator: "\n")
        case let dict as [String: any Sendable]:
            return serializeSQLInsert(dict, tableName: tableName)
        default:
            return "-- Cannot serialize non-object value to SQL"
        }
    }

    private static func serializeSQLInsert(_ dict: [String: any Sendable], tableName: String) -> String {
        let columns = dict.keys.sorted()
        let columnList = columns.joined(separator: ", ")
        let values = columns.map { key -> String in
            let val = dict[key]!
            return serializeSQLValue(val)
        }
        let valueList = values.joined(separator: ", ")
        return "INSERT INTO \(tableName) (\(columnList)) VALUES (\(valueList));"
    }

    private static func serializeSQLValue(_ value: any Sendable) -> String {
        switch value {
        case let str as String:
            return "'\(escapeSQL(str))'"
        case let int as Int:
            return String(int)
        case let double as Double:
            return String(double)
        case let bool as Bool:
            return bool ? "TRUE" : "FALSE"
        case is NSNull:
            return "NULL"
        default:
            return "'\(escapeSQL(String(describing: value)))'"
        }
    }

    // MARK: - Log Serialization

    private static func serializeLog(_ value: any Sendable) -> String {
        let timestamp = AROISO8601.string(from: Date())

        switch value {
        case let array as [any Sendable]:
            // Multiple log entries - each gets its own timestamp
            return array.map { entry in
                let message = logStringValue(entry)
                return "\(timestamp): \(message)"
            }.joined(separator: "\n")
        case let array as [Any]:
            return array.map { entry in
                let message = logStringValueAny(entry)
                return "\(timestamp): \(message)"
            }.joined(separator: "\n")
        case let str as String:
            return "\(timestamp): \(str)"
        case let dict as [String: any Sendable]:
            return "\(timestamp): \(buildJSONManually(dict))"
        case let dict as [String: Any]:
            return "\(timestamp): \(buildJSONManuallyAny(dict))"
        default:
            return "\(timestamp): \(String(describing: value))"
        }
    }

    private static func logStringValue(_ value: any Sendable) -> String {
        switch value {
        case let str as String:
            return str
        case let dict as [String: any Sendable]:
            return buildJSONManually(dict)
        case let array as [any Sendable]:
            return buildJSONManually(array)
        default:
            return String(describing: value)
        }
    }

    private static func logStringValueAny(_ value: Any) -> String {
        switch value {
        case let str as String:
            return str
        case let dict as [String: Any]:
            return buildJSONManuallyAny(dict)
        case let array as [Any]:
            return buildJSONManuallyAny(array)
        default:
            return String(describing: value)
        }
    }

    // MARK: - Environment File Serialization

    private static func serializeEnv(_ value: any Sendable) -> String {
        var lines: [String] = []
        flattenToEnv(value, prefix: "", into: &lines)
        return lines.sorted().joined(separator: "\n")
    }

    private static func flattenToEnv(
        _ value: any Sendable,
        prefix: String,
        into lines: inout [String]
    ) {
        switch value {
        case let dict as [String: any Sendable]:
            for key in dict.keys.sorted() {
                let envKey = prefix.isEmpty ? key : "\(prefix)_\(key)"
                flattenToEnv(dict[key]!, prefix: envKey, into: &lines)
            }
        case let dict as [String: Any]:
            for key in dict.keys.sorted() {
                let envKey = prefix.isEmpty ? key : "\(prefix)_\(key)"
                flattenToEnvAny(dict[key]!, prefix: envKey, into: &lines)
            }
        case let str as String:
            lines.append("\(prefix.uppercased())=\(str)")
        case let int as Int:
            lines.append("\(prefix.uppercased())=\(int)")
        case let double as Double:
            lines.append("\(prefix.uppercased())=\(double)")
        case let bool as Bool:
            lines.append("\(prefix.uppercased())=\(bool)")
        case let array as [any Sendable]:
            // Flatten arrays with numeric indices
            for (index, item) in array.enumerated() {
                let envKey = prefix.isEmpty ? "\(index)" : "\(prefix)_\(index)"
                flattenToEnv(item, prefix: envKey, into: &lines)
            }
        default:
            lines.append("\(prefix.uppercased())=\(String(describing: value))")
        }
    }

    private static func flattenToEnvAny(
        _ value: Any,
        prefix: String,
        into lines: inout [String]
    ) {
        switch value {
        case let dict as [String: Any]:
            for key in dict.keys.sorted() {
                let envKey = prefix.isEmpty ? key : "\(prefix)_\(key)"
                flattenToEnvAny(dict[key]!, prefix: envKey, into: &lines)
            }
        case let sendable as (any Sendable):
            flattenToEnv(sendable, prefix: prefix, into: &lines)
        default:
            lines.append("\(prefix.uppercased())=\(String(describing: value))")
        }
    }

    // MARK: - Helper Methods

    private static func convertToJSONSerializable(_ value: any Sendable) -> Any {
        switch value {
        case let str as String:
            return str
        // Bool BEFORE Int: a value read back from JSON is an NSNumber, and
        // `NSNumber(true) as? Int` succeeds — so testing Int first turned
        // every boolean into 1/0 on the way back out.
        case let bool as Bool:
            return bool
        case let int as Int:
            return int
        case let double as Double:
            return double
        case let exact as AROCurrency:
            // Passed through rather than widened to Double: `writeJSON` knows
            // how to spell it exactly, and `Double(7.20)` does not
            // (GitLab #906).
            return exact
        case let array as [any Sendable]:
            return array.map { convertToJSONSerializable($0) }
        case let dict as [String: any Sendable]:
            var result: [String: Any] = [:]
            for (key, val) in dict {
                result[key] = convertToJSONSerializable(val)
            }
            return result
        case let dict as [String: Any]:
            // Handle [String: Any] dictionaries from the runtime
            var result: [String: Any] = [:]
            for (key, val) in dict {
                result[key] = convertAnyToJSONSerializable(val)
            }
            return result
        case let array as [Any]:
            // Handle [Any] arrays from the runtime
            return array.map { convertAnyToJSONSerializable($0) }
        default:
            return String(describing: value)
        }
    }

    /// Convert Any type to JSON-serializable (for runtime values)
    private static func convertAnyToJSONSerializable(_ value: Any) -> Any {
        switch value {
        case let str as String:
            return str
        case let bool as Bool:   // before Int — see convertToJSONSerializable
            return bool
        case let int as Int:
            return int
        case let double as Double:
            return double
        case let exact as AROCurrency:
            return exact
        case let array as [Any]:
            return array.map { convertAnyToJSONSerializable($0) }
        case let dict as [String: Any]:
            var result: [String: Any] = [:]
            for (key, val) in dict {
                result[key] = convertAnyToJSONSerializable(val)
            }
            return result
        case let sendable as (any Sendable):
            return convertToJSONSerializable(sendable)
        default:
            return String(describing: value)
        }
    }

    private static func stringValue(_ value: any Sendable) -> String {
        switch value {
        case let str as String:
            return str
        case let int as Int:
            return String(int)
        case let double as Double:
            return String(double)
        case let exact as AROCurrency:
            // The exact decimal spelling, unquoted — this is the CSV cell a
            // gold-layer data product ships, and the one GitLab #517 found
            // reading `99.94999999999999` (GitLab #906).
            return exact.description
        case let bool as Bool:
            return String(bool)
        default:
            return String(describing: value)
        }
    }

    // MARK: - Escape Functions

    // MARK: - Single-pass escape functions (O(n) instead of O(n*m))

    private static func escapeJSON(_ str: String) -> String {
        var result = ""
        result.reserveCapacity(str.count + str.count / 8)
        for char in str {
            switch char {
            case "\\": result += "\\\\"
            case "\"": result += "\\\""
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:   result.append(char)
            }
        }
        return result
    }

    private static func escapeXML(_ str: String) -> String {
        var result = ""
        result.reserveCapacity(str.count + str.count / 4)
        for char in str {
            switch char {
            case "&":  result += "&amp;"
            case "<":  result += "&lt;"
            case ">":  result += "&gt;"
            case "\"": result += "&quot;"
            case "'":  result += "&apos;"
            default:   result.append(char)
            }
        }
        return result
    }

    private static func escapeTOML(_ str: String) -> String {
        var result = ""
        result.reserveCapacity(str.count + str.count / 8)
        for char in str {
            switch char {
            case "\\": result += "\\\\"
            case "\"": result += "\\\""
            case "\n": result += "\\n"
            case "\t": result += "\\t"
            default:   result.append(char)
            }
        }
        return result
    }

    private static func escapeCSV(_ str: String, delimiter: String, quoteChar: String = "\"") -> String {
        let quoteCharacter = quoteChar.first ?? "\""
        let delimCharacter = delimiter.first
        var needsQuoting = false
        for char in str {
            if char == quoteCharacter || char == delimCharacter || char == "\n" {
                needsQuoting = true
                break
            }
        }
        guard needsQuoting else { return str }
        var result = ""
        result.reserveCapacity(str.count + 4)
        result.append(quoteCharacter)
        for char in str {
            if char == quoteCharacter {
                result.append(quoteCharacter)
            }
            result.append(char)
        }
        result.append(quoteCharacter)
        return result
    }

    private static func escapeMarkdown(_ str: String) -> String {
        var result = ""
        result.reserveCapacity(str.count)
        for char in str {
            switch char {
            case "|":  result += "\\|"
            case "\n": result += " "
            default:   result.append(char)
            }
        }
        return result
    }

    private static func escapeHTML(_ str: String) -> String {
        var result = ""
        result.reserveCapacity(str.count + str.count / 4)
        for char in str {
            switch char {
            case "&":  result += "&amp;"
            case "<":  result += "&lt;"
            case ">":  result += "&gt;"
            case "\"": result += "&quot;"
            default:   result.append(char)
            }
        }
        return result
    }

    private static func escapeSQL(_ str: String) -> String {
        var result = ""
        result.reserveCapacity(str.count + str.count / 8)
        for char in str {
            if char == "'" {
                result += "''"
            } else {
                result.append(char)
            }
        }
        return result
    }
}
