// ============================================================
// ExtractAction.swift
// ARO Runtime - Extract Action Implementation
// ============================================================

import Foundation
import AROParser


/// Extracts a value from a source object
///
/// The Extract action is a REQUEST action that pulls data from an external
/// or internal source. It supports:
/// - Simple variable extraction: `<Extract> the <user> from the <request>`
/// - Nested property access: `<Extract> the <id> from the <user: profile>`
/// - Array indexing (via specifiers): `<Extract> the <first> from the <items: 0>`
///
/// ## Example
/// ```
/// <Extract> the <user: identifier> from the <incoming-request: parameters>.
/// ```
public struct ExtractAction: SynchronousAction {
    public static let role: ActionRole = .request
    /// `parse` moved to `ParseDispatchAction` (GitLab #521): the verb was
    /// registered by three actions and won by registration order.
    public static let verbs: Set<String> = ["extract", "get"]
    public static let validPrepositions: Set<Preposition> = [.from, .via]

    public init() {}

    public func executeSynchronously(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) throws -> any Sendable {
        try validatePreposition(object.preposition)

        // Handle environment variable extraction: <env: VAR_NAME>
        //
        // An unset variable took the empty string, and there was no way to
        // say what it should be instead — so every reader wrote
        // `when <x> == ""` and the books taught that as the idiom
        // (GitLab #830 item 1). `default` now answers it:
        //
        //     Extract the <port> from the <env: PORT> default "8080".
        //
        // Only an *unset* variable takes the default. `PORT=` sets it to
        // the empty string, and that is a value somebody wrote — the same
        // rule the `default` operator follows for `false`, `0` and `""`
        // (GitLab #547). Without a default the old empty string stands, so
        // nothing that worked before reads differently now.
        if object.base == "env", let varName = object.specifiers.first {
            if let value = ProcessInfo.processInfo.environment[varName] {
                return value
            }
            if let defaultVal = context.resolveAny("_default_value_") {
                return defaultVal
            }
            return ""
        }

        // ARO-0047: Handle command-line parameter extraction: <parameter: NAME>
        if object.base == "parameter" {
            if let paramName = object.specifiers.first {
                // Extract specific parameter
                guard let value = context.container.parameterStorage.get(paramName) else {
                    // Same clause, same meaning: an absent parameter takes
                    // the default rather than failing the statement
                    // (GitLab #830 item 1). Without one it still throws —
                    // a required parameter that was not passed is an error,
                    // not an empty string.
                    if let defaultVal = context.resolveAny("_default_value_") {
                        return defaultVal
                    }
                    throw ActionError.undefinedVariable("parameter:\(paramName)")
                }
                return value
            } else {
                // Return all parameters as a dictionary
                return context.container.parameterStorage.getAll()
            }
        }

        // Get source object
        guard let source = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // An unread request body (GitLab #477). Extracting the body itself is
        // a rebinding — it moves the stream to another name and reads nothing.
        // Extracting something *inside* it needs the body to exist as a value,
        // which is a materialization and has to happen asynchronously.
        if source is any UnreadBody {
            if object.specifiers.isEmpty { return source }
            throw NeedsAsyncExecution()
        }
        if let dictionary = source as? [String: any Sendable],
           let first = object.specifiers.first,
           dictionary[first] is any UnreadBody {
            if object.specifiers.count == 1 { return dictionary[first]! }
            throw NeedsAsyncExecution()
        }

        // First, apply any object specifiers for nested property access
        var resolvedSource = source
        if !object.specifiers.isEmpty {
            do {
                resolvedSource = try extractValue(from: source, path: object.specifiers)
            } catch let error as ActionError {
                // An UNSET setting on a Configure-written category answers
                // nil (ARO-0035 §3.2) — configuration is optional by
                // definition; the `when <x> = nil` idiom needs a value to
                // compare. Data records keep the happy-path error
                // (GitLab #506).
                if case .propertyNotFound = error,
                   contextIsConfigured(context, category: object.base) {
                    // NullValue is what the expression evaluator's
                    // `= nil` / `!= nil` comparisons recognise.
                    return NullValue.null
                }
                throw error
            }
        } else if let stringSource = source as? String {
            // If source is a string containing JSON, parse it
            if let parsed = parseJSONString(stringSource) {
                resolvedSource = parsed
            }
        }

        // ARO-0041 §7: timezone conversion, ahead of schema detection because
        // a zone name looks like a schema name to it — `UTC` is uppercase and
        // not a property, so `Extract the <utc: UTC> from <date>.` was routed
        // to schema validation and failed there (GitLab #865).
        if let converted = try Self.timezoneConversion(
            result: result, source: resolvedSource, context: context) {
            return converted
        }

        // ARO-0046: Check for schema qualifier for typed event extraction
        // PascalCase qualifiers (e.g., ExtractLinksEvent) trigger schema validation
        if let schemaName = detectSchemaQualifier(result.specifiers) {
            // Debug: Check if schema registry is available
            guard let registry = context.schemaRegistry else {
                // Schema qualifier detected but no registry available
                // This is a configuration error - the openapi.yaml should define schemas
                throw SchemaValidationError.schemaNotFound(
                    schemaName: schemaName,
                    availableSchemas: ["(schema registry not available - ensure openapi.yaml is present)"]
                )
            }

            if let schema = registry.schema(named: schemaName) {
                // Validate and coerce the resolved source against the schema
                let validated = try SchemaBinding.validateAgainstSchema(
                    value: resolvedSource,
                    schemaName: schemaName,
                    schema: schema,
                    components: registry.components
                )
                return validated
            } else {
                // Schema not found - provide helpful error
                throw SchemaValidationError.schemaNotFound(
                    schemaName: schemaName,
                    availableSchemas: registry.schemaNames
                )
            }
        }

        // ARO-0038: Check result specifiers for list element access
        if let array = resolvedSource as? [any Sendable],
           let specifier = result.specifiers.first {
            let extracted = try extractFromList(array, specifier: specifier)
            return extracted
        }

        // Extract from dictionary using result specifier as key
        // Example: <Extract> the <message-text: message> from the <body>.
        // When body is already a parsed dictionary, uses "message" as key
        if let specifier = result.specifiers.first,
           let dict = resolvedSource as? [String: any Sendable],
           let value = dict[specifier] {
            return value
        }

        // Use result specifier to extract from string (form data, JSON, etc.)
        // Example: <Extract> the <message-text: message> from the <body>.
        // Uses "message" as the key to extract from body string
        if let specifier = result.specifiers.first,
           let stringSource = resolvedSource as? String {
            if let value = extractFromString(stringSource, key: specifier) {
                return value
            }
        }

        // ARO-0041: Check result specifiers for property extraction on Extractable types
        // (ARODate, ARODateRange, ARORecurrence, DateDistance).
        // Syntax: <Extract> the <vacation-days: days> from <vacation>.
        if let specifier = result.specifiers.first,
           let extractable = resolvedSource as? any Extractable,
           let value = extractable.property(specifier) {
            return value
        }

        return resolvedSource
    }


