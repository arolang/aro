// ============================================================
// ComputeAction.swift
// ARO Runtime - Compute and Transform Action Implementations
// ============================================================

import Foundation
import AROParser
import Crypto

// MARK: - Helper Functions

/// Resolves the operation name from a result descriptor.
///
/// This function enables two syntax patterns:
/// 1. **New syntax** `<variable: operation>`: specifier defines the operation, base is the variable name
/// 2. **Legacy syntax** `<operation>`: base is both the variable name and operation (for known operations)
///
/// - Parameters:
///   - result: The result descriptor from the statement
///   - knownOperations: Set of known operation names for backward compatibility
///   - fallback: Default value if no operation can be determined
/// - Returns: The operation name to use
private func resolveOperationName(
    from result: ResultDescriptor,
    object: ObjectDescriptor,
    knownOperations: Set<String>,
    fallback: String
) -> String {
    // Priority 1: Explicit specifiers (new syntax: <var: operation> or <var: plugin.qualifier>)
    // Join all specifiers with '.' to support namespaced qualifier form (e.g., plugin-name.qualifier)
    if !result.specifiers.isEmpty {
        return result.specifiers.joined(separator: ".")
    }

    // Priority 2: Base name if it's a known operation (legacy syntax: <operation>)
    //
    // Only when the object is something to *apply* an operation to. Where the
    // object slot holds an expression, the user has written arithmetic and the
    // result's name is a name:
    //
    //     Compute the <difference> from <x> - <y>.
    //
    // `difference` is also a set operation (ARO-0042), and reading it as one
    // made that statement mean subtraction interpreted and a set difference
    // compiled — which then failed for want of a `with` clause while the
    // binary still exited `[OK]` (GitLab #903).
    //
    // The interpreter never saw it: `FeatureSetExecutor`'s fast path binds an
    // expression and skips the action when the result carries no qualifier, so
    // only the compiled path reached here. Fixing it in the action rather than
    // in that fast path is what makes the two modes agree by construction —
    // whoever dispatches, the answer is the same.
    //
    // `Compute the <length> from <text>.` is unaffected: a bare variable
    // reference is not an expression object, so the legacy spelling still
    // resolves its operation from the name.
    if !object.isExpressionValue,
       knownOperations.contains(result.base.lowercased()) {
        return result.base
    }

    // Priority 3: Fallback default
    return fallback
}

/// The value an object clause denotes, with `<record: field>` read as the
/// field it names (GitLab #594).
///
/// `Compute` and `Create` resolved `object.base` and dropped the specifiers, so
/// `Compute the <doubled> from <item: price>.` bound the whole `item` record
/// and `Compute the <upper: uppercase> from <item: name>.` uppercased every key
/// and value in it. Nothing said so: it checked clean and exited `[OK]`.
///
/// The same statement with an operator — `<item: price> * 2` — always worked,
/// because the parser makes that an expression and the expression evaluator
/// resolves member access properly. So the two halves of one statement
/// disagreed about what `<item: price>` meant.
///
/// A specifier that names nothing on the value is an error, as it is for
/// `Extract`, rather than quietly yielding the container.
private func resolveObjectValue(
    _ object: ObjectDescriptor,
    context: ExecutionContext
) throws -> any Sendable {
    try context.resolveWithSpecifiers(object.base, specifiers: object.specifiers)
}

// MARK: - Compute Actions

/// Computes a value from inputs
///
/// The Compute action is an OWN action that performs internal computation.
/// It uses the result specifiers to determine the computation name and
/// the object as input.
///
/// ## Example
/// ```
/// <Compute> the <password: hash> for the <user: credentials>.
/// ```
public struct ComputeAction: SynchronousAction {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["compute", "calculate", "derive"]
    public static let validPrepositions: Set<Preposition> = [.from, .for, .with]

    public init() {}

    // MARK: - #326: table-driven computation dispatch
    //
    // Built-in computations were a 100-line switch keyed by the
    // canonical operation name. Each new operation grew the switch and
    // bumped the cyclomatic complexity of the same method. Move them
    // into a name→closure registry so adding an op is one entry instead
    // of one more branch in the giant switch, and so the operation set
    // can be enumerated for documentation and tests.
    //
    // Each operation receives the resolved input plus the calling
    // ExecutionContext (for `_with_`, `_to_`, `_expression_` and
    // service lookups) and returns the computed value. Operations that
    // need to surface a "use the async path" signal still throw
    // `NeedsAsyncExecution`; everything else throws `ActionError`.

    typealias ComputeOp = @Sendable (any Sendable, any ExecutionContext) throws -> any Sendable

    /// One built-in qualifier: how to run it, and what to say about
    /// it when something asks what exists.
    ///
    /// The metadata rides along with the implementation on purpose
    /// (GitLab #486). It used to live in a hand-written list inside
    /// `QualifierRegistry`, which drifted to 15 entries while this
    /// table grew to 25 — so `aro actions --qualifiers` under-reported
    /// the runtime, and any catalog generated from it inherited the
    /// gap. One table, one truth.
    public struct BuiltInQualifier: Sendable {
        public let name: String
        public let inputTypes: Set<QualifierInputType>
        public let acceptsParameters: Bool
        public let summary: String
        let op: ComputeOp
    }

    /// Every built-in Compute qualifier, in documentation order.
    static let builtInQualifiers: [BuiltInQualifier] = [
        .init(name: "hash", inputTypes: Set(QualifierInputType.allCases),
              acceptsParameters: false,
              summary: "SHA-256 digest, hex-encoded", op: Self.opHash),
        .init(name: "sha256", inputTypes: Set(QualifierInputType.allCases),
              acceptsParameters: false,
              summary: "SHA-256 digest, hex-encoded (alias of hash)",
              op: Self.opHash),
        .init(name: "length", inputTypes: [.string, .list, .object],
              acceptsParameters: false,
              summary: "Count elements or characters", op: Self.opLength),
        .init(name: "count", inputTypes: [.string, .list, .object],
              acceptsParameters: false,
              summary: "Count elements or characters (alias of length)",
              op: Self.opLength),
        .init(name: "uppercase", inputTypes: [.string], acceptsParameters: false,
              summary: "Convert to UPPERCASE", op: Self.opUppercase),
        .init(name: "lowercase", inputTypes: [.string], acceptsParameters: false,
              summary: "Convert to lowercase", op: Self.opLowercase),
        .init(name: "trim", inputTypes: [.string], acceptsParameters: false,
              summary: "Strip leading and trailing whitespace", op: Self.opTrim),
        .init(name: "identity", inputTypes: Set(QualifierInputType.allCases),
              acceptsParameters: false,
              summary: "Pass-through (no-op)", op: Self.opIdentity),
        .init(name: "clip", inputTypes: [.string], acceptsParameters: true,
              summary: "Truncate string to width", op: Self.opClip),
        .init(name: "take", inputTypes: [.string, .list], acceptsParameters: true,
              summary: "First N elements", op: Self.opTake),
        .init(name: "date", inputTypes: [.string], acceptsParameters: false,
              summary: "Parse ISO 8601 string to date", op: Self.opDate),
        .init(name: "format", inputTypes: [.string], acceptsParameters: true,
              summary: "Format date with pattern", op: Self.opFormat),
        .init(name: "distance", inputTypes: [.string], acceptsParameters: true,
              summary: "Date distance between two dates", op: Self.opDistance),
        .init(name: "intersect", inputTypes: [.list, .object], acceptsParameters: true,
              summary: "Set intersection", op: Self.opIntersect),
        .init(name: "difference", inputTypes: [.list, .object], acceptsParameters: true,
              summary: "Set difference", op: Self.opDifference),
        .init(name: "union", inputTypes: [.list, .object], acceptsParameters: true,
              summary: "Set union", op: Self.opUnion),
        .init(name: "symmetric-difference", inputTypes: [.list, .string, .object],
              acceptsParameters: true,
              summary: "Elements in exactly one of the two (ARO-0042 §3.7)",
              op: Self.opSymmetricDifference),
        .init(name: "markdown", inputTypes: [.string], acceptsParameters: false,
              summary: "Render markdown to HTML", op: Self.opMarkdown),
        // Encoding / escaping primitives (GitLab #482)
        .init(name: "html-escape", inputTypes: [.string], acceptsParameters: false,
              summary: "Escape & < > \" ' for HTML", op: Self.opHTMLEscape),
        .init(name: "url-encode", inputTypes: [.string], acceptsParameters: false,
              summary: "Percent-encode a query value", op: Self.opURLEncode),
        .init(name: "url-decode", inputTypes: [.string], acceptsParameters: false,
              summary: "Decode a percent-encoded value", op: Self.opURLDecode),
        // URL arithmetic (ARO-0019 §3.1a, GitLab #859). `url-encode` and
        // `url-decode` were already here, so the namespace and the precedent
        // were too — what was missing is everything you do to a URL that is
        // not escaping it.
        .init(name: "url-resolve", inputTypes: [.string], acceptsParameters: true,
              summary: "Resolve a relative URL against a base; "
                     + "with { base: … } or with <base>", op: Self.opURLResolve),
        .init(name: "url-defragment", inputTypes: [.string], acceptsParameters: false,
              summary: "The URL without its #fragment", op: Self.opURLDefragment),
        .init(name: "url-normalize", inputTypes: [.string], acceptsParameters: false,
              summary: "Lowercase scheme and host, remove . and .. and a "
                     + "default port", op: Self.opURLNormalize),
        .init(name: "url-parts", inputTypes: [.string], acceptsParameters: false,
              summary: "Split into scheme, host, port, path, query, fragment",
              op: Self.opURLParts),
        .init(name: "base64-encode", inputTypes: [.string], acceptsParameters: false,
              summary: "Standard Base64 encode", op: Self.opBase64Encode),
        .init(name: "base64-decode", inputTypes: [.string], acceptsParameters: false,
              summary: "Standard Base64 decode", op: Self.opBase64Decode),
        .init(name: "base64url-encode", inputTypes: [.string], acceptsParameters: false,
              summary: "URL-safe Base64 encode (JWTs)", op: Self.opBase64URLEncode),
        .init(name: "base64url-decode", inputTypes: [.string], acceptsParameters: false,
              summary: "URL-safe Base64 decode", op: Self.opBase64URLDecode),
        .init(name: "json-escape", inputTypes: [.string], acceptsParameters: false,
              summary: "Escape for a JSON string literal", op: Self.opJSONEscape),
        .init(name: "replace", inputTypes: [.string], acceptsParameters: true,
              summary: "Substring replacement", op: Self.opReplace),
        // Collection / text primitives (GitLab #486). Each of these
        // was among the names `aro ask` invented most often, which is
        // the strongest evidence there is that the gap was real: the
        // model reached for them because the idiom they replace runs
        // to three statements.
        .init(name: "lines", inputTypes: [.string], acceptsParameters: false,
              summary: "Split text into a list of lines (no phantom "
                     + "trailing element)", op: Self.opLines),
        .init(name: "join", inputTypes: [.list], acceptsParameters: true,
              summary: "Join a collection into a string; "
                     + "with { separator: \", \" }", op: Self.opJoin),
        .init(name: "sum", inputTypes: [.list], acceptsParameters: false,
              summary: "Total of a numeric collection", op: Self.opSum),
        .init(name: "avg", inputTypes: [.list], acceptsParameters: false,
              summary: "Arithmetic mean of a numeric collection", op: Self.opAverage),
        .init(name: "average", inputTypes: [.list], acceptsParameters: false,
              summary: "Arithmetic mean (alias of avg)", op: Self.opAverage),
        .init(name: "unique", inputTypes: [.string, .list], acceptsParameters: false,
              summary: "Remove duplicates, preserving first-seen order",
              op: Self.opUnique),
        .init(name: "random", inputTypes: [.string, .list, .int, .double],
              acceptsParameters: false,
              summary: "A random element, or a random Int below a bound",
              op: Self.opRandom),
        // Paths (ARO-0036 §9, GitLab #861). Pure functions on a string, so
        // they belong here rather than in a file action: none of them touches
        // the filesystem, and `absolute` only consults the working directory.
        .init(name: "basename", inputTypes: [.string], acceptsParameters: false,
              summary: "Last path component, extension included", op: Self.opBasename),
        .init(name: "dirname", inputTypes: [.string], acceptsParameters: false,
              summary: "Everything before the last path component", op: Self.opDirname),
        .init(name: "extension", inputTypes: [.string], acceptsParameters: false,
              summary: "File extension without the dot; empty when there is none",
              op: Self.opExtension),
        .init(name: "stem", inputTypes: [.string], acceptsParameters: false,
              summary: "Last path component without its extension", op: Self.opStem),
        .init(name: "absolute", inputTypes: [.string], acceptsParameters: false,
              summary: "Resolved against the working directory, . and .. removed",
              op: Self.opAbsolute),
        .init(name: "path-join", inputTypes: [.string, .list], acceptsParameters: true,
              summary: "Join path components with exactly one separator; "
                     + "with <name> or with [\"a\", \"b\"]", op: Self.opPathJoin),
        // Regex capture groups (ARO-0037 §7, GitLab #858). The pattern
        // comes from the `by /…/` clause Split already owns, so one
        // regex spelling covers both actions.
        .init(name: "captures", inputTypes: [.string], acceptsParameters: true,
              summary: "First regex match as a record of its capture groups; "
                     + "by /pattern/flags", op: Self.opCaptures),
        .init(name: "all-captures", inputTypes: [.string], acceptsParameters: true,
              summary: "Every regex match, as a list of capture records; "
                     + "by /pattern/flags", op: Self.opAllCaptures),
        // Money (GitLab #517).
        .init(name: "fixed", inputTypes: [.int, .double, .string],
              acceptsParameters: true,
              summary: "Round to a fixed number of decimal places "
                     + "(2 by default); with { places: 3 }", op: Self.opFixed),
    ]

