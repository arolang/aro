// ============================================================
// ExpressionEvaluator.swift
// ARO Runtime - Expression Evaluation (ARO-0002)
// ============================================================

import Foundation
import AROParser

// ============================================================
// Expression-evaluation boundary (audit — GitLab #325)
// ============================================================
//
// ARO has THREE expression-evaluation sites. They are intentionally
// separate because each consumes a different representation and produces
// a different output; they are NOT accidental copies of one another:
//
//   1. `ExpressionEvaluator` (this file, ARORuntime/Core) — the
//      INTERPRETER runtime evaluator (`aro run`, REPL, debugger
//      predicates). Input: `AROParser.Expression` AST. Output: live
//      `any Sendable` runtime values. Owns everything that needs a live
//      `ExecutionContext`: variable/qualifier resolution, repository and
//      metrics access, dates, member/subscript access, and string
//      interpolation. This is the reference semantics for operators.
//
//   2. `ConstantFolder` (AROCompiler/LLVMC/ConstantFolder.swift) — the
//      COMPILE-TIME literal folder. Input: `AROParser.Expression` AST.
//      Output: `AROParser.LiteralValue?` (nil when the subtree is not a
//      pure literal). It only ever sees constant subtrees — no context,
//      no variables — so it is a strict subset of the operators here and
//      returns `nil` rather than throwing on anything it cannot fold.
//
//   3. `evaluateBinaryOp` (ARORuntime/Bridge/RuntimeExecutionBridge.swift)
//      — the COMPILED-BINARY runtime evaluator (`aro build`). Input:
//      serialized JSON expression trees with stringly-typed operators
//      ("+", "<", …), reached over the C ABI. Output: `any Sendable`.
//      It must stay operator-compatible with THIS file so that `aro run`
//      and `aro build` agree.
//
// The parser (`AROParser`) owns *syntax → AST* only; it never evaluates
// values. That responsibility split is the answer to #325: parser =
// syntax, these three sites = values, kept apart by input representation
// and lifecycle stage, not by duplicated intent.
//
// Operator-semantics contract (must hold across sites 1 and 3):
//   - Int / Int and Int % Int by zero → a catchable runtime error, never
//     a process trap (see the `.divide` / `intOperation` guards below and
//     the `evaluateBinaryOp` "/" and "%" cases).
//   - Int arithmetic stays in Int and reports overflow; it is never routed
//     through Double and narrowed back, which both trapped the process and
//     lost precision above 2^53 (#472). `+ - * / %` and unary `-` all use
//     the `…ReportingOverflow` family. Site 1 throws
//     `ActionError.runtimeError("Integer overflow in <l> <op> <r>")`;
//     site 3 cannot throw (non-throwing C ABI) and exits with the same
//     message; site 2 returns nil so the expression is left for runtime.
//   - `+` is numeric; string joining uses `++` (`.concat`).
//   - `*` with a String operand and an Int count is repetition; any other
//     count (Double, an exact amount, a Bool) is a type mismatch, never a
//     truncated count or a numeric product (GitLab #911). Both sites read
//     `ExpressionEvaluator.stringRepetition`.
// When you change operator behaviour in one runtime site, mirror it in
// the other and extend the cross-mode tests.
// ============================================================

/// Evaluates expressions at runtime for the interpreter (`aro run`).
///
/// See the boundary note above for how this relates to the compile-time
/// `ConstantFolder` and the compiled-binary `evaluateBinaryOp`.
public struct ExpressionEvaluator: Sendable {

    /// How Int-valued arithmetic is treated.
    public enum NumericMode: Sendable {
        /// Int ⊕ Int stays Int; `/` truncates. The default.
        case natural
        /// Int ⊕ Int is evaluated in floating point and the result stays a
        /// Double, so `7 / 2` is 3.5. Selected by an `as Float` / `as Double`
        /// result annotation (GitLab #475).
        case float
        /// Arithmetic is done in exact base 10 and the result is an
        /// `AROCurrency`, so `3 * 2.40` is `7.20` and not
        /// `7.199999999999999`. Selected by an `as Currency` / `as Decimal`
        /// result annotation (GitLab #906).
        case exact
    }

    /// The numeric mode for this evaluator.
    ///
    /// Stored rather than threaded through `evaluate` because evaluation is
    /// deeply recursive: every nested call uses `self`, so the mode reaches
    /// sub-expressions automatically and `7 / 2 + 1` behaves consistently.
    public let numericMode: NumericMode

    public init(numericMode: NumericMode = .natural) {
        self.numericMode = numericMode
    }

