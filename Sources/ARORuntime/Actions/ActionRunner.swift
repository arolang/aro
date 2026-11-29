// ============================================================
// ActionRunner.swift
// ARO Runtime - Unified Action Execution
// ============================================================
//
// This module provides a unified interface for executing ARO actions
// that can be called from both the interpreter and compiled binaries.
// It handles verb canonicalization and async-to-sync bridging.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Dispatch
import AROParser

/// Unified action runner that bridges async actions for synchronous callers
///
/// The ActionRunner provides:
/// - Verb canonicalization (map synonym verbs to canonical verbs)
/// - Async-to-sync bridging for compiled binaries
/// - Consistent execution path for both `aro run` and `aro build`
public final class ActionRunner: @unchecked Sendable {
    /// Shared singleton instance
    public static let shared = ActionRunner()

    /// The action registry to use
    private let registry: ActionRegistry

    /// Synchronous-action lookup table (verb → type). Populated
    /// at startup from the built-in modules and rebuilt when
    /// \`ActionRegistry.register(_:)\` adds a new SynchronousAction
    /// (e.g. a plugin-supplied one) so dynamically registered
    /// actions can still enter the fast sync path (#327).
    private var syncActions: [String: any SynchronousAction.Type]
    private let syncActionsLock = AROLock()

    /// Private initializer
    private init() {
        self.registry = ActionRegistry.shared
        self.syncActions = Self.buildSyncActionsTable()
    }

    /// Re-populate the sync-action cache from the current state
    /// of the registry. Invoked by \`ActionRegistry.register(_:)\`
    /// after a static SynchronousAction registration so the new
    /// verb routes through \`executeSynchronouslyIfSupported\`
    /// without falling back to the async path.
    public func rebuildSyncCache() {
        let fresh = Self.buildSyncActionsTable()
        syncActionsLock.lock(); defer { syncActionsLock.unlock() }
        self.syncActions = fresh
    }

    /// Build a flat verb → SynchronousAction.Type table that mirrors ActionRegistry's
    /// final verb→type mapping but only retains entries where the winning type is a
    /// SynchronousAction.  This prevents a sync-capable type from shadowing a
    /// later-registered non-sync type that overrides the same verb.
    private static func buildSyncActionsTable() -> [String: any SynchronousAction.Type] {
        let allModuleActions: [[any ActionImplementation.Type]] = [
            RequestActionsModule.actions,
            OwnActionsModule.actions,
            ResponseActionsModule.actions,
            ServerActionsModule.actions,
            SocketActionsModule.actions,
            FileActionsModule.actions,
            DataPipelineActionsModule.actions,
            TestActionsModule.actions,
            TerminalActionsModule.actions,
            SystemActionsModule.actions,
        ]

        // Step 1: build the full verb→type dict in the same order as ActionRegistry.
        // #316: lowercase once per verb. `verb` is the loop variable so the
        // closure over `let lower = verb.lowercased()` is captured cleanly.
        var fullDict: [String: any ActionImplementation.Type] = [:]
        for moduleActions in allModuleActions {
            for actionType in moduleActions {
                for verb in actionType.verbs {
                    fullDict[verb.lowercased()] = actionType
                }
            }
        }

        // Step 1b: overlay anything registered dynamically with
        // \`ActionRegistry.register(_:)\` (plugins or apps that
        // ship their own SynchronousAction conformances). The
        // built-in modules already produced via Step 1 still win
        // when both register the same verb because the registry
        // iteration happens after.
        for (verb, type) in ActionRegistry.shared.allRegisteredActionTypes() {
            fullDict[verb] = type
        }

        // Step 2: retain only verbs whose winning type is a SynchronousAction.
        // The fullDict keys are already lowercased; pass them through the
        // synonym mapping directly instead of having canonicalizeVerb lowercase
        // a second time (#316). Most verbs have no synonym so the lookup is
        // a single dictionary miss.
        var table: [String: any SynchronousAction.Type] = [:]
        for (verb, actionType) in fullDict {
            if let syncType = actionType as? any SynchronousAction.Type {
                let canonical = verbMappings[verb] ?? verb
                table[canonical] = syncType
            }
        }
        return table
    }

