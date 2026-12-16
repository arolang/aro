// ============================================================
// TemplateExecutor.swift
// ARO Runtime - Template Executor (ARO-0050)
// ============================================================

import Foundation
import AROParser

/// Executes parsed templates to produce rendered output
public final class TemplateExecutor: @unchecked Sendable {
    // MARK: - Properties

    private let actionRegistry: ActionRegistry
    private let eventBus: EventBus
    private let globalSymbols: GlobalSymbolStorage
    private let compiler = Compiler()

    // MARK: - Initialization

    public init(
        actionRegistry: ActionRegistry,
        eventBus: EventBus
    ) {
        self.actionRegistry = actionRegistry
        self.eventBus = eventBus
        // Templates use their own isolated GlobalSymbolStorage since they don't publish variables
        self.globalSymbols = GlobalSymbolStorage()
    }

    // MARK: - Rendering

    /// Strip ANSI escape sequences to compute visible character count
    private func stripANSI(_ text: String) -> String {
        var result = ""
        var i = text.startIndex
        while i < text.endIndex {
            if text[i] == "\u{001B}" {
                let next = text.index(after: i)
                if next < text.endIndex && text[next] == "[" {
                    // Skip CSI sequence: ESC [ <params> <final-byte>
                    var j = text.index(after: next)
                    while j < text.endIndex && !text[j].isLetter {
                        j = text.index(after: j)
                    }
                    i = j < text.endIndex ? text.index(after: j) : j
                } else {
                    i = next
                }
            } else {
                result.append(text[i])
                i = text.index(after: i)
            }
        }
        return result
    }

    /// Extract the base variable key from a template expression for position tracking
    /// e.g., "<cpu>" → "cpu", "<cpu-bar>" → "cpu-bar", "<memory: used>" → "memory: used"
    private func expressionBaseKey(_ expression: String) -> String {
        var trimmed = expression.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("<") && trimmed.hasSuffix(">") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        return trimmed.trimmingCharacters(in: .whitespaces)
    }

    /// Render a parsed template and track the terminal position of each variable.
    /// Returns the rendered string and a map of variable name → position within the output.
    /// Positions are (row, col) 0-indexed relative to the start of the rendered content.
    public func renderAndTrack(
        template: ParsedTemplate,
        context: ExecutionContext,
        templateService: TemplateService
    ) async throws -> (String, [String: TerminalVarPosition]) {
        guard let runtimeContext = context as? RuntimeContext else {
            // Fall back to plain render with no position tracking
            let rendered = try await render(template: template, context: context, templateService: templateService)
            return (rendered, [:])
        }

        let templateContext = runtimeContext.createTemplateContext()
        templateContext.register(templateService)
        // GitLab #476: escape-by-default for HTML templates. Derived from the
        // template's extension, so `Print … to the <template>` is safe in an
        // .html file without the author having to remember.
        templateContext.setTemplateEscaping(TemplateEscaping.forTemplate(path: template.path))

        // Inject terminal object (mirrors render()) — always bind with defaults for non-TTY contexts
        let terminalObject: [String: any Sendable]
        if let terminalService = context.service(TerminalService.self) {
            let capabilities = await terminalService.detectCapabilities()
            terminalObject = [
                "rows": capabilities.rows,
                "columns": capabilities.columns,
                "width": capabilities.columns,
                "height": capabilities.rows,
                "supports_color": capabilities.supportsColor,
                "supports_true_color": capabilities.supportsTrueColor,
                "is_tty": capabilities.isTTY,
                "encoding": capabilities.encoding
            ]
        } else {
            terminalObject = [
                "rows": 24,
                "columns": 80,
                "width": 80,
                "height": 24,
                "supports_color": false,
                "supports_true_color": false,
                "is_tty": false,
                "encoding": "UTF-8"
            ]
        }
        templateContext.bind("terminal", value: terminalObject, allowRebind: true)

        var parts: [String] = []
        var currentRow = 0
        var currentCol = 0
        var positions: [String: TerminalVarPosition] = [:]

        /// Advance row/col tracking over visible characters in a string.
        func advancePosition(_ text: String) {
            for char in text {
                if char == "\n" {
                    currentRow += 1
                    currentCol = 0
                } else {
                    currentCol += 1
                }
            }
        }

        var index = 0
        while index < template.segments.count {
            let segment = template.segments[index]

            switch segment {
            case .staticText(let text):
                advancePosition(text)
                parts.append(text)
                index += 1

            case .expressionShorthand(let expression):
                let key = expressionBaseKey(expression)

                // Record position before rendering
                let startRow = currentRow
                let startCol = currentCol

                let rendered = try await renderShorthand(expression, context: templateContext)

                // Compute visible width (strip ANSI codes)
                let stripped = stripANSI(rendered)
                let visibleLen = stripped.count

                // First occurrence wins for position tracking
                if positions[key] == nil {
                    positions[key] = TerminalVarPosition(row: startRow, col: startCol, visibleWidth: visibleLen)
                }

                // Advance position tracker by visible characters
                advancePosition(stripped)

                parts.append(rendered)
                index += 1

            case .statements(let statementsSource):
                // Execute directly against templateContext so bindings are visible
                // to subsequent expression blocks in the same template rendering pass.
                try await executeStatements(
                    statementsSource,
                    context: templateContext,
                    templatePath: template.path,
                    templateLine: template.line(ofSegment: index)
                )
                let stmtOutput = templateContext.flushTemplateBuffer()
                advancePosition(stmtOutput)
                parts.append(stmtOutput)
                index += 1

            case .forEachOpen(let config):
                // Collect all for-each segments (open + body + close) — mirrors render()
                let (loopBody, closeIndex) = try extractForEachBody(
                    segments: template.segments,
                    startIndex: index + 1
                )
                let loopOutput = try await executeForEachLoop(
                    config: config,
                    body: loopBody,
                    context: templateContext,
                    templateService: templateService,
                    templatePath: template.path
                )
                advancePosition(loopOutput)
                parts.append(loopOutput)
                index = closeIndex + 1

            case .forEachClose:
                throw TemplateError.renderError(path: template.path, message: "Unexpected for-each close")
            }
        }

        return (parts.joined(), positions)
    }