    /// Evaluates an expression in the given context
    /// - Parameters:
    ///   - expression: The expression to evaluate
    ///   - context: The execution context for variable resolution
    /// - Returns: The evaluated value
    public func evaluate(_ expression: any AROParser.Expression, context: ExecutionContext) async throws -> any Sendable {
        switch expression {
        // Literal expressions
        case let literal as LiteralExpression:
            return evaluateLiteral(literal.value)

        // Variable reference
        case let varRef as VariableRefExpression:
            // Special handling for repository count access: <repository-name: count>
            if InMemoryRepositoryStorage.isRepositoryName(varRef.noun.base) &&
               varRef.noun.specifiers == ["count"] {
                return await context.container.repositoryStorage.count(
                    repository: varRef.noun.base,
                    businessActivity: context.businessActivity,
                    caller: try context.repositoryPartition(of: varRef.noun.base)
                )
            }

            // ARO-0044: Special handling for metrics format qualifiers
            // <metrics: plain/short/table/prometheus>
            if varRef.noun.base == "metrics", !varRef.noun.specifiers.isEmpty,
               let metricsSnapshot = context.resolveAny("metrics") as? MetricsSnapshot {
                let format = varRef.noun.specifiers[0]
                return MetricsFormatter.format(metricsSnapshot, as: format, context: context.outputContext)
            }

            // Environment variable access: <env: VAR_NAME>
            if varRef.noun.base == "env", let varName = varRef.noun.specifiers.first {
                return ProcessInfo.processInfo.environment[varName] ?? ""
            }

            // ARO-0047: command-line parameters in an expression, so
            // `Create the <port> with <parameter: port> default 8080.` reads
            // the argument rather than an unbound name (GitLab #547). A
            // parameter that was not passed is *absent*, which is what
            // `default` asks about — hence the throw rather than an empty
            // string. Extract keeps its own path for the noun spelling.
            if varRef.noun.base == "parameter" {
                guard let name = varRef.noun.specifiers.first else {
                    return context.container.parameterStorage.getAll()
                }
                guard let value = context.container.parameterStorage.get(name) else {
                    throw ExpressionError.undefinedVariable("parameter: \(name)")
                }
                return value
            }

            // Every `with`, `to`, `where`, `against`, `default` and sink clause,
            // and every `when` guard, reads its variables through here — so this
            // is where `Return an <OK: status> with <users>.` waits for the
            // `Retrieve` that produced `<users>`. `resolveAny` did that wait by
            // parking the calling pthread on a `DispatchGroup`, and this function
            // is `async`: the thread it parked was a cooperative-pool thread, of
            // which there are only as many as cores (GitLab #707). Same walk,
            // same value, same failure attribution — only the wait moves off the
            // pthread.
            guard var value = await context.resolveAnyAwaitingDeferred(varRef.noun.base) else {
                throw ExpressionError.undefinedVariable(varRef.noun.base)
            }
            // Handle specifiers as qualifiers or property access
            // Plugin qualifiers are checked first, then property access as fallback
            let specifiers = varRef.noun.specifiers

            // Qualifier chaining: <value: stats.sort | list.take>
            // The typeAnnotation contains "|" separating chained qualifiers.
            if let chain = varRef.noun.qualifierChain {
                if let transformed = try context.container.qualifierRegistry.resolveChain(chain, value: value) {
                    return transformed
                }
            }

            // Try namespaced qualifier form first (e.g., <list: plugin-swift-collection.reverse>)
            // This allows disambiguation when multiple plugins provide the same qualifier
            if specifiers.count > 1 {
                let joined = specifiers.joined(separator: ".")
                if let transformed = try context.container.qualifierRegistry.resolve(joined, value: value) {
                    return transformed
                }
            }

            for specifier in specifiers {
                // Try plugin qualifier first (e.g., <list: pick-random>)
                if let transformed = try context.container.qualifierRegistry.resolve(specifier, value: value) {
                    value = transformed
                } else {
                    // Fall back to property access (e.g., <user: name> -> user.name)
                    value = try accessProperty(specifier, on: value)
                }
            }
            return value

        // Array literal
        case let array as ArrayLiteralExpression:
            var elements: [any Sendable] = []
            for element in array.elements {
                let value = try await evaluate(element, context: context)
                elements.append(value)
            }
            return elements

        // Map literal
        case let map as MapLiteralExpression:
            var dict: [String: any Sendable] = [:]
            for entry in map.entries {
                let value = try await evaluate(entry.value, context: context)
                dict[entry.key] = value
            }
            return dict

        // Binary expression
        case let binary as BinaryExpression:
            return try await evaluateBinary(binary, context: context)

        // Range: `1->10` (ARO-0089, GitLab #546)
        case let range as RangeExpression:
            return try await evaluateRange(range, context: context).sendableElements

        // Unary expression
        case let unary as UnaryExpression:
            return try await evaluateUnary(unary, context: context)

        // Member access
        case let member as MemberAccessExpression:
            return try await evaluateMemberAccess(member, context: context)

        // Subscript
        case let subscript_ as SubscriptExpression:
            return try await evaluateSubscript(subscript_, context: context)

        // Grouped expression
        case let grouped as GroupedExpression:
            return try await evaluate(grouped.expression, context: context)

        // Existence check
        case let existence as ExistenceExpression:
            if let varRef = existence.expression as? VariableRefExpression {
                return context.exists(varRef.noun.base)
            }
            // For other expressions, try to evaluate and check for nil
            do {
                _ = try await evaluate(existence.expression, context: context)
                return true
            } catch {
                return false
            }

        // Type check
        case let typeCheck as TypeCheckExpression:
            let value = try await evaluate(typeCheck.expression, context: context)
            return checkType(value, typeName: typeCheck.typeName)

        // `is empty` / `is not empty` (GitLab #463)
        case let emptiness as EmptinessCheckExpression:
            let value = try await evaluate(emptiness.expression, context: context)
            let empty = Self.isEmptyValue(value)
            return emptiness.negated ? !empty : empty

        // Interpolated string
        case let interp as InterpolatedStringExpression:
            return try await evaluateInterpolatedString(interp, context: context)

        default:
            throw ExpressionError.unsupportedExpression(String(describing: type(of: expression)))
        }
    }