    /// Whether this verb's winning implementation is a `SynchronousAction`.
    ///
    /// A table lookup, not an execution: the answer says the action *can* run
    /// without suspending, not that it will for these particular arguments
    /// (`executeSynchronously` still rejects a stream with
    /// `NeedsAsyncExecution`). Used by `FeatureSetExecutor` to decide whether
    /// deferring a statement could buy anything (GitLab #706).
    public func hasSynchronousImplementation(_ canonicalVerb: String) -> Bool {
        syncActionsLock.lock(); defer { syncActionsLock.unlock() }
        return syncActions[canonicalVerb] != nil
    }

    /// Execute an action on the calling thread if it is a `SynchronousAction`.
    /// Returns `nil` if the verb is unknown or the action signals `NeedsAsyncExecution`.
    private func executeSynchronouslyIfSupported(
        canonicalVerb: String,
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) -> ActionRunnerResult? {
        syncActionsLock.lock()
        let syncType = syncActions[canonicalVerb]
        syncActionsLock.unlock()
        guard let syncType else { return nil }
        let action = syncType.init()
        do {
            let value = try action.executeSynchronously(result: result, object: object, context: context)
            return .success(value)
        } catch is NeedsAsyncExecution {
            // Action has async paths that need Task dispatch — fall through
            return nil
        } catch {
            return .failure(Self.failureMessage(for: error),
                            hint: AROError.curatedHint(for: error))
        }
    }

    /// The message an action failure should carry across the C bridge.
    ///
    /// `String(describing:)` on an error *struct* prints its memberwise
    /// initialiser, so a compiled binary answered a rejected state transition
    /// with
    ///
    ///     AcceptStateError(expectedFrom: "draft", expectedTo: "cancelled",
    ///                      actualState: "placed", objectName: "order",
    ///                      fieldName: "status")
    ///
    /// — Swift internals, over HTTP, to whoever called the API. The
    /// interpreter never did that, so the two modes disagreed about what an
    /// error even looks like, and the compiled one contradicted ARO's own
    /// error philosophy (ARO-0006).
    ///
    /// `localizedDescription` alone is not the fix: for an error that is not
    /// `LocalizedError`, Foundation invents "The operation couldn't be
    /// completed. (Module.Error error 0.)", which says less than the struct
    /// dump it replaced. So the message is used only when the error actually
    /// provides one, and `String(describing:)` remains the fallback.
    static func failureMessage(for error: any Error) -> String {
        if let localized = error as? any LocalizedError,
           let description = localized.errorDescription, !description.isEmpty {
            return description
        }
        return String(describing: error)
    }

    // MARK: - Verb Canonicalization

    /// Canonical verb mappings - maps synonym verbs to their primary verb
    /// Synonym → canonical verb.
    ///
    /// Internal rather than private so `VerbMappingParityTests` can assert
    /// every canonical target is a verb some action actually implements. It
    /// could not before, and the table drifted: `forward → route` and
    /// `monitor`/`observe → watch` pointed at verbs no `ActionImplementation`
    /// ever claimed, so the synonyms they promised failed at `executeAction`
    /// exactly as the bare verb did (GitLab #722, and #698 for the phantoms).
    static let verbMappings: [String: String] = [
        // compute synonyms
        "calculate": "compute",
        "derive": "compute",

        // validate synonyms
        "verify": "validate",
        "check": "validate",

        // compare synonyms
        "match": "compare",

        // transform synonyms
        "convert": "transform",

        // create synonyms
        // NOTE: "make" is NOT a synonym for "create" - MakeAction handles directory creation
        "build": "create",
        "construct": "create",

        // update synonyms
        "modify": "update",
        "change": "update",
        "set": "update",
        // `configure` is NOT mapped here: it is its own action
        // (ConfigureAction), and the compiled runtime's synchronous table is
        // keyed by canonical verb — mapping it to `update` would send a
        // Configure statement to UpdateAction in compiled binaries only.

        // return synonyms
        "respond": "return",

        // throw synonyms
        "raise": "throw",
        "fail": "throw",

        // send synonyms
        "dispatch": "send",

        // log synonyms
        "print": "log",
        "output": "log",
        "debug": "log",

        // store synonyms
        "save": "store",
        "persist": "store",

        // publish synonyms
        "export": "publish",
        "expose": "publish",
        "share": "publish",

        // start synonyms
        "initialize": "start",
        "boot": "start",

        // listen synonyms. `await` is ListenAction's own verb, so this is a
        // no-op that documents the pair.
        //
        // `wait` is NOT here. It belongs to `WaitForEventsAction`
        // (["wait", "keepalive", "block"]), so canonicalising it to `listen`
        // dispatched `Wait the <application> for the <events>.` to
        // `ListenAction` — the wrong action, and in compiled binaries
        // especially, whose table is keyed by the canonical verb (GitLab #722).
        "await": "listen",

        // sleep synonyms (ARO-0054)
        "delay": "sleep",
        "pause": "sleep"
    ]

