// ============================================================
// ExecutionContext.swift
// ARO Runtime - Execution Context
// ============================================================

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import AROParser

// MARK: - Response

/// Response from feature set execution
public struct Response: Sendable, Equatable {
    /// Status name (e.g., "OK", "Forbidden", "NotFound")
    public let status: String

    /// Reason or description
    public let reason: String

    /// The values the feature set answered with, in the shape it produced
    /// them: lists stay lists, records stay records (GitLab #504).
    ///
    /// This is the only payload a response carries. There used to be a second
    /// one — `data`, flattened for transport — stored alongside it and built
    /// eagerly by `Return`, which meant every response paid for a rendering
    /// whether or not its boundary wanted that one; the HTTP renderer then
    /// parsed the rendering back to re-serialise it (GitLab #711). The
    /// flattened form is now computed by the boundary that needs it.
    public let payload: [String: any Sendable]

    /// The payload flattened for transport: nested records become dot-notation
    /// keys and collections become their JSON text, because `AnySendable` can
    /// only hold `Equatable` values.
    ///
    /// Computed on each access, so read it once into a local. The CLI printer,
    /// `aro test` and this type's own identity are what still want it; the two
    /// HTTP renderers go from `payload` to a JSON body directly.
    public var data: [String: AnySendable] {
        ResponsePayload.flatten(payload)
    }

    public init(
        status: String,
        reason: String = "",
        payload: [String: any Sendable] = [:]
    ) {
        self.status = status
        self.reason = reason
        self.payload = payload
    }

    /// Build a response from an already-flattened dictionary.
    ///
    /// For the handful of in-runtime callers that have one. Unwrapping it back
    /// into a payload is lossless in the direction that matters: a flat value
    /// has no structure left to recover, and flattening it again returns the
    /// same dictionary.
    public init(
        status: String,
        reason: String = "",
        data: [String: AnySendable]
    ) {
        self.status = status
        self.reason = reason
        var payload: [String: any Sendable] = [:]
        payload.reserveCapacity(data.count)
        for (key, wrapped) in data {
            payload[key] = wrapped.erased
        }
        self.payload = payload
    }

    /// Common responses
    public static func ok(_ data: [String: AnySendable] = [:]) -> Response {
        Response(status: "OK", reason: "success", data: data)
    }

    public static func error(_ reason: String, data: [String: AnySendable] = [:]) -> Response {
        Response(status: "Error", reason: reason, data: data)
    }

    /// Identity is the flattened rendering of the payload, because
    /// `any Sendable` has no `==` to compare the payload itself with.
    ///
    /// Each comparison therefore flattens both sides. That is affordable
    /// because `Response` equality is a test and debugger convenience — no
    /// request, event or statement path compares two responses — and the
    /// alternative is storing a second payload on every response for the
    /// benefit of a few assertions, which is what GitLab #711 was.
    public static func == (lhs: Response, rhs: Response) -> Bool {
        lhs.status == rhs.status && lhs.reason == rhs.reason && lhs.data == rhs.data
    }
}

// MARK: - AnySendable Wrapper

/// Type-erased Sendable wrapper for storing heterogeneous values
public struct AnySendable: Sendable, Equatable {
    private let value: any Sendable
    private let equals: @Sendable (any Sendable) -> Bool

    public init<T: Sendable & Equatable>(_ value: T) {
        self.value = value
        self.equals = { other in
            guard let otherValue = other as? T else { return false }
            return value == otherValue
        }
    }

    /// Get the underlying value
    public func get<T>() -> T? {
        value as? T
    }

    /// The underlying value without naming its type.
    ///
    /// `get()` needs the caller to guess, which is why unwrapping used to be a
    /// ladder of typed attempts ending in `String(describing:)`. Needed to
    /// turn an already-flattened dictionary back into a payload (GitLab #711).
    public var erased: any Sendable {
        value
    }

    public static func == (lhs: AnySendable, rhs: AnySendable) -> Bool {
        lhs.equals(rhs.value)
    }
}

// MARK: - Runtime Event

/// Protocol for runtime events
public protocol RuntimeEvent: Sendable {
    /// Event type identifier
    static var eventType: String { get }

    /// Timestamp when the event occurred
    var timestamp: Date { get }