    /// Emptiness across the types a guard actually meets.
    ///
    /// Nil counts as empty: `when <username> is empty` is asking
    /// "is there nothing here", and an unset binding is the most
    /// literal form of nothing. A number is never empty — there is
    /// no reading of `0 is empty` that helps anyone.
    static func isEmptyValue(_ value: any Sendable) -> Bool {
        if value is NullValue { return true }
        if let text = value as? String { return text.isEmpty }
        if let list = value as? [any Sendable] { return list.isEmpty }
        if let object = value as? [String: any Sendable] { return object.isEmpty }
        // Foundation-bridged shapes reach here from JSON payloads.
        if let list = value as? [Any] { return list.isEmpty }
        if let object = value as? [String: Any] { return object.isEmpty }
        return false
    }

    // MARK: - Literal Evaluation

    private func evaluateLiteral(_ literal: LiteralValue) -> any Sendable {
        switch literal {
        case .string(let s): return s
        case .integer(let i): return i
        case .float(let f): return f
        case .boolean(let b): return b
        case .null: return NullValue.null
        case .array(let elements):
            return elements.map { evaluateLiteral($0) }
        case .object(let fields):
            var dict: [String: any Sendable] = [:]
            for (key, value) in fields {
                dict[key] = evaluateLiteral(value)
            }
            return dict
        case .regex(let pattern, let flags):
            // Return regex as a dictionary for use with matches operator
            return ["pattern": pattern, "flags": flags]
        }
    }

    // MARK: - Binary Expression Evaluation

    private func evaluateBinary(_ expr: BinaryExpression, context: ExecutionContext) async throws -> any Sendable {
        // `<params: count> default 3` (GitLab #547) returns a *value*, so it
        // cannot go through the eager both-sides evaluation below: a missing
        // left operand is the normal case, not a failure, and the right operand
        // must not be evaluated when the left one is there.
        if expr.op == .defaulting {
            if let present = try await evaluatePresentValue(expr.left, context: context) {
                return present
            }
            return try await evaluate(expr.right, context: context)
        }

        let left = try await evaluate(expr.left, context: context)
        let right = try await evaluate(expr.right, context: context)

        switch expr.op {
        // Arithmetic operators
        case .add:
            // `+` on text names `++` (GitLab #851).
            //
            // ARO-0001 makes `++` the concatenation operator and `+` strictly
            // arithmetic, and the language is right — but the diagnostic was
            // "Cannot convert String to number", which describes the machine's
            // difficulty rather than the author's mistake. Someone writing
            // `"Hello, " + <name>` has not asked for a conversion; they have
            // used the operator every other language spells this way. Naming
            // `++` turns a puzzle into a correction.
            if left is String || right is String {
                throw ExpressionError.typeMismatch(
                    "'+' adds numbers; use '++' to join text: "
                    + "Compute the <greeting> from \"Hello, \" ++ <name>.")
            }
            return try numericOperation(
                left, right, symbol: "+",
                intOp: { $0.addingReportingOverflow($1) },
                doubleOp: { $0 + $1 }
            )
        case .subtract:
            return try numericOperation(
                left, right, symbol: "-",
                intOp: { $0.subtractingReportingOverflow($1) },
                doubleOp: { $0 - $1 }
            )
        case .multiply:
            // String repetition: "●" * 7 → "●●●●●●●" (like Python). A count
            // that is not an Int is a type mismatch, in both modes (GitLab #911).
            switch Self.stringRepetition(left, right) {
            case .repeated(let text): return text
            case .mismatch(let message): throw ExpressionError.typeMismatch(message)
            case nil: break
            }
            return try numericOperation(
                left, right, symbol: "*",
                intOp: { $0.multipliedReportingOverflow(by: $1) },
                doubleOp: { $0 * $1 }
            )
        case .divide:
            // Exact first: division is the one currency operation that has to
            // round, and `AROCurrency.divided` states how (GitLab #906).
            if Self.wantsExact(numericMode, left, right) {
                return try Self.exactOperation(left, right, symbol: "/")
            }
            // Int/Int → integer floor division (matches binary mode evaluateBinaryOp behavior).
            // Skipped in .float mode so `<x> / 2 as Float` yields 3.5 rather than 3.
            if numericMode == .natural, let li = left as? Int, let ri = right as? Int {
                guard ri != 0 else { throw ActionError.runtimeError("Division by zero") }
                // Int.min / -1 overflows — the quotient is not representable.
                let (value, overflow) = li.dividedReportingOverflow(by: ri)
                guard !overflow else { throw Self.overflowError(li, "/", ri) }
                return value
            }
            // Everything that reaches here divides in Double: mixed Int/Double in
            // either mode, and Int/Int in `.float` mode. The Int/Int `.natural` case
            // is fully handled above, including its distinct zero-divisor message —
            // so `.float` has to guard the zero divisor itself.
            if numericMode == .float, let ri = right as? Int, ri == 0 {
                throw ActionError.runtimeError("Division by zero")
            }
            if numericMode == .float, let rd = right as? Double, rd == 0 {
                throw ActionError.runtimeError("Division by zero")
            }
            return try asDouble(left) / asDouble(right)
        case .modulo:
            return try intOperation(left, right, symbol: "%") { $0.remainderReportingOverflow(dividingBy: $1) }

        // String concatenation
        case .concat:
            return "\(left)\(right)"

        // Comparison operators
        case .equal:
            return areEqual(left, right)
        case .notEqual:
            return !areEqual(left, right)
        case .lessThan:
            return try compareValues(left, right) { $0 < $1 }
        case .greaterThan:
            return try compareValues(left, right) { $0 > $1 }
        case .lessEqual:
            return try compareValues(left, right) { $0 <= $1 }
        case .greaterEqual:
            return try compareValues(left, right) { $0 >= $1 }

        // Logical operators
        case .and:
            return try asBool(left, operator: "and") && asBool(right, operator: "and")
        case .or:
            return try asBool(left, operator: "or") || asBool(right, operator: "or")

        // Temporal comparison (Book ch. 42 §42.8, GitLab #516).
        // `compareValues` already orders dates — and ISO strings,
        // which is how dates arrive from JSON and HTTP — so `before`
        // and `after` are `<` and `>` said the way the domain says
        // them. Comparing two non-dates falls through to the numeric
        // path, and comparing a date with something that is not one
        // raises there, naming the value.
        case .before:
            return try compareValues(left, right, <)
        case .after:
            return try compareValues(left, right, >)

        // Collection operators
        case .contains:
            return containsValue(left, right)
        // `a in b` is `b contains a`. `containsValue` already knew about
        // date ranges and collections; only the guard spelling was missing
        // (GitLab #558).
        case .in:
            return containsValue(right, left)
        case .notIn:
            return !containsValue(right, left)
        case .matches:
            return matchesPattern(left, right)

        // Set containment (ARO-0042 §3.6, GitLab #864).
        case .subset:
            return isSubset(left, of: right)

        // Affix tests (GitLab #830 item 5). `where` has dispatched
        // `starts-with` / `ends-with` since ARO-0018; the guard grammar
        // could not say them, so a prefix test in a `when` was written as
        // a `matches "^…"` regex — which escapes wrong the moment the
        // prefix contains a `.` or a `?`.
        case .startsWith:
            return affixText(left).hasPrefix(affixText(right))
        case .endsWith:
            return affixText(left).hasSuffix(affixText(right))

        // Type operators (handled in type check expression)
        case .is, .isNot:
            return false // Should not reach here

        // Handled above, before either operand is evaluated.
        case .defaulting:
            return left
        }
    }