    // MARK: - Timezone conversion (ARO-0041 §7, GitLab #865)

    /// `Extract the <local: timezone> from <date> with "Europe/Berlin".`
    /// `Extract the <berlin: "Europe/Berlin"> from <date>.`
    ///
    /// Returns the converted date, or `nil` when the statement is not a
    /// conversion — in which case the caller falls through to the ordinary
    /// property lookup.
    ///
    /// The instant never moves. Only its rendering does, so two dates in
    /// different zones still compare as the two moments they are: a comparison
    /// between instants means the same thing whatever zone each is written in.
    static func timezoneConversion(
        result: ResultDescriptor,
        source: any Sendable,
        context: ExecutionContext
    ) throws -> (any Sendable)? {
        guard let date = source as? ARODate,
              let specifier = result.specifiers.first else { return nil }

        // Form 1: `<r: timezone>` with the zone in the `with` clause.
        if specifier.lowercased() == "timezone" {
            guard let raw = context.resolveAny("_with_") ?? context.resolveAny("_literal_") else {
                // No zone asked for — this is a read of the date's own zone.
                return nil
            }
            let name = raw as? String ?? String(describing: raw)
            guard let zone = ARODate.resolveTimezone(name) else {
                throw ActionError.invalidInput(
                    "Extract the <\(result.base): timezone>: an IANA zone like "
                    + "\"Europe/Berlin\", \"UTC\", \"local\", or a UTC offset like \"+02:00\"",
                    received: name)
            }
            return date.converted(to: zone)
        }

        // Form 2: the zone as the qualifier itself — `<utc: UTC>`,
        // `<berlin: "Europe/Berlin">`. Only a specifier that is unambiguously
        // a zone qualifies: every readable property name is rejected first, so
        // `<d: day>` stays a property read.
        if date.property(specifier) == nil, let zone = ARODate.resolveTimezone(specifier) {
            return date.converted(to: zone)
        }

        return nil
    }

    // MARK: - ARO-0046: Schema Qualifier Detection