    /// Canonical computation name → implementation, derived from
    /// `builtInQualifiers` so the two can never disagree.
    private static let computations: [String: ComputeOp] = Dictionary(
        uniqueKeysWithValues: builtInQualifiers.map { ($0.name, $0.op) }
    )

    /// Names recognised by the fast-path resolver. Derived from the
    /// registry plus the synonym for `count` (which `computations`
    /// already covers via a duplicate entry).
    private static let knownComputationNames: Set<String> = Set(computations.keys)

    // MARK: - Synchronous fast path (no Task.detached overhead in binary mode)

    public func executeSynchronously(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) throws -> any Sendable {
        try validatePreposition(object.preposition)

        let input = try resolveObjectValue(object, context: context)

        // #326: name set comes from the registry. Markdown is a
        // built-in but explicitly *not* in `knownComputations` because
        // it shouldn't be auto-resolved by qualifier inference — it's
        // only reachable via an explicit `:markdown` qualifier or the
        // result identifier.
        let computationName = resolveOperationName(
            from: result,
            object: object,
            knownOperations: Self.knownComputationNames,
            fallback: "identity"
        )

        // Qualifier chain — `a|b` applied left-to-right (ARO-0019 §3.3,
        // GitLab #492). Each stage descends the same ladder a lone
        // qualifier does (plugin registry → date offset → built-in
        // table), so mixed chains like `stats.sort|take` or `date|+1d`
        // work, and an unknown stage names *itself*, not the whole
        // chain. This used to hand the chain to `resolveChain`, which
        // only knows plugin registrations — a chain of built-ins fell
        // through and the whole string ("trim|uppercase") reached the
        // computation lookup as one name.
        if computationName.contains("|") {
            // A streamed input folds or materializes stage by stage on
            // the async path.
            if input is any UnreadBody || input is AnyStreamingValue {
                throw NeedsAsyncExecution()
            }
            let value = try Self.applyChain(computationName, to: input, context: context)
            return ResultTypeCoercion.coerce(value, to: result.asType)
        }

        // Plugin qualifier — synchronous when the qualifier registry is sync
        // Pass with-clause parameters if present (bound as _with_ by FeatureSetExecutor)
        let withParams: [String: any Sendable]? = context.resolveAny("_with_") as? [String: any Sendable]
        if let pluginResult = try context.container.qualifierRegistry.resolve(computationName, value: input, withParams: withParams) {
            return pluginResult
        }

        // Date offset — synchronous
        if DateOffset.isOffsetPattern(computationName) {
            return try computeDateOffset(input: input, offsetPattern: computationName, context: context)
        }

        // An unread request body (GitLab #477). A folding qualifier answers
        // its question while the bytes go past and needs the async path;
        // anything else needs the body as a value, which the executor has
        // already materialized before getting here.
        if input is any UnreadBody, BodyFold.forQualifier(computationName) != nil {
            throw NeedsAsyncExecution()
        }

        // Built-in computations — all synchronous except "count" on
        // streaming input, which throws NeedsAsyncExecution from the
        // length op. Markdown is the one entry not in
        // `knownComputationNames` so it stays explicit.
        let canonical = computationName.lowercased()
        if canonical == "markdown" {
            return try Self.opMarkdown(input, context)
        }
        if let op = Self.computations[canonical] {
            // GitLab #475: honour `as <Type>` on the result. Expression-valued
            // statements are already evaluated in the right numeric mode by
            // FeatureSetExecutor; this covers the operation paths, e.g.
            // `Compute the <n: length> as Float from <s>.`
            return ResultTypeCoercion.coerce(try op(input, context), to: result.asType)
        }

        // GitLab #486: an explicit qualifier that resolves to nothing
        // is a bug, and until now it silently returned the input
        // unchanged. That made every hallucinated qualifier —
        // `<total: lines>`, `<n: sum>`, 202 distinct names across the
        // training corpus — compile, check clean, run green, and
        // print the wrong answer. The namespace is closed (built-ins
        // + registered plugin qualifiers + date offsets), so there is
        // no case where an unrecognised name is correct.
        //
        // Only *explicit* qualifiers reach here. A result with no
        // specifiers resolves to `identity`, which is registered, so
        // plain `Compute the <total> from <a> + <b>` is untouched.
        if !result.specifiers.isEmpty {
            throw ActionError.unknownComputation(
                name: computationName,
                known: Self.knownComputationNames,
                chain: nil)
        }
        return ResultTypeCoercion.coerce(input, to: result.asType)
    }

    // MARK: - Qualifier chains (ARO-0019 §3.3, GitLab #492)

    /// The stages of a chain qualifier, in application order.
    ///
    /// An empty stage (`trim|`, `a||b`) is an error rather than a
    /// silently dropped element — the written form does not say what
    /// the author meant, and guessing is how #486's silent
    /// pass-through went unnoticed.
    static func chainStages(of chainName: String) throws -> [String] {
        let stages = chainName.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard stages.allSatisfy({ !$0.isEmpty }) else {
            throw ActionError.runtimeError(
                "Empty stage in Compute qualifier chain '\(chainName)' — "
                + "every '|' needs a qualifier on both sides, e.g. 'trim|uppercase'")
        }
        return stages
    }

    /// Applies a chain of qualifiers left-to-right; each stage's
    /// output is the next stage's input.
    static func applyChain(
        _ chainName: String,
        to input: any Sendable,
        context: ExecutionContext
    ) throws -> any Sendable {
        var current: any Sendable = input
        for stage in try chainStages(of: chainName) {
            current = try applyStage(stage, to: current, chain: chainName, context: context)
        }
        return current
    }

    /// One stage of a chain, through the same resolution ladder a lone
    /// qualifier descends: plugin registry, then date offset, then the
    /// built-in table. The namespace stays closed (GitLab #486): a
    /// stage that resolves to nothing is an error naming the stage,
    /// with the chain it sat in for context.
    ///
    /// The statement's `with` clause is shared across the chain (the
    /// same rule `QualifierRegistry.resolveChain` applies to plugin
    /// chains): built-in stages read `_with_` from the context
    /// themselves, plugin stages receive it explicitly.
    static func applyStage(
        _ name: String,
        to value: any Sendable,
        chain: String,
        context: ExecutionContext
    ) throws -> any Sendable {
        let withParams = context.resolveAny("_with_") as? [String: any Sendable]
        if let pluginResult = try context.container.qualifierRegistry.resolve(
            name, value: value, withParams: withParams) {
            return pluginResult
        }
        if DateOffset.isOffsetPattern(name) {
            return try ComputeAction().computeDateOffset(
                input: value, offsetPattern: name, context: context)
        }
        if let op = computations[name.lowercased()] {
            return try op(value, context)
        }
        throw ActionError.unknownComputation(
            name: name,
            known: knownComputationNames,
            chain: chain)
    }

    // MARK: - #326: extracted computation implementations
    //
    // Each method is reachable from `computations` and from a fast
    // path above (when the operation name needs explicit handling).
    // Signatures are uniform so the registry's `ComputeOp` typealias
    // can store all of them. Prefix is `op` to avoid shadowing the
    // existing instance helpers (`computeIntersect`, `computeUnion`,
    // …) that take their operands directly.

    private static func opHash(_ input: any Sendable, _ context: any ExecutionContext) throws -> any Sendable {
        let stringToHash: String
        if let str = input as? String {
            stringToHash = str
        // `isValidJSONObject` has already said this serialises; the `try?` covers
        // only the residual encoder failure, and falling through to the
        // `String(describing:)` branch below hashes the same value either way.
        } else if JSONSerialization.isValidJSONObject(input),
                  let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
                  let json = String(data: data, encoding: .utf8) {
            stringToHash = json
        } else {
            stringToHash = "\(input)"
        }
        guard let data = stringToHash.data(using: .utf8) else {
            throw ActionError.ioError("Failed to encode string as UTF-8")
        }
        let hash = SHA256.hash(data: data)
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }

    /// Implements both `length` and `count` (registry has two entries
    /// pointing at this method).
    private static func opLength(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        if let str = input as? String { return str.count }
        if let arr = input as? [any Sendable] { return arr.count }
        if let dict = input as? [String: any Sendable] { return dict.count }
        // Streaming inputs need async — fall back to Task path
        if input is AnyStreamingValue { throw NeedsAsyncExecution() }
        return input
    }

    private static func opUppercase(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        if let str = input as? String { return str.uppercased() }
        return String(describing: input).uppercased()
    }

    private static func opLowercase(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        if let str = input as? String { return str.lowercased() }
        return String(describing: input).lowercased()
    }

