// ============================================================
// QueryActions.swift
// ARO Runtime - Data Pipeline Action Implementations (ARO-0018)
// ============================================================

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import AROParser

// MARK: - Map Action

/// Maps a collection to a different type by extracting matching fields
///
/// The Map action transforms a collection to a target type defined in OpenAPI.
/// Fields with matching names are automatically copied from source to target.
///
/// ## Example
/// ```aro
/// <Map> the <summaries: List<UserSummary>> from the <users>.
/// ```
public struct MapAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["map"]
    public static let validPrepositions: Set<Preposition> = [.from, .to]

    public init() {}

    // Known type specifiers that should not be treated as field names
    private static let typeSpecifiers: Set<String> = [
        "List", "Array", "Set",
        "Integer", "Int", "Float", "Double", "Number",
        "String", "Boolean", "Bool",
        "Object", "Dictionary", "Map"
    ]


    // MARK: - Schema projection (GitLab #559)

    /// The schema name a result annotation asks to project onto, if any.
    ///
    /// `Map` is documented (ARO-0018, Chapter 34) as mapping a collection onto
    /// a target type from `components/schemas`, copying only the fields the
    /// target declares. It did not: `execute` took the first specifier that is
    /// not a known *scalar* type name and treated it as a **field name**, and a
    /// schema name is not in that set — so `<summaries: List<UserSummary>>`
    /// became a field lookup for "List<UserSummary>" and missed, yielding `[]`.
    ///
    /// The `as` spelling was worse, because it looked like it worked: `as
    /// List<UserSummary>` sets `asType` rather than a specifier, so there was
    /// no field specifier at all and the rows passed through **untouched** —
    /// `password-hash` included. Chapter 34 offers exactly that as the way to
    /// keep sensitive fields out of a response.
    ///
    /// Accepts `UserSummary`, `List<UserSummary>`, `Array<…>` and `Set<…>`,
    /// from either the qualifier slot or `as`.
    static func schemaAnnotation(_ result: ResultDescriptor) -> String? {
        for candidate in [result.specifiers.first, result.asType].compactMap({ $0 }) {
            if let name = schemaName(fromAnnotation: candidate) { return name }
        }
        return nil
    }

    /// Unwrap one collection wrapper and keep what looks like a schema name.
    static func schemaName(fromAnnotation annotation: String) -> String? {
        var inner = annotation.trimmingCharacters(in: .whitespaces)

        // `List<X>` / `Array<X>` / `Set<X>` → X
        for wrapper in ["List", "Array", "Set"] where inner.hasPrefix(wrapper + "<") && inner.hasSuffix(">") {
            inner = String(inner.dropFirst(wrapper.count + 1).dropLast())
            break
        }
        inner = inner.trimmingCharacters(in: .whitespaces)

        // A bare scalar or collection type names no schema.
        guard !typeSpecifiers.contains(inner) else { return nil }
        // Schema names are PascalCase; a field name is not. This is the same
        // rule `ExtractAction.detectSchemaQualifier` applies (ARO-0046).
        guard let first = inner.first, first.isUppercase else { return nil }
        return inner
    }

    /// Copy `value` onto `schema`, keeping only what the schema declares.
    ///
    /// Recurses through object properties and array items, so a nested record
    /// is projected too — projecting only the top level would leave a
    /// sensitive field one nesting away from the response.
    ///
    /// Deliberately not `SchemaBinding.validateAgainstSchema`: that keeps
    /// undeclared keys when `additionalProperties` is unset, which is right for
    /// binding a request body and exactly wrong for projection.
    static func project(
        _ value: any Sendable,
        onto schema: Schema,
        components: Components?,
        schemaName: String
    ) -> any Sendable {
        if let ref = schema.ref,
           let resolved = SchemaBinding.resolveRef(ref, components: components) {
            return project(value, onto: resolved, components: components, schemaName: schemaName)
        }

        if let items = schema.items, let array = value as? [any Sendable] {
            return array.map {
                project($0, onto: items.value, components: components, schemaName: schemaName)
            }
        }

        guard let properties = schema.properties else { return value }

        if let array = value as? [any Sendable] {
            // A collection mapped onto a bare object schema projects per row,
            // which is what `List<UserSummary>` means.
            return array.map {
                project($0, onto: schema, components: components, schemaName: schemaName)
            }
        }

        guard let dict = value as? [String: any Sendable] else { return value }

        var projected: [String: any Sendable] = [:]
        for (name, propertyRef) in properties {
            guard let propertyValue = dict[name] else { continue }
            projected[name] = project(
                propertyValue,
                onto: propertyRef.value,
                components: components,
                schemaName: schemaName
            )
        }
        return projected
    }

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // Get source collection
        guard let source = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // ARO-0018 / Chapter 34: a schema annotation projects onto the target
        // type, keeping only the fields it declares (GitLab #559).
        if let schemaName = Self.schemaAnnotation(result) {
            guard let registry = context.schemaRegistry else {
                throw SchemaValidationError.schemaNotFound(
                    schemaName: schemaName,
                    availableSchemas: ["(schema registry not available - ensure openapi.yaml is present)"]
                )
            }
            guard let schema = registry.schema(named: schemaName) else {
                // A PascalCase annotation that names no schema used to become a
                // field lookup and silently return [] (or, via `as`, pass every
                // row through). Saying so is the whole point.
                throw SchemaValidationError.schemaNotFound(
                    schemaName: schemaName,
                    availableSchemas: registry.schemaNames
                )
            }
            return Self.project(
                source,
                onto: schema,
                components: registry.components,
                schemaName: schemaName
            )
        }

        // Find field specifier (skip known type specifiers)
        let fieldSpecifier = result.specifiers.first { !Self.typeSpecifiers.contains($0) }

        // ARO-0051: Streaming support - only use streaming for lazy values
        if let runtimeContext = context as? RuntimeContext,
           runtimeContext.isLazy(object.base),
           let stream = runtimeContext.resolveAsRowStream(object.base) {
            // Return mapped stream (lazy - preserves streaming)
            if let field = fieldSpecifier {
                // Extract specific field from each row
                let mappedStream: AROStream<any Sendable> = stream.compactMap { item in
                    item[field]
                }
                return mappedStream
            }
            // Pass through entire rows as stream
            runtimeContext.bindLazy(result.base, stream: stream)
            return stream
        }

        // Handle array mapping
        // ARO-0051 / Issue #165: Return lazy stream for large collections so
        // downstream Filter/Map/Reduce can chain without O(n) intermediate arrays.
        if let array = source as? [any Sendable] {
            let useLazy = array.count >= StreamingHeuristics.elementCountThreshold
                          && context is RuntimeContext

            if let field = fieldSpecifier {
                if useLazy, let runtimeContext = context as? RuntimeContext {
                    let rows: [[String: any Sendable]] = array.compactMap { $0 as? [String: any Sendable] }
                    let mappedStream = AROStream<[String: any Sendable]>.from(rows).compactMap { item -> (any Sendable)? in
                        item[field]
                    }
                    let value = AROValue<any Sendable>.lazy(mappedStream)
                    runtimeContext.bindStreamingValue(result.base, value: value)
                    return value
                }
                return array.compactMap { item -> (any Sendable)? in
                    if let dict = item as? [String: any Sendable] {
                        return dict[field]
                    }
                    return nil
                }
            }

            // No field specifier — pass through as lazy stream for large collections
            if useLazy, let runtimeContext = context as? RuntimeContext {
                let rows: [[String: any Sendable]] = array.compactMap { $0 as? [String: any Sendable] }
                let stream = AROStream<[String: any Sendable]>.from(rows)
                runtimeContext.bindLazy(result.base, stream: stream)
                return stream
            }
            return array
        }

        // Handle dictionary - extract field
        if let dict = source as? [String: any Sendable] {
            if let field = fieldSpecifier {
                if let value = dict[field] {
                    return value
                }
                throw ActionError.undefinedVariable(field)
            }
            return dict
        }

        return source
    }
}