    /// Detects if a specifier is a schema name vs property/element specifier
    ///
    /// Schema names are PascalCase (e.g., ExtractLinksEvent, UserData).
    /// Property specifiers are lowercase or kebab-case (e.g., html, user-id).
    /// Element specifiers are reserved words (first, last) or numeric.
    ///
    /// - Parameter specifiers: The result specifiers to check
    /// - Returns: The schema name if detected, nil otherwise
    private func detectSchemaQualifier(_ specifiers: [String]) -> String? {
        guard let first = specifiers.first else { return nil }

        // Reserved element specifiers - never schema names
        let reserved = ["first", "last", "length", "count", "days", "year", "month",
                        "day", "hour", "minute", "second", "weekday", "timezone",
                        "start", "end", "pattern", "next", "all", "years", "months",
                        "hours", "minutes", "seconds", "as string"]
        if reserved.contains(first.lowercased()) { return nil }

        // Numeric index - never a schema name
        if Int(first) != nil { return nil }

        // Range pattern (3-5) - never a schema name
        if first.contains("-") && first.split(separator: "-").allSatisfy({ Int($0) != nil }) {
            return nil
        }

        // Pick pattern (3,5,7) - never a schema name
        if first.contains(",") { return nil }

        // PascalCase check: starts with uppercase letter
        guard let firstChar = first.first, firstChar.isUppercase else {
            return nil
        }

        // Additional check: must contain only letters and numbers (no hyphens/underscores)
        // This distinguishes PascalCase schema names from OTHER-FORMAT names
        if first.allSatisfy({ $0.isLetter || $0.isNumber }) {
            return first
        }

        return nil
    }

    // MARK: - ARO-0038: List Element Access

    /// Extracts element(s) from a list using specifier patterns
    /// Supports: first, last, numeric index, ranges (3-5), picks (3,5,7)
    ///
    /// An index past the end **throws** (GitLab #843). It used to fall
    /// through to the "unknown specifier" branch below and return the
    /// *whole list*, so `Extract the <item: 5> from the <short>.` on a
    /// two-element list bound `[1, 2]` where the reader expected an element,
    /// and the mistake surfaced much later as a type confusion or not at
    /// all. Two proposals described two other behaviours (ARO-0002 §5.7 said
    /// empty string, ARO-0038 §6.1 said nil) and the code did neither.
    ///
    /// Erroring is ARO-0006: the statement is the error message, and the
    /// runtime can name the index and the length. It is also what the
    /// interpreter's subscript form already did, so this is the behaviour
    /// the compiled bridge is brought into line with rather than a third
    /// new one.
    ///
    /// A *non-numeric* specifier still returns the list unchanged — that
    /// path is how `<users: name>`-shaped reads pass through, and it is not
    /// what this issue is about.
    private func extractFromList(_ array: [any Sendable], specifier: String) throws -> any Sendable {
        let spec = specifier.lowercased()

        // Keyword access: first, last
        switch spec {
        case "last":
            return array.last ?? ""
        case "first":
            return array.first ?? ""
        default:
            break
        }

        // Range access: "3-5" = elements from index 3 to 5
        if spec.contains("-"), !spec.hasPrefix("-") {
            if let range = parseRange(spec) {
                return extractRange(from: array, range: range)
            }
        }

        // Pick access: "3,5,7" = elements at specific indices
        if spec.contains(",") {
            let indices = spec.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if !indices.isEmpty {
                return indices.compactMap { idx -> (any Sendable)? in
                    guard idx >= 0, idx < array.count else { return nil }
                    return array[array.count - 1 - idx]
                }
            }
        }

        // Single numeric index (0 = last element, reverse indexing per ARO-0038)
        if let index = Int(spec) {
            guard index >= 0, index < array.count else {
                throw ActionError.indexOutOfBounds(index: index, count: array.count)
            }
            return array[array.count - 1 - index]
        }

        // Unknown specifier - return full array
        return array
    }

    /// Parses a range specifier like "3-5"
    private func parseRange(_ spec: String) -> (start: Int, end: Int)? {
        let parts = spec.split(separator: "-")
        guard parts.count == 2,
              let start = Int(parts[0].trimmingCharacters(in: .whitespaces)),
              let end = Int(parts[1].trimmingCharacters(in: .whitespaces)),
              start >= 0, end >= 0 else { return nil }
        return (start, end)
    }

    /// Extracts a range of elements from an array (reverse indexed)
    private func extractRange(from array: [any Sendable], range: (start: Int, end: Int)) -> [any Sendable] {
        let (start, end) = range
        let minIdx = min(start, end)
        let maxIdx = max(start, end)
        var result: [any Sendable] = []

        for i in minIdx...maxIdx {
            let forwardIdx = array.count - 1 - i
            if forwardIdx >= 0, forwardIdx < array.count {
                result.append(array[forwardIdx])
            }
        }

        return result
    }

    private func extractValue(from source: any Sendable, path: [String]) throws -> any Sendable {
        var current: any Sendable = source

        for key in path {
            current = try extractProperty(from: current, key: key)
        }

        return current
    }