    /// Evaluates an expression for the `default` operator's left side,
    /// returning `nil` when the value is **absent** rather than failing.
    ///
    /// Absent means one of three things, and nothing else (GitLab #547):
    /// an unbound variable, a missing field on a record, or an explicit
    /// `nil`/`null`. A present-but-falsy value — `false`, `0`, `""`, `[]` —
    /// is a value the author wrote, so it wins over the default; defaulting on
    /// falsiness is the classic footgun and ARO does not do it.
    ///
    /// Genuine errors still propagate: a type mismatch (`<count: name>` on an
    /// Int), an out-of-bounds index or a failing qualifier is a program bug,
    /// not a missing value, and `default` must not paper over it.
    private func evaluatePresentValue(
        _ expression: any AROParser.Expression,
        context: ExecutionContext
    ) async throws -> (any Sendable)? {
        let value: any Sendable
        do {
            value = try await evaluate(expression, context: context)
        } catch ExpressionError.undefinedVariable, ExpressionError.undefinedMember {
            return nil
        }
        return Self.isAbsentValue(value) ? nil : value
    }

    /// True for the runtime's spellings of "no value": the `NullValue`
    /// sentinel a `nil`/`null` literal evaluates to, and `NSNull` as it arrives
    /// from decoded JSON.
    static func isAbsentValue(_ value: any Sendable) -> Bool {
        if value is NullValue { return true }
        if value is NSNull { return true }
        return false
    }

    // MARK: - Range Evaluation (ARO-0089)

    /// Evaluate a range's endpoints into the span they describe.
    ///
    /// Endpoints are evaluated **once** (§3.1) — this is called from the
    /// expression path, and the for-each driver calls it once before the
    /// first iteration. A non-Int endpoint throws: `aro check` catches the
    /// literal cases, and a variable that turns out to hold a String has to
    /// fail at the statement rather than count something it did not mean
    /// (GitLab #546).
    func evaluateRange(_ expr: RangeExpression, context: ExecutionContext) async throws -> AROIntRange {
        let lowerValue = try await evaluate(expr.lower, context: context)
        let upperValue = try await evaluate(expr.upper, context: context)
        return AROIntRange(
            lower: try Self.rangeEndpoint(lowerValue, side: "lower", of: expr),
            upper: try Self.rangeEndpoint(upperValue, side: "upper", of: expr))
    }

    /// An Int endpoint, or an error naming the offending side.
    ///
    /// A Double that is a whole number is accepted — arithmetic on a parsed
    /// value lands there easily (`<n> / 2` with an even `<n>`), and refusing
    /// `1->5.0` while accepting `1->5` would be a surprise about
    /// representation rather than about the program. A fractional one is
    /// refused, which is the rule §3.1 states.
    private static func rangeEndpoint(
        _ value: any Sendable, side: String, of expr: RangeExpression
    ) throws -> Int {
        if let i = value as? Int { return i }
        if let d = value as? Double, d == d.rounded(), d.magnitude < 9e18 { return Int(d) }
        if let s = value as? String, let i = Int(s) { return i }
        throw ActionError.typeMismatch(
            expected: "Int",
            actual: "\(type(of: value))",
            variable: "the \(side) endpoint of \(expr.description)")
    }