    /// Canonicalize a verb to its primary form
    /// - Parameter verb: The verb to canonicalize
    /// - Returns: The canonical verb
    public static func canonicalizeVerb(_ verb: String) -> String {
        let lowercased = verb.lowercased()
        return verbMappings[lowercased] ?? lowercased
    }

    // MARK: - Async Execution

    /// Execute an action asynchronously
    /// - Parameters:
    ///   - verb: The action verb (will be canonicalized)
    ///   - result: The result descriptor
    ///   - object: The object descriptor
    ///   - context: The execution context
    /// - Returns: The action result
    /// - Throws: ActionError if action not found or execution fails
    public func executeAsync(
        verb: String,
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) async throws -> any Sendable {
        let canonicalVerb = Self.canonicalizeVerb(verb)
        return try await registry.execute(
            verb: canonicalVerb,
            result: result,
            object: object,
            context: context
        )
    }

    // MARK: - Lazy Execution (Issue #55, Phase 2)

    /// Build an AROFuture wrapping `executeAsync(...)`. The future's task
    /// starts running on the cooperative pool immediately; the caller may
    /// hold the handle without blocking. Forcing the handle (or awaiting
    /// `future.value()`) materializes the result.
    ///
    /// Used by the C bridge for non-force-at-site verbs. See
    /// `LazyActionPolicy` for the force-at-site set.
    public func executeLazy(
        verb: String,
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext,
        sourceLocation: String? = nil
    ) -> AROFuture {
        // Capture only Sendable-friendly values into the future closure.
        let capturedVerb = verb
        let capturedResult = result
        let capturedObject = object
        let capturedContext = context
        return AROFuture(bindingName: result.base, sourceLocation: sourceLocation) { [self] in
            return try await self.executeAsync(
                verb: capturedVerb,
                result: capturedResult,
                object: capturedObject,
                context: capturedContext
            )
        }
    }

    // MARK: - Action Lookup

    /// Check if a verb has a registered action
    /// - Parameter verb: The verb to check (will be canonicalized)
    /// - Returns: true if an action is registered for this verb
    public func hasAction(for verb: String) async -> Bool {
        let canonicalVerb = Self.canonicalizeVerb(verb)
        return registry.isRegistered(canonicalVerb)
    }

    /// Get the canonical verb for a given verb
    /// - Parameter verb: The input verb
    /// - Returns: The canonical form of the verb
    public func getCanonicalVerb(_ verb: String) -> String {
        return Self.canonicalizeVerb(verb)
    }
}

// MARK: - Compiled Execution Pool

/// Bounds concurrent compiled code execution to prevent GCD thread pool exhaustion.
///
/// Compiled handlers block GCD threads via semaphore.wait(). Without limits,
/// cascading event chains (emit -> handler -> emit -> ...) create unbounded
/// blocked threads. The pool gates execution to `4 * CPU count` slots, and
/// the yield pattern in executeSync/executeSyncWithResult releases slots
/// while blocked on async actions, allowing other work to proceed.
///
/// Phase 5 (Issue #55): slot ownership migrated from
/// `Thread.current.threadDictionary` to a `@TaskLocal`. The previous design
/// was fragile under Swift Concurrency: a Task that suspends on one thread
/// and resumes on another would see the wrong slot-ownership flag. The
/// TaskLocal value is properly scoped to the current Task (or, in sync code,
/// to the enclosing `withValue` closure).
public final class CompiledExecutionPool: @unchecked Sendable {
    public static let shared = CompiledExecutionPool()

    /// Gate limiting concurrent compiled code executions
    public let gate: DispatchSemaphore

    /// Serial queue for handler submission — only 1 thread waits on the gate at a time,
    /// preventing GCD thread explosion when many events fire simultaneously
    public let submitQueue = DispatchQueue(label: "aro.compiled.submit")