    private func extractProperty(from source: any Sendable, key: String) throws -> any Sendable {
        // Handle ServerStartResult — lets ARO code extract port/type from server startup result.
        if let serverResult = source as? ServerStartResult {
            switch key {
            case "port": return (serverResult.port ?? 8080) as any Sendable
            case "type", "serverType": return serverResult.serverType
            case "success": return serverResult.success
            default: break
            }
        }

        // Handle HTTPServerConfig — lets ARO code extract port/hostname from http-server magic object.
        if let config = source as? HTTPServerConfig {
            if let value = config.property(key) { return value }
        }

        // Handle Contract — lets ARO code extract http-server config from contract magic object.
        if let contract = source as? Contract {
            if let value = contract.property(key) { return value }
        }

        // Handle AROHTTPResult — body, status, headers keys plus body-fallthrough
        // for backwards compatibility (existing key access delegated to body).
        if let httpResult = source as? AROHTTPResult {
            switch key {
            case "body":
                return httpResult.body
            case "status":
                return httpResult.status
            case "headers":
                var dict: [String: any Sendable] = [:]
                for (k, v) in httpResult.headers { dict[k] = v }
                return dict
            default:
                // Backwards compat: unknown keys fall through to body so that
                // existing code like `Extract the <users> from the <response: users>`
                // continues to work without modification.
                return try extractProperty(from: httpResult.body, key: key)
            }
        }

        // Try dictionary access (any Sendable values)
        if let dict = source as? [String: any Sendable], let value = dict[key] {
            return value
        }

        // Try string dictionary access
        if let dict = source as? [String: String], let value = dict[key] {
            return value
        }

        // Try generic dictionary access (handles type-erased dictionaries)
        if let dict = source as? Dictionary<String, Any> {
            if let value = dict[key] {
                // Convert common types, preserving nested structures
                if let str = value as? String {
                    return str
                } else if let num = value as? Int {
                    return num
                } else if let num = value as? Double {
                    return num
                } else if let b = value as? Bool {
                    return b
                } else if let nestedDict = value as? [String: any Sendable] {
                    // Preserve nested dictionaries for further extraction
                    return nestedDict
                } else if let nestedDict = value as? Dictionary<String, Any> {
                    // Convert Dictionary<String, Any> to [String: any Sendable]
                    var result: [String: any Sendable] = [:]
                    for (k, v) in nestedDict {
                        result[k] = convertToSendable(v)
                    }
                    return result
                } else if let arr = value as? [Any] {
                    // Convert arrays
                    return arr.map { convertToSendable($0) }
                }
                return String(describing: value)
            }
        }

        // Try array index access (0 = most recent element)
        if let array = source as? [any Sendable], let index = Int(key), index >= 0, index < array.count {
            return array[array.count - 1 - index]
        }

        // If source is a String, try to parse it as various formats
        if let stringSource = source as? String {
            if let value = extractFromString(stringSource, key: key) {
                return value
            }
        }

        // If source is a LogResult, try to extract from its message
        if let logResult = source as? LogResult {
            // First check if we want a property of LogResult itself
            switch key {
            case "message":
                return logResult.message
            case "target":
                return logResult.target
            default:
                // Try to extract from the message content
                if let value = extractFromString(logResult.message, key: key) {
                    return value
                }
            }
        }

        // If source is Data, try to parse it as various formats
        if let dataSource = source as? Data {
            if let stringSource = String(data: dataSource, encoding: .utf8),
               let value = extractFromString(stringSource, key: key) {
                return value
            }
        }

        #if !os(Windows)
        // Handle SocketPacket properties
        if let packet = source as? SocketPacket {
            switch key {
            case "buffer", "data":
                return packet.buffer
            case "connection", "connectionId":
                return packet.connection
            case "message", "text":
                return String(data: packet.data, encoding: .utf8) ?? ""
            default:
                // Try to parse the packet data as string and extract from it
                if let stringData = String(data: packet.data, encoding: .utf8),
                   let value = extractFromString(stringData, key: key) {
                    return value
                }
            }
        }

        // Handle SocketConnection properties
        if let conn = source as? SocketConnection {
            switch key {
            case "id":
                return conn.id
            case "remoteAddress":
                return conn.remoteAddress
            default:
                break
            }
        }

        // Handle SocketDisconnectInfo properties
        if let info = source as? SocketDisconnectInfo {
            switch key {
            case "connectionId":
                return info.connectionId
            case "reason":
                return info.reason
            default:
                break
            }
        }
        #endif

        // ARO-0041: Handle all Extractable types (ARODate, ARODateRange,
        // ARORecurrence, DateDistance) uniformly via the Extractable protocol.
        // Adding a new property-bearing type only requires an Extractable conformance;
        // no changes here are needed.
        if let extractable = source as? any Extractable,
           let value = extractable.property(key) {
            return value
        }

        // Return original source if key not found but exists
        throw ActionError.propertyNotFound(property: key, on: String(describing: type(of: source)))
    }

    /// Whether `category` was written by Configure in this context chain.
    private func contextIsConfigured(_ context: ExecutionContext, category: String) -> Bool {
        (context as? RuntimeContext)?.isConfigured(category) ?? false
    }