    // MARK: - Unary Expression Evaluation

    private func evaluateUnary(_ expr: UnaryExpression, context: ExecutionContext) async throws -> any Sendable {
        let operand = try await evaluate(expr.operand, context: context)

        switch expr.op {
        case .negate:
            if let i = operand as? Int {
                // -Int.min is not representable, so negation can overflow too.
                let (value, overflow) = Int(0).subtractingReportingOverflow(i)
                guard !overflow else { throw Self.overflowError(0, "-", i) }
                return value
            }
            if let d = operand as? Double { return -d }
            // An exact amount negates exactly (GitLab #906).
            if let c = operand as? AROCurrency { return c.negated }
            throw ExpressionError.typeMismatch("Cannot negate \(type(of: operand))")
        case .not:
            return try !asBool(operand, operator: "not")
        }
    }

    // MARK: - Member Access Evaluation

    private func evaluateMemberAccess(_ expr: MemberAccessExpression, context: ExecutionContext) async throws -> any Sendable {
        let base = try await evaluate(expr.base, context: context)

        // Handle dictionary access
        if let dict = base as? [String: any Sendable] {
            if let value = dict[expr.member] {
                return value
            }
            throw ExpressionError.undefinedMember(expr.member)
        }

        // Handle key-value pairs with AnySendable
        if let dict = base as? [String: AnySendable] {
            if let value = dict[expr.member] {
                return value
            }
            throw ExpressionError.undefinedMember(expr.member)
        }

        throw ExpressionError.typeMismatch("Cannot access member '\(expr.member)' on \(type(of: base))")
    }

    // MARK: - Subscript Evaluation

    private func evaluateSubscript(_ expr: SubscriptExpression, context: ExecutionContext) async throws -> any Sendable {
        let base = try await evaluate(expr.base, context: context)
        let index = try await evaluate(expr.index, context: context)

        // Array subscript (0 = most recent element)
        if let array = base as? [any Sendable], let i = index as? Int {
            guard i >= 0 && i < array.count else {
                throw ExpressionError.indexOutOfBounds(i, count: array.count)
            }
            return array[array.count - 1 - i]
        }

        // Dictionary subscript with string key
        if let dict = base as? [String: any Sendable], let key = index as? String {
            if let value = dict[key] {
                return value
            }
            throw ExpressionError.undefinedMember(key)
        }

        throw ExpressionError.typeMismatch("Cannot subscript \(type(of: base)) with \(type(of: index))")
    }

    // MARK: - Interpolated String Evaluation

    private func evaluateInterpolatedString(_ expr: InterpolatedStringExpression, context: ExecutionContext) async throws -> any Sendable {
        var result = ""
        for part in expr.parts {
            switch part {
            case .literal(let s):
                result += s
            case .interpolation(let innerExpr):
                let value = try await evaluate(innerExpr, context: context)
                result += "\(value)"
            }
        }
        return result
    }

    // MARK: - Helper Methods

    /// Access a property on a value (dictionary, AnySendable, etc.)
    private func accessProperty(_ property: String, on value: any Sendable) throws -> any Sendable {
        // Handle Contract property access (magic system object)
        if let contract = value as? Contract {
            if let propValue = contract.property(property) {
                return propValue
            }
            throw ExpressionError.undefinedMember(property)
        }

        // Handle HTTPServerConfig property access (contract.http-server)
        if let serverConfig = value as? HTTPServerConfig {
            if let propValue = serverConfig.property(property) {
                return propValue
            }
            throw ExpressionError.undefinedMember(property)
        }

        // Handle ARODate property access (ARO-0041)
        if let date = value as? ARODate {
            if let propValue = date.property(property) {
                return propValue
            }
            throw ExpressionError.undefinedMember(property)
        }

        // Handle ARODateRange property access (ARO-0041)
        if let range = value as? ARODateRange {
            if let propValue = range.property(property) {
                return propValue
            }
            throw ExpressionError.undefinedMember(property)
        }

        // Handle ARORecurrence property access (ARO-0041)
        if let recurrence = value as? ARORecurrence {
            if let propValue = recurrence.property(property) {
                return propValue
            }
            throw ExpressionError.undefinedMember(property)
        }

        // Handle DateDistance property access (ARO-0041)
        if let distance = value as? DateDistance {
            if let propValue = distance.property(property) {
                return propValue
            }
            throw ExpressionError.undefinedMember(property)
        }

        // Handle [String: any Sendable] dictionary
        if let dict = value as? [String: any Sendable] {
            guard let propValue = dict[property] else {
                throw ExpressionError.undefinedMember(property)
            }
            return propValue
        }

        // Handle [String: AnySendable] dictionary
        if let dict = value as? [String: AnySendable] {
            guard let propValue = dict[property] else {
                throw ExpressionError.undefinedMember(property)
            }
            return propValue
        }

        throw ExpressionError.typeMismatch("Cannot access property '\(property)' on \(type(of: value))")
    }