    private static func opTrim(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        let str = input as? String ?? String(describing: input)
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func opIdentity(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        input
    }

    // MARK: - Encoding / escaping (GitLab #482)

    /// Coerces the operand to a String the same way `opTrim`/`opUppercase` do,
    /// so encoding a number or a bool works rather than erroring.
    private static func asText(_ input: any Sendable) -> String {
        input as? String ?? String(describing: input)
    }

    private static func opHTMLEscape(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        StringEncoding.htmlEscape(asText(input))
    }

    private static func opURLEncode(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        StringEncoding.urlEncode(asText(input))
    }

    private static func opURLDecode(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        StringEncoding.urlDecode(asText(input))
    }

    private static func opBase64Encode(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        StringEncoding.base64Encode(asText(input))
    }

    private static func opBase64Decode(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        let text = asText(input)
        guard let decoded = StringEncoding.base64Decode(text) else {
            throw ActionError.runtimeError("Cannot base64-decode the value: not valid Base64 UTF-8")
        }
        return decoded
    }

    private static func opBase64URLEncode(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        StringEncoding.base64URLEncode(asText(input))
    }

    private static func opBase64URLDecode(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        let text = asText(input)
        guard let decoded = StringEncoding.base64URLDecode(text) else {
            throw ActionError.runtimeError("Cannot base64url-decode the value: not valid Base64URL UTF-8")
        }
        return decoded
    }

    private static func opJSONEscape(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        StringEncoding.jsonEscape(asText(input))
    }

    /// `Compute the <out: replace> from <text> with { find: "-", replace: "_" }.`
    ///
    /// Takes its arguments from the `with` clause because it needs two of them,
    /// which the single-qualifier shape cannot express. `find` may not be empty —
    /// replacing the empty string is a no-op at best and ambiguous at worst, so
    /// it is reported rather than silently ignored.
    private static func opReplace(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        let text = asText(input)
        guard let config = context.resolveAny("_with_") as? [String: any Sendable] else {
            throw ActionError.missingRequiredField(
                "replace requires 'with { find: \"…\", replace: \"…\" }'"
            )
        }
        guard let find = config["find"] as? String, !find.isEmpty else {
            throw ActionError.missingRequiredField("replace requires a non-empty 'find'")
        }
        let replacement = config["replace"] as? String ?? ""
        return text.replacingOccurrences(of: find, with: replacement)
    }

    // MARK: - URL arithmetic (ARO-0019 §3.1a, GitLab #859)

    /// The base a `url-resolve` was given: `with { base: … }` or `with <base>`.
    private static func resolveBase(_ context: ExecutionContext) -> String? {
        if let config = context.resolveAny("_with_") as? [String: any Sendable],
           let base = config["base"] {
            return asText(base)
        }
        for slot in ["_with_", "_literal_"] {
            if let value = context.resolveAny(slot), !(value is [String: any Sendable]) {
                let text = asText(value)
                if !text.isEmpty { return text }
            }
        }
        return nil
    }

    /// `Compute the <abs: url-resolve> from <href> with { base: <page-url> }.`
    ///
    /// Resolution is RFC 3986's, via `URL(string:relativeTo:)` — which is the
    /// point of having this at all. The crawler chapter built it out of
    /// `Split` and concatenation, and that is wrong for `../`, for a
    /// protocol-relative `//host/path`, and for a fragment on a relative link.
    ///
    /// An absolute input is returned unchanged, so resolving a page's links
    /// does not need to ask which kind each one is.
    private static func opURLResolve(_ input: any Sendable,
                                     _ context: ExecutionContext) throws -> any Sendable {
        let href = asText(input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let base = resolveBase(context) else {
            throw ActionError.missingRequiredField(
                field: "a base: with { base: \"https://example.com/a/b\" }",
                action: "Compute url-resolve")
        }
        guard let baseURL = URL(string: base.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ActionError.invalidInput(
                "Compute url-resolve: the base must be an absolute URL", received: base)
        }
        guard let resolved = URL(string: href, relativeTo: baseURL) else {
            // Not a URL at all. Returning the input unchanged would be the
            // silent-wrong-answer this qualifier exists to remove.
            throw ActionError.invalidInput(
                "Compute url-resolve: not a URL", received: href)
        }
        return resolved.absoluteURL.absoluteString
    }

    /// The URL without its `#fragment`.
    ///
    /// A fragment is a client-side pointer into a document, so two URLs that
    /// differ only there are the same *request* — which is why a crawler has
    /// to strip it before deciding whether it has seen a page.
    private static func opURLDefragment(_ input: any Sendable,
                                        _ context: ExecutionContext) throws -> any Sendable {
        // Lexical, deliberately: RFC 3986 reserves `#`, so a literal one must
        // be written `%23` and the first raw `#` is always where the fragment
        // starts. Cutting there is exact.
        //
        // Going through `URLComponents` would also be exact for a well-formed
        // URL and *wrong* for anything else: it re-renders what it parsed, so
        // `"not a url#frag"` came back `"not%20a%20url"` — a value this
        // qualifier was only asked to truncate, quietly re-encoded.
        let text = asText(input)
        guard let hash = text.firstIndex(of: "#") else { return text }
        return String(text[..<hash])
    }

    /// Lowercase the scheme and host, remove `.` and `..`, and drop a port
    /// that is the scheme's default.
    ///
    /// The three things that make two spellings of one address compare
    /// unequal. It does **not** touch the path's case or the query's order:
    /// a path is case-sensitive on most servers and a query's order can carry
    /// meaning, so "normalising" either would change what the URL means.
    private static func opURLNormalize(_ input: any Sendable,
                                       _ context: ExecutionContext) throws -> any Sendable {
        let text = asText(input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: text) else { return text }

        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()

        let defaultPorts = ["http": 80, "https": 443, "ftp": 21, "ws": 80, "wss": 443]
        if let scheme = components.scheme, components.port == defaultPorts[scheme] {
            components.port = nil
        }

        if !components.path.isEmpty, let url = URL(string: text) {
            // `standardized` is what removes `.` and `..`, and it only applies
            // to a URL with a path to walk.
            let standardizedPath = url.standardized.path
            if !standardizedPath.isEmpty { components.path = standardizedPath }
        }
        // An authority with no path is `https://example.com` — the empty path
        // is what `URLComponents` renders, and `/` is the same resource.
        if components.path.isEmpty, components.host != nil {
            components.path = "/"
        }

        return components.string ?? text
    }

    /// `{ scheme, host, port, path, query, fragment }`.
    ///
    /// Absent parts are absent from the record rather than present and empty,
    /// so `<parts: port>` reads as missing for a URL that names no port —
    /// which is the difference between "no port" and "port 0".
    private static func opURLParts(_ input: any Sendable,
                                   _ context: ExecutionContext) throws -> any Sendable {
        let text = asText(input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: text) else {
            throw ActionError.invalidInput("Compute url-parts: not a URL", received: text)
        }
        var parts: [String: any Sendable] = [:]
        if let scheme = components.scheme { parts["scheme"] = scheme }
        if let host = components.host, !host.isEmpty { parts["host"] = host }
        if let port = components.port { parts["port"] = port }
        if !components.path.isEmpty { parts["path"] = components.path }
        if let query = components.query { parts["query"] = query }
        if let fragment = components.fragment { parts["fragment"] = fragment }
        if let user = components.user { parts["user"] = user }
        return parts
    }

    // MARK: - Paths (ARO-0036 §9, GitLab #861)

    /// A path's components, with empty ones dropped and the leading `/` noted.
    ///
    /// Written by hand rather than through `URL`: `URL(fileURLWithPath:)`
    /// consults the filesystem to decide whether a path is a directory, so
    /// `basename` of a path that happens to exist could differ from
    /// `basename` of one that does not. A path operation is a string
    /// operation, and it has to answer the same way on every machine.
    private static func pathComponents(_ path: String) -> (isAbsolute: Bool, parts: [String]) {
        let isAbsolute = path.hasPrefix("/")
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return (isAbsolute, parts)
    }

    /// `"/var/data/report.csv"` → `"report.csv"`.
    ///
    /// A trailing slash is not a component: the basename of `"/var/data/"` is
    /// `"data"`, which is what every shell means by it.
    private static func opBasename(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        let (isAbsolute, parts) = pathComponents(asText(input))
        return parts.last ?? (isAbsolute ? "/" : "")
    }

    /// `"/var/data/report.csv"` → `"/var/data"`.
    ///
    /// `"."` for a bare filename, because that is the directory it is in and
    /// the answer composes with `path-join`; `""` would not.
    private static func opDirname(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        let (isAbsolute, parts) = pathComponents(asText(input))
        let leading = parts.dropLast()
        if leading.isEmpty { return isAbsolute ? "/" : "." }
        return (isAbsolute ? "/" : "") + leading.joined(separator: "/")
    }

    /// `"report.csv"` → `"csv"`. Without the dot, because every use of it —
    /// a comparison, a switch, building a new name — otherwise has to strip one.
    ///
    /// A dotfile has no extension: `.gitignore` is a name, not an extension,
    /// and treating it as one is the classic off-by-one here.
    private static func opExtension(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        guard let name = try opBasename(input, context) as? String,
              let dot = name.lastIndex(of: "."),
              dot != name.startIndex,
              dot != name.index(before: name.endIndex) else { return "" }
        return String(name[name.index(after: dot)...])
    }

    /// `"/var/data/report.csv"` → `"report"`.
    ///
    /// The piece `basename` and `extension` leave between them, so that
    /// renaming a file keeps its name and changes its type.
    private static func opStem(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        guard let name = try opBasename(input, context) as? String else { return "" }
        guard let ext = try opExtension(input, context) as? String, !ext.isEmpty else { return name }
        return String(name.dropLast(ext.count + 1))
    }

    /// Resolve against the working directory and remove `.` and `..`.
    ///
    /// Purely lexical after the working-directory prefix: `..` pops a
    /// component rather than following a symlink, so the answer does not
    /// depend on what exists.
    private static func opAbsolute(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        let path = asText(input)
        let rooted = path.hasPrefix("/") ? path : AROWorkingDirectory.url(path).path
        let (_, parts) = pathComponents(rooted)
        var resolved: [String] = []
        for part in parts {
            switch part {
            case ".": continue
            case "..": if !resolved.isEmpty { resolved.removeLast() }
            default: resolved.append(part)
            }
        }
        return "/" + resolved.joined(separator: "/")
    }

    /// `Compute the <full: path-join> from <dir> with <name>.`
    ///
    /// Joins with **exactly one** separator, which is the whole point: string
    /// concatenation gets `"a/" + "/b"` wrong and nobody notices until a path
    /// arrives with a trailing slash.
    ///
    /// **An absolute right-hand component does not reset the path.**
    /// `path-join` of `"/uploads"` and `"/etc/passwd"` is
    /// `"/uploads/etc/passwd"`, not `"/etc/passwd"`. This is deliberately
    /// unlike Python's `os.path.join`, and the reason is the call it is for:
    /// joining a trusted directory to an untrusted name. A join that a
    /// leading slash can turn into "anywhere on the filesystem" is a path
    /// traversal waiting to be written, and the surprising behaviour would be
    /// found the hard way. Use `absolute` when you want a path resolved.
    private static func opPathJoin(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        var segments: [any Sendable] = [input]
        if let extra = context.resolveAny("_with_") ?? context.resolveAny("_literal_") {
            if let list = extra as? [any Sendable] {
                segments.append(contentsOf: list)
            } else {
                segments.append(extra)
            }
        }
        // A list as the *input* joins its own elements, so
        // `Compute the <p: path-join> from <parts>.` reads naturally too.
        if segments.count == 1, let list = input as? [any Sendable] {
            segments = list
        }

        let leadingSlash = asText(segments.first ?? "").hasPrefix("/")
        var parts: [String] = []
        for segment in segments {
            parts.append(contentsOf: pathComponents(asText(segment)).parts)
        }
        let joined = parts.joined(separator: "/")
        return leadingSlash ? "/" + joined : joined
    }

    // MARK: - Regex capture groups (ARO-0037 §7, GitLab #858)

    /// The `by /pattern/flags` clause, as a compiled regex.
    ///
    /// Shared with `Split`, which binds the same two framework variables —
    /// there is one regex spelling in the language and this is it.
    private static func byClauseRegex(_ context: ExecutionContext,
                                      qualifier: String) throws -> NSRegularExpression {
        guard let pattern = context.resolveAny("_by_pattern_") as? String else {
            throw ActionError.missingRequiredField(
                "\(qualifier) requires a pattern: by /(?<name>…)/"
            )
        }
        let flags = (context.resolveAny("_by_flags_") as? String) ?? ""
        var options: NSRegularExpression.Options = []
        if flags.contains("i") { options.insert(.caseInsensitive) }
        if flags.contains("s") { options.insert(.dotMatchesLineSeparators) }
        if flags.contains("m") { options.insert(.anchorsMatchLines) }
        // Built directly rather than through `RegexCache`: on this branch the
        // cache vends a native `Regex`, while the capture-group readers below
        // are written against `NSTextCheckingResult` (named/numbered ranges),
        // which `Regex<AnyRegexOutput>` does not offer the same way. This file
        // still imports full Foundation, so this compiles; porting the capture
        // readers is part of finishing the Foundation removal, not of this merge.
        return try NSRegularExpression(pattern: pattern, options: options)
    }

    /// One match as a record: the whole match under `match`, each named group
    /// under its name, each numbered group under its number as a string.
    ///
    /// A group that took part in no match is absent rather than empty — the
    /// difference between "matched nothing" and "did not participate" is the
    /// one a caller needs, and an absent key is how ARO says the latter.
    private static func captureRecord(_ match: NSTextCheckingResult,
                                      in text: String,
                                      names: [String]) -> [String: any Sendable] {
        var record: [String: any Sendable] = [:]
        if let whole = Range(match.range, in: text) {
            record["match"] = String(text[whole])
        }
        for index in 1..<match.numberOfRanges {
            guard let range = Range(match.range(at: index), in: text) else { continue }
            record["\(index)"] = String(text[range])
        }
        for name in names {
            guard let range = Range(match.range(withName: name), in: text) else { continue }
            record[name] = String(text[range])
        }
        return record
    }

    /// Named groups in a pattern, in source order.
    ///
    /// `NSRegularExpression` will hand back a range for a name it knows, but
    /// will not enumerate the names — so they are read off the pattern.
    private static func groupNames(in pattern: String) -> [String] {
        guard let finder = try? NSRegularExpression(pattern: "\\(\\?<([A-Za-z_][A-Za-z0-9_]*)>") else {
            return []
        }
        let range = NSRange(pattern.startIndex..., in: pattern)
        return finder.matches(in: pattern, range: range).compactMap { match in
            guard let r = Range(match.range(at: 1), in: pattern) else { return nil }
            return String(pattern[r])
        }
    }

    /// `Compute the <parts: captures> from the <line> by /(?<k>\w+)=(?<v>.*)/.`
    ///
    /// Binds the first match's capture groups. **A non-match binds an empty
    /// record**, it does not fail — the same call ARO-0006 makes for a
    /// `Retrieve` that matches nothing (GitLab #835): finding nothing is an
    /// answer, and the program guards on it.
    private static func opCaptures(_ input: any Sendable,
                                   _ context: ExecutionContext) throws -> any Sendable {
        let text = asText(input)
        let regex = try byClauseRegex(context, qualifier: "captures")
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else {
            return [String: any Sendable]()
        }
        return captureRecord(match, in: text, names: groupNames(in: regex.pattern))
    }

    /// Every match, as a list of the records `captures` binds.
    /// No match binds an empty list, for the same reason.
    private static func opAllCaptures(_ input: any Sendable,
                                      _ context: ExecutionContext) throws -> any Sendable {
        let text = asText(input)
        let regex = try byClauseRegex(context, qualifier: "all-captures")
        let range = NSRange(text.startIndex..., in: text)
        let names = groupNames(in: regex.pattern)
        return regex.matches(in: text, range: range).map {
            captureRecord($0, in: text, names: names) as any Sendable
        }
    }

    // MARK: - Collection / text primitives (GitLab #486)

    /// Numeric value of one element, for the aggregate operations.
    /// Accepts the numeric types the runtime actually produces plus
    /// numeric strings, so `sum` works on a list parsed out of CSV
    /// without a conversion step first.
    private static func numeric(_ value: any Sendable) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let f = value as? Float { return Double(f) }
        if let c = value as? AROCurrency { return c.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    /// True when the aggregate must be exact (GitLab #906): either an element
    /// already is an amount, or the statement asked with `as Currency`.
    ///
    /// One `Currency` in a column is enough — a pipeline that computed
    /// `line_total` exactly must not lose it in the `sum` that reads the
    /// column back. The annotation covers the other direction: a column of
    /// `Double`s read out of a file, which the author wants added in base 10
    /// rather than summed in binary and converted afterwards.
    ///
    /// The annotation is read from `_as_type_` rather than from the result
    /// descriptor because the qualifier operations are not handed one. Both
    /// execution modes bind that name, so this answers the same in `aro run`
    /// and in a compiled binary.
    private static func wantsExact(
        _ items: [any Sendable], _ context: ExecutionContext
    ) -> Bool {
        if items.contains(where: { $0 is AROCurrency }) { return true }
        guard let asType = context.resolveAny("_as_type_") as? String else { return false }
        return ResultTypeCoercion.requestsExact(asType)
    }

    /// Every element of `input` as a list, for the collection ops.
    /// A bare scalar counts as a one-element list — `sum` of a single
    /// number is that number, which is less surprising than an error.
    private static func elements(_ input: any Sendable) -> [any Sendable] {
        if let arr = input as? [any Sendable] { return arr }
        if let arr = input as? [Int] { return arr }
        if let arr = input as? [Double] { return arr }
        if let arr = input as? [String] { return arr }
        return [input]
    }

    /// Total of a numeric collection. Returns an `Int` when every
    /// element was integral, so `sum` of `[1, 2, 3]` logs as `6`
    /// rather than `6.0`.
    private static func opSum(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        if input is AnyStreamingValue { throw NeedsAsyncExecution() }
        let items = elements(input)
        guard !items.isEmpty else { return 0 }

        // An exact column sums exactly (GitLab #906). Addition of amounts is
        // the operation money most needs to be right, and this is the path a
        // gold-layer aggregate takes.
        if wantsExact(items, context) {
            var total = AROCurrency(0)
            for item in items {
                guard let amount = AROCurrency.from(item) else {
                    throw ActionError.typeMismatch(
                        expected: "Number",
                        actual: String(describing: type(of: item)),
                        variable: "sum")
                }
                do { total = try total.adding(amount) }
                catch let error as AROCurrencyError {
                    throw ActionError.runtimeError(error.description)
                }
            }
            return total
        }

        var total = 0.0
        var allIntegral = true
        for item in items {
            guard let value = numeric(item) else {
                throw ActionError.typeMismatch(
                    expected: "Number",
                    actual: String(describing: type(of: item)),
                    variable: "sum")
            }
            if !(item is Int) { allIntegral = false }
            total += value
        }
        return allIntegral ? Int(total) : total
    }

    /// Arithmetic mean. Always a `Double` — averaging integers rarely
    /// gives an integer, and silently truncating would be worse than
    /// a decimal point.
    private static func opAverage(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        if input is AnyStreamingValue { throw NeedsAsyncExecution() }
        let items = elements(input)
        guard !items.isEmpty else {
            throw ActionError.validationFailed("avg of an empty collection is undefined")
        }

        // An exact column averages exactly as far as it can: the sum is
        // exact, and the division follows `AROCurrency`'s stated rule — six
        // decimal places, half-up (GitLab #906). A mean is not generally
        // representable at the operands' scale, so the alternative is a
        // silent rounding, and this one is at least written down.
        if wantsExact(items, context) {
            var total = AROCurrency(0)
            for item in items {
                guard let amount = AROCurrency.from(item) else {
                    throw ActionError.typeMismatch(
                        expected: "Number",
                        actual: String(describing: type(of: item)),
                        variable: "avg")
                }
                do { total = try total.adding(amount) }
                catch let error as AROCurrencyError {
                    throw ActionError.runtimeError(error.description)
                }
            }
            do { return try total.divided(by: AROCurrency(items.count)) }
            catch let error as AROCurrencyError {
                throw ActionError.runtimeError(error.description)
            }
        }

        var total = 0.0
        for item in items {
            guard let value = numeric(item) else {
                throw ActionError.typeMismatch(
                    expected: "Number",
                    actual: String(describing: type(of: item)),
                    variable: "avg")
            }
            total += value
        }
        return total / Double(items.count)
    }

    /// Duplicates removed, first occurrence wins so the original
    /// order survives. On a string this dedupes characters.
    private static func opUnique(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        if input is AnyStreamingValue { throw NeedsAsyncExecution() }
        if let str = input as? String {
            var seen = Set<Character>()
            return String(str.filter { seen.insert($0).inserted })
        }
        guard let items = input as? [any Sendable] else { return input }
        var seen = Set<AROValueKey>()
        var out: [any Sendable] = []
        for item in items {
            // The element type is `any Sendable`, which is not Hashable, so
            // it is reduced to one that is. This used to serialise each
            // element to JSON with `.sortedKeys` — 100 000 JSON documents for
            // 100 000 records (GitLab #712).
            if seen.insert(AROValueKey(item)).inserted { out.append(item) }
        }
        return out
    }

    /// The lines of a text, as a list.
    ///
    /// The trailing newline does *not* produce a phantom empty last
    /// element — that subtlety is exactly what made the hand-rolled
    /// `trim` → `Split` → `length` idiom easy to get wrong (it
    /// answers 4 for a 3-line file if you forget the trim). Counting
    /// lines is `lines` then `length`.
    ///
    /// `\r\n` is treated as one terminator, so a CRLF file counts the
    /// same as a LF one and no line comes back with a stray `\r`.
    ///
    /// The split is over `Character`s, not over the `"\n"` substring.
    /// Swift treats `\r\n` as a single grapheme cluster, and
    /// `components(separatedBy: "\n")` is grapheme-aware on
    /// swift-corelibs-foundation — it finds no separator at all inside
    /// a CRLF document and hands back the whole text as one line. On
    /// Darwin the same call bridges to NSString and splits on UTF-16
    /// units, so it does the expected thing. That divergence is why
    /// this passed locally and failed on the Linux runner.
    /// `Character.isNewline` matches `\n`, `\r`, `\r\n` and the
    /// Unicode line/paragraph separators identically on both.
    private static func opLines(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        let text = asText(input)
        guard !text.isEmpty else { return [any Sendable]() }
        var lines = text.split(omittingEmptySubsequences: false,
                               whereSeparator: \.isNewline).map(String.init)
        if lines.last == "" { lines.removeLast() }
        return lines.map { $0 as any Sendable }
    }

    /// Collection → string. `with { separator: ", " }` interleaves;
    /// without it the elements are concatenated.
    private static func opJoin(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        if input is AnyStreamingValue { throw NeedsAsyncExecution() }
        var separator = ""
        if let config = context.resolveAny("_with_") as? [String: any Sendable],
           let value = config["separator"] as? String {
            separator = value
        } else if let value = context.resolveAny("_with_") as? String {
            // `with ", "` — the bare form reads fine for a single
            // obvious parameter, so accept it too.
            separator = value
        }
        return elements(input).map { asText($0) }.joined(separator: separator)
    }

    /// One element picked at random.
    ///
    /// On a collection: a random element. On a whole number `n`: a
    /// random integer in `0..<n`, which is what "random" means when
    /// there is nothing to pick *from*. Empty collections have no
    /// element to return, so they are an error rather than a silent
    /// nil.
    private static func opRandom(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        if input is AnyStreamingValue { throw NeedsAsyncExecution() }
        if let items = input as? [any Sendable] {
            guard let pick = items.randomElement() else {
                throw ActionError.validationFailed("random of an empty collection")
            }
            return pick
        }
        if let str = input as? String {
            guard let pick = str.randomElement() else {
                throw ActionError.validationFailed("random of an empty string")
            }
            return String(pick)
        }
        if let bound = input as? Int {
            guard bound > 0 else {
                throw ActionError.validationFailed("random requires a positive bound")
            }
            return Int.random(in: 0..<bound)
        }
        if let bound = input as? Double, bound > 0 {
            return Double.random(in: 0..<bound)
        }
        throw ActionError.typeMismatch(
            expected: "List, String, or positive Number",
            actual: String(describing: type(of: input)),
            variable: "random")
    }

    /// A number rounded to a fixed number of decimal places — money,
    /// without the IEEE noise (GitLab #517).
    ///
    /// Console output already absorbs binary artifacts: 15 significant
    /// digits turns `19.99 * 5` into `99.95` for a human reader
    /// (`AroNumberFormatting`). Files do not, and must not — `Write` and
    /// HTTP bodies serialize at full precision, so a data product built
    /// from float arithmetic ships `99.94999999999999` in its revenue
    /// column and the analyst who opens it has a question.
    ///
    /// The fix is to make the *value* the one a person would write, not
    /// to prettify it on the way out. Rounding through the decimal
    /// rendering (`%.2f`, then parsed back) yields the `Double` nearest
    /// to `99.95`, which every downstream path — JSON, CSV, console,
    /// further arithmetic — then agrees about.
    ///
    /// The result stays numeric. Returning a string would render
    /// correctly and then quote itself into a JSON data product, which
    /// is a different wrong answer.
    private static func opFixed(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        var places = 2
        if let config = context.resolveAny("_with_") as? [String: any Sendable] {
            if let p = config["places"] as? Int { places = p }
            else if let p = config["places"] as? Double { places = Int(p) }
        } else if let p = context.resolveAny("_with_") as? Int {
            // `with 3` — the bare form reads fine for one obvious parameter.
            places = p
        } else if let p = context.resolveAny("_with_") as? Double {
            places = Int(p)
        }
        guard places >= 0, places <= 15 else {
            throw ActionError.validationFailed(
                "fixed expects 0…15 decimal places, got \(places)")
        }

        // An exact amount rescales exactly and stays exact (GitLab #906).
        // `fixed` keeps its job — settling on a presentation scale — but on a
        // `Currency` it is no longer a repair: there is nothing to repair, so
        // it rounds half-up to `places` and hands back an amount, not the
        // nearest Double to one.
        if let exact = input as? AROCurrency {
            do { return try exact.rescaled(to: places) }
            catch let error as AROCurrencyError {
                throw ActionError.runtimeError(error.description)
            }
        }

        let value: Double
        if let d = input as? Double { value = d }
        else if let i = input as? Int { value = Double(i) }
        else if let s = input as? String, let d = Double(s) { value = d }
        else {
            throw ActionError.typeMismatch(
                expected: "Number", actual: String(describing: type(of: input)),
                variable: "fixed")
        }
        // NaN and the infinities have no fixed-point form; passing them
        // through beats inventing one.
        guard value.isFinite else { return value }
        guard let rounded = Double(String(format: "%.\(places)f", value)) else {
            return value
        }
        return rounded
    }

    private static func opClip(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        let str = input as? String ?? String(describing: input)
        var width = 80
        if let w = context.resolveAny("_with_") as? Int { width = w }
        else if let w = context.resolveAny("_with_") as? Double { width = Int(w) }
        // A negative width reached `prefix`, which traps: the whole process
        // died instead of the statement failing.
        guard width >= 0 else {
            throw ActionError.validationFailed("clip requires a width of 0 or more, got \(width)")
        }
        if str.count <= width { return str }
        return String(str.prefix(width))
    }

    private static func opTake(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        var n = 0
        if let w = context.resolveAny("_with_") as? Int { n = w }
        else if let w = context.resolveAny("_with_") as? Double { n = Int(w) }
        // As for clip: `prefix` traps on a negative count, which took the
        // process down with "Can't take a prefix of negative length".
        guard n >= 0 else {
            throw ActionError.validationFailed("take requires a count of 0 or more, got \(n)")
        }
        if let arr = input as? [any Sendable] { return Array(arr.prefix(n)) }
        if let str = input as? String { return String(str.prefix(n)) }
        return input
    }

    private static func opDate(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        if let str = input as? String { return try ARODate.parse(str) }
        if let date = input as? ARODate { return date }
        throw ActionError.typeMismatch(expected: "String (ISO 8601)", actual: String(describing: type(of: input)))
    }

    private static func opFormat(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        // ComputeAction is a stateless `struct`, so a fresh instance
        // is essentially free and lets the existing instance helpers
        // (`getARODate`, `computeIntersect`, …) stay where they are.
        guard let date = ComputeAction().getARODate(from: input) else {
            throw ActionError.typeMismatch(expected: "ARODate or ISO 8601 String", actual: String(describing: type(of: input)))
        }
        // The pattern comes from the statement's `with` clause:
        //
        //     Compute the <f: format> from <date> with "dd.MM.yyyy".
        //
        // It used to be read from `_expression_`, which is the *object* —
        // `<date>` — so the `as? String` cast failed and every call silently
        // fell back to `fullDate`. Whatever pattern you asked for, you got
        // "January 15, 2026", with no diagnostic (GitLab #577). `opDistance`
        // reads `_to_` and `opIntersect` reads `_with_`; this one was the
        // outlier.
        //
        // `_with_` and `_literal_` are both consulted because a bare string
        // literal and an object literal land in different slots, and
        // `_expression_` is kept last so a pattern that did arrive there
        // still works.
        let pattern = Self.formatPattern(from: context) ?? DateFormatPattern.fullDate
        let dateService = context.service(DateService.self) ?? DefaultDateService()
        return dateService.format(date, pattern: pattern)
    }

    /// The date pattern a `format` statement asked for, if it asked for one.
    private static func formatPattern(from context: ExecutionContext) -> String? {
        for slot in ["_with_", "_literal_", "_expression_"] {
            if let pattern = context.resolveAny(slot) as? String, !pattern.isEmpty {
                return pattern
            }
        }
        return nil
    }

    private static func opDistance(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        let helper = ComputeAction()
        guard let fromDate = helper.getARODate(from: input) else {
            throw ActionError.typeMismatch(expected: "ARODate", actual: String(describing: type(of: input)))
        }
        guard let toValue = context.resolveAny("_to_"),
              let toDate = helper.getARODate(from: toValue) else {
            throw ActionError.missingRequiredField(field: "a 'to' clause", action: "Compute distance")
        }
        let dateService = context.service(DateService.self) ?? DefaultDateService()
        return dateService.distance(from: fromDate, to: toDate)
    }

    private static func opIntersect(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        guard let secondOperand = context.resolveAny("_with_") else {
            throw ActionError.missingRequiredField(field: "a 'with' clause", action: "Compute intersect")
        }
        return try ComputeAction().computeIntersect(input, with: secondOperand)
    }

    private static func opDifference(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        guard let secondOperand = context.resolveAny("_with_") else {
            throw ActionError.missingRequiredField(field: "a 'with' clause", action: "Compute difference")
        }
        return try ComputeAction().computeDifference(input, minus: secondOperand)
    }

    private static func opUnion(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        guard let secondOperand = context.resolveAny("_with_") else {
            throw ActionError.missingRequiredField(field: "a 'with' clause", action: "Compute union")
        }
        return try ComputeAction().computeUnion(input, with: secondOperand)
    }

    /// Everything in exactly one of the two (ARO-0042 §3.7, GitLab #864).
    ///
    /// Written as two differences and a union until this existed — three
    /// statements and two intermediate bindings for one question, which is
    /// "what changed".
    private static func opSymmetricDifference(_ input: any Sendable,
                                              _ context: ExecutionContext) throws -> any Sendable {
        guard let secondOperand = context.resolveAny("_with_") else {
            throw ActionError.missingRequiredField(
                field: "a 'with' clause", action: "Compute symmetric-difference")
        }
        let helper = ComputeAction()
        // (A - B) ∪ (B - A), built from the operations ARO-0042 already
        // defines, so it inherits their per-type behaviour exactly: multiset
        // for lists, character-wise for strings, deep for objects. Defining it
        // independently would be a second answer to "what does difference mean
        // for an object", and one of the two would drift.
        let onlyInA = try helper.computeDifference(input, minus: secondOperand)
        let onlyInB = try helper.computeDifference(secondOperand, minus: input)
        return try helper.computeUnion(onlyInA, with: onlyInB)
    }

    /// Built-in markdown → HTML so apps don't need a plugin for
    /// routine CMS-style content. Subset is intentionally small
    /// (ATX headings, paragraphs, fenced code, **bold**, *italic*,
    /// `code`, [text](url)); plug a richer renderer in via a Swift
    /// / Rust plugin if you outgrow it.
    private static func opMarkdown(_ input: any Sendable, _ context: ExecutionContext) throws -> any Sendable {
        let md = input as? String ?? String(describing: input)
        return MinimalMarkdown.toHTML(md)
    }

    // MARK: - Async path (handles computeService plugins and streaming inputs)

    /// Override the default `SynchronousAction.execute` to handle the two cases
    /// that genuinely need `await`: plugin compute services and streaming count.
    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        do {
            return try executeSynchronously(result: result, object: object, context: context)
        } catch is NeedsAsyncExecution {
            // Fall through to async-only paths
        }

        try validatePreposition(object.preposition)
        let input = try resolveObjectValue(object, context: context)
        // Fold over an unread body without building it (GitLab #477).
        // The bytes go past once; the digest, the count or the lines come out
        // the other side, and the body's size never becomes the process's.
        let asyncComputationName = resolveOperationName(
            from: result,
            object: object,
            knownOperations: Self.knownComputationNames,
            fallback: "identity"
        )
        if let body = input as? any UnreadBody,
           let fold = BodyFold.forQualifier(asyncComputationName) {
            let statement = "Compute the <\(result.fullName)> from the <\(object.fullName)>"
            let chunks = try body.chunkStream(consumer: statement)
            return try await fold.apply(to: chunks)
        }

        // Qualifier chain over a streamed input (GitLab #492). A stage
        // that can fold folds (`lines` over an unread body stays a
        // chunk at a time); a stage that needs the value materializes
        // exactly what the previous stage produced, then the chain
        // continues through the ordinary ladder. `lines|length` over a
        // body therefore counts lines without the body ever being one
        // value in memory.
        if asyncComputationName.contains("|") {
            var current: any Sendable = input
            for stage in try Self.chainStages(of: asyncComputationName) {
                if let body = current as? any UnreadBody,
                   let fold = BodyFold.forQualifier(stage) {
                    let statement = "Compute the <\(result.fullName)> from the <\(object.fullName)>"
                    current = try await fold.apply(to: body.chunkStream(consumer: statement))
                    continue
                }
                if let streaming = current as? AnyStreamingValue {
                    current = try await streaming.materialize()
                }
                current = try Self.applyStage(
                    stage, to: current, chain: asyncComputationName, context: context)
            }
            return ResultTypeCoercion.coerce(current, to: result.asType)
        }

        // ARO-0051: Streaming count — materialize and rebind
        if let anyStreaming = input as? AnyStreamingValue {
            let materialized = try await anyStreaming.materialize()
            // Only when the object *is* the base. With specifiers the value is
            // a field of it, and rebinding the base to its own field would
            // replace the record with one of its members.
            if object.specifiers.isEmpty {
                context.bind(object.base, value: materialized, allowRebind: true)
            }
            return materialized.count
        }

        return input
    }

    /// Get an ARODate from various input types
    private func getARODate(from input: any Sendable) -> ARODate? {
        if let date = input as? ARODate {
            return date
        }
        if let str = input as? String {
            // Asking whether this string is a date. Unparseable means "not a
            // date", which the nil return says; the caller decides if that matters.
            return try? ARODate.parse(str)
        }
        return nil
    }

    /// Compute a date offset (e.g., +1h, -3d from a date)
    private func computeDateOffset(input: any Sendable, offsetPattern: String, context: ExecutionContext) throws -> ARODate {
        guard let date = getARODate(from: input) else {
            throw ActionError.typeMismatch(expected: "ARODate or ISO 8601 String", actual: String(describing: type(of: input)))
        }

        let offset = try DateOffset.parse(offsetPattern)
        let dateService = context.service(DateService.self) ?? DefaultDateService()
        return dateService.offset(date, by: offset)
    }

    // MARK: - Set Operations (ARO-0042)

    /// Compute intersection of two collections (multiset semantics for arrays)
    /// - Lists: Elements in both, preserving duplicates up to minimum count
    /// - Strings: Characters in both, preserving order from first string
    /// - Objects: Keys with matching values (deep recursive)
    private func computeIntersect(_ a: any Sendable, with b: any Sendable) throws -> any Sendable {
        // Arrays - multiset intersection
        if let arrA = a as? [any Sendable], let arrB = b as? [any Sendable] {
            return multisetIntersect(arrA, arrB)
        }

        // Strings - character intersection preserving order
        if let strA = a as? String, let strB = b as? String {
            var bCounts = characterCounts(strB)
            var result = ""
            for char in strA {
                if let count = bCounts[char], count > 0 {
                    result.append(char)
                    bCounts[char] = count - 1
                }
            }
            return result
        }

        // Dictionaries - deep recursive intersection
        if let dictA = a as? [String: any Sendable],
           let dictB = b as? [String: any Sendable] {
            return intersectDictionaries(dictA, dictB)
        }

        throw ActionError.typeMismatch(
            expected: "Array, String, or Object",
            actual: String(describing: type(of: a))
        )
    }

    /// Compute difference of two collections (A - B, multiset semantics for arrays)
    /// - Lists: Elements in A but not in B, with multiset subtraction
    /// - Strings: Characters in A but not in B, preserving order
    /// - Objects: Keys/values in A that are not matching in B
    private func computeDifference(_ a: any Sendable, minus b: any Sendable) throws -> any Sendable {
        // Arrays - multiset difference
        if let arrA = a as? [any Sendable], let arrB = b as? [any Sendable] {
            return multisetDifference(arrA, arrB)
        }

        // Strings - character difference preserving order
        if let strA = a as? String, let strB = b as? String {
            var bCounts = characterCounts(strB)
            var result = ""
            for char in strA {
                if let count = bCounts[char], count > 0 {
                    bCounts[char] = count - 1
                } else {
                    result.append(char)
                }
            }
            return result
        }

        // Dictionaries - deep recursive difference
        if let dictA = a as? [String: any Sendable],
           let dictB = b as? [String: any Sendable] {
            return differenceDictionaries(dictA, dictB)
        }

        throw ActionError.typeMismatch(
            expected: "Array, String, or Object",
            actual: String(describing: type(of: a))
        )
    }

    /// Compute union of two collections (deduplicated for arrays)
    /// - Lists: All unique elements from both (A wins for duplicates)
    /// - Strings: All unique characters from both, preserving order from A
    /// - Objects: Merge keys (A wins for conflicts)
    private func computeUnion(_ a: any Sendable, with b: any Sendable) throws -> any Sendable {
        // Arrays - deduplicated union
        if let arrA = a as? [any Sendable], let arrB = b as? [any Sendable] {
            var result = arrA
            var seen = Set(arrA.map { hashKey(for: $0) })
            for item in arrB {
                let key = hashKey(for: item)
                if !seen.contains(key) {
                    seen.insert(key)
                    result.append(item)
                }
            }
            return result
        }

        // Strings - character union (preserves A, adds unique chars from B)
        // Consistent with list union: start with A, add chars from B not in A's set
        if let strA = a as? String, let strB = b as? String {
            var seen = Set(strA)  // Characters already in A
            var result = strA     // Start with all of A (including duplicates)

            // Add characters from B that aren't in A's character set
            for char in strB {
                if !seen.contains(char) {
                    seen.insert(char)
                    result.append(char)
                }
            }
            return result
        }

        // Dictionaries - merge with A winning conflicts
        // Start with B's keys, then overwrite with all of A's keys (A wins)
        if let dictA = a as? [String: any Sendable],
           let dictB = b as? [String: any Sendable] {
            var result = dictB
            for (key, value) in dictA {
                result[key] = value
            }
            return result
        }

        throw ActionError.typeMismatch(
            expected: "Array, String, or Object",
            actual: String(describing: type(of: a))
        )
    }

    // MARK: - Set Operation Helpers

    /// Multiset intersection: elements in both, preserving duplicates up to min count
    private func multisetIntersect(_ a: [any Sendable], _ b: [any Sendable]) -> [any Sendable] {
        var bCounts: [AROValueKey: Int] = [:]
        for item in b {
            let key = hashKey(for: item)
            bCounts[key, default: 0] += 1
        }

        var result: [any Sendable] = []
        for item in a {
            let key = hashKey(for: item)
            if let count = bCounts[key], count > 0 {
                result.append(item)
                bCounts[key] = count - 1
            }
        }
        return result
    }

    /// Multiset difference: elements in A minus occurrences in B
    private func multisetDifference(_ a: [any Sendable], _ b: [any Sendable]) -> [any Sendable] {
        var bCounts: [AROValueKey: Int] = [:]
        for item in b {
            let key = hashKey(for: item)
            bCounts[key, default: 0] += 1
        }

        var result: [any Sendable] = []
        for item in a {
            let key = hashKey(for: item)
            if let count = bCounts[key], count > 0 {
                bCounts[key] = count - 1
            } else {
                result.append(item)
            }
        }
        return result
    }

    /// Deep recursive dictionary intersection
    private func intersectDictionaries(
        _ a: [String: any Sendable],
        _ b: [String: any Sendable]
    ) -> [String: any Sendable] {
        var result: [String: any Sendable] = [:]
        for (key, valueA) in a {
            guard let valueB = b[key] else { continue }

            // Recursive for nested objects
            if let nestedA = valueA as? [String: any Sendable],
               let nestedB = valueB as? [String: any Sendable] {
                let nested = intersectDictionaries(nestedA, nestedB)
                if !nested.isEmpty {
                    result[key] = nested
                }
            }
            // Arrays within objects
            else if let arrA = valueA as? [any Sendable],
                    let arrB = valueB as? [any Sendable] {
                let intersected = multisetIntersect(arrA, arrB)
                if !intersected.isEmpty {
                    result[key] = intersected
                }
            }
            // Primitive equality
            else if areStrictlyEqual(valueA, valueB) {
                result[key] = valueA
            }
        }
        return result
    }

    /// Deep recursive dictionary difference
    private func differenceDictionaries(
        _ a: [String: any Sendable],
        _ b: [String: any Sendable]
    ) -> [String: any Sendable] {
        var result: [String: any Sendable] = [:]
        for (key, valueA) in a {
            guard let valueB = b[key] else {
                // Key not in B - include it
                result[key] = valueA
                continue
            }

            // Recursive for nested objects
            if let nestedA = valueA as? [String: any Sendable],
               let nestedB = valueB as? [String: any Sendable] {
                let diff = differenceDictionaries(nestedA, nestedB)
                if !diff.isEmpty {
                    result[key] = diff
                }
            }
            // Arrays within objects
            else if let arrA = valueA as? [any Sendable],
                    let arrB = valueB as? [any Sendable] {
                let diffArr = multisetDifference(arrA, arrB)
                if !diffArr.isEmpty {
                    result[key] = diffArr
                }
            }
            // Values differ - include A's value
            else if !areStrictlyEqual(valueA, valueB) {
                result[key] = valueA
            }
        }
        return result
    }

    /// Count occurrences of each character in a string
    private func characterCounts(_ str: String) -> [Character: Int] {
        var counts: [Character: Int] = [:]
        for char in str {
            counts[char, default: 0] += 1
        }
        return counts
    }

    /// A hashable stand-in for a value, for set membership and multiset
    /// counting.
    ///
    /// This used to build a recursive `String(describing:)` per element, so
    /// `intersect` formatted both operands in full before comparing anything
    /// (GitLab #712). It also made `1`, `"1"` and — through
    /// `String(describing:)` — `true` and `"true"` the same element;
    /// `AROValueKey` follows the language's equality instead, so a string is
    /// never a number and a Bool is never either.
    private func hashKey(for value: any Sendable) -> AROValueKey {
        AROValueKey(value)
    }

    /// Strict equality check for two values
    private func areStrictlyEqual(_ a: any Sendable, _ b: any Sendable) -> Bool {
        // Same type checks
        if let aInt = a as? Int, let bInt = b as? Int {
            return aInt == bInt
        }
        if let aDouble = a as? Double, let bDouble = b as? Double {
            return aDouble == bDouble
        }
        if let aStr = a as? String, let bStr = b as? String {
            return aStr == bStr
        }
        if let aBool = a as? Bool, let bBool = b as? Bool {
            return aBool == bBool
        }
        if let aDict = a as? [String: any Sendable],
           let bDict = b as? [String: any Sendable] {
            guard aDict.count == bDict.count else { return false }
            for (key, valueA) in aDict {
                guard let valueB = bDict[key] else { return false }
                if !areStrictlyEqual(valueA, valueB) { return false }
            }
            return true
        }
        if let aArr = a as? [any Sendable], let bArr = b as? [any Sendable] {
            guard aArr.count == bArr.count else { return false }
            for (itemA, itemB) in zip(aArr, bArr) {
                if !areStrictlyEqual(itemA, itemB) { return false }
            }
            return true
        }
        // Fallback to string comparison
        return String(describing: a) == String(describing: b)
    }
}

/// Validates input against rules
public struct ValidateAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["validate", "verify", "check"]
    public static let validPrepositions: Set<Preposition> = [.for, .against, .with]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // Get value to validate
        guard let value = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // Validation rule from result specifiers or base (for backward compatibility)
        let knownRules: Set<String> = ["required", "exists", "nonempty", "email", "numeric"]
        let ruleName = resolveOperationName(from: result, object: object, knownOperations: knownRules, fallback: "required")

        // Built-in validations
        let isValid: Bool
        switch ruleName.lowercased() {
        case "required", "exists":
            isValid = !isNilOrEmpty(value)

        case "nonempty":
            if let str = value as? String {
                isValid = !str.isEmpty
            } else if let arr = value as? [Any] {
                isValid = !arr.isEmpty
            } else {
                isValid = true
            }

        case "email":
            if let str = value as? String {
                isValid = str.contains("@") && str.contains(".")
            } else {
                isValid = false
            }

        case "numeric":
            if value is Int || value is Double || value is Float {
                isValid = true
            } else if let str = value as? String {
                isValid = Double(str) != nil
            } else {
                isValid = false
            }

        default:
            // An unknown rule does not pass (GitLab #643).
            //
            // It used to set `isValid = true`, so `Validate the <ok: emial>
            // for the <address>.` — a typo — reported success for every input.
            // This is the same hole GitLab #486 closed for Compute
            // qualifiers: an invented name that compiles, checks green and
            // produces a confident wrong answer. A validation that always
            // passes is worse than no validation, because the program reads
            // as though it checked something.
            throw ActionError.invalidInput(
                "'\(ruleName)' is not a validation rule "
                + "(\(knownRules.sorted().joined(separator: ", ")))",
                received: ruleName)
        }

        return ValidationResult(isValid: isValid, rule: ruleName)
    }