    /// Extract a value from a string that might be JSON, form data, or key-value format
    /// Parse a JSON string into a dictionary or array (for Parse action with no key)
    private func parseJSONString(_ source: String) -> (any Sendable)? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)

        // Asking "is this string JSON?". A parse failure is the answer "no",
        // not an error to report: the caller falls back to the raw string.
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
              let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return nil
        }

        // Handle JSON object
        if let dict = parsed as? [String: Any] {
            return convertJSONDict(dict)
        }

        // Handle JSON array
        if let array = parsed as? [Any] {
            return array.map { convertJSONValue($0) }
        }

        return nil
    }

    /// Convert a JSON dictionary to a Sendable dictionary
    private func convertJSONDict(_ dict: [String: Any]) -> [String: any Sendable] {
        SendableConverter.fromJSONDict(dict)
    }

    /// Convert any value to Sendable (for type-erased dictionaries)
    private func convertToSendable(_ value: Any) -> any Sendable {
        SendableConverter.fromJSON(value)
    }

    private func extractFromString(_ source: String, key: String) -> (any Sendable)? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)

        // Try JSON parsing first (most common for HTTP APIs)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if let jsonValue = extractFromJSON(trimmed, key: key) {
                return jsonValue
            }
        }

        // Try form-urlencoded format: key=value&key2=value2
        if trimmed.contains("=") && !trimmed.contains(":") {
            if let formValue = extractFromFormData(trimmed, key: key) {
                return formValue
            }
        }

        // Try key-value format: "key: value" or "key:value" (socket/text protocols)
        if trimmed.contains(":") {
            if let kvValue = extractFromKeyValue(trimmed, key: key) {
                return kvValue
            }
        }

        // Try simple "key value" format (space-separated)
        if let simpleValue = extractFromSimpleFormat(trimmed, key: key) {
            return simpleValue
        }

        return nil
    }

    /// Extract value from JSON string
    private func extractFromJSON(_ jsonString: String, key: String) -> (any Sendable)? {
        guard let data = jsonString.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return nil
        }

        // Handle JSON object
        if let dict = parsed as? [String: Any], let value = dict[key] {
            return convertJSONValue(value)
        }

        // Handle JSON array with numeric key
        if let array = parsed as? [Any], let index = Int(key), index >= 0, index < array.count {
            return convertJSONValue(array[index])
        }

        return nil
    }

    /// Convert JSON value to Sendable
    private func convertJSONValue(_ value: Any) -> any Sendable {
        SendableConverter.fromJSON(value)
    }

    /// Extract value from form-urlencoded data: key=value&key2=value2
    private func extractFromFormData(_ formData: String, key: String) -> (any Sendable)? {
        let pairs = formData.split(separator: "&")
        for pair in pairs {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                let pairKey = String(parts[0]).trimmingCharacters(in: .whitespaces)
                    .removingPercentEncoding ?? String(parts[0])
                if pairKey == key {
                    let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
                        .removingPercentEncoding ?? String(parts[1])
                    return value
                }
            }
        }
        return nil
    }

    /// Extract value from key-value format: "key: value" or multiline "key: value\nkey2: value2"
    private func extractFromKeyValue(_ kvString: String, key: String) -> (any Sendable)? {
        // Handle multiline key-value
        let lines = kvString.split(whereSeparator: { $0.isNewline })

        for line in lines {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                let lineKey = String(parts[0]).trimmingCharacters(in: .whitespaces)
                if lineKey.lowercased() == key.lowercased() {
                    return String(parts[1]).trimmingCharacters(in: .whitespaces)
                }
            }
        }

        // Try single-line format: "key: value"
        if lines.count == 1 {
            let parts = kvString.split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                let lineKey = String(parts[0]).trimmingCharacters(in: .whitespaces)
                if lineKey.lowercased() == key.lowercased() {
                    return String(parts[1]).trimmingCharacters(in: .whitespaces)
                }
            }
        }

        return nil
    }

    /// Extract value from simple "command value" format (e.g., "say hello")
    private func extractFromSimpleFormat(_ text: String, key: String) -> (any Sendable)? {
        let parts = text.split(separator: " ", maxSplits: 1)
        if parts.count == 2 {
            let command = String(parts[0]).lowercased()
            if command == key.lowercased() {
                return String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    /// Async path for reading inside an unread request body (GitLab #477).
    ///
    /// The synchronous path signals `NeedsAsyncExecution` when a statement
    /// names a field inside a body that has not arrived yet. Reading it is a
    /// materialization: bounded by the route's limit, and reported with the
    /// statement that asked when it doesn't fit.
    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        do {
            return try executeSynchronously(result: result, object: object, context: context)
        } catch is NeedsAsyncExecution {
            try await Self.materializeRequestBody(result: result, object: object, context: context)
            return try executeSynchronously(result: result, object: object, context: context)
        }
    }

    /// Replace the unread body with its value, in place, so the synchronous
    /// path can run again against an ordinary dictionary.
    static func materializeRequestBody(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws {
        let statement = "Extract the <\(result.base)> from the <\(object.fullName)>"

        guard let source = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        if let body = source as? any UnreadBody {
            let value = try await body.materializedValue(statement: statement)
            context.bind(object.base, value: value, allowRebind: true)
            return
        }

        if var dictionary = source as? [String: any Sendable],
           let key = object.specifiers.first,
           let body = dictionary[key] as? any UnreadBody {
            let value = try await body.materializedValue(statement: statement)
            dictionary[key] = value
            context.bind(object.base, value: dictionary, allowRebind: true)
        }
    }
}

/// Retrieves data from a repository
///
/// When the source name ends with `-repository`, the data is retrieved from
/// the RepositoryStorage service, which persists across HTTP requests
/// within the same business activity.
///
/// ## Examples
/// ```
/// <Retrieve> the <messages> from the <message-repository>.
/// <Retrieve> the <message> from the <message-repository: last>.
/// <Retrieve> the <message> from the <message-repository: first>.
/// ```
public struct RetrieveAction: ActionImplementation {
    public static let role: ActionRole = .request
    public static let verbs: Set<String> = ["retrieve", "fetch", "load", "find"]
    public static let validPrepositions: Set<Preposition> = [.from]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // Get repository name
        let repoName = object.base

        // Git: Retrieve the <status> from the <git>.
        // Retrieve the <status> from the <git: "/path/to/repo">.
        // Qualifiers select what to retrieve: status (default), log, branch
        #if !os(Windows)
        if repoName == "git" {
            let git = GitService.shared
            // Same reading as every other Git verb: a literal path, or a
            // variable holding one. `Retrieve` alone took the qualifier
            // literally, so `<git: repo>` opened a directory named `repo`
            // (GitLab #918).
            let repoURL = git.resolveRepoPath(resolveGitQualifier(object, context: context))

            let subcommand = result.specifiers.first?.lowercased()
                ?? result.base.lowercased()

            switch subcommand {
            case "log", "history":
                let limit = (context.resolveAny("_expression_") as? [String: any Sendable])?["limit"] as? Int ?? 10
                let entries = try git.log(limit: limit, in: repoURL)
                let value = entries.map { $0.asDictionary }
                context.bind(result.base, value: value)
                return value
            case "branch":
                let branch = try git.currentBranch(in: repoURL) ?? "detached HEAD"
                context.bind(result.base, value: branch)
                return branch
            default:
                // Default: full status
                let status = try git.status(in: repoURL)
                context.bind(result.base, value: status.asDictionary)
                return status.asDictionary
            }
        }
        #endif

        // Special case: "system" object returns real system-wide metrics
        // Retrieve the <stats> from the <system>.
        // Retrieve the <cpu> from the <system: cpu>.
        if repoName == "system" {
            let metrics = await SystemMetricsService.collect()
            if let specifier = object.specifiers.first {
                let value: any Sendable = metrics[specifier] ?? 0
                context.bind(result.base, value: value)
                return value
            }
            context.bind(result.base, value: metrics)
            return metrics
        }

        // Check if this is a repository (ends with -repository)
        if InMemoryRepositoryStorage.isRepositoryName(repoName) {
            // Check for where clause (bound by FeatureSetExecutor)
            let whereField: String? = context.resolve("_where_field_")
            let whereValue = context.resolveAny("_where_value_")
            let whereOp: String? = context.resolve("_where_op_")
            // Compound and/or condition (GitLab #498): storage only knows
            // field-equals, so retrieve everything and filter here with the
            // same matcher Filter uses.
            var condition: ResolvedWhereCondition? =
                context.resolveAny("_where_tree_") is String
                    ? ResolvedWhereCondition.resolve(from: context)
                    : nil

            // A *single* predicate went straight to `storage.retrieve(where:
            // equals:)` and dropped `_where_op_` on the floor, so
            // `where <qty> > 2` silently matched on equality instead — a
            // clean `aro check`, an `[OK]` exit, and the wrong rows
            // (GitLab #565). The compound branch never had the bug because it
            // goes through `matchesElement`, which honours the operator;
            // hence the asymmetry where adding a second predicate fixed the
            // first one's answer.
            //
            // `is` is the only operator the storage layer can answer, so it
            // keeps the indexed fast path. Everything else — `<`, `<=`, `>`,
            // `>=`, `is not`, `in`, `contains`, `matches`, `before`, `after`
            // (ARO-0018 §2.1) — becomes a one-predicate condition evaluated
            // by the same matcher the `and`/`or` trees use, so a lone
            // predicate and a chained one can no longer disagree.
            let equalityFastPath = whereOp == nil
                || whereOp?.lowercased() == WhereOperator.equal.rawValue
            if condition == nil, !equalityFastPath,
               let field = whereField, let matchValue = whereValue, let op = whereOp {
                condition = .predicate(field: field, op: op, value: matchValue)
            }
            // Below, a non-equality single predicate must retrieve everything
            // and filter, exactly as a compound condition does.
            let compoundCondition = condition

            // Retrieve from repository storage service
            let storage = context.service(RepositoryStorageService.self)
                ?? context.container.repositoryStorage
            let partition = try context.repositoryPartition(of: repoName)
            var values: [any Sendable]
            if compoundCondition == nil, let field = whereField, let matchValue = whereValue {
                // Filtered retrieval with where clause
                values = await storage.retrieve(
                    from: repoName,
                    businessActivity: context.businessActivity,
                    caller: partition,
                    where: field,
                    equals: matchValue
                )
            } else {
                // Retrieve all
                values = await storage.retrieve(
                    from: repoName,
                    businessActivity: context.businessActivity,
                    caller: partition
                )
            }

            if let condition = compoundCondition {
                values = values.filter { condition.matchesElement($0) }
            }

            // Check for specifiers like "first" or "last"
            if let specifier = object.specifiers.first?.lowercased() {
                switch specifier {
                case "last":
                    // Return last element or empty string if empty
                    return values.last ?? ""
                case "first":
                    // Return first element or empty string if empty
                    return values.first ?? ""
                default:
                    // Try numeric index (0 = most recent element)
                    if let index = Int(specifier), index >= 0, index < values.count {
                        return values[values.count - 1 - index]
                    }
                    // Unknown specifier - return all values
                    return values
                }
            }

            // If where clause was used and we got exactly one result, return it directly
            // (not as an array) since we're looking for a specific entity
            if (whereField != nil || compoundCondition != nil) && values.count == 1 {
                return values[0]
            }

            // ARO-0072: If no results and a default value was provided, return the default
            if values.isEmpty, let defaultVal = context.resolveAny("_default_value_") {
                context.bind(result.base, value: defaultVal)
                return defaultVal
            }

            // No specifier - return the list of values (empty list if repository is empty)
            // Note: Repository data is already in-memory so streaming provides no RAM benefit.
            return values
        }

        // Try to resolve as a regular variable
        if let source = context.resolveAny(repoName) {
            return source
        }

        throw ActionError.undefinedRepository(repoName)
    }
}

/// Receives data from an external source (e.g., HTTP request, socket)
public struct ReceiveAction: ActionImplementation {
    public static let role: ActionRole = .request
    public static let verbs: Set<String> = ["receive"]
    public static let validPrepositions: Set<Preposition> = [.from, .via]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // Receive is typically handled by the event system
        // Here we just resolve the source
        guard let source = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // source is already `any Sendable` from resolveAny
        return source
    }
}