    /// Render a parsed template with the given context
    /// - Parameters:
    ///   - template: The parsed template
    ///   - context: The parent execution context
    ///   - templateService: The template service for nested includes
    /// - Returns: The rendered template content
    public func render(
        template: ParsedTemplate,
        context: ExecutionContext,
        templateService: TemplateService
    ) async throws -> String {
        // Create isolated template context
        guard let runtimeContext = context as? RuntimeContext else {
            throw TemplateError.renderError(path: template.path, message: "Invalid context type")
        }

        let templateContext = runtimeContext.createTemplateContext()

        // Register the template service for nested includes
        templateContext.register(templateService)
        // GitLab #476: escape-by-default for HTML templates. Derived from the
        // template's extension, so `Print … to the <template>` is safe in an
        // .html file without the author having to remember.
        templateContext.setTemplateEscaping(TemplateEscaping.forTemplate(path: template.path))

        // Inject terminal object (ARO-0052) — always bind with defaults for non-TTY contexts
        let terminalObject: [String: any Sendable]
        if let terminalService = context.service(TerminalService.self) {
            let capabilities = await terminalService.detectCapabilities()
            terminalObject = [
                "rows": capabilities.rows,
                "columns": capabilities.columns,
                "width": capabilities.columns,
                "height": capabilities.rows,
                "supports_color": capabilities.supportsColor,
                "supports_true_color": capabilities.supportsTrueColor,
                "is_tty": capabilities.isTTY,
                "encoding": capabilities.encoding
            ]
        } else {
            terminalObject = [
                "rows": 24,
                "columns": 80,
                "width": 80,
                "height": 24,
                "supports_color": false,
                "supports_true_color": false,
                "is_tty": false,
                "encoding": "UTF-8"
            ]
        }
        templateContext.bind("terminal", value: terminalObject, allowRebind: true)

        // Process segments — collect parts and join once to avoid O(n²) copying
        var parts: [String] = []

        var index = 0
        while index < template.segments.count {
            let segment = template.segments[index]

            switch segment {
            case .staticText(let text):
                parts.append(text)
                index += 1

            case .expressionShorthand(let expression):
                parts.append(try await renderShorthand(expression, context: templateContext))
                index += 1

            case .statements(let statementsSource):
                try await executeStatements(
                    statementsSource,
                    context: templateContext,
                    templatePath: template.path,
                    templateLine: template.line(ofSegment: index)
                )
                parts.append(templateContext.flushTemplateBuffer())
                index += 1

            case .forEachOpen(let config):
                // Find the matching close
                let (loopBody, closeIndex) = try extractForEachBody(
                    segments: template.segments,
                    startIndex: index + 1
                )

                // Execute the loop
                let loopOutput = try await executeForEachLoop(
                    config: config,
                    body: loopBody,
                    context: templateContext,
                    templateService: templateService,
                    templatePath: template.path
                )
                parts.append(loopOutput)
                index = closeIndex + 1

            case .forEachClose:
                // This should not be reached directly; it's handled by forEachOpen
                throw TemplateError.renderError(path: template.path, message: "Unexpected for-each close")
            }
        }

        return parts.joined()
    }