    private func isNilOrEmpty(_ value: Any) -> Bool {
        // Note: value is Any, so it can't be nil - check for NSNull instead
        if value is NSNull {
            return true
        }
        if let str = value as? String, str.isEmpty {
            return true
        }
        if let arr = value as? [Any], arr.isEmpty {
            return true
        }
        return false
    }
}

/// Compares two values
public struct CompareAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["compare", "match"]
    // `from` is the operand slot in the #469 shape; `against` stays
    // valid so the old spelling still parses and gets a message
    // that names the new one rather than a rebind error.
    public static let validPrepositions: Set<Preposition> = [.from, .against, .with, .to]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // `Compare the <same> from the <a> against the <b>.`
        // (GitLab #469). The old shape read its left operand out of
        // the *result* slot, so the statement both read and wrote
        // the same immutable binding and every documented example
        // died on "Cannot rebind variable 'a'" before it ever ran.
        //
        // Operands are now both inputs and the result is a fresh
        // binding, which is the only shape immutability allows.
        guard let lhs = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        guard let rhs = context.resolveAny("_against_") else {
            throw ActionError.missingRequiredField(
                "against <value> — Compare takes both operands as inputs: "
                + "`Compare the <\(result.base)> from the <\(object.base)> "
                + "against the <other>.`")
        }

        let outcome = compare(lhs, rhs)

        // A dictionary rather than an opaque struct so the outcome
        // is actually readable: `<same: matches>` / `<same: result>`.
        // Nothing in the codebase consumed the old `ComparisonResult`
        // — there was no way to get at it.
        let value: [String: any Sendable] = [
            "matches": outcome == .equal,
            "result": outcome.rawValue,
        ]
        context.bind(result.base, value: value)
        return value
    }

    private func compare(_ lhs: Any, _ rhs: Any) -> ComparisonOutcome {
        // Numbers before text, including numbers spelled as text.
        //
        // The string branch used to come first, so two operands that both
        // *looked* like numbers were ordered lexicographically and
        // `Compare the <r> from <"10"> against <"9">` answered `less`
        // (GitLab #633). That is not an edge case: values read from a CSV, a
        // query parameter, the environment or a `.store` file are strings, so
        // the wrong answer was the common one, and it is silently wrong —
        // a sort or a threshold check just comes out in the wrong order.
        //
        // Only when *both* sides parse as numbers. A number against a word
        // still compares as text, which is the only sensible reading left.
        if let lhsNum = asDouble(lhs), let rhsNum = asDouble(rhs) {
            if lhsNum == rhsNum { return .equal }
            if lhsNum < rhsNum { return .less }
            return .greater
        }

        // String comparison
        if let lhsStr = lhs as? String, let rhsStr = rhs as? String {
            if lhsStr == rhsStr { return .equal }
            if lhsStr < rhsStr { return .less }
            return .greater
        }

        // Bool comparison
        if let lhsBool = lhs as? Bool, let rhsBool = rhs as? Bool {
            return lhsBool == rhsBool ? .equal : .notEqual
        }

        // Fallback to string representation
        let lhsDesc = String(describing: lhs)
        let rhsDesc = String(describing: rhs)
        return lhsDesc == rhsDesc ? .equal : .notEqual
    }

    private func asDouble(_ value: Any) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let f = value as? Float { return Double(f) }
        if let s = value as? String { return Double(s) }
        return nil
    }
}