/// Reads data from a file with automatic format detection (ARO-0040)
/// The file extension determines the parsing format:
/// - .json: Parse as JSON -> Map or Array
/// - .yaml/.yml: Parse as YAML -> Map or Array
/// - .xml: Parse as XML -> Map
/// - .toml: Parse as TOML -> Map or Array
/// - .csv: Parse as CSV -> Array of Maps
/// - .tsv: Parse as TSV -> Array of Maps
/// - .txt: Parse as key=value -> Map
/// - .md/.html/.sql/.obj/unknown: Return raw string
///
/// Use `raw` (or legacy `as String`) specifier to bypass parsing and get raw content:
/// `<Read> the <raw: raw> from "./bigfile.txt".`
///
/// Use an explicit format qualifier to override extension-based detection:
/// `<Read> the <data: json> from "./payload.txt".`
public struct ReadAction: ActionImplementation {
    public static let role: ActionRole = .request
    public static let verbs: Set<String> = ["read"]
    public static let validPrepositions: Set<Preposition> = [.from]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // Handle <url: ...> pattern for HTTP GET (ARO-0052)
        // Check URL first before requiring FileSystemService
        if object.base == "url", let specifier = object.pathSpecifier {
            let urlString: String
            if let resolvedURL: String = context.resolve(specifier) {
                urlString = resolvedURL
            } else {
                urlString = specifier
            }
            return try await readFromURL(urlString, result: result, context: context)
        }