// MARK: - Reduce Action

/// Reduces a collection to a single value using an aggregation function
///
/// The Reduce action applies aggregation functions (sum, avg, count, min, max)
/// to a collection and returns a single value.
///
/// ## Example
/// ```aro
/// <Reduce> the <total: Float> from the <orders> with sum(<amount>).
/// <Reduce> the <count: Integer> from the <users> with count().
/// ```
public struct ReduceAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["reduce", "aggregate"]
    public static let validPrepositions: Set<Preposition> = [.from, .with]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // Get source collection
        guard let source = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // Get aggregation function from context binding (ARO-0018) or fall back to specifiers
        let aggregateFunc: String
        var field: String?

        if let aggType = context.resolveAny("_aggregation_type_") as? String {
            // New ARO-0018 syntax: with sum(<field>)
            aggregateFunc = aggType.lowercased()
            field = context.resolveAny("_aggregation_field_") as? String
        } else {
            // Legacy syntax: specifiers
            aggregateFunc = result.specifiers.first?.lowercased() ?? "count"
            field = result.specifiers.count > 1 ? result.specifiers[1] : nil
        }
        // Honour the object's colon qualifier as the projection
        // field when the caller didn't pass `with sum(<field>)`:
        // `Reduce ... from <content: value> with sum().` should
        // be read as "sum the value field of content". Without
        // this fallback the qualifier was silently dropped, the
        // reducer saw an array of dicts, asDouble returned nil
        // for each, and the sum came back as 0 (#?).
        if field == nil, let qualifier = object.specifiers.first,
           !qualifier.isEmpty {
            field = qualifier
        }

        // ARO-0051: Streaming support - only use streaming for lazy values
        if let runtimeContext = context as? RuntimeContext,
           runtimeContext.isLazy(object.base),
           let stream = runtimeContext.resolveAsRowStream(object.base) {
            // Reduce stream with O(1) memory using accumulators
            return try await reduceStream(stream, aggregateFunc: aggregateFunc, field: field)
        }

        // Handle array aggregation (eager mode)
        guard let array = source as? [any Sendable] else {
            // Single value - return as-is for count=1, value for others
            switch aggregateFunc {
            case "count":
                return 1
            default:
                return source
            }
        }

        // first()/last() (ARO-0018 §5, GitLab #499) select an ELEMENT —
        // no numeric projection. With a field, they select that field of
        // the element, mirroring sum(<field>). An empty collection has
        // no first element to invent: happy-path error (ARO-0006).
        if aggregateFunc == "first" || aggregateFunc == "last" {
            guard let element = aggregateFunc == "first" ? array.first : array.last else {
                throw ActionError.validationFailed(
                    "Reduce with \(aggregateFunc)(): the collection is empty")
            }
            if let field = field {
                guard let dict = element as? [String: any Sendable],
                      let value = dict[field] else {
                    throw ActionError.propertyNotFound(
                        property: field, on: String(describing: type(of: element)))
                }
                return value
            }
            return element
        }

        // GitLab #906: `Reduce the <revenue> as Currency from the <rows> with
        // sum(<line_total>).` aggregates in exact base 10.
        //
        // The annotation has to reach the *elements*, not the result. A gold
        // layer reads its column back out of a file, so the values arrive as
        // the `Double` nearest each written amount; summing those and
        // coercing afterwards gives `99.94999999999999` converted faithfully,
        // which is the wrong number spelled exactly. Converting each element
        // by its decimal spelling first and adding in base 10 gives `99.95`.
        if ResultTypeCoercion.requestsExact(result.asType),
           let exact = try exactAggregate(
            array, aggregateFunc: aggregateFunc, field: field) {
            return exact
        }

        // Extract numeric values from array
        let values: [Double] = array.compactMap { item -> Double? in
            if let field = field, let dict = item as? [String: any Sendable] {
                return asDouble(dict[field])
            }
            // For simple arrays of numbers, convert directly
            return asDouble(item)
        }
        // Apply aggregation function
        switch aggregateFunc {
        case "count":
            return array.count

        case "sum":
            return values.reduce(0, +)

        case "avg", "average":
            guard !values.isEmpty else { return 0.0 }
            return values.reduce(0, +) / Double(values.count)

        case "min":
            return values.min() ?? 0.0

        case "max":
            return values.max() ?? 0.0

        case "first":
            return array.first ?? ([] as [any Sendable])

        case "last":
            return array.last ?? ([] as [any Sendable])

        default:
            return array.count
        }
    }

    /// `sum`, `avg`, `min` and `max` over a column of amounts, in exact
    /// base 10 (GitLab #906).
    ///
    /// Returns `nil` for an aggregation this cannot answer exactly — `count`,
    /// `first`, `last` — so the caller falls through to the ordinary path.
    /// A non-numeric element is also `nil` rather than an error: the Double
    /// path below reports that in the shape it always has.
    private func exactAggregate(
        _ array: [any Sendable], aggregateFunc: String, field: String?
    ) throws -> (any Sendable)? {
        guard ["sum", "avg", "average", "min", "max"].contains(aggregateFunc) else {
            return nil
        }
        var amounts: [AROCurrency] = []
        amounts.reserveCapacity(array.count)
        for item in array {
            let raw: (any Sendable)?
            if let field, let dict = item as? [String: any Sendable] {
                raw = dict[field]
            } else {
                raw = item
            }
            guard let raw, let amount = AROCurrency.from(raw) else { return nil }
            amounts.append(amount)
        }
        guard !amounts.isEmpty else {
            // `sum` of nothing is 0 (ARO-0019 §3.2); the others have no
            // defensible answer and the Double path already says so.
            return aggregateFunc == "sum" ? AROCurrency(0) : nil
        }

        do {
            switch aggregateFunc {
            case "min": return amounts.min()
            case "max": return amounts.max()
            default:
                var total = AROCurrency(0)
                for amount in amounts { total = try total.adding(amount) }
                if aggregateFunc == "sum" { return total }
                // The mean is not generally representable at the operands'
                // scale, so it follows `Currency`'s stated division rule —
                // six places, half-up — rather than a silent rounding.
                return try total.divided(by: AROCurrency(amounts.count))
            }
        } catch let error as AROCurrencyError {
            throw ActionError.runtimeError(error.description)
        }
    }

    /// Reduce a stream with O(1) memory using accumulators
    private func reduceStream(
        _ stream: AROStream<[String: any Sendable]>,
        aggregateFunc: String,
        field: String?
    ) async throws -> any Sendable {
        switch aggregateFunc {
        case "count":
            return try await stream.count()

        case "first", "last":
            // O(1) memory: keep only the candidate row (or its field).
            var candidate: (any Sendable)? = nil
            for try await item in stream.stream {
                let value: any Sendable = field.flatMap { item[$0] } ?? item
                if aggregateFunc == "last" {
                    candidate = value
                } else if candidate == nil {
                    candidate = value
                    // NB: no early break — the stream contract drains the
                    // producer; a partial read would leave it dangling.
                }
            }
            guard let found = candidate else {
                throw ActionError.validationFailed(
                    "Reduce with \(aggregateFunc)(): the stream is empty")
            }
            return found

        case "sum":
            var sum: Double = 0
            for try await item in stream.stream {
                if let field = field, let value = asDouble(item[field]) {
                    sum += value
                } else if field == nil, let value = asDouble(item) {
                    sum += value
                }
            }
            return sum

        case "avg", "average":
            var sum: Double = 0
            var count: Int = 0
            for try await item in stream.stream {
                if let field = field, let value = asDouble(item[field]) {
                    sum += value
                    count += 1
                }
            }
            return count > 0 ? sum / Double(count) : 0.0

        case "min":
            var minValue: Double?
            for try await item in stream.stream {
                if let field = field, let value = asDouble(item[field]) {
                    minValue = minValue.map { Swift.min($0, value) } ?? value
                }
            }
            return minValue ?? 0.0

        case "max":
            var maxValue: Double?
            for try await item in stream.stream {
                if let field = field, let value = asDouble(item[field]) {
                    maxValue = maxValue.map { Swift.max($0, value) } ?? value
                }
            }
            return maxValue ?? 0.0

        case "first":
            return try await stream.first() ?? ([:] as [String: any Sendable])

        case "last":
            var lastItem: [String: any Sendable]?
            for try await item in stream.stream {
                lastItem = item
            }
            return lastItem ?? ([:] as [String: any Sendable])

        default:
            return try await stream.count()
        }
    }

    private func asDouble(_ value: Any?) -> Double? {
        guard let value = value else { return nil }
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let f = value as? Float { return Double(f) }
        if let s = value as? String { return Double(s) }
        return nil
    }
}