    /// The canonical overflow error, shared with the compiled-mode evaluator so
    /// both runtimes report overflow identically.
    static func overflowError(_ left: Int, _ symbol: String, _ right: Int) -> ActionError {
        .runtimeError("Integer overflow in \(left) \(symbol) \(right)")
    }

    /// Applies an arithmetic operator, keeping Int arithmetic in Int.
    ///
    /// Int/Int used to be computed in `Double` and narrowed back with `Int(result)`.
    /// That trapped the process on overflow — `Int.max + 1` produced a Double that
    /// no `Int` can represent — and silently lost precision above 2^53 for values
    /// that did fit (GitLab #472). Both operands being Int now takes an exact Int
    /// path with overflow reporting; mixed operands still go through Double, where
    /// the narrowing branch is unreachable and the result stays a Double.
    ///
    /// The Int path is skipped in `.float` mode: the caller asked for a Double, and
    /// keeping `<x> * 2 as Float` in Int would drop the annotation again (#475).
    private func numericOperation(
        _ left: any Sendable,
        _ right: any Sendable,
        symbol: String,
        intOp: (Int, Int) -> (partialValue: Int, overflow: Bool),
        doubleOp: (Double, Double) -> Double
    ) throws -> any Sendable {
        if Self.wantsExact(numericMode, left, right) {
            return try Self.exactOperation(left, right, symbol: symbol)
        }

        if numericMode == .natural, let li = left as? Int, let ri = right as? Int {
            let (value, overflow) = intOp(li, ri)
            guard !overflow else { throw Self.overflowError(li, symbol, ri) }
            return value
        }

        let l = try asDouble(left)
        let r = try asDouble(right)
        return doubleOp(l, r)
    }

    /// The outcome of `*` when one operand is text (GitLab #911).
    enum StringRepetition: Equatable {
        /// `"ab" * 3` → `"ababab"`.
        case repeated(String)
        /// Text with a count that is not an `Int`. Carries the diagnostic.
        case mismatch(String)
    }

    /// `*` with exactly one String operand is repetition, and the count must
    /// be an `Int` (ARO-0001 §4.4, GitLab #911).
    ///
    /// Shared by both runtime sites so they cannot drift apart again: the
    /// interpreter used to truncate a `Double` count (`"2.40" * 3.0` →
    /// `"2.402.402.40"`) while the compiled path multiplied it (`7.2`). A
    /// String paired with a `Double` usually arrives by accident — a count
    /// read out of JSON as a number — so neither guess is safe, and the
    /// statement is reported instead.
    ///
    /// Returns nil when `*` is not a repetition question at all: no String
    /// operand, or two of them (two numeric strings stay arithmetic, as they
    /// are for every other operator that reads numeric text).
    static func stringRepetition(
        _ left: any Sendable, _ right: any Sendable
    ) -> StringRepetition? {
        let text: String
        let count: any Sendable
        switch (left, right) {
        case (is String, is String):
            return nil
        case (let l as String, _):
            text = l; count = right
        case (_, let r as String):
            text = r; count = left
        default:
            return nil
        }
        guard let n = count as? Int else {
            return .mismatch(
                "'*' repeats text by a whole-number count, but the count is "
                + "\(type(of: count)) (\(count)). Convert it first: "
                + "Transform the <times: int> from the <count>.")
        }
        return .repeated(String(repeating: text, count: max(0, n)))
    }

    /// Whether this operation must be done in exact base 10 (GitLab #906).
    ///
    /// Either the statement asked for it (`as Currency`), or one of the
    /// operands already *is* an exact amount — in which case staying exact is
    /// the only answer that does not throw the precision away a line after it
    /// was established. That contagion is what lets a pipeline compute
    /// `line_total` once, exactly, and have every `sum` downstream agree.
    static func wantsExact(
        _ mode: NumericMode, _ left: any Sendable, _ right: any Sendable
    ) -> Bool {
        mode == .exact || left is AROCurrency || right is AROCurrency
    }

    /// `+ - * / %` in exact base 10.
    ///
    /// A non-numeric operand is a type mismatch here rather than a silent
    /// zero: the whole point of the annotation is that the author cares what
    /// the number is.
    static func exactOperation(
        _ left: any Sendable, _ right: any Sendable, symbol: String
    ) throws -> any Sendable {
        guard let l = AROCurrency.from(left) else {
            throw ExpressionError.typeMismatch(
                "Cannot read \(type(of: left)) as an exact amount for '\(symbol)'")
        }
        guard let r = AROCurrency.from(right) else {
            throw ExpressionError.typeMismatch(
                "Cannot read \(type(of: right)) as an exact amount for '\(symbol)'")
        }
        do {
            switch symbol {
            case "+": return try l.adding(r)
            case "-": return try l.subtracting(r)
            case "*": return try l.multiplied(by: r)
            case "/": return try l.divided(by: r)
            case "%": return try l.remainder(dividingBy: r)
            default:
                throw ExpressionError.typeMismatch(
                    "'\(symbol)' has no exact-decimal form")
            }
        } catch let error as AROCurrencyError {
            // Re-thrown as the runtime error shape every other arithmetic
            // failure uses, so the statement reconstruction reads the same.
            throw ActionError.runtimeError(error.description)
        }
    }