/// Transforms a value or renders a template (ARO-0050)
public struct TransformAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["transform", "convert", "map"]
    public static let validPrepositions: Set<Preposition> = [.from, .into, .to]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // ARO-0050: Check for template rendering
        // Syntax: <Transform> the <result> from the <template: path>.
        if object.base.lowercased() == "template" {
            return try await renderTemplate(object: object, result: result, context: context)
        }

        // Get value to transform
        guard let value = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // Transformation type from result specifiers or base (for backward compatibility)
        let knownTransforms: Set<String> = ["string", "int", "integer", "double", "float", "bool", "boolean", "json", "identity"]
        let transformType = resolveOperationName(from: result, object: object, knownOperations: knownTransforms, fallback: "identity")

        switch transformType.lowercased() {
        case "string":
            return String(describing: value)

        case "int", "integer":
            if let i = value as? Int { return i }
            if let d = value as? Double { return Int(d) }
            if let s = value as? String, let i = Int(s) { return i }
            throw ActionError.typeMismatch(expected: "Int", actual: String(describing: type(of: value)))

        case "double", "float":
            if let d = value as? Double { return d }
            if let i = value as? Int { return Double(i) }
            if let s = value as? String, let d = Double(s) { return d }
            throw ActionError.typeMismatch(expected: "Double", actual: String(describing: type(of: value)))

        case "bool", "boolean":
            if let b = value as? Bool { return b }
            if let s = value as? String { return s.lowercased() == "true" || s == "1" }
            if let i = value as? Int { return i != 0 }
            return false

        case "json":
            if let dict = value as? [String: Any] {
                let data = try JSONSerialization.data(withJSONObject: dict)
                return String(data: data, encoding: .utf8) ?? "{}"
            }
            return "{}"

        case "identity":
            // value is already `any Sendable`
            return value

        default:
            // An unknown format is an error, not the identity (GitLab #643).
            //
            // `Transform the <x: jsn> from <y>.` used to return `<y>`
            // unchanged and answer OK, so a typo became a silent no-op that
            // `aro check` was happy with — and the program carried the
            // untransformed value onward as though it had been converted.
            throw ActionError.invalidInput(
                "'\(transformType)' is not a Transform format "
                + "(\(knownTransforms.sorted().joined(separator: ", ")))",
                received: transformType)
        }
    }

    /// Render a template (ARO-0050) and track variable positions for reactive updates
    private func renderTemplate(
        object: ObjectDescriptor,
        result: ResultDescriptor,
        context: ExecutionContext
    ) async throws -> String {
        // Get template path from specifiers
        // Specifiers are split by ':' and '.', so "foo.tpl" becomes ["foo", "tpl"]
        // and "emails/welcome.tpl" becomes ["emails/welcome", "tpl"]
        // We join with '.' to reconstruct the original path with extension
        guard !object.specifiers.isEmpty else {
            throw ActionError.missingRequiredField(field: "a template path", action: "Render")
        }

        // Join specifiers with '.' to reconstruct path with extension
        let rawPath = object.specifiers.joined(separator: ".")

        // Check if this is a variable reference that should be resolved
        let templatePath: String
        if object.specifiers.count == 1, let resolved: String = context.resolve(object.specifiers[0]) {
            templatePath = resolved
        } else {
            templatePath = rawPath
        }

        // Get template service
        guard let templateService = context.service(TemplateService.self) else {
            throw ActionError.missingService("TemplateService not registered. Templates require the template service to be configured.")
        }

        // Render with position tracking for reactive Repaint action
        let (rendered, positions) = try await templateService.renderAndTrack(path: templatePath, context: context)

        // Store positions under "_positions_<resultName>_" for RenderAction to pick up
        if !positions.isEmpty {
            context.bind("_positions_\(result.base)_", value: positions, allowRebind: true)
        }

        return rendered
    }
}