// MARK: - Filter Action

/// Filters a collection using a where clause
///
/// The Filter action filters a collection based on field predicates.
///
/// ## Example
/// ```aro
/// <Filter> the <active: List<User>> from the <users> where <status> is "active".
/// <Filter> the <high-value: List<Order>> from the <orders> where <amount> > 1000.
/// ```
public struct FilterAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["filter"]
    public static let validPrepositions: Set<Preposition> = [.from]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // Get source collection
        guard let source = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // Get where condition from context bindings (ARO-0018, and/or trees
        // per GitLab #498) or fall back to legacy specifiers
        let condition: ResolvedWhereCondition
        if let resolved = ResolvedWhereCondition.resolve(from: context) {
            condition = resolved
        } else if result.specifiers.count >= 3 {
            // Legacy syntax: specifiers
            condition = .predicate(
                field: result.specifiers[0],
                op: result.specifiers[1],
                value: result.specifiers[2])
        } else {
            // No predicate - return all
            return source
        }

        // ARO-0051: Streaming support - only use streaming for lazy values
        if let runtimeContext = context as? RuntimeContext,
           runtimeContext.isLazy(object.base),
           let stream = runtimeContext.resolveAsRowStream(object.base) {
            // Return filtered stream (lazy - preserves streaming)
            let filteredStream = stream.filter { [condition] item in
                condition.matches(item)
            }
            // Bind as streaming value
            runtimeContext.bindLazy(result.base, stream: filteredStream)
            return filteredStream
        }

        // Materialise LazyDirectoryList (compiled mode) before filtering
        let arraySource: [any Sendable]
        if let lazyList = source as? LazyDirectoryList {
            var materialized: [any Sendable] = []
            while let entry = lazyList.next() { materialized.append(entry) }
            arraySource = materialized
        } else if let array = source as? [any Sendable] {
            arraySource = array
        } else {
            return source
        }

        // ARO-0051 / Issue #165: Return lazy stream for large collections so
        // downstream collection operations chain without O(n) intermediate arrays.
        //
        // Records only. The stream carries `[String: any Sendable]`, so the
        // `compactMap` below *discards* any element that is not a record — and
        // a large list of scalars would therefore filter to nothing whatever
        // the predicate said. That is the same silent-empty failure as
        // GitLab #569, reachable at 10 000 elements, which is exactly the size
        // a filtered log file reaches. A scalar list takes the eager path
        // instead: it is a filter over strings, so the intermediate array the
        // streaming path exists to avoid costs little here.
        let allRecords = arraySource.allSatisfy { $0 is [String: any Sendable] }
        if allRecords,
           arraySource.count >= StreamingHeuristics.elementCountThreshold,
           let runtimeContext = context as? RuntimeContext {
            let rows: [[String: any Sendable]] = arraySource.compactMap { $0 as? [String: any Sendable] }
            let stream = AROStream<[String: any Sendable]>.from(rows)
            let filteredStream = stream.filter { [condition] item in
                condition.matches(item)
            }
            runtimeContext.bindLazy(result.base, stream: filteredStream)
            return filteredStream
        }

        return arraySource.filter { condition.matchesElement($0) }
    }
}