    /// The event's name as a user would write it.
    ///
    /// For most events this is the static `eventType`. It is *not* for the one
    /// kind an ARO program emits: every `Emit` produces a `DomainEvent`, whose
    /// static `eventType` is the routing prefix `"domain"` and whose real name
    /// lives in the instance's `domainEventType`. Handler routing has always
    /// compared against that instance value (`event.domainEventType ==
    /// eventType`, in `FeatureSetExecutor` and `ExecutionEngine`), but the
    /// debugger's event breakpoint matched `type(of: event).eventType` — so
    /// `be NumberTriggered` was compared against `"domain"` and could never
    /// match any event a user writes (GitLab #557).
    ///
    /// The default keeps every existing conformer as it was.
    var eventName: String { get }
}

extension RuntimeEvent {
    public var eventName: String { Self.eventType }
}

// MARK: - Repository Protocol

/// Protocol for data repositories
public protocol Repository<Entity>: Sendable {
    associatedtype Entity: Sendable

    /// Find an entity by query
    func find(_ query: Query) async throws -> Entity?

    /// Find all entities matching query
    func findAll(_ query: Query) async throws -> [Entity]

    /// Save an entity
    func save(_ entity: Entity) async throws

    /// Delete an entity
    func delete(_ entity: Entity) async throws
}

/// Query for repository operations
public struct Query: Sendable {
    public let type: String
    public let fields: [String]
    public let predicate: String?

    public init(type: String, fields: [String] = [], predicate: String? = nil) {
        self.type = type
        self.fields = fields
        self.predicate = predicate
    }
}

// MARK: - Focused Execution Context Protocols
//
// `ExecutionContext` is decomposed into a set of focused protocols, each
// grouping a single concern (variable binding, service registry, repository
// access, response management, event emission, metadata, wait-state
// signaling, output formatting, template buffering). `ExecutionContext`
// composes them all, so existing code that depends on the full context keeps
// compiling and the concrete `RuntimeContext` conforms automatically. Tests
// and mocks may instead conform to just the focused protocol(s) they need
// (e.g. `VariableBinding` alone) rather than stubbing every member.

/// Variable binding and resolution, including type-aware bindings.
public protocol VariableBinding: AnyObject, Sendable {
    // MARK: - Variable Management

    /// Resolve a variable by name
    /// - Parameter name: The variable name to look up
    /// - Returns: The value if found and of correct type, nil otherwise
    func resolve<T: Sendable>(_ name: String) -> T?

    /// Resolve a variable by name as any Sendable
    /// - Parameter name: The variable name to look up
    /// - Returns: The value if found, nil otherwise
    func resolveAny(_ name: String) -> (any Sendable)?

    /// Resolve a binding without forcing an AROFuture. Used by EmitAction to
    /// capture lazy payload handles in a DomainEvent so they are forced at
    /// first handler read (memoized for the rest) — see issue #55, "Resolved
    /// Emit semantics."
    /// - Parameter name: The variable name to look up
    /// - Returns: The AROFuture itself when the binding holds one, otherwise
    ///   the materialized value (nil if no binding).
    func resolveAnyRaw(_ name: String) -> (any Sendable)?

    /// Resolve a variable, throwing if not found
    /// - Parameter name: The variable name to look up
    /// - Returns: The value
    /// - Throws: ActionError.undefinedVariable if not found
    func require<T: Sendable>(_ name: String) throws -> T

    /// Bind a value to a variable name
    /// - Parameters:
    ///   - name: The variable name
    ///   - value: The value to bind
    func bind(_ name: String, value: any Sendable)

    /// Bind a value to a variable name with optional rebinding
    /// - Parameters:
    ///   - name: The variable name
    ///   - value: The value to bind
    ///   - allowRebind: If true, allows rebinding an existing variable (for Accept/Update actions)
    func bind(_ name: String, value: any Sendable, allowRebind: Bool)

    /// Remove a variable binding
    /// - Parameter name: The variable name to unbind
    func unbind(_ name: String)

    /// Enter a mutable scope (e.g., while loop body)
    func enterMutableScope()

    /// Exit a mutable scope
    func exitMutableScope()

    /// Check if a variable exists
    /// - Parameter name: The variable name to check
    /// - Returns: true if the variable is defined
    func exists(_ name: String) -> Bool

    /// Get all variable names in scope
    var variableNames: Set<String> { get }

    // MARK: - Type-Aware Variable Management

    /// Resolve a variable returning the full TypedValue (type + value)
    /// - Parameter name: The variable name to look up
    /// - Returns: The TypedValue if found, nil otherwise
    func resolveTyped(_ name: String) -> TypedValue?