    private func intOperation(
        _ left: any Sendable,
        _ right: any Sendable,
        symbol: String,
        _ op: (Int, Int) -> (partialValue: Int, overflow: Bool)
    ) throws -> any Sendable {
        if Self.wantsExact(numericMode, left, right) {
            return try Self.exactOperation(left, right, symbol: symbol)
        }
        guard let l = left as? Int, let r = right as? Int else {
            throw ExpressionError.typeMismatch("Expected integers for modulo operation")
        }
        // Modulo is division: guard the zero divisor so `<a> % 0` raises a
        // catchable runtime error instead of trapping the process. Mirrors
        // the `.divide` Int/Int guard above and keeps the interpreter from
        // crashing where the compiled runtime (evaluateBinaryOp) does not.
        guard r != 0 else { throw ActionError.runtimeError("Division by zero") }
        // Int.min % -1 overflows in the same way Int.min / -1 does.
        let (value, overflow) = op(l, r)
        guard !overflow else { throw Self.overflowError(l, symbol, r) }
        return value
    }

    private func compareValues(_ left: any Sendable, _ right: any Sendable, _ compare: (Double, Double) -> Bool) throws -> Bool {
        // Date comparison (ARO-0041)
        if let leftDate = getARODate(from: left), let rightDate = getARODate(from: right) {
            let leftTime = leftDate.date.timeIntervalSince1970
            let rightTime = rightDate.date.timeIntervalSince1970
            return compare(leftTime, rightTime)
        }

        // Exact amounts compare exactly (GitLab #906): two amounts a cent
        // apart at the limit of Double's precision must not come out equal.
        // The `compare` closure is fed -1/0/1, which answers every one of
        // `<`, `>`, `<=`, `>=` correctly.
        if left is AROCurrency || right is AROCurrency,
           let l = AROCurrency.from(left), let r = AROCurrency.from(right) {
            return compare(Double(l.compare(r)), 0)
        }

        let l = try asDouble(left)
        let r = try asDouble(right)
        return compare(l, r)
    }

    /// Get an ARODate from various input types (ARO-0041)
    private func getARODate(from value: any Sendable) -> ARODate? {
        if let date = value as? ARODate {
            return date
        }
        if let str = value as? String {
            // Asking whether this string is a date. Unparseable means "not a
            // date", which the nil return says; the caller decides if that matters.
            return try? ARODate.parse(str)
        }
        return nil
    }

    private func asDouble(_ value: any Sendable) throws -> Double {
        if let i = value as? Int { return Double(i) }
        if let d = value as? Double { return d }
        if let c = value as? AROCurrency { return c.doubleValue }
        if let s = value as? String, let d = Double(s) { return d }
        throw ExpressionError.typeMismatch("Cannot convert \(type(of: value)) to number")
    }

    /// An operand of `and` / `or` / `not`, as the boolean it must be.
    ///
    /// This was the fifth competing truthiness rule (GitLab #644): a
    /// non-empty string or array was true and *anything unrecognised* was
    /// true, so `when <user> and <admin>` was true for two records whatever
    /// they contained, and `not <name>` was false for every name. ARO-0002
    /// says conditions are boolean expressions; `Int` stays because 0/1 is
    /// how a compiled binary carries one across the C ABI.
    ///
    /// Naming the operator matters here — the operand is usually a noun, and
    /// the author needs to know which half of the condition the runtime could
    /// not read.
    private func asBool(_ value: any Sendable, operator op: String) throws -> Bool {
        guard let b = AROTruthiness.strict(value) else {
            throw ExpressionError.typeMismatch(
                "'\(op)' needs a condition on each side, but was given "
                + "\(type(of: value)). Compare it first: <count> > 0, "
                + "<name> != \"\".")
        }
        return b
    }

    private func areEqual(_ left: any Sendable, _ right: any Sendable) -> Bool {
        // Handle nil comparison
        if isNil(left) && isNil(right) { return true }
        if isNil(left) || isNil(right) { return false }

        // Date comparison (ARO-0041)
        if let leftDate = getARODate(from: left), let rightDate = getARODate(from: right) {
            return leftDate == rightDate
        }

        // String comparison
        if let l = left as? String, let r = right as? String { return l == r }

        // Numeric comparison
        if let l = left as? Int, let r = right as? Int { return l == r }
        if let l = left as? Double, let r = right as? Double { return l == r }
        if let l = left as? Int, let r = right as? Double { return Double(l) == r }
        if let l = left as? Double, let r = right as? Int { return l == Double(r) }

        // Exact amounts compare exactly, and compare equal to the Int or
        // Double that spells the same number (GitLab #906). Without this the
        // fallback below compared "7.20" to "7.2" as text.
        if left is AROCurrency || right is AROCurrency,
           let l = AROCurrency.from(left), let r = AROCurrency.from(right) {
            return l == r
        }

        // Boolean comparison
        if let l = left as? Bool, let r = right as? Bool { return l == r }

        // String representation comparison as fallback
        return "\(left)" == "\(right)"
    }

    private func isNil(_ value: any Sendable) -> Bool {
        if value is NullValue { return true }
        if case Optional<Any>.none = value { return true }
        return false
    }