// MARK: - Group Action

/// Groups a collection by a field, returning a dictionary of key → array of items
///
/// The Group action partitions a collection into sub-collections based on the
/// value of a specified field. Each unique field value becomes a key in the
/// resulting dictionary.
///
/// ## Example
/// ```aro
/// Group the <by-status> from the <orders> by "status".
/// Group the <by-country> from the <users> by "country".
/// ```
public struct GroupAction: ActionImplementation {
    public static let role: ActionRole = .own
    public static let verbs: Set<String> = ["group"]
    public static let validPrepositions: Set<Preposition> = [.from]

    public init() {}

    public func execute(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        try validatePreposition(object.preposition)

        // Get source collection
        guard let source = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // Get grouping field from by clause or result specifier
        let groupField: String
        if let byField = context.resolveAny("_by_field_") as? String {
            groupField = byField
        } else if let specifier = result.specifiers.first {
            groupField = specifier
        } else {
            throw ActionError.missingRequiredField(field: "a 'by' clause with field name", action: "Group")
        }

        // ARO-0051: Streaming support — materialise lazy sources before grouping
        let arraySource: [any Sendable]
        if let runtimeContext = context as? RuntimeContext,
           runtimeContext.isLazy(object.base),
           let stream = runtimeContext.resolveAsRowStream(object.base) {
            arraySource = try await stream.collect()
        } else if let array = source as? [any Sendable] {
            arraySource = array
        } else {
            // Single item — wrap in array
            arraySource = [source]
        }

        // Group items by field value
        var groups: [String: [any Sendable]] = [:]
        for item in arraySource {
            guard let dict = item as? [String: any Sendable] else { continue }
            let key = dict[groupField].map { String(describing: $0) } ?? "(nil)"
            groups[key, default: []].append(item)
        }

        return groups as [String: any Sendable]
    }
}