    // MARK: - Expression Evaluation

    /// Render one `{{ … }}` shorthand: filters, then the template's escaping.
    ///
    /// GitLab #476 made `.html`/`.htm` templates escape by default so that
    /// `Print … to the <template>` is safe "without the author having to
    /// remember". The escaping was installed on the template context and
    /// applied by the Print path only — so `{{ <x> }}`, which ARO-0050 §3 and
    /// Chapter 44 §44.3 both describe as *equivalent* to the Print form, wrote
    /// its value through unescaped (GitLab #560). The shorthand is the form
    /// every example reaches for first, so the short path was the unsafe one:
    /// the exact inversion #476 set out to fix.
    ///
    /// `{{ <x> | raw }}` is the opt-out, mirroring `<template: raw>` on the
    /// Print form. It is a filter rather than a target qualifier because the
    /// shorthand has no target, and filters are already its own syntax.
    ///
    /// Escaping runs *after* the filters, as Print escapes its finished
    /// message: a filter that deliberately emits markup (`markdown`) is
    /// therefore escaped unless `raw` is asked for, which is the safe default
    /// and the same rule Print follows.
    private func renderShorthand(
        _ expression: String,
        context templateContext: ExecutionContext
    ) async throws -> String {
        let (value, filters) = try await evaluateExpressionWithFilters(expression, context: templateContext)
        let isRaw = filters.contains { TemplateEscaping.isRawQualifier($0.name) }
        let effective = filters.filter { !TemplateEscaping.isRawQualifier($0.name) }
        let rendered = await applyFilters(
            formatValue(value), filters: effective,
            context: templateContext, original: value)
        return isRaw ? rendered : templateContext.templateEscaping.apply(to: rendered)
    }

    /// Evaluate an expression with optional filters: <expr | filter: "arg">
    private func evaluateExpressionWithFilters(
        _ expression: String,
        context: ExecutionContext
    ) async throws -> (Any, [(name: String, arg: String?)]) {
        let trimmed = expression.trimmingCharacters(in: .whitespaces)

        // Check for filter syntax: <expr> | filter: "arg"
        // Need to find pipe outside of angle brackets
        if let pipeIndex = findPipeOutsideBrackets(trimmed) {
            let exprPart = String(trimmed[..<pipeIndex]).trimmingCharacters(in: .whitespaces)
            let filterPart = String(trimmed[trimmed.index(after: pipeIndex)...]).trimmingCharacters(in: .whitespaces)

            let value = try await evaluateExpression(exprPart, context: context)
            let filters = parseFilters(filterPart)
            return (value, filters)
        }

        // No filters
        let value = try await evaluateExpression(trimmed, context: context)
        return (value, [])
    }

    /// Find the pipe that separates an expression from its filters.
    ///
    /// Delegates to `TemplateParser.findFilterPipe`, which also skips pipes
    /// inside a string literal — needed now that a literal may carry filters
    /// (`{{ "a|b" | bold }}`, GitLab #568). Sharing it keeps the parser's
    /// classification and the executor's split from disagreeing about where
    /// the filters start.
    private func findPipeOutsideBrackets(_ str: String) -> String.Index? {
        TemplateParser.findFilterPipe(str)
    }

    /// Parse filter chain: filter1: "arg1" | filter2
    private func parseFilters(_ filterStr: String) -> [(name: String, arg: String?)] {
        var filters: [(name: String, arg: String?)] = []

        // Split by pipe for chained filters
        let parts = filterStr.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }

        for part in parts where !part.isEmpty {
            // Parse: filterName: "arg" or filterName
            if let colonIndex = part.firstIndex(of: ":") {
                let name = String(part[..<colonIndex]).trimmingCharacters(in: .whitespaces)
                var arg = String(part[part.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)

                // Remove quotes from argument
                if arg.hasPrefix("\"") && arg.hasSuffix("\"") {
                    arg = String(arg.dropFirst().dropLast())
                }

                filters.append((name: name, arg: arg))
            } else {
                filters.append((name: part, arg: nil))
            }
        }

        return filters
    }