        // Get file service for file operations
        guard let fileService = context.service(FileSystemService.self) else {
            throw ActionError.missingService("FileSystemService")
        }

        // Get file path - handle <file: path-variable> pattern
        let path: String
        if object.base == "file", let specifier = object.pathSpecifier {
            // Pattern: <file: path-variable> - resolve the specifier as the path
            if let resolvedPath: String = context.resolve(specifier) {
                path = resolvedPath
            } else {
                // Use specifier as literal path
                path = specifier
            }
        } else if let resolvedPath: String = context.resolve(object.base) {
            // Pattern: <path-variable> - resolve base as path
            path = resolvedPath
        } else {
            // Use object base as literal path
            path = object.base
        }

        // Read file content
        let content = try await fileService.read(path: path)

        // Check for `raw` / `as String` qualifier — bypass format detection
        // entirely and return the file content unchanged (issue #197).
        if result.specifiers.contains(where: { FileFormat.isRawQualifier($0) }) {
            return content
        }

        // Check for an explicit format qualifier (e.g. `<data: json>`),
        // which overrides extension-based detection (issue #197).
        let explicitFormat = result.specifiers.lazy.compactMap { FileFormat.fromQualifier($0) }.first

        // Get format options from "with" clause (ARO-0040)
        // Options can include: delimiter, header, quote
        var formatOptions: [String: any Sendable] = [:]
        let configDict = resolveWithConfig(context)
        if !configDict.isEmpty {
            if let delimiter = configDict["delimiter"] as? String {
                formatOptions["delimiter"] = delimiter
            }
            if let header = configDict["header"] as? Bool {
                formatOptions["header"] = header
            }
            if let quote = configDict["quote"] as? String {
                formatOptions["quote"] = quote
            }
        }