// MARK: - Aggregation Helpers

/// Helper functions for collection aggregations
public enum Aggregations {
    /// Count items in a collection
    public static func count(_ collection: Any) -> Int {
        if let array = collection as? [Any] {
            return array.count
        }
        if let dict = collection as? [String: Any] {
            return dict.count
        }
        return 1
    }

    /// Sum numeric values in a collection
    public static func sum(_ collection: Any, field: String? = nil) -> Double {
        guard let array = collection as? [Any] else { return 0 }

        return array.compactMap { item -> Double? in
            if let field = field, let dict = item as? [String: Any] {
                return asDouble(dict[field])
            }
            return asDouble(item)
        }.reduce(0, +)
    }

    /// Average numeric values in a collection
    public static func avg(_ collection: Any, field: String? = nil) -> Double {
        guard let array = collection as? [Any], !array.isEmpty else { return 0 }

        let values = array.compactMap { item -> Double? in
            if let field = field, let dict = item as? [String: Any] {
                return asDouble(dict[field])
            }
            return asDouble(item)
        }

        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    /// Minimum value in a collection
    public static func min(_ collection: Any, field: String? = nil) -> Double? {
        guard let array = collection as? [Any] else { return nil }

        let values = array.compactMap { item -> Double? in
            if let field = field, let dict = item as? [String: Any] {
                return asDouble(dict[field])
            }
            return asDouble(item)
        }

        return values.min()
    }

    /// Maximum value in a collection
    public static func max(_ collection: Any, field: String? = nil) -> Double? {
        guard let array = collection as? [Any] else { return nil }

        let values = array.compactMap { item -> Double? in
            if let field = field, let dict = item as? [String: Any] {
                return asDouble(dict[field])
            }
            return asDouble(item)
        }

        return values.max()
    }

    private static func asDouble(_ value: Any?) -> Double? {
        guard let value = value else { return nil }
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let f = value as? Float { return Double(f) }
        if let s = value as? String { return Double(s) }
        return nil
    }
}

// MARK: - Streaming Query Support (ARO-0051)

/// Extension to support streaming Filter operations
extension FilterAction {
    /// Execute filter with streaming support
    ///
    /// If the source is a lazy stream, returns a lazy filtered stream.
    /// Otherwise, falls back to eager filtering.
    public func executeStreaming(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        // Get source - check for streaming value first
        guard let source = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // Check if source is already a stream
        if let streamValue = source as? AROValue<[String: any Sendable]> {
            // Get condition (single or compound, GitLab #498)
            let condition: ResolvedWhereCondition?
            if let resolved = ResolvedWhereCondition.resolve(from: context) {
                condition = resolved
            } else if result.specifiers.count >= 3 {
                condition = .predicate(
                    field: result.specifiers[0],
                    op: result.specifiers[1],
                    value: result.specifiers[2])
            } else {
                condition = nil
            }

            guard let condition else {
                // No predicate - return as-is
                return streamValue
            }

            // Return lazy filtered stream
            return streamValue.filter { item in
                condition.matches(item)
            }
        }

        // Fall back to eager execution
        return try await execute(result: result, object: object, context: context)
    }
}

/// Extension to support streaming Map operations
extension MapAction {
    /// Execute map with streaming support
    ///
    /// If the source is a lazy stream, returns a lazy mapped stream.
    /// Otherwise, falls back to eager mapping.
    public func executeStreaming(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        guard let source = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // Check if source is a streaming value
        if let streamValue = source as? AROValue<[String: any Sendable]> {
            let fieldSpecifier = result.specifiers.first { !Self.typeSpecifiers.contains($0) }

            if let field = fieldSpecifier {
                // Map to extract a single field
                let mapped: AROValue<any Sendable> = streamValue.map { item in
                    return item[field] ?? "" as any Sendable
                }
                return mapped
            }

            // Pass through entire objects
            return streamValue
        }

        // Fall back to eager execution
        return try await execute(result: result, object: object, context: context)
    }
}

/// Extension to support streaming Reduce operations
extension ReduceAction {
    /// Execute reduce with streaming support
    ///
    /// Reduce operations naturally stream - they consume elements one at a time
    /// and maintain an accumulator with O(1) memory.
    public func executeStreaming(
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        guard let source = context.resolveAny(object.base) else {
            throw ActionError.undefinedVariable(object.base)
        }

        // Get aggregation function
        let aggregateFunc: String
        let field: String?

        if let aggType = context.resolveAny("_aggregation_type_") as? String {
            aggregateFunc = aggType.lowercased()
            field = context.resolveAny("_aggregation_field_") as? String
        } else {
            aggregateFunc = result.specifiers.first?.lowercased() ?? "count"
            field = result.specifiers.count > 1 ? result.specifiers[1] : nil
        }

        // Check if source is a streaming value
        if let streamValue = source as? AROValue<[String: any Sendable]> {
            let stream = streamValue.asStream()

            // Perform streaming reduction using explicit iteration
            // (avoids Swift 6.2.x compiler crash with async reduce closures)
            let asyncStream = stream.stream
            switch aggregateFunc {
            case "count":
                var count = 0
                for try await _ in asyncStream { count += 1 }
                return count

            case "sum":
                var sum = 0.0
                for try await item in asyncStream {
                    if let fieldName = field, let value = item[fieldName] {
                        sum += asDouble(value) ?? 0
                    }
                }
                return sum

            case "avg", "average":
                var sum = 0.0
                var count = 0
                for try await item in asyncStream {
                    if let fieldName = field, let value = item[fieldName], let num = asDouble(value) {
                        sum += num
                        count += 1
                    }
                }
                return count > 0 ? sum / Double(count) : 0.0

            case "min":
                var minValue: Double?
                for try await item in asyncStream {
                    if let fieldName = field, let value = item[fieldName], let num = asDouble(value) {
                        minValue = minValue.map { Swift.min($0, num) } ?? num
                    }
                }
                return minValue ?? 0.0

            case "max":
                var maxValue: Double?
                for try await item in asyncStream {
                    if let fieldName = field, let value = item[fieldName], let num = asDouble(value) {
                        maxValue = maxValue.map { Swift.max($0, num) } ?? num
                    }
                }
                return maxValue ?? 0.0

            case "first":
                for try await item in asyncStream {
                    return item
                }
                return [:] as [String: any Sendable]

            case "last":
                var lastItem: [String: any Sendable]?
                for try await item in asyncStream { lastItem = item }
                return lastItem ?? ([:] as [String: any Sendable])

            default:
                // Default to count
                var count = 0
                for try await _ in asyncStream { count += 1 }
                return count
            }
        }

        // Fall back to eager execution
        return try await execute(result: result, object: object, context: context)
    }
}

/// Streaming aggregation helpers
/// Note: Uses explicit iteration instead of reduce to avoid Swift 6.2.x compiler crash
extension Aggregations {
    /// Stream-based count
    public static func streamCount<T: Sendable>(_ stream: AROStream<T>) async throws -> Int {
        var count = 0
        for try await _ in stream.stream { count += 1 }
        return count
    }