    /// Parse a row-count specifier relative to terminal height.
    ///   "full"      → terminalRows
    ///   "full-N"    → terminalRows - N
    ///   "full+N"    → terminalRows + N
    ///   "1/2"       → terminalRows / 2  (integer fractions: 1/3, 2/3, 1/4, 3/4, …)
    ///   "N"         → absolute integer
    private func parseRowSpec(_ spec: String, terminalRows: Int) -> Int {
        let s = spec.trimmingCharacters(in: .whitespaces)
        if s == "full" { return terminalRows }
        if s.hasPrefix("full-"), let n = Int(s.dropFirst(5)) { return max(0, terminalRows - n) }
        if s.hasPrefix("full+"), let n = Int(s.dropFirst(5)) { return terminalRows + n }
        if s.contains("/") {
            let parts = s.split(separator: "/")
            if parts.count == 2,
               let num = Int(parts[0].trimmingCharacters(in: .whitespaces)),
               let den = Int(parts[1].trimmingCharacters(in: .whitespaces)),
               den > 0 {
                return (terminalRows * num) / den
            }
        }
        if let n = Int(s) { return n }
        return terminalRows
    }

    /// Apply filters to a formatted value
    /// Count the elements a `length` filter should report.
    ///
    /// A collection counts its elements and a string its characters, matching
    /// the `length` Compute qualifier. The rendered string is the fallback for
    /// a value the filter is handed after another filter has already
    /// stringified it.
    static func elementCount(of value: Any?, rendered: String) -> Int {
        switch value {
        case let array as [Any]: return array.count
        case let dict as [String: Any]: return dict.count
        case let string as String: return string.count
        default: return rendered.count
        }
    }

    private func applyFilters(
        _ value: String,
        filters: [(name: String, arg: String?)],
        context: ExecutionContext,
        original: Any? = nil
    ) async -> String {
        var result = value
        let value = original

        for filter in filters {
            switch filter.name {
            case "date":
                result = formatDate(result, format: filter.arg ?? "dd.MM.yyyy HH:mm")
            case "uppercase":
                result = result.uppercased()
            case "lowercase":
                result = result.lowercased()
            case "trim":
                result = result.trimmingCharacters(in: .whitespacesAndNewlines)

            // `{{ <tasks> | length }}` printed the whole collection: the filter
            // table had only the styling filters, and an unknown filter was
            // skipped in silence, so the output was simply wrong (GitLab #568).
            // `count` is the same filter under the other name the Compute
            // qualifiers use (ARO-0019 §3.2).
            case "length", "count":
                result = String(Self.elementCount(of: value, rendered: result))

            // Markdown -> HTML via the shared MinimalMarkdown helper. The
            // same subset is also exposed as the `markdown` Compute
            // qualifier so ARO code outside templates can call it too.
            case "markdown":
                result = MinimalMarkdown.toHTML(result)

            // Height constraint: pad or clip content to exactly N rows.
            // Counts \n characters; pads with empty lines or clips to target.
            // Spec: "full", "full-N", "full+N", "1/2", "1/3", "2/3", "3/4", N (absolute)
            case "rows":
                if let spec = filter.arg {
                    let caps = await getTerminalCapabilities(from: context)
                    let targetRows = parseRowSpec(spec, terminalRows: caps.rows)
                    let currentCount = result.filter { $0 == "\n" }.count
                    if currentCount < targetRows {
                        result += String(repeating: "\n", count: targetRows - currentCount)
                    } else if currentCount > targetRows {
                        // Clip: keep first targetRows newline-terminated lines
                        var seen = 0
                        for i in result.indices {
                            if result[i] == "\n" {
                                seen += 1
                                if seen == targetRows {
                                    result = String(result[...i])
                                    break
                                }
                            }
                        }
                    }
                }

            // Terminal color filters (ARO-0052)
            // Only apply styling in TTY mode to avoid ANSI codes in piped/test output
            case "color":
                if let colorName = filter.arg {
                    let caps = await getTerminalCapabilities(from: context)
                    if caps.isTTY {
                        result = ANSIRenderer.color(colorName, capabilities: caps) + result + ANSIRenderer.reset()
                    }
                }
            case "bg":
                if let colorName = filter.arg {
                    let caps = await getTerminalCapabilities(from: context)
                    if caps.isTTY {
                        result = ANSIRenderer.backgroundColor(colorName, capabilities: caps) + result + ANSIRenderer.reset()
                    }
                }

            // Terminal style filters (ARO-0052)
            case "bold":
                let boldCaps = await getTerminalCapabilities(from: context)
                if boldCaps.isTTY {
                    result = ANSIRenderer.bold() + result + ANSIRenderer.reset()
                }
            case "dim":
                let dimCaps = await getTerminalCapabilities(from: context)
                if dimCaps.isTTY {
                    result = ANSIRenderer.dim() + result + ANSIRenderer.reset()
                }
            case "italic":
                let italicCaps = await getTerminalCapabilities(from: context)
                if italicCaps.isTTY {
                    result = ANSIRenderer.italic() + result + ANSIRenderer.reset()
                }
            case "underline":
                let underlineCaps = await getTerminalCapabilities(from: context)
                if underlineCaps.isTTY {
                    result = ANSIRenderer.underline() + result + ANSIRenderer.reset()
                }
            case "strikethrough":
                let strikethroughCaps = await getTerminalCapabilities(from: context)
                if strikethroughCaps.isTTY {
                    result = ANSIRenderer.strikethrough() + result + ANSIRenderer.reset()
                }

            default:
                break
            }
        }

        return result
    }