    /// Whether the current scope owns a global execution slot.
    /// Backed by a TaskLocal so the value follows Swift Concurrency tasks
    /// across thread hops, and behaves as a stack-scoped flag in sync code.
    @TaskLocal
    public static var holdsSlot: Bool = false

    private init() {
        gate = DispatchSemaphore(value: 4 * ProcessInfo.processInfo.activeProcessorCount)
    }

    /// Read the current slot-ownership flag. Equivalent to
    /// `CompiledExecutionPool.holdsSlot` but lives on the instance for
    /// call-site ergonomics.
    @inline(__always)
    public var threadHoldsSlot: Bool {
        Self.holdsSlot
    }

    /// Mark the current scope as owning a slot for the duration of `body`.
    /// Does NOT touch the gate counter — pair with `gate.wait()` /
    /// `gate.signal()` at the call site if you need the counter.
    public func withSlotOwnership<T>(_ body: () throws -> T) rethrows -> T {
        try Self.$holdsSlot.withValue(true, operation: body)
    }

    /// Acquire a slot (gate.wait), mark ownership, run `body`, release on exit.
    public func withAcquiredSlot<T>(_ body: () throws -> T) rethrows -> T {
        gate.wait()
        defer { gate.signal() }
        return try Self.$holdsSlot.withValue(true, operation: body)
    }

    /// If the current scope holds a slot, release it for the duration of
    /// `body` (which is typically a blocking wait), then re-acquire on
    /// return. If not held, just runs `body` straight through.
    public func withYieldedSlot<T>(_ body: () throws -> T) rethrows -> T {
        guard Self.holdsSlot else { return try body() }
        gate.signal()
        defer { gate.wait() }
        return try Self.$holdsSlot.withValue(false, operation: body)
    }
}

// MARK: - C Bridge Support

/// Result type for C bridge calls
public struct ActionRunnerResult: @unchecked Sendable {
    public let value: (any Sendable)?
    public let error: String?

    /// The curated sentence for this failure, when it is one of the few the
    /// statement cannot explain by itself (`AROError.curatedHint`). Carried
    /// alongside the message because the bridge only ever received a `String`,
    /// and a string cannot be classified back into the error it came from.
    public let hint: String?

    public var succeeded: Bool { error == nil }

    public static func success(_ value: any Sendable) -> ActionRunnerResult {
        ActionRunnerResult(value: value, error: nil, hint: nil)
    }

    public static func failure(_ error: String, hint: String? = nil) -> ActionRunnerResult {
        ActionRunnerResult(value: nil, error: error, hint: hint)
    }
}

extension ActionRunner {
    /// Execute an action and return a detailed result for C bridge
    /// - Parameters:
    ///   - verb: The action verb
    ///   - result: The result descriptor
    ///   - object: The object descriptor
    ///   - context: The execution context
    /// - Returns: ActionRunnerResult with value or error
    public func executeSyncWithResult(
        verb: String,
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) -> ActionRunnerResult {
        // Fast path: bypass the future for trivially-synchronous actions.
        //
        // Skipped entirely while any middleware is registered (#107). Middleware
        // is async and wraps `ActionRegistry.execute`, which this path bypasses —
        // so taking it would silently skip the chain for exactly the actions
        // (store, delete, log, …) that an authorization or audit hook most needs
        // to see. Correctness over the optimization; with no middleware
        // registered the check is one uncontended lock read and behaviour is
        // unchanged.
        let canonicalVerb = Self.canonicalizeVerb(verb)
        // The fast paths below bypass ActionRegistry.execute, which is where
        // progress is otherwise counted for the shutdown drain (GitLab #947).
        defer { RuntimeProgress.tick() }
        if !registry.hasMiddleware,
           let syncResult = executeSynchronouslyIfSupported(
            canonicalVerb: canonicalVerb, result: result, object: object, context: context
        ) {
            return syncResult
        }

        // Dynamic handlers that declared themselves synchronous run inline too.
        // A user-defined action in a compiled binary is the case that matters:
        // routing it through the future below blocks one GCD worker per nesting
        // level, and a recursion 200 deep exhausted the pool and hung for good
        // (GitLab #473).
        if !registry.hasMiddleware,
           let syncHandler = registry.synchronousDynamicHandler(for: verb) {
            do {
                return .success(try syncHandler(result, object, context))
            } catch {
                return .failure(Self.failureMessage(for: error),
                            hint: AROError.curatedHint(for: error))
            }
        }

        // Async actions run as an AROFuture on ActionTaskExecutor (elastic
        // GCD). The C-bridge pthread blocks via AROFuture.force() — action
        // work cannot starve the cooperative pool, so cascading-emit chains
        // never deadlock. Issue #55 Phases 4 & 7.
        let future = self.executeLazy(
            verb: verb, result: result, object: object, context: context
        )
        do {
            let value = try future.force()
            return .success(value)
        } catch {
            return .failure(Self.failureMessage(for: error),
                            hint: AROError.curatedHint(for: error))
        }
    }