/// Creates a new entity
public struct CreateAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["create", "build", "construct"]
    public static let validPrepositions: Set<Preposition> = [.with, .from, .for, .to]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // Check for special types in result.specifiers (ARO-0041)
        if let typeSpecifier = result.specifiers.first?.lowercased() {
            switch typeSpecifier {
            case "date-range", "daterange":
                return try createDateRange(object: object, context: context)

            case "recurrence":
                return try createRecurrence(object: object, context: context)

            default:
                break  // Fall through to regular entity creation
            }
        }

        // Get the source value - check _expression_ first (binary mode), then _literal_, then object.base
        // In binary mode, variable references in expressions are resolved and bound to _expression_
        // In interpreter mode, variables may be directly resolvable via object.base
        let sourceValue: (any Sendable)?
        if let expr = context.resolveAny("_expression_") {
            sourceValue = expr
        } else if let literal = context.resolveAny("_literal_") {
            sourceValue = literal
        } else {
            // `<record: field>` means the field (GitLab #594), the same as it
            // does on the expression side of the very same statement.
            sourceValue = try resolveObjectValue(object, context: context)
        }

        if let value = sourceValue {
            // Check if we're creating a typed entity (e.g., <order: Order>)
            // In this case, we should generate an ID if not present
            if !result.specifiers.isEmpty {
                // Creating a typed entity - ensure it has an ID
                if var dict = value as? [String: any Sendable] {
                    if dict["id"] == nil {
                        dict["id"] = generateEntityId()
                    }
                    return dict
                }
            }
            // Return the actual value directly - this gets bound to result.base
            // by the FeatureSetExecutor
            return value
        }

        // If no source found, return empty string as default
        return ""
    }

    /// Generate a unique entity ID
    private func generateEntityId() -> String {
        let timestamp = UInt64(Date().timeIntervalSince1970 * 1000)
        let random = UInt32.random(in: 0..<UInt32.max)
        return String(format: "%llx%08x", timestamp, random)
    }

    /// Create a date range from start to end (ARO-0041)
    /// Syntax: <Create> the <range: date-range> from <start> to <end>.
    private func createDateRange(object: ObjectDescriptor, context: ExecutionContext) throws -> ARODateRange {
        // Get start date from object.base (the 'from' clause)
        guard let startValue = context.resolveAny(object.base),
              let startDate = getARODate(from: startValue) else {
            throw ActionError.typeMismatch(expected: "ARODate (start)", actual: object.base)
        }

        // Get end date from _to_ (the 'to' clause)
        // Debug: Log _to_ resolution for ARO-0041 diagnostics (enable with ARO_DEBUG=1)
        let endValue = context.resolveAny("_to_")
        if endValue == nil && RuntimeEnvironment.isDebug {
            FileHandle.standardError.write(Data("[CreateAction] DEBUG: _to_ is nil - date range 'to' clause not bound\n".utf8))
        }
        guard let endValue, let endDate = getARODate(from: endValue) else {
            throw ActionError.missingRequiredField(field: "a 'to' clause", action: "Create date-range")
        }

        let dateService = context.service(DateService.self) ?? DefaultDateService()
        return dateService.createRange(from: startDate, to: endDate)
    }

    /// Create a recurrence pattern (ARO-0041)
    /// Syntax: <Create> the <schedule: recurrence> with "every monday".
    private func createRecurrence(object: ObjectDescriptor, context: ExecutionContext) throws -> ARORecurrence {
        // Get pattern from _expression_ (the 'with' clause) or object.base
        let pattern: String
        if let expr = context.resolveAny("_expression_") as? String {
            pattern = expr
        } else if let literal = context.resolveAny("_literal_") as? String {
            pattern = literal
        } else if let resolved = context.resolveAny(object.base) as? String {
            pattern = resolved
        } else {
            pattern = object.base
        }

        // Get optional start date from _from_ clause
        let startDate: ARODate?
        if let fromValue = context.resolveAny("_from_") {
            startDate = getARODate(from: fromValue)
        } else {
            startDate = nil
        }

        let dateService = context.service(DateService.self) ?? DefaultDateService()
        return try dateService.createRecurrence(pattern: pattern, from: startDate)
    }

    /// Get an ARODate from various input types
    private func getARODate(from input: any Sendable) -> ARODate? {
        if let date = input as? ARODate {
            return date
        }
        if let str = input as? String {
            // Asking whether this string is a date. Unparseable means "not a
            // date", which the nil return says; the caller decides if that matters.
            return try? ARODate.parse(str)
        }
        return nil
    }
}