    /// Get terminal capabilities from execution context (ARO-0052)
    private func getTerminalCapabilities(from context: ExecutionContext) async -> Capabilities {
        if let terminalService = context.service(TerminalService.self) {
            return await terminalService.detectCapabilities()
        }

        // Safe defaults for non-TTY environments
        return Capabilities(
            rows: 24,
            columns: 80,
            supportsColor: false,
            supportsTrueColor: false,
            supportsUnicode: true,
            isTTY: false,
            encoding: "UTF-8"
        )
    }

    /// Format an ISO date string to a custom format
    private func formatDate(_ isoString: String, format: String) -> String {
        // Parse ISO 8601 date (Foundation-free; handles fractional + offset)
        guard let parsedDate = AROISO8601.date(from: isoString) else {
            return isoString // Return original if parsing fails
        }

        // Format to desired output
        let outputFormatter = DateFormatter()
        outputFormatter.dateFormat = convertToDateFormat(format)
        outputFormatter.timeZone = TimeZone(identifier: "UTC")

        return outputFormatter.string(from: parsedDate)
    }

    /// Convert user-friendly format to DateFormatter format
    private func convertToDateFormat(_ format: String) -> String {
        // The format string uses standard DateFormatter patterns
        // dd = day, MM = month, yyyy = year, HH = hour, mm = minute, ss = second
        return format
    }

    /// Evaluate an expression shorthand and return its value
    private func evaluateExpression(_ expression: String, context: ExecutionContext) async throws -> Any {
        // Parse the expression: <variable> or <variable: property> or <a> ++ <b>
        let trimmed = expression.trimmingCharacters(in: .whitespaces)

        // A string literal is its own value. The concatenation path below has
        // always recognised one; the top level did not, so a styled literal
        // reached `resolveVariableExpression` and failed with
        // `Variable '"=== Task Manager ==="' is not defined` (GitLab #568).
        if trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
            return String(trimmed.dropFirst().dropLast())
        }

        // Check for operators (concatenation, arithmetic)
        if trimmed.contains(" ++ ") {
            return try await evaluateConcatenation(trimmed, context: context)
        }

        if trimmed.contains(" * ") || trimmed.contains(" + ") ||
           trimmed.contains(" - ") || trimmed.contains(" / ") {
            return try await evaluateArithmetic(trimmed, context: context)
        }