    /// Stream-based sum
    public static func streamSum(_ stream: AROStream<[String: any Sendable]>, field: String) async throws -> Double {
        var sum = 0.0
        for try await item in stream.stream {
            if let value = item[field], let num = asDouble(value) {
                sum += num
            }
        }
        return sum
    }

    /// Stream-based average
    public static func streamAvg(_ stream: AROStream<[String: any Sendable]>, field: String) async throws -> Double {
        var sum = 0.0
        var count = 0
        for try await item in stream.stream {
            if let value = item[field], let num = asDouble(value) {
                sum += num
                count += 1
            }
        }
        return count > 0 ? sum / Double(count) : 0.0
    }

    /// Stream-based min
    public static func streamMin(_ stream: AROStream<[String: any Sendable]>, field: String) async throws -> Double? {
        var minValue: Double?
        for try await item in stream.stream {
            if let value = item[field], let num = asDouble(value) {
                minValue = minValue.map { Swift.min($0, num) } ?? num
            }
        }
        return minValue
    }

    /// Stream-based max
    public static func streamMax(_ stream: AROStream<[String: any Sendable]>, field: String) async throws -> Double? {
        var maxValue: Double?
        for try await item in stream.stream {
            if let value = item[field], let num = asDouble(value) {
                maxValue = maxValue.map { Swift.max($0, num) } ?? num
            }
        }
        return maxValue
    }
}

// MARK: - Collection Extensions

extension Array where Element == any Sendable {
    /// Filter collection with a field predicate
    public func whereField(_ field: String, equals value: String) -> [any Sendable] {
        filter { item in
            guard let dict = item as? [String: any Sendable],
                  let fieldValue = dict[field] else {
                return false
            }
            return String(describing: fieldValue) == value
        }
    }