// MARK: - Supporting Types

/// Result of a validation operation
public struct ValidationResult: Sendable, Equatable {
    public let isValid: Bool
    public let rule: String
    public let message: String?

    public init(isValid: Bool, rule: String, message: String? = nil) {
        self.isValid = isValid
        self.rule = rule
        self.message = message
    }
}

/// Outcome of a comparison
public enum ComparisonOutcome: String, Sendable {
    case equal
    case notEqual
    case less
    case greater
}

// MARK: - Additional OWN Actions (ARO-0001)

// Note: FilterAction with ARO-0018 where clause support is now in QueryActions.swift

/// Sorts a collection
public struct SortAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["sort", "order", "arrange"]
    public static let validPrepositions: Set<Preposition> = [.for, .with, .from]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // Get collection to sort
        guard let collection = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // Sort order: trailing `by <field> descending` (ARO-0002
        // §Ordering) wins over the result qualifier form
        // `<sorted: descending>`; both default ascending.
        let knownOrders: Set<String> = ["ascending", "descending"]
        let qualifierOrder = resolveOperationName(from: result, object: object, knownOperations: knownOrders, fallback: "ascending")
        let order = (context.resolveAny("_by_order_") as? String) ?? qualifierOrder
        let ascending = order.lowercased() != "descending"

        // Field-based sort (GitLab #491), both spellings:
        //     Sort the <sorted> from the <users> by "score".
        //     Sort the <sorted> from the <users> by <score>.
        // The string form arrives as `_by_field_` (the channel Group
        // uses). The angle form arrives as `_by_var_`: a bound string
        // variable names the field dynamically, an unbound name IS the
        // field — that is what ARO-0002's `by <name>` means.
        if let byField = context.resolveAny("_by_field_") as? String {
            return try Self.sortRecords(collection, by: byField, ascending: ascending)
        }
        if let byVar = context.resolveAny("_by_var_") as? String {
            let field = (context.resolveAny(byVar) as? String) ?? byVar
            return try Self.sortRecords(collection, by: field, ascending: ascending)
        }

        // `Array(...)` around the descending branch is load-bearing
        // (GitLab #466): `sorted().reversed()` is a lazy
        // `ReversedCollection`, and binding it meant `Log` printed
        // `ReversedCollection<Array<Int>>(_base: [1, 2, 3])` — a
        // Swift internal leaking into user-facing output where a
        // list belonged.
        if let array = collection as? [String] {
            return ascending ? array.sorted() : Array(array.sorted().reversed())
        }

        if let array = collection as? [Int] {
            return ascending ? array.sorted() : Array(array.sorted().reversed())
        }

        if let array = collection as? [Double] {
            return ascending ? array.sorted() : Array(array.sorted().reversed())
        }

        // A list built by ARO literal syntax arrives as
        // `[any Sendable]`, which none of the casts above match —
        // so the most common shape in real code was silently
        // returned unsorted. Sort it when the elements are
        // uniformly comparable.
        if let array = collection as? [any Sendable] {
            if let strings = array as? [String] {
                return ascending ? strings.sorted() : Array(strings.sorted().reversed())
            }
            if let ints = array.asHomogeneousInts() {
                let sorted = ints.sorted()
                return (ascending ? sorted : Array(sorted.reversed()))
                    .map { $0 as any Sendable }
            }
            if let doubles = array.asHomogeneousDoubles() {
                let sorted = doubles.sorted()
                return (ascending ? sorted : Array(sorted.reversed()))
                    .map { $0 as any Sendable }
            }
        }

        // A record list without `by` reads as "sort these somehow" —
        // there is no natural order on records, so say what would work.
        if let array = collection as? [any Sendable],
           array.contains(where: { $0 is [String: any Sendable] }) {
            throw ActionError.validationFailed(
                "Sort: a record list needs a field to sort by — add `by \"<field>\"` (GitLab #491)."
            )
        }

        // Anything else used to be returned untouched, which made an
        // `aro check`-green program compute wrong results (GitLab #491).
        // A silent no-op is the worst failure mode; name the contract.
        throw ActionError.validationFailed(
            "Sort: '\(object.base)' is not sortable — expected a list of strings, "
            + "numbers, or records (records need `by \"<field>\"`), got \(type(of: collection))."
        )
    }

    /// Sorts a list of records by one field's value (GitLab #491).
    ///
    /// Field values must be uniformly comparable: all numeric (Int and
    /// Double may mix) or all strings. A missing field or a mixed/other
    /// type is an error, never a silent pass-through — that is the
    /// failure mode this exists to remove.
    public static func sortRecords(_ collection: any Sendable, by field: String, ascending: Bool) throws -> any Sendable {
        guard let array = collection as? [any Sendable] else {
            throw ActionError.validationFailed(
                "Sort by \"\(field)\": expected a list of records, got \(type(of: collection))."
            )
        }

        var keyed: [(key: SortKey, element: any Sendable)] = []
        keyed.reserveCapacity(array.count)
        for (index, element) in array.enumerated() {
            guard let record = element as? [String: any Sendable] else {
                throw ActionError.validationFailed(
                    "Sort by \"\(field)\": element \(index + 1) is not a record (got \(type(of: element)))."
                )
            }
            guard let value = record[field] else {
                let available = record.keys.sorted().joined(separator: ", ")
                throw ActionError.validationFailed(
                    "Sort by \"\(field)\": record \(index + 1) has no field '\(field)' (fields: \(available))."
                )
            }
            switch value {
            case let number as Int:
                keyed.append((.number(Double(number)), element))
            case let number as Double:
                keyed.append((.number(number), element))
            case let text as String:
                keyed.append((.text(text), element))
            default:
                throw ActionError.validationFailed(
                    "Sort by \"\(field)\": record \(index + 1) holds a \(type(of: value)) — "
                    + "only numbers and strings order."
                )
            }
        }

        let allNumbers = keyed.allSatisfy { if case .number = $0.key { return true } else { return false } }
        let allTexts = keyed.allSatisfy { if case .text = $0.key { return true } else { return false } }
        guard allNumbers || allTexts else {
            throw ActionError.validationFailed(
                "Sort by \"\(field)\": values mix numbers and strings, which do not order against each other."
            )
        }

        // `enumerated` + index tiebreak keeps the sort stable — equal
        // keys preserve input order, which record lists rely on.
        let sorted = keyed.enumerated().sorted { lhs, rhs in
            if lhs.element.key == rhs.element.key { return lhs.offset < rhs.offset }
            return ascending
                ? lhs.element.key < rhs.element.key
                : rhs.element.key < lhs.element.key
        }
        return sorted.map { $0.element.element }
    }

    private enum SortKey: Comparable {
        case number(Double)
        case text(String)

        static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            switch (lhs, rhs) {
            case (.number(let l), .number(let r)): return l < r
            case (.text(let l), .text(let r)): return l < r
            // Unreachable: execute() rejects mixed key types first.
            case (.number, .text): return true
            case (.text, .number): return false
            }
        }
    }
}

private extension Array where Element == any Sendable {
    /// The elements as Ints, or nil when any element isn't one.
    func asHomogeneousInts() -> [Int]? {
        var out: [Int] = []
        out.reserveCapacity(count)
        for element in self {
            guard let value = element as? Int else { return nil }
            out.append(value)
        }
        return out
    }

    /// The elements as Doubles, accepting Ints so a mixed numeric
    /// list still sorts rather than silently coming back untouched.
    func asHomogeneousDoubles() -> [Double]? {
        var out: [Double] = []
        out.reserveCapacity(count)
        for element in self {
            if let value = element as? Double { out.append(value) }
            else if let value = element as? Int { out.append(Double(value)) }
            else { return nil }
        }
        return out
    }
}

/// Reverses a collection or string (GitLab #466).
///
/// Distinct from `Sort … descending`, which the issue's repro
/// reached for as a substitute: sorting descending orders the
/// elements, reversing preserves the order they were in and flips
/// it. `[3, 1, 2]` reversed is `[2, 1, 3]`, not `[3, 2, 1]`.
public struct ReverseAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["reverse", "flip"]
    public static let validPrepositions: Set<Preposition> = [.for, .from, .with]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        guard let value = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        let reversed: any Sendable
        if let text = value as? String {
            reversed = String(text.reversed())
        } else if let array = value as? [any Sendable] {
            reversed = Array(array.reversed())
        } else if let array = value as? [String] {
            reversed = Array(array.reversed())
        } else if let array = value as? [Int] {
            reversed = Array(array.reversed())
        } else if let array = value as? [Double] {
            reversed = Array(array.reversed())
        } else {
            throw ActionError.typeMismatch(
                expected: "List or String",
                actual: String(describing: type(of: value)))
        }

        context.bind(result.base, value: reversed)
        return reversed
    }
}