        // Simple variable reference: <variable> or <variable: property>
        return try resolveVariableExpression(trimmed, context: context)
    }

    /// Evaluate concatenation expression: <a> ++ <b> ++ "literal"
    private func evaluateConcatenation(_ expression: String, context: ExecutionContext) async throws -> String {
        let segments = expression.components(separatedBy: " ++ ")
        var results: [String] = []
        results.reserveCapacity(segments.count)

        for part in segments {
            let trimmed = part.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") {
                // String literal
                results.append(String(trimmed.dropFirst().dropLast()))
            } else if trimmed.hasPrefix("<") && trimmed.hasSuffix(">") {
                // Variable reference
                let value = try resolveVariableExpression(trimmed, context: context)
                results.append(formatValue(value))
            } else {
                // Literal text
                results.append(trimmed)
            }
        }

        return results.joined()
    }

    /// Evaluate arithmetic expression
    private func evaluateArithmetic(_ expression: String, context: ExecutionContext) async throws -> Any {
        // This is a simplified implementation - for full arithmetic, we'd use ExpressionEvaluator
        // For now, handle simple binary operations

        let operators = [" * ", " + ", " - ", " / "]

        for op in operators {
            if let range = expression.range(of: op) {
                let leftStr = String(expression[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let rightStr = String(expression[range.upperBound...]).trimmingCharacters(in: .whitespaces)

                let left = try resolveNumericValue(leftStr, context: context)
                let right = try resolveNumericValue(rightStr, context: context)

                switch op.trimmingCharacters(in: .whitespaces) {
                case "*": return left * right
                case "+": return left + right
                case "-": return left - right
                case "/": return right != 0 ? left / right : 0
                default: break
                }
            }
        }

        // Fallback to variable resolution
        return try resolveVariableExpression(expression, context: context)
    }

    /// Resolve a numeric value from expression or literal
    private func resolveNumericValue(_ expression: String, context: ExecutionContext) throws -> Double {
        let trimmed = expression.trimmingCharacters(in: .whitespaces)

        // Try parsing as number literal
        if let number = Double(trimmed) {
            return number
        }

        // Try resolving as variable
        if trimmed.hasPrefix("<") && trimmed.hasSuffix(">") {
            let value = try resolveVariableExpression(trimmed, context: context)
            if let num = value as? Double { return num }
            if let num = value as? Int { return Double(num) }
            if let str = value as? String, let num = Double(str) { return num }
        }

        throw TemplateError.renderError(path: "", message: "Cannot convert '\(trimmed)' to number")
    }

    /// Resolve a variable expression: <variable> or <variable: property>
    private func resolveVariableExpression(_ expression: String, context: ExecutionContext) throws -> Any {
        var trimmed = expression.trimmingCharacters(in: .whitespaces)

        // Remove angle brackets if present
        if trimmed.hasPrefix("<") && trimmed.hasSuffix(">") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }

        // Check for qualified name: variable: property
        if trimmed.contains(":") {
            let parts = trimmed.split(separator: ":", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 {
                let baseName = parts[0]
                let propertyPath = parts[1]

                // Resolve the base variable
                guard let baseValue = context.resolveAny(baseName) else {
                    throw TemplateError.renderError(path: "", message: "Variable '\(baseName)' is not defined")
                }

                // Navigate the property path
                return try resolvePropertyPath(baseValue, path: propertyPath)
            }
        }

        // Simple variable resolution
        guard let value = context.resolveAny(trimmed) else {
            throw TemplateError.renderError(path: "", message: "Variable '\(trimmed)' is not defined")
        }

        return value
    }

    /// Resolve a property path on an object
    private func resolvePropertyPath(_ value: Any, path: String) throws -> Any {
        // Unwrap AnySendableWrapper if present
        var unwrapped = value
        if let wrapper = value as? AnySendableWrapper {
            unwrapped = wrapper.value
        }

        // Handle dictionary-like objects
        if let dict = unwrapped as? [String: Any] {
            // Split path by ":" for nested access
            let parts = path.split(separator: ":").map { String($0).trimmingCharacters(in: .whitespaces) }
            var current: Any = dict

            for part in parts {
                if let currentDict = current as? [String: Any], let next = currentDict[part] {
                    current = next
                } else if let currentDict = current as? [String: any Sendable], let next = currentDict[part] {
                    current = next
                } else {
                    // Missing fields render as empty string so optional-field
                    // patterns (e.g. an `active` class set on one nav item)
                    // don't force every other item to set an empty value.
                    return ""
                }
            }

            return current
        }

        // Handle other types by trying to access as dictionary
        if let sendableDict = value as? [String: any Sendable], let result = sendableDict[path] {
            return result
        }

        throw TemplateError.renderError(path: "", message: "Cannot access property '\(path)' on value")
    }

    // MARK: - Statement Execution

    /// Execute ARO statements from template
    private func executeStatements(
        _ source: String,
        context: ExecutionContext,
        templatePath: String,
        templateLine: Int? = nil
    ) async throws {
        // Wrap statements in a temporary feature set for parsing
        let wrappedSource = """
        (Template Execution: Template) {
            \(source)
        }
        """

        // Compile the statements
        let result = compiler.compile(wrappedSource)

        if result.hasErrors {
            let errorMessages = result.diagnostics.filter { $0.severity == .error }.map { $0.message }
            let message = errorMessages.joined(separator: "; ")
            // Report the block's position and text when we know it, plus a hint
            // for the common authoring mistakes — a bare Mustache-style
            // `{{name}}` otherwise yields a token-level message that explains
            // nothing to a template author (GitLab #484).
            if let templateLine {
                throw TemplateError.renderErrorAt(
                    path: templatePath,
                    line: templateLine,
                    source: source,
                    message: message,
                    hint: TemplateBlockHint.hint(forBlock: source)
                )
            }
            throw TemplateError.renderError(
                path: templatePath,
                message: "Statement compilation error: \(message)"
            )
        }

        guard let featureSet = result.analyzedProgram.featureSets.first else {
            throw TemplateError.renderError(path: templatePath, message: "No statements to execute")
        }

        // Create executor for the statements
        let executor = FeatureSetExecutor(
            actionRegistry: actionRegistry,
            eventBus: eventBus,
            globalSymbols: globalSymbols
        )

        // Execute the feature set
        _ = try await executor.execute(featureSet, context: context)
    }

    // MARK: - For-Each Loop

    /// Extract the body segments of a for-each loop
    private func extractForEachBody(
        segments: [TemplateSegment],
        startIndex: Int
    ) throws -> (body: [TemplateSegment], closeIndex: Int) {
        var depth = 1
        var index = startIndex
        var body: [TemplateSegment] = []

        while index < segments.count {
            let segment = segments[index]

            switch segment {
            case .forEachOpen:
                depth += 1
                body.append(segment)
            case .forEachClose:
                depth -= 1
                if depth == 0 {
                    return (body, index)
                }
                body.append(segment)
            default:
                body.append(segment)
            }

            index += 1
        }

        throw TemplateError.renderError(path: "", message: "Unclosed for-each loop")
    }

    /// Execute a for-each loop over a collection
    private func executeForEachLoop(
        config: ForEachConfig,
        body: [TemplateSegment],
        context: ExecutionContext,
        templateService: TemplateService,
        templatePath: String
    ) async throws -> String {
        // Direct context lookup bypasses the Any boxing from resolveVariableExpression.
        // resolveVariableExpression returns Any which wraps any Sendable which wraps [any Sendable],
        // making cast and Mirror detection fail for collections stored via RetrieveAction.
        let directLookup = context.resolveAny(config.collection)
        if let directValue = directLookup {
            if let items = directValue as? [any Sendable] {
                return try await executeForEachOverItems(
                    items: items, config: config, body: body,
                    context: context, templateService: templateService, templatePath: templatePath
                )
            }
            if let items = directValue as? [Any] {
                return try await executeForEachOverItems(
                    items: items, config: config, body: body,
                    context: context, templateService: templateService, templatePath: templatePath
                )
            }
            // Dictionary fallback: iterate over values sorted by key (handles "retrieve all" in binary mode)
            if let dict = directValue as? [String: any Sendable] {
                let sorted = dict.sorted { a, b in
                    if let ia = Int(a.key), let ib = Int(b.key) { return ia < ib }
                    return a.key < b.key
                }.map { $0.value }
                return try await executeForEachOverItems(
                    items: sorted, config: config, body: body,
                    context: context, templateService: templateService, templatePath: templatePath
                )
            }
            let directMirror = Mirror(reflecting: directValue)
            if directMirror.displayStyle == .collection {
                let items = directMirror.children.map { $0.value }
                return try await executeForEachOverItems(
                    items: items, config: config, body: body,
                    context: context, templateService: templateService, templatePath: templatePath
                )
            }
        }

        // Resolve the collection
        let collection = try resolveVariableExpression("<\(config.collection)>", context: context)

        // Try [Any] first (most common path)
        if let items = collection as? [Any] {
            return try await executeForEachOverItems(
                items: items, config: config, body: body,
                context: context, templateService: templateService, templatePath: templatePath
            )
        }

        // Try [any Sendable] (returned directly from RetrieveAction)
        if let items = collection as? [any Sendable] {
            return try await executeForEachOverItems(
                items: items, config: config, body: body,
                context: context, templateService: templateService, templatePath: templatePath
            )
        }

        // Unwrap AnySendableWrapper and retry
        if let wrapper = collection as? AnySendableWrapper {
            if let items = wrapper.value as? [Any] {
                return try await executeForEachOverItems(
                    items: items, config: config, body: body,
                    context: context, templateService: templateService, templatePath: templatePath
                )
            }
            if let items = wrapper.value as? [any Sendable] {
                return try await executeForEachOverItems(
                    items: items, config: config, body: body,
                    context: context, templateService: templateService, templatePath: templatePath
                )
            }
            // Mirror fallback on the inner value (wrapper itself is a struct, not a collection)
            let innerMirror = Mirror(reflecting: wrapper.value)
            if innerMirror.displayStyle == .collection {
                let items = innerMirror.children.map { $0.value }
                return try await executeForEachOverItems(
                    items: items, config: config, body: body,
                    context: context, templateService: templateService, templatePath: templatePath
                )
            }
        }

        // Mirror fallback: handles any collection regardless of how it was existential-boxed
        let mirror = Mirror(reflecting: collection)
        if mirror.displayStyle == .collection {
            let items = mirror.children.map { $0.value }
            return try await executeForEachOverItems(
                items: items, config: config, body: body,
                context: context, templateService: templateService, templatePath: templatePath
            )
        }

        // Missing / empty / non-iterable: render zero iterations. Matches
        // the analogous "missing dictionary field reads as empty string"
        // rule — a template that loops over an absent yaml field should
        // simply emit nothing rather than abort the whole page render.
        // The empty-string sentinel is what `resolvePropertyPath` returns
        // for a missing key, so a yaml without `footer_learn:` ends up
        // here legitimately.
        if let str = collection as? String, str.isEmpty {
            return ""
        }
        return ""
    }

    private func executeForEachOverItems(
        items: [Any],
        config: ForEachConfig,
        body: [TemplateSegment],
        context: ExecutionContext,
        templateService: TemplateService,
        templatePath: String
    ) async throws -> String {
        var parts: [String] = []
        parts.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            // Create child context for this iteration
            guard let runtimeContext = context as? RuntimeContext else {
                throw TemplateError.renderError(path: templatePath, message: "Invalid context type")
            }

            let iterationContext = runtimeContext.createTemplateContext()

            // Bind the item as the value it is. Wrapping every item made the
            // loop variable usable only by interpolation (`formatValue`
            // unwraps): `++` printed "AnySendableWrapper(value: 0)", `in` and
            // `=` compared the wrapper and were always false, and a field
            // access such as `<cell: x>` failed outright.
            iterationContext.bind(config.itemVariable, value: Self.loopValue(item), allowRebind: true)

            // Bind the index variable if specified
            if let indexVar = config.indexVariable {
                iterationContext.bind(indexVar, value: index, allowRebind: true)
            }

            // Register template service for nested includes
            iterationContext.register(templateService)

            // Create a sub-template with the body segments
            let bodyTemplate = ParsedTemplate(path: templatePath, segments: body)

            // Render the body
            parts.append(try await render(template: bodyTemplate, context: iterationContext, templateService: templateService))
        }

        return parts.joined()
    }

    /// A loop item as a binding: the plain value for every type the
    /// runtime's expressions understand, the wrapper only for anything else.
    static func loopValue(_ item: Any) -> any Sendable {
        if let wrapper = item as? AnySendableWrapper {
            return loopValue(wrapper.value)
        }
        switch item {
        case let v as String: return v
        case let v as Int: return v
        case let v as Double: return v
        case let v as Bool: return v
        case let v as [String: any Sendable]: return v
        case let v as [any Sendable]: return v
        default: return AnySendableWrapper(item)
        }
    }

    // MARK: - Formatting

    /// Format a value for output
    private func formatValue(_ value: Any) -> String {
        // Unwrap AnySendableWrapper if present
        let unwrapped: Any
        if let wrapper = value as? AnySendableWrapper {
            unwrapped = wrapper.value
        } else {
            unwrapped = value
        }

        if let string = unwrapped as? String {
            return string
        }
        if let number = unwrapped as? Int {
            return String(number)
        }
        if let number = unwrapped as? Double {
            // Format nicely (remove trailing .0)
            if number == Double(Int(number)) {
                return String(Int(number))
            }
            return String(number)
        }
        if let bool = unwrapped as? Bool {
            return bool ? "true" : "false"
        }
        return String(describing: unwrapped)
    }
}

// MARK: - Sendable Wrapper

/// Wrapper to make Any values Sendable for template context binding
/// This is needed because template loop items come from Any arrays
/// but ExecutionContext.bind requires Sendable values.
public struct AnySendableWrapper: @unchecked Sendable {
    public let value: Any

    public init(_ value: Any) {
        self.value = value
    }
}