    /// Bind a typed value to a variable name
    /// - Parameters:
    ///   - name: The variable name
    ///   - value: The TypedValue to bind
    func bindTyped(_ name: String, value: TypedValue)

    /// Get the type of a variable without retrieving its value
    /// - Parameter name: The variable name to look up
    /// - Returns: The DataType if the variable exists, nil otherwise
    func typeOf(_ name: String) -> DataType?
}

/// Service registry (dependency injection) and schema registry access.
public protocol ServiceRegistryAccess: AnyObject, Sendable {
    // MARK: - Service Access

    /// Get a registered service by type
    /// - Parameter type: The service type to look up
    /// - Returns: The service instance if registered, nil otherwise
    func service<S>(_ type: S.Type) -> S?

    /// Register a service
    /// - Parameter service: The service instance to register
    func register<S: Sendable>(_ service: S)

    /// Register a service with an explicit type ID (for preserving type info across type-erased collections)
    /// - Parameters:
    ///   - typeId: The ObjectIdentifier for the service type
    ///   - service: The service instance to register
    func registerWithTypeId(_ typeId: ObjectIdentifier, service: any Sendable)

    // MARK: - Schema Registry (ARO-0046)

    /// Access the schema registry for typed event extraction
    ///
    /// Returns nil if no OpenAPI spec is loaded or schemas aren't available.
    /// Used by ExtractAction when a PascalCase qualifier indicates a schema name.
    var schemaRegistry: SchemaRegistry? { get }
}

/// Named repository registration and lookup.
public protocol RepositoryAccess: AnyObject, Sendable {
    // MARK: - Repository Access

    /// Get a repository by name
    /// - Parameter named: The repository name
    /// - Returns: The repository if registered, nil otherwise
    func repository<T: Sendable>(named: String) -> (any Repository<T>)?

    /// Register a repository
    /// - Parameters:
    ///   - name: The repository name
    ///   - repository: The repository instance
    func registerRepository<T: Sendable>(name: String, repository: any Repository<T>)
}

/// Response management for a feature set execution.
public protocol ResponseManagement: AnyObject, Sendable {
    // MARK: - Response Management

    /// Set the response for this execution
    /// - Parameter response: The response to set
    func setResponse(_ response: Response)

    /// Get the current response
    /// - Returns: The response if set, nil otherwise
    func getResponse() -> Response?
}

/// Event emission and event-bus access.
public protocol EventEmission: AnyObject, Sendable {
    // MARK: - Event Emission

    /// Access to the event bus for direct event operations
    var eventBus: EventBus? { get }

    /// Emit an event to the event bus
    /// - Parameter event: The event to emit
    func emit(_ event: any RuntimeEvent)
}

/// Execution metadata, dependency-injection container, and child-context creation.
public protocol ContextMetadata: AnyObject, Sendable {
    // MARK: - Dependency Injection

    /// The runtime container providing shared infrastructure services.
    ///
    /// Actions should prefer `context.container.xxx` over direct singleton
    /// access (`XYZ.shared`) so tests can inject isolated instances.
    var container: RuntimeContainer { get }

    // MARK: - Metadata

    /// The feature set being executed
    var featureSetName: String { get }

    /// The business activity this feature set belongs to
    var businessActivity: String { get }

    /// Who this execution is on behalf of (ARO-0094).
    ///
    /// Set by whichever transport accepted the work — an HTTP request from its
    /// session cookie, a WebSocket frame from the session resolved at upgrade,
    /// a socket event from the connection — and inherited by every child
    /// context, so a statement nested three loops deep still knows whose
    /// repository it is touching. `.none` in `Application-Start`, in a file
    /// watcher, and anywhere else no caller exists.
    var caller: CallerIdentity { get }

    /// Unique identifier for this execution
    var executionId: String { get }

    /// Parent context (for nested scopes)
    var parent: ExecutionContext? { get }

    /// Create a child context for nested execution
    /// - Parameter featureSetName: Name of the child feature set
    /// - Returns: A new child context
    func createChild(featureSetName: String) -> ExecutionContext

    /// Whether execution is in debug mode
    var isDebugMode: Bool { get }

    /// Whether execution is in test mode
    var isTestMode: Bool { get }

    /// Whether execution is from a compiled binary (vs interpreter)
    var isCompiled: Bool { get }

}

/// Wait-state signaling for long-running (server/watcher) applications.
public protocol WaitStateSignaling: AnyObject, Sendable {
    // MARK: - Wait State Management

    /// Enter wait state - signals the application should stay alive for events
    func enterWaitState()