    /// Execute an action without waiting for completion (fire-and-forget)
    /// Used for Emit in compiled binaries to enable parallel event handling
    public func executeFireAndForget(
        verb: String,
        result: ResultDescriptor,
        object: ObjectDescriptor,
        context: ExecutionContext
    ) {
        // Register this task with EventBus so awaitPendingEvents knows to wait
        context.eventBus?.registerPendingHandler()

        // Spawn task that runs the action - don't wait for it to complete
        Task.detached { @Sendable [self] in
            defer {
                // Unregister when task completes
                context.eventBus?.unregisterPendingHandler()
            }
            do {
                _ = try await self.executeAsync(
                    verb: verb,
                    result: result,
                    object: object,
                    context: context
                )
            } catch {
                // Fire-and-forget means nobody is waiting for the result, not
                // that the result does not matter (GitLab #650). This was a
                // bare `try?` with no justifying comment, so an `Emit` whose
                // handler threw inside a compiled binary vanished: no output,
                // no non-zero exit, no trace. CLAUDE.md requires every `try?`
                // to say why the fallback is acceptable, and here it was not.
                //
                // Reported as a recoverable error event, the same shape the
                // interpreter's handler path uses, so a program can observe it
                // and `aro run` can say something happened.
                context.eventBus?.publish(ErrorOccurredEvent(
                    error: String(describing: error),
                    context: "\(verb) (fire-and-forget)",
                    recoverable: true
                ))
                // `AROStandardError`, not `FileHandle`: this file is flipped
                // to `FoundationEssentials`, which has no `FileHandle`
                // (GitLab #600 / Compat/README.md). The Foundation idiom
                // compiles on macOS, where the `#else` branch imports full
                // Foundation, and fails only on Linux.
                AROStandardError.write(
                    "[ARO] Fire-and-forget \(verb) failed: \(error)\n")
            }
        }
    }

    /// Execute an emit action with pre-captured literal value (fire-and-forget)
    /// This avoids race conditions where _literal_ is overwritten before the Task runs
    public func executeFireAndForgetEmit(
        eventType: String,
        capturedLiteral: (any Sendable)?,
        capturedExpressionName: String?,
        objectBase: String,
        context: ExecutionContext
    ) {
        // Register this task with EventBus so awaitPendingEvents knows to wait
        context.eventBus?.registerPendingHandler()

        // Capture the event bus reference before spawning
        let eventBus = context.eventBus

        // Spawn task that emits the event directly - don't wait for handlers to complete
        Task.detached {
            defer {
                // Unregister when task completes
                eventBus?.unregisterPendingHandler()
            }

            // Build payload directly using captured values (no context lookup)
            var payload: [String: any Sendable] = [:]

            // Determine the payload key name
            let payloadKey: String
            if let exprName = capturedExpressionName {
                payloadKey = exprName
            } else if objectBase != "_expression_" {
                payloadKey = objectBase
            } else {
                payloadKey = "data"
            }

            // Use the captured literal value
            if let literal = capturedLiteral {
                payload[payloadKey] = literal
            }

            // Create and emit the domain event (binary mode fire-and-forget path).
            // DomainEvent eventType: user-defined (result.base, e.g. "UserCreated")
            // DomainEvent payload:   { payloadKey: value } — same schema as interpreter EmitAction
            let event = DomainEvent(eventType: eventType, payload: payload)

            // Publish and wait for handlers
            if let bus = eventBus {
                await bus.publishAndTrack(event)
            }
        }
    }
}

// MARK: - Per-Feature-Set Async Driver