    /// Filter collection with a numeric comparison
    public func whereField(_ field: String, greaterThan value: Double) -> [any Sendable] {
        filter { item in
            guard let dict = item as? [String: any Sendable],
                  let fieldValue = dict[field],
                  let numValue = fieldValue as? Double ?? (fieldValue as? Int).map(Double.init) else {
                return false
            }
            return numValue > value
        }
    }

    /// Extract a single field from all items
    public func pluck(_ field: String) -> [any Sendable] {
        compactMap { item -> (any Sendable)? in
            guard let dict = item as? [String: any Sendable] else { return nil }
            return dict[field]
        }
    }

    /// Sort by a field
    public func sortedBy(_ field: String, ascending: Bool = true) -> [any Sendable] {
        sorted { lhs, rhs in
            guard let lhsDict = lhs as? [String: any Sendable],
                  let rhsDict = rhs as? [String: any Sendable],
                  let lhsValue = lhsDict[field],
                  let rhsValue = rhsDict[field] else {
                return false
            }

            // Numeric comparison
            if let lhsNum = lhsValue as? Double ?? (lhsValue as? Int).map(Double.init),
               let rhsNum = rhsValue as? Double ?? (rhsValue as? Int).map(Double.init) {
                return ascending ? lhsNum < rhsNum : lhsNum > rhsNum
            }

            // String comparison
            let lhsStr = String(describing: lhsValue)
            let rhsStr = String(describing: rhsValue)
            return ascending ? lhsStr < rhsStr : lhsStr > rhsStr
        }
    }
}