    /// Wait for shutdown signal (blocks until application should terminate)
    func waitForShutdown() async throws

    /// Check if the context is in wait state
    var isWaiting: Bool { get }

    /// Signal that the wait should end
    func signalShutdown()
}

/// Output-context access for formatting responses and logs.
public protocol OutputFormatting: AnyObject, Sendable {
    // MARK: - Output Context

    /// The output context for formatting responses and logs
    var outputContext: OutputContext { get }
}

/// Template output buffer used by the template engine (ARO-0050).
public protocol TemplateBuffering: AnyObject, Sendable {
    // MARK: - Template Buffer (ARO-0050)

    /// Append content to the template output buffer
    /// Used by Print action when target is "template"
    /// - Parameter value: The string value to append
    func appendToTemplateBuffer(_ value: String)

    /// Retrieve and clear the template output buffer
    /// - Returns: The accumulated template output
    func flushTemplateBuffer() -> String

    /// Check if we're currently in a template rendering context
    var isTemplateContext: Bool { get }

    /// How values printed into the template buffer are escaped (GitLab #476).
    ///
    /// Set by the template engine from the template's extension when it creates
    /// the render context. `.none` outside a template render.
    var templateEscaping: TemplateEscaping { get }
}

// MARK: - Execution Context Protocol

/// Protocol for runtime execution context
///
/// The execution context composes focused protocols, each covering a single
/// concern:
/// - `VariableBinding`: variable binding and resolution (incl. typed values)
/// - `ServiceRegistryAccess`: service access (dependency injection) + schemas
/// - `RepositoryAccess`: repository access for data operations
/// - `ResponseManagement`: response management
/// - `EventEmission`: event emission
/// - `ContextMetadata`: metadata, container, child-context creation
/// - `WaitStateSignaling`: keepalive / shutdown signaling
/// - `OutputFormatting`: output context
/// - `TemplateBuffering`: template output buffer
public protocol ExecutionContext:
    VariableBinding,
    ServiceRegistryAccess,
    RepositoryAccess,
    ResponseManagement,
    EventEmission,
    ContextMetadata,
    WaitStateSignaling,
    OutputFormatting,
    TemplateBuffering,
    AnyObject,
    Sendable
{}

// MARK: - Default Implementations

public extension VariableBinding {

    /// Remove every framework variable that belongs to a single statement.
    ///
    /// A statement's modifiers reach its action through `_`-prefixed context
    /// bindings rather than as arguments, so they have to go when the
    /// statement does — otherwise the next statement inherits them, and a
    /// `join` with no `with` clause quietly reuses the previous one's
    /// separator (GitLab #552).
    ///
    /// Both execution modes call this: the interpreter directly, the compiled
    /// binary through the `aro_context_clear_transients` bridge. That is the
    /// point of it being one function — the compiled path used to spell the
    /// sweep out as one `aro_variable_unbind` call per name in the generated
    /// IR, which was 21 C-ABI crossings before every statement (GitLab #714)
    /// and, before that, a hand-written list that had drifted from the
    /// interpreter's by seven names.
    func clearTransientFrameworkVariables() {
        for key in FrameworkVariables.transientKeys {
            unbind(key)
        }
    }
}

public extension VariableBinding {
    func require<T: Sendable>(_ name: String) throws -> T {
        guard let value: T = resolve(name) else {
            throw ActionError.undefinedVariable(name)
        }
        return value
    }

    /// Default implementation: fall back to `resolveAny`. Conformers that
    /// store bindings as AROFutures (RuntimeContext) override this to return
    /// the unforced future.
    func resolveAnyRaw(_ name: String) -> (any Sendable)? {
        resolveAny(name)
    }

    /// `resolveAny(_:)` for a caller that is already `async`: identical in what
    /// it returns, but a still-pending deferred result is *awaited* rather than
    /// waited on with a blocking `force()` (GitLab #707).
    ///
    /// Use this, never `resolveAny`, from `async` code that runs on Swift's
    /// cooperative pool — which is where every eager action and every statement
    /// of the interpreter runs. `force()` parks the calling pthread on a
    /// `DispatchGroup`, and the pool has only as many threads as there are
    /// cores: at that many concurrent handlers, every thread ends up parked on a
    /// deferred result and nothing async can run, including the work that would
    /// resolve those results. Measured on an 18-core machine, 24 concurrent
    /// requests to a handler reading a deferred `Request` deadlocked outright.
    ///
    /// Not a protocol requirement, so the call is statically dispatched and the
    /// overwhelmingly common case — no future bound to `name` — costs the same
    /// walk `resolveAny` would have done and nothing else.
    func resolveAnyAwaitingDeferred(_ name: String) async -> (any Sendable)? {
        // Only `RuntimeContext` stores bindings as `AROFuture`s, so for anything
        // else the two resolves are the same function.
        if let runtime = self as? RuntimeContext {
            return await runtime.resolveAnyAsync(name)
        }
        return resolveAny(name)
    }