/// Merges two or more values into a NEW variable (immutable design)
///
/// The Merge action creates a new variable containing the merged result,
/// preserving ARO's immutability principle. The original variables remain unchanged.
///
/// ## Syntax
/// ```aro
/// (* Merge source into base, creating new variable 'result' *)
/// <Merge> the <result> from <base> with <source>.
///
/// (* Alternative: merge with preposition *)
/// <Merge> the <result> from <base> with <updates>.
/// ```
///
/// ## Examples
/// ```aro
/// (* Merge user data with updates *)
/// <Retrieve> the <existing-user> from the <user-repository> where id = <id>.
/// <Extract> the <updates> from the <request: body>.
/// <Merge> the <updated-user> from <existing-user> with <updates>.
/// <Store> the <updated-user> into the <user-repository>.
///
/// (* Merge arrays *)
/// <Merge> the <all-items> from <list-a> with <list-b>.
///
/// (* Merge strings *)
/// <Merge> the <full-name> from <first-name> with <last-name>.
/// ```
///
/// ## Merge Rules
/// - Dictionaries: Source keys overwrite base keys (shallow merge)
/// - Arrays: Source elements are appended to base
/// - Strings: Source is concatenated to base
public struct MergeAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["merge", "combine"]
    public static let validPrepositions: Set<Preposition> = [.with, .from]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // New immutable design:
        // <Merge> the <result> from <base> with <source>.
        // - result.base = new variable name to create
        // - result.specifiers[0] = base variable (from clause)
        // - object.base = source variable (with clause)

        // Get base variable name from specifiers or object
        let baseName: String
        let sourceName: String

        if !result.specifiers.isEmpty {
            // New syntax: <Merge> the <result> from <base> with <source>.
            baseName = result.specifiers[0]
            sourceName = object.base
        } else if object.preposition == .from {
            // Alternative: <Merge> the <result> from <source>.
            // In this case, result is the target and object is the source
            // We need a base to merge into - check if result already exists
            if let existing = context.resolveAny(result.base) {
                // Merge source into existing result
                guard let source = context.resolveAny(object.base) else {
                    throw ActionError.undefinedVariable(object.base)
                }
                return mergeValues(base: existing, source: source, resultName: result.base, context: context)
            }
            throw ActionError.missingRequiredField(field: "a base value", action: "Merge")
        } else {
            // Legacy syntax: <Merge> the <target> with <source>.
            // For backwards compatibility, use result as both base and target
            baseName = result.base
            sourceName = object.base
        }

        // Get base value
        guard let base = context.resolveAny(baseName) else {
            throw ActionError.undefinedVariable(baseName)
        }

        // Get source value
        guard let source = context.resolveAny(sourceName) else {
            throw ActionError.undefinedVariable(sourceName)
        }

        // Perform merge and bind to NEW result variable
        return mergeValues(base: base, source: source, resultName: result.base, context: context)
    }

    private func mergeValues(
        base: any Sendable,
        source: any Sendable,
        resultName: String,
        context: ExecutionContext
    ) -> any Sendable {
        // Merge dictionaries (shallow merge, source overwrites base)
        if let baseDict = base as? [String: any Sendable],
           let sourceDict = source as? [String: any Sendable] {
            var merged = baseDict
            for (key, value) in sourceDict {
                merged[key] = value
            }
            // Bind to NEW variable (immutable design)
            context.bind(resultName, value: merged)
            return merged
        }

        // Merge arrays (append source to base)
        if let baseArray = base as? [any Sendable],
           let sourceArray = source as? [any Sendable] {
            var merged = baseArray
            merged.append(contentsOf: sourceArray)
            // Bind to NEW variable (immutable design)
            context.bind(resultName, value: merged)
            return merged
        }

        // Merge strings (concatenate)
        if let baseStr = base as? String,
           let sourceStr = source as? String {
            let merged = baseStr + sourceStr
            // Bind to NEW variable (immutable design)
            context.bind(resultName, value: merged)
            return merged
        }

        // Types don't match - return base unchanged
        context.bind(resultName, value: base)
        return base
    }
}

/// Deletes an entity or value
///
/// Supports deleting from:
/// - Dictionaries: removes the key
/// - Arrays: removes by index
/// - Repositories: removes items matching the where clause
/// - Files and directories: removes the item at the path (ARO-0036 §7)
///
/// ## Examples
/// ```
/// <Delete> the <key> from the <dictionary>.
/// <Delete> the <0> from the <array>.
/// <Delete> the <user> from the <user-repository> where id = <userId>.
/// <Delete> the <gone> from "./scratch.txt".
/// <Delete> the <gone> from the <file: "./scratch.txt">.
/// ```
public struct DeleteAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["delete", "remove", "destroy", "clear"]
    public static let validPrepositions: Set<Preposition> = [.from, .for]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        let targetName = object.base

        // Check if this is a repository (ends with -repository)
        if InMemoryRepositoryStorage.isRepositoryName(targetName) {
            return try await deleteFromRepository(
                result: result,
                repositoryName: targetName,
                context: context
            )
        }

        // File deletion via qualified object (ARO-0036 §7, GitLab #493):
        // `from the <file: path>` / `from the <directory: path>` carry the
        // path in the qualifier, like every other ARO-0036 action.
        if targetName == "file" || targetName == "directory" {
            let path = try context.resolveString(
                base: object.base,
                specifiers: object.specifiers,
                excluding: ["file", "directory"],
                field: "a file or directory path",
                action: "Delete"
            )
            return try await deleteFile(at: path, resultName: result.base, context: context)
        }

        // Get the source containing the item to delete
        guard let source = context.resolveAny(targetName) else {
            throw ActionError.undefinedVariable(targetName)
        }

        // A string object is a path (GitLab #493): `Delete the <gone> from
        // "./f.txt"` arrives here as an `_expression_` binding, and a string
        // variable behaves the same way Write's and Read's path objects do.
        if let path = source as? String {
            return try await deleteFile(at: path, resultName: result.base, context: context)
        }

        // Key to delete from result specifiers
        let keyToDelete = result.specifiers.first ?? result.base

        // Delete from dictionary
        if var dict = source as? [String: any Sendable] {
            dict.removeValue(forKey: keyToDelete)
            return dict
        }

        // Delete from array by index, counting from the front.
        //
        // This used to be `array.count - 1 - index`, so `Delete the <0> from
        // <list>` removed the *last* element (GitLab #646). The doc comment
        // said only "removes by index" and nothing else in the language counts
        // backwards by default: ARO-0038's reverse indexing is a specifier on
        // `Extract`, not a rule for every index everywhere. A program that
        // deleted element 0 in a loop silently ate the list from the wrong end.
        if var array = source as? [any Sendable], let index = Int(keyToDelete), index >= 0, index < array.count {
            array.remove(at: index)
            return array
        }

        // No recognized target. Answering ok while deleting nothing is the
        // failure GitLab #493 exists to prevent — a destructive-sounding
        // statement must delete or error, never silently succeed.
        throw ActionError.typeMismatch(
            expected: "a repository, dictionary, array, or file path",
            actual: "\(type(of: source))",
            variable: targetName
        )
    }

    /// Delete the file or directory at `path` via the file system service.
    ///
    /// A missing path is a hard error (FileSystemError.fileNotFound), matching
    /// Copy and Move on a missing source (ARO-0006): rerunning a delete fails
    /// loudly instead of pretending the file was just removed (GitLab #493).
    /// Directories are removed recursively; the service publishes
    /// FileDeletedEvent on success.
    private func deleteFile(at path: String, resultName: String,
                            context: ExecutionContext) async throws -> any Sendable {
        guard let fileService = context.service(FileSystemService.self) else {
            throw ActionError.missingService("FileSystemService")
        }
        try await fileService.delete(path: path)
        let outcome = DeleteResult(target: path, success: true, count: 1)
        context.bind(resultName, value: outcome.asDictionary, allowRebind: true)
        return outcome.asDictionary
    }

    private func deleteFromRepository(
        result: ResultDescriptor,
        repositoryName: String,
        context: ExecutionContext
    ) async throws -> any Sendable {
        // GitLab #498: a compound where (and/or chaining) has no
        // single-field delete path in storage — and treating it as "no
        // where clause" would fall through to clearing the entire
        // repository. `aro check` rejects the shape; this guard covers
        // programs that reach the runtime without the analyzer.
        if context.resolveAny("_where_tree_") != nil {
            throw ActionError.missingRequiredField(
                field: "a single-predicate 'where' clause — and/or chaining is not supported for Delete",
                action: "Delete from \(repositoryName)")
        }

        // Check for where clause (bound by FeatureSetExecutor)
        let whereField: String? = context.resolve("_where_field_")
        let whereValue = context.resolveAny("_where_value_")

        // If no where clause, clear the entire repository
        // This supports: <Clear> the <all> from the <message-repository>.
        if whereField == nil || whereValue == nil {
            let storage = context.service(RepositoryStorageService.self)
                ?? context.container.repositoryStorage
            // Counted before the clear, because afterwards there is nothing to
            // count and "cleared 0" would be indistinguishable from "cleared
            // everything" — which is the distinction GitLab #866 is about.
            let partition = try context.repositoryPartition(of: repositoryName)
            let cleared = await storage.retrieve(
                from: repositoryName, businessActivity: context.businessActivity,
                caller: partition).count
            await storage.clear(repository: repositoryName,
                                businessActivity: context.businessActivity,
                                caller: partition)
            // Emit repository cleared event
            context.emit(RepositoryChangedEvent(
                repositoryName: repositoryName,
                changeType: .deleted,
                entityId: nil,
                newValue: nil,
                oldValue: nil
            ))
            let outcome = DeleteResult(target: result.base, success: true, count: cleared)
            context.bind(result.base, value: outcome.asDictionary, allowRebind: true)
            return outcome.asDictionary
        }

        guard let field = whereField, let matchValue = whereValue else {
            throw ActionError.missingRequiredField(field: "a 'where' clause", action: "Delete from \(repositoryName)")
        }

        // Delete from repository storage service
        let deleteResult: RepositoryDeleteResult
        if let storage = context.service(RepositoryStorageService.self) {
            deleteResult = await storage.delete(
                from: repositoryName,
                businessActivity: context.businessActivity,
                caller: try context.repositoryPartition(of: repositoryName),
                where: field,
                equals: matchValue
            )
        } else {
            // Fallback to container storage
            deleteResult = await context.container.repositoryStorage.delete(
                from: repositoryName,
                businessActivity: context.businessActivity,
                where: field,
                equals: matchValue
            )
        }

        // Emit repository change events for each deleted item
        for deletedItem in deleteResult.deletedItems {
            let entityId: String?
            if let dict = deletedItem as? [String: any Sendable] {
                entityId = dict["id"] as? String
            } else {
                entityId = nil
            }

            context.emit(RepositoryChangedEvent(
                repositoryName: repositoryName,
                changeType: .deleted,
                entityId: entityId,
                newValue: nil,
                oldValue: deletedItem
            ))
        }

        // Emit legacy delete event
        context.emit(DataDeletedEvent(target: result.base, source: repositoryName))

        // Bind the record the statement's result names. The rows used to be
        // bound here and then overwritten by the returned struct, so `<gone>`
        // held a `DeleteResult` with nothing an ARO program could read
        // (GitLab #866). They are a field of the record now:
        //
        //   <gone: count>    how many rows went — 0 when nothing matched
        //   <gone: deleted>  the rows themselves
        //
        // A `where` that matches exactly one row still puts that row in
        // `deleted` as a one-element list, rather than as the row: a result
        // whose shape depends on how many things it found is the trap
        // ARO-0038's indexing rules already exist to avoid.
        let outcome = DeleteResult(
            target: result.base,
            success: deleteResult.count > 0,
            count: deleteResult.count,
            deleted: deleteResult.deletedItems
        )
        context.bind(result.base, value: outcome.asDictionary, allowRebind: true)

        return outcome.asDictionary
    }
}

/// Result of a delete operation.
///
/// `count` and `deleted` exist because the struct alone had nothing an ARO
/// program could read (GitLab #866): `Delete the <gone> from the
/// <orders-repository> where <id> is <id>.` bound `<gone>`, and a handler
/// could not report "deleted 3" or tell a delete that matched nothing from one
/// that matched.
public struct DeleteResult: Sendable, Equatable {
    public let target: String
    public let success: Bool
    /// How many entries were removed. `0` for a delete that matched nothing.
    public let count: Int
    /// The removed entries, where the operation had them to hand.
    ///
    /// A repository delete already holds the rows — storage returns them so
    /// the change events can carry each one — so passing them on costs
    /// nothing that was not already paid for. Clearing a whole repository
    /// does not hold them, and says so by leaving this empty rather than by
    /// reading the repository back first.
    public let deleted: [any Sendable]

    public init(target: String, success: Bool, count: Int = 0, deleted: [any Sendable] = []) {
        self.target = target
        self.success = success
        self.count = count
        self.deleted = deleted
    }

    public static func == (lhs: DeleteResult, rhs: DeleteResult) -> Bool {
        lhs.target == rhs.target && lhs.success == rhs.success && lhs.count == rhs.count
    }

    /// What an ARO program reads off the statement's result.
    public var asDictionary: [String: any Sendable] {
        ["target": target, "success": success, "count": count, "deleted": deleted]
    }
}

/// Event emitted when data is deleted
public struct DataDeletedEvent: RuntimeEvent {
    public static var eventType: String { "data.deleted" }
    public let timestamp: Date
    public let target: String
    public let source: String

    public init(target: String, source: String) {
        self.timestamp = Date()
        self.target = target
        self.source = source
    }
}