/// Work item for cooperative directory iteration.
///
/// `aro_array_get_next_ctx` submits one of these per loop iteration so that
/// `PipelinedDirectoryIterator.nextAsync()` is awaited on the cooperative pool
/// rather than on the C pthread — letting the producer and consumer overlap.
///
/// (Issue #55 cleanup: the action-dispatch path that previously also used
/// this channel is gone — `executeSyncWithResult` now blocks via
/// `AROFuture.force()` on `ActionTaskExecutor`. The channel still earns its
/// keep for directory iteration, where the producer Task and the consumer
/// pthread need to interleave on the same cooperative pool.)
public struct ArrayNextWorkItem: @unchecked Sendable {
    public let iterator: PipelinedDirectoryIterator
    public let holder: ActionRunnerResultBox
    public let semaphore: DispatchSemaphore
}

/// Thread-safe box for `ActionRunnerResult` shared between the C bridge
/// (writer, from the driver task) and the calling pthread (reader).
public final class ActionRunnerResultBox: @unchecked Sendable {
    private let lock = AROLock()
    private var _result: ActionRunnerResult = .failure("pending")

    public init() {}

    public var result: ActionRunnerResult {
        lock.lock(); defer { lock.unlock() }
        return _result
    }
    public func set(_ r: ActionRunnerResult) {
        lock.lock(); defer { lock.unlock() }
        _result = r
    }
}

/// Single-producer, single-consumer channel used to ferry array-next work
/// items from the C feature set pthread to the cooperative driver Swift Task.
/// Closed via `close()` after the C function returns; `next()` returns `nil`
/// when the channel is drained and closed.
public final class ActionDriverChannel: @unchecked Sendable {
    private let lock = AROLock()
    private var queue: [ArrayNextWorkItem] = []
    private var waiter: CheckedContinuation<ArrayNextWorkItem?, Never>? = nil
    private var closed = false

    public init() {}

    /// Submit an array-next work item from `aro_array_get_next_ctx`.
    public func submitArrayNext(iterator: PipelinedDirectoryIterator,
                                holder: ActionRunnerResultBox,
                                semaphore: DispatchSemaphore) {
        let item = ArrayNextWorkItem(iterator: iterator, holder: holder, semaphore: semaphore)
        lock.lock()
        if let cont = waiter {
            waiter = nil
            lock.unlock()
            cont.resume(returning: item)
        } else {
            queue.append(item)
            lock.unlock()
        }
    }

    /// Receive the next work item on the driver Task.  Returns `nil` when the
    /// channel is closed and the queue is drained.
    public func next() async -> ArrayNextWorkItem? {
        // Fast path: item already queued (synchronous, no suspension)
        if let item = lock.withLock({ () -> ArrayNextWorkItem? in
            guard let item = queue.first else { return nil }
            queue.removeFirst()
            return item
        }) {
            return item
        }
        // Closed and empty?
        if lock.withLock({ closed }) { return nil }

        // Slow path: register a continuation, re-checking under lock to close the TOCTOU
        // window between the two withLock calls above.
        return await withCheckedContinuation { (cont: CheckedContinuation<ArrayNextWorkItem?, Never>) in
            lock.withLock {
                if let item = queue.first {
                    queue.removeFirst()
                    cont.resume(returning: item)
                } else if closed {
                    cont.resume(returning: nil)
                } else {
                    waiter = cont
                }
            }
        }
    }

    /// Signal end-of-stream after the C function returns.
    public func close() {
        lock.lock()
        closed = true
        if let cont = waiter {
            waiter = nil
            lock.unlock()
            cont.resume(returning: nil)
        } else {
            lock.unlock()
        }
    }
}

extension ActionRunner {
    /// Drive cooperative directory iteration for a single feature set.
    ///
    /// Called as `Task.detached { await ActionRunner.shared.driveFeatureSet(channel) }`
    /// once per compiled feature set invocation. The C feature set pthread submits
    /// `aro_array_get_next_ctx` items via `channel.submitArrayNext`; the driver
    /// awaits the producer cooperatively so producer and consumer overlap.
    public func driveFeatureSet(channel: ActionDriverChannel) async {
        while let nextItem = await channel.next() {
            // Cooperative: await the next directory entry from the producer Task.
            // The producer runs on a different cooperative-pool thread, so this
            // await allows the producer to prefetch while the driver is suspended.
            if let entry = await nextItem.iterator.nextAsync() {
                nextItem.holder.set(.success(entry as any Sendable))
            } else {
                nextItem.holder.set(.failure("__exhausted__"))
            }
            nextItem.semaphore.signal()
        }
    }
}