    // MARK: - Default Type-Aware Implementations

    /// Default implementation: wrap resolved value with unknown type
    func resolveTyped(_ name: String) -> TypedValue? {
        guard let value = resolveAny(name) else { return nil }
        // If it's already a TypedValue, return it
        if let typed = value as? TypedValue { return typed }
        // Otherwise wrap with inferred type
        return TypedValue.infer(value)
    }

    /// Default implementation: unwrap and bind as regular value
    func bindTyped(_ name: String, value: TypedValue) {
        bind(name, value: value.value)
    }

    /// Default implementation: resolve and infer type
    func typeOf(_ name: String) -> DataType? {
        resolveTyped(name)?.type
    }
}

public extension ContextMetadata {
    /// Default: no caller. A context nobody attributed to a caller belongs to
    /// none — which is the honest answer, and the one that makes a
    /// caller-scoped repository fail loudly rather than read the wrong rows.
    var caller: CallerIdentity { .none }
}

public extension ServiceRegistryAccess {
    /// Default: no schema registry (no OpenAPI spec loaded)
    var schemaRegistry: SchemaRegistry? { nil }
}

public extension ContextMetadata {
    /// Default: the global container backed by all shared singletons.
    /// Conformers that need test isolation should store and return a
    /// per-instance `RuntimeContainer`.
    var container: RuntimeContainer { .default }

    /// Default: not compiled (interpreter mode)
    var isCompiled: Bool { false }

}

public extension TemplateBuffering {
    // MARK: - Default Template Buffer Implementations

    /// Default: no-op (not in template context)
    func appendToTemplateBuffer(_ value: String) {
        // No-op in non-template contexts
    }

    /// Default: empty string (not in template context)
    func flushTemplateBuffer() -> String {
        return ""
    }

    /// Default: not a template context
    var isTemplateContext: Bool { false }

    /// Default: no escaping outside a template render.
    var templateEscaping: TemplateEscaping { .none }
}

public extension VariableBinding {
    // MARK: - Object Resolution with Specifiers

    /// Resolve an object with optional property access via specifiers
    ///
    /// This supports syntax like `<event-data: url>` where:
    /// - `base` = "event-data" (the variable name)
    /// - `specifiers` = ["url"] (the property path)
    ///
    /// - Parameters:
    ///   - base: The variable name to resolve
    ///   - specifiers: Property path to extract from the resolved value
    /// - Returns: The resolved value, or the nested property if specifiers are provided
    /// - Throws: ActionError.undefinedVariable if base not found,
    ///           ActionError.propertyNotFound if property access fails
    func resolveWithSpecifiers(_ base: String, specifiers: [String]) throws -> any Sendable {
        guard let resolvedBase = resolveAny(base) else {
            throw ActionError.undefinedVariable(base)
        }

        if specifiers.isEmpty {
            return resolvedBase
        }

        var value: any Sendable = resolvedBase
        for specifier in specifiers {
            if let dict = value as? [String: any Sendable], let nested = dict[specifier] {
                value = nested
            } else {
                throw ActionError.propertyNotFound(property: specifier, on: base)
            }
        }
        return value
    }

    /// Resolve an object with specifiers, expecting a specific type
    ///
    /// - Parameters:
    ///   - base: The variable name to resolve
    ///   - specifiers: Property path to extract from the resolved value
    /// - Returns: The resolved value cast to the expected type
    /// - Throws: ActionError.undefinedVariable, propertyNotFound, or type mismatch
    func resolveWithSpecifiers<T>(_ base: String, specifiers: [String]) throws -> T {
        let value = try resolveWithSpecifiers(base, specifiers: specifiers)
        guard let typed = value as? T else {
            throw ActionError.typeMismatch(expected: "\(T.self)", actual: "\(type(of: value))")
        }
        return typed
    }

    // MARK: - Path/Value Resolution Helper