        // Detect format from file extension (ARO-0040), unless an explicit
        // format qualifier was supplied above (issue #197).
        let format = explicitFormat ?? FileFormat.detect(from: path)
        return FormatDeserializer.deserialize(content, format: format, options: formatOptions)
    }

    // MARK: - URL Support (ARO-0052)

    /// Read content from a URL via HTTP GET
    private func readFromURL(
        _ urlString: String,
        result: ResultDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        #if !os(Windows)
        // Get or create HTTP client
        let httpClient: URLSessionHTTPClient
        if let existingClient = context.service(URLSessionHTTPClient.self) {
            httpClient = existingClient
        } else {
            let newClient = URLSessionHTTPClient.shared  // never released: see `shared`
            context.register(newClient)
            httpClient = newClient
        }

        // Extract options from with { ... } clause
        var headers: [String: String] = [:]
        var timeout: TimeInterval? = nil

        let config = resolveWithConfig(context)
        if !config.isEmpty {
            // Extract headers
            if let headersValue = config["headers"] {
                if let headersDict = headersValue as? [String: String] {
                    headers = headersDict
                } else if let headersDict = headersValue as? [String: any Sendable] {
                    for (key, value) in headersDict {
                        headers[key] = String(describing: value)
                    }
                }
            }

            // Extract timeout
            if let t = config["timeout"] as? Int {
                timeout = TimeInterval(t)
            } else if let t = config["timeout"] as? Double {
                timeout = t
            }
        }

        // Validate URL
        guard urlString.hasPrefix("http://") || urlString.hasPrefix("https://") else {
            throw ActionError.invalidURL(urlString)
        }

        // Perform GET request
        let response = try await httpClient.get(url: urlString, headers: headers, timeout: timeout)

        // Check for `raw` / `as String` qualifier — return body unparsed (issue #197).
        if result.specifiers.contains(where: { FileFormat.isRawQualifier($0) }) {
            return response.bodyString ?? ""
        }

        // Allow an explicit format qualifier to override Content-Type detection.
        let explicitFormat = result.specifiers.lazy.compactMap { FileFormat.fromQualifier($0) }.first

        // Get Content-Type header for format detection
        let contentType = response.headers["Content-Type"]
            ?? response.headers["content-type"]
            ?? "text/plain"

        // Detect format from Content-Type (ARO-0052), unless overridden.
        let format = explicitFormat ?? FormatDeserializer.formatFromContentType(contentType)

        // Deserialize response body
        let content = response.bodyString ?? ""
        return FormatDeserializer.deserialize(content, format: format, options: [:])
        #else
        throw ActionError.unsupportedPlatform("HTTP client")
        #endif
    }
}

// MARK: - Placeholder Services

/// HTTP client service protocol
public protocol HTTPClientService: Sendable {
    func get(url: String) async throws -> any Sendable
    func post(url: String, body: any Sendable) async throws -> any Sendable
}

/// File system service protocol
public protocol FileSystemService: Sendable {
    func read(path: String) async throws -> String
    func write(path: String, content: String) async throws
    func exists(path: String) -> Bool

    // ARO-0036: Extended file operations
    func stat(path: String) async throws -> FileInfo
    func list(directory: String, pattern: String?, recursive: Bool) async throws -> [FileInfo]

    // ARO-0051: Streaming variant — yields entries one at a time, O(1) memory
    func listStream(directory: String, pattern: String?, recursive: Bool) throws -> AROStream<[String: any Sendable]>
    func existsWithType(path: String) -> (exists: Bool, isDirectory: Bool)
    func createDirectory(path: String) async throws
    func touch(path: String) async throws
    func copy(source: String, destination: String) async throws
    func move(source: String, destination: String) async throws
    func append(path: String, content: String) async throws

    // ARO-0036 §7 (GitLab #493): remove the file or directory at `path`.
    // Missing path throws, matching copy/move on a missing source. Both
    // platform implementations already provided this; it was just absent
    // from the protocol, which is why DeleteAction could not reach it.
    func delete(path: String) async throws

    // ARO-0036 §10 (GitLab #861): set the POSIX permission bits. `Stat` read
    // them from the start and nothing could write them, so a script a program
    // had just generated could not be made executable by the program that
    // generated it.
    func setPermissions(path: String, mode: FileMode) async throws -> FileMode?
}