    private func containsValue(_ container: any Sendable, _ element: any Sendable) -> Bool {
        // Date range membership check (ARO-0041)
        // For "when <date> in <range>" the container is the range and element is the date
        if let range = container as? ARODateRange, let date = getARODate(from: element) {
            return range.contains(date)
        }
        // Reverse check: "when <date> in <range>" might have swapped order
        if let range = element as? ARODateRange, let date = getARODate(from: container) {
            return range.contains(date)
        }

        if let array = container as? [any Sendable] {
            return array.contains { areEqual($0, element) }
        }
        if let str = container as? String, let substr = element as? String {
            // Substring match (issue #296). Swift's `String.contains("")`
            // returns false, but every string conceptually contains the
            // empty string — special-case it so the operator matches the
            // mathematical reading callers expect.
            return substr.isEmpty || str.contains(substr)
        }
        if let dict = container as? [String: any Sendable], let key = element as? String {
            return dict[key] != nil
        }
        return false
    }

    /// `<a> subset of <b>` — is every element of `a` present in `b`?
    /// (ARO-0042 §3.6, GitLab #864.)
    ///
    /// Set semantics, not multiset: `[1, 1]` is a subset of `[1]`, because the
    /// question is about membership and a duplicate does not make a new
    /// member. The collection-producing operations of ARO-0042 are multiset,
    /// and this deliberately is not — "does this list contain everything that
    /// one does" is the question people ask, and counting duplicates answers a
    /// different one.
    ///
    /// The empty set is a subset of everything, including itself. That is the
    /// mathematical convention and also the useful one: "the roles this route
    /// requires" being empty means every caller is allowed.
    private func isSubset(_ subset: any Sendable, of superset: any Sendable) -> Bool {
        // Objects: every key of A present in B with an equal value.
        if let a = subset as? [String: any Sendable] {
            guard let b = superset as? [String: any Sendable] else { return false }
            return a.allSatisfy { key, value in
                guard let other = b[key] else { return false }
                return areEqual(value, other)
            }
        }

        // Strings: every character of A appears somewhere in B.
        if let a = subset as? String, let b = superset as? String {
            let characters = Set(b)
            return a.allSatisfy { characters.contains($0) }
        }

        // Lists — and a bare scalar as a one-element list, so
        // `when "admin" subset of <roles>` reads the way it looks.
        let elements: [any Sendable] = (subset as? [any Sendable]) ?? [subset]
        guard superset is [any Sendable] || superset is String
                || superset is [String: any Sendable] else { return false }
        return elements.allSatisfy { containsValue(superset, $0) }
    }

    /// Text for an affix test. A `starts with` on a number is a
    /// reasonable thing to write (`when <code> starts with "4"`), so the
    /// operand is rendered rather than required to already be a String.
    private func affixText(_ value: any Sendable) -> String {
        if let s = value as? String { return s }
        if let i = value as? Int { return String(i) }
        if let d = value as? Double {
            return d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : String(d)
        }
        if let b = value as? Bool { return b ? "true" : "false" }
        return String(describing: value)
    }

    private func matchesPattern(_ value: any Sendable, _ pattern: any Sendable) -> Bool {
        guard let str = value as? String else {
            return false
        }

        var patternStr: String
        var flags: String = ""

        // Check if pattern is a regex literal (dictionary with pattern and flags)
        if let regexDict = pattern as? [String: any Sendable],
           let p = regexDict["pattern"] as? String {
            patternStr = p
            flags = (regexDict["flags"] as? String) ?? ""
        } else if let p = pattern as? String {
            patternStr = p
        } else {
            return false
        }

        var options: ARORegexOptions = []
        if flags.contains("i") { options.insert(.caseInsensitive) }
        if flags.contains("s") { options.insert(.dotMatchesLineSeparators) }
        if flags.contains("m") { options.insert(.anchorsMatchLines) }

        return RegexCache.shared.matches(patternStr, in: str, options: options)
    }

    private func checkType(_ value: any Sendable, typeName: String) -> Bool {
        switch typeName.lowercased() {
        case "string": return value is String
        case "number", "integer", "int": return value is Int || value is Double
        case "float", "double": return value is Double
        case "boolean", "bool": return value is Bool
        case "list", "array": return value is [any Sendable]
        case "map", "dictionary", "object": return value is [String: any Sendable]
        case "null", "nil": return value is NullValue || isNil(value)
        default: return false
        }
    }
}

// MARK: - Null Value

/// Represents a null value in ARO expressions
public struct NullValue: Sendable, Equatable, CustomStringConvertible {
    public static let null = NullValue()
    private init() {}

    public var description: String { "null" }
}

// MARK: - Expression Errors

/// Errors that can occur during expression evaluation
public enum ExpressionError: Error, CustomStringConvertible {
    case undefinedVariable(String)
    case undefinedMember(String)
    case typeMismatch(String)
    case indexOutOfBounds(Int, count: Int)
    case unsupportedExpression(String)

    public var description: String {
        switch self {
        case .undefinedVariable(let name):
            return "Undefined variable: \(name)"
        case .undefinedMember(let name):
            return "Undefined member: \(name)"
        case .typeMismatch(let msg):
            return "Type mismatch: \(msg)"
        case .indexOutOfBounds(let index, let count):
            // Same wording as `ActionError.indexOutOfBounds` and the
            // compiled bridge (GitLab #843) — one behaviour deserves one
            // sentence, whichever of the three paths produced it.
            if count == 0 {
                return "index \(index) on an empty list"
            }
            return "index \(index) is past the end of a \(count)-element list "
                + "(valid indices are 0 to \(count - 1))"
        case .unsupportedExpression(let type):
            return "Unsupported expression type: \(type)"
        }
    }
}