    /// Resolve a string value from a descriptor's specifiers and base, using the
    /// standard ARO resolution order:
    ///   1. Specifier resolved as a context variable
    ///   2. Base resolved as a context variable
    ///   3. Base used as a literal (unless it's a generic keyword like "file" or "directory")
    ///   4. Specifier used as a literal
    ///
    /// The specifiers are rejoined with `.` before resolution, because this helper
    /// resolves *paths*: an unquoted `<file: data.json>` is parsed as the property
    /// path `["data", "json"]`, and taking only the first element silently drops the
    /// extension (GitLab #470). Rejoining restores `data.json`, and is a no-op for
    /// the single-specifier cases (`<file: hello-file>`, `<file: "data.json">`).
    ///
    /// - Parameters:
    ///   - base: The descriptor's base identifier
    ///   - specifiers: The descriptor's specifiers
    ///   - excluding: Generic keywords that should not be treated as literal values
    ///   - field: Human-readable field name for the error message
    ///   - action: Action name for the error message
    /// - Returns: The resolved string value
    /// - Throws: ActionError.missingRequiredField if no value can be resolved
    func resolveString(
        base: String,
        specifiers: [String],
        excluding: Set<String>,
        field: String,
        action: String
    ) throws -> String {
        let specifier = specifiers.isEmpty ? nil : specifiers.joined(separator: ".")
        if let spec = specifier, let v: String = resolve(spec) { return v }
        if let v: String = resolve(base) { return v }
        if !excluding.contains(base) { return base }
        if let spec = specifier { return spec }
        throw ActionError.missingRequiredField(field: field, action: action)
    }

    /// Resolve a path where the **specifier carries it and the base is a
    /// name the caller chose** — `Copy the <backup: "a.txt"> to …`.
    ///
    /// `resolveString` reads the base first and falls back to the
    /// specifier, which is right when the base is the path. For Copy and
    /// Move it is not: the result slot is a binding whose name the author
    /// picks, and the path is in the specifier. Reading the base first
    /// meant only the two literal names `file` and `directory` worked, so
    /// two Copies in one feature set both bound `file` and the second was
    /// an immutability error — with the documented workaround being to
    /// split them across feature sets (GitLab #830 item 13).
    ///
    /// Order here: a specifier naming a bound variable, then the
    /// specifier literally, then the base as a variable, then the base
    /// literally. `<file: "a.txt">` and `<backup: "a.txt">` both give
    /// `a.txt`; `<source-path>` alone still resolves as a variable.
    func resolveNamedPath(
        base: String,
        specifiers: [String],
        reservedBases: Set<String>,
        field: String,
        action: String
    ) throws -> String {
        let specifier = specifiers.isEmpty ? nil : specifiers.joined(separator: ".")
        if let spec = specifier {
            if let v: String = resolve(spec) { return v }
            return spec
        }
        if let v: String = resolve(base) { return v }
        // No specifier and a reserved base is `Copy the <file> to …`,
        // which names no path at all.
        if reservedBases.contains(base) {
            throw ActionError.missingRequiredField(field: field, action: action)
        }
        return base
    }

    // MARK: - Port Resolution Helper

    /// Resolve a port number from context bindings and object specifiers, using
    /// the standard ARO resolution order:
    ///   1. `_with_` binding (Int directly, or dict with "port" key)
    ///   2. `_literal_` binding (Int or parseable String)
    ///   3. `_expression_` binding (Int)
    ///   4. First object specifier (parseable as Int)
    ///   5. Default value
    ///
    /// - Parameters:
    ///   - specifiers: The object descriptor's specifiers
    ///   - defaultPort: Fallback port if nothing resolves
    ///   - envVar: Optional environment variable that overrides the resolved port
    /// - Returns: The resolved port number
    func resolvePort(
        specifiers: [String],
        defaultPort: Int,
        envVar: String? = nil
    ) -> Int {
        var port = defaultPort

        if let withValue = resolveAny("_with_") {
            if let p = withValue as? Int {
                port = p
            } else if let config = withValue as? [String: any Sendable],
                      let p = config["port"] as? Int {
                port = p
            }
        } else if let p = resolveAny("_literal_") as? Int {
            port = p
        } else if let s = resolveAny("_literal_") as? String, let p = Int(s) {
            port = p
        } else if let p = resolveAny("_expression_") as? Int {
            port = p
        } else if let spec = specifiers.first, let p = Int(spec) {
            port = p
        }

        if let envName = envVar,
           let envVal = ProcessInfo.processInfo.environment[envName],
           let p = Int(envVal) {
            port = p
        }

        return port
    }
}
