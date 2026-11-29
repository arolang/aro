// ============================================================
// EventBus.swift
// ARO Runtime - Event Bus
// ============================================================

import Foundation

/// Default timeout in seconds for waiting on event handlers to
/// complete. Kept here as a top-level alias for backwards source
/// compatibility; the canonical value lives in
/// `RuntimeDefaults.eventHandlerTimeout` (#328).
public let AROEventHandlerDefaultTimeout: TimeInterval = RuntimeDefaults.eventHandlerTimeout

/// Synchronously-mutable counter for fire-and-forget publishes that have
/// been initiated but whose `publishInternal` Task has not yet incremented
/// the actor's `inFlightHandlers`. Without this, `publish()` can return,
/// the calling handler can finish, and `awaitPendingEvents()` can see
/// `inFlightHandlers == 0` and let the runtime exit — all before the
/// fire-and-forget Task even gets scheduled. AROLock + Int is fine: the
/// critical section is one arithmetic op and contention is low.
fileprivate final class EventBusPendingPublishCounter: @unchecked Sendable {
    private let lock = AROLock()
    private var count: Int = 0

    func increment() {
        lock.lock(); defer { lock.unlock() }
        count += 1
    }

    /// Decrement; return true iff the counter reached zero.
    @discardableResult
    func decrement() -> Bool {
        lock.lock(); defer { lock.unlock() }
        count -= 1
        return count == 0
    }

    var isZero: Bool {
        lock.lock(); defer { lock.unlock() }
        return count == 0
    }

    var isPositive: Bool {
        lock.lock(); defer { lock.unlock() }
        return count > 0
    }
}

/// Result box for synchronous bridge methods
/// Semaphore ensures no actual data races occur
private final class EventBusResultBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

// MARK: - Subscription Store

/// Thread-safe subscription storage with synchronous add/remove.
///
/// `add` must complete before the call returns so that an event published
/// immediately after `subscribe(...)` sees the new handler. The earlier
/// actor-based design used a fire-and-forget `Task { await store.add(...) }`
/// from the nonisolated `subscribe` shim, which left a window where an
/// emit could miss the just-registered subscription — flaky in tests
/// where Application-Start emits an event right after registration.
///
/// AROLock is sufficient: critical sections are tiny (dictionary mutation),
/// there's no async work inside the lock, and contention is low compared
/// to a per-call Task hop.
private final class SubscriptionStore: @unchecked Sendable {
    private let lock = AROLock()
    private var subscriptionsByType: [String: [EventBus.Subscription]] = [:]
    private var wildcardSubscriptions: [EventBus.Subscription] = []
    /// Side-map from subscription ID to its event type (or "*" for wildcard).
    /// Allows remove() to locate the correct bucket in O(1).
    private var idToType: [UUID: String] = [:]

    func add(_ subscription: EventBus.Subscription) {
        lock.lock()
        defer { lock.unlock() }
        idToType[subscription.id] = subscription.eventType
        if subscription.eventType == "*" {
            wildcardSubscriptions.append(subscription)
        } else {
            subscriptionsByType[subscription.eventType, default: []].append(subscription)
        }
    }

    func remove(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard let eventType = idToType.removeValue(forKey: id) else { return }
        if eventType == "*" {
            wildcardSubscriptions.removeAll { $0.id == id }
        } else {
            subscriptionsByType[eventType]?.removeAll { $0.id == id }
            if subscriptionsByType[eventType]?.isEmpty == true {
                subscriptionsByType.removeValue(forKey: eventType)
            }
        }
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        wildcardSubscriptions.removeAll()
        subscriptionsByType.removeAll()
        idToType.removeAll()
    }

    /// Whether anything at all would be delivered for `eventType`.
    ///
    /// Answers the question `publish` needs before deciding to spawn a Task,
    /// without building the array `matching(for:)` returns (GitLab #708).
    func hasSubscribers(for eventType: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if !wildcardSubscriptions.isEmpty { return true }
        return !(subscriptionsByType[eventType]?.isEmpty ?? true)
    }

    func matching(for eventType: String) -> [EventBus.Subscription] {
        lock.lock()
        defer { lock.unlock() }
        let typeSubscriptions = subscriptionsByType[eventType] ?? []
        return typeSubscriptions + wildcardSubscriptions
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return wildcardSubscriptions.count + subscriptionsByType.values.reduce(0) { $0 + $1.count }
    }
}

// MARK: - Event Bus

/// Central event bus for publishing and subscribing to runtime events
///
/// The EventBus provides a decoupled communication mechanism between
/// components in the ARO runtime. Events can be published from
/// actions and feature sets, and handled by registered subscribers.
///
/// Thread-safety is provided by Swift's actor model.
public actor EventBus {
    /// Subscription handler type
    public typealias EventHandler = @Sendable (any RuntimeEvent) async -> Void

    /// Subscription entry
    public struct Subscription: Sendable {
        let id: UUID
        let eventType: String
        let handler: EventHandler

        /// An optional pre-dispatch test, evaluated before the handler's task
        /// is created.
        ///
        /// Every `X Handler` in an ARO program subscribes to the single key
        /// `DomainEvent.eventType` — `"domain"` — and then, inside the
        /// handler, returns immediately unless `event.domainEventType` is its
        /// own. That guard ran *after* the fan-out had already spawned a Task
        /// and taken an actor hop, so an application with H handlers paid H
        /// task spawns for every `Emit` even when one handler matched
        /// (GitLab #704).
        ///
        /// Moving the same test here costs one closure call instead. It is
        /// deliberately not a routing key: prefix-matching plugin
        /// subscriptions and wildcard subscribers share the `"domain"` bucket,
        /// and re-keying it would silently stop delivering to them.
        let accepts: (@Sendable (any RuntimeEvent) -> Bool)?

        init(id: UUID, eventType: String, handler: @escaping EventHandler,
             accepts: (@Sendable (any RuntimeEvent) -> Bool)? = nil) {
            self.id = id
            self.eventType = eventType
            self.handler = handler
            self.accepts = accepts
        }
    }

    /// Actor-isolated subscription storage — replaces nonisolated(unsafe) + AROLock
    private let store = SubscriptionStore()

    /// Async stream continuations for stream-based subscriptions
    private var continuations: [UUID: AsyncStream<any RuntimeEvent>.Continuation] = [:]

    /// How many of those there are, readable without the actor.
    ///
    /// `continuations` is actor-isolated and `publish` is not, so the
    /// fast-path check above needs a second, nonisolated view of the same
    /// fact (GitLab #708). Kept in step with every mutation of the dictionary.
    private nonisolated let streamContinuationCount = EventBusPendingPublishCounter()

    /// In-flight event handler counter
    private var inFlightHandlers: Int = 0

    /// Active event sources (HTTP servers, file monitors, socket servers)
    /// These are long-lived services that can generate events asynchronously
    private var activeEventSources: Int = 0

    /// Tracks fire-and-forget publishes from the moment `publish()` is called
    /// until `publishInternal()` has finished registering subscriptions in
    /// `inFlightHandlers`. Both must be zero before `awaitPendingEvents()` may
    /// resume — see the type's doc comment.
    private nonisolated let pendingFireAndForgetPublishes = EventBusPendingPublishCounter()

    /// Configurable staleness timeout for flush continuations (default: 30 s).
    /// Stale continuations are resumed and removed after this interval even if
    /// handlers are still in flight, preventing unbounded growth of the list.
    private var flushContinuationStaleness: TimeInterval = 30

    /// A continuation wrapper that ensures resume is called exactly once.
    /// Swift continuations crash fatally on double-resume; this guard prevents
    /// that when cleanup, timeout, and handler-completion race.
    private final class SafeContinuation: Sendable {
        nonisolated(unsafe) private var resumed = false
        private let continuation: CheckedContinuation<Void, Never>

        init(_ continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
        }

        /// Resume the continuation if it hasn't been resumed yet.
        /// Returns true if this call actually resumed, false if already resumed.
        @discardableResult
        func resumeOnce() -> Bool {
            guard !resumed else { return false }
            resumed = true
            continuation.resume()
            return true
        }
    }

    /// Flush continuations indexed by call-site UUID for targeted removal on timeout.
    /// Each entry carries a deadline so background cleanup can sweep expired ones.
    private var flushContinuations: [UUID: (deadline: Date, continuation: SafeContinuation)] = [:]

    // MARK: - Bounded observer worker pool (#227)

    /// One unit of backpressured observer work: run `subscription.handler` with
    /// `event`. Small (two references), so a deep queue is cheap — the memory
    /// bound that matters is on *concurrent handler bodies*, enforced by the
    /// fixed worker count, not on the queue.
    private struct ObserverWork {
        let subscription: Subscription
        let event: any RuntimeEvent
    }

    /// FIFO of pending observer work. Consumed head-first via `observerQueueHead`
    /// (amortised O(1)) and compacted periodically so the backing array doesn't
    /// grow without bound.
    private var observerQueue: [ObserverWork] = []
    private var observerQueueHead: Int = 0

    /// Workers parked because the queue was empty. `enqueueObserverWork` resumes
    /// one per item pushed.
    private var idleObserverWorkers: [CheckedContinuation<Void, Never>] = []

    /// Producers suspended because the queue was at capacity. A worker resumes
    /// one each time it frees a slot. Producers are always the fire-and-forget
    /// publish Task — never a pool worker — so suspending them can't stall the
    /// drain (no deadlock in recursive observer → store → observer patterns).
    private var observerSpaceWaiters: [CheckedContinuation<Void, Never>] = []

    /// Whether the persistent worker Tasks have been spawned yet (lazy on first
    /// backpressured publish, so programs that never opt in pay nothing).
    private var observerWorkersStarted = false

    /// Per-instance overrides for the pool sizing (else the process-wide
    /// `RuntimeDefaults`). Set via `configureObserverPool` before the first
    /// backpressured publish; primarily for deterministic tests that don't want
    /// to mutate global config.
    private var observerWorkerCountOverride: Int?
    private var observerQueueCapacityOverride: Int?

    private var effectiveObserverWorkerCount: Int {
        max(1, observerWorkerCountOverride ?? RuntimeDefaults.observerWorkerCount)
    }
    private var effectiveObserverQueueCapacity: Int {
        max(1, observerQueueCapacityOverride ?? RuntimeDefaults.observerQueueCapacity)
    }

    /// Override the observer pool's worker count / queue capacity for this bus.
    /// Must be called before the first `publishBackpressured` (the pool starts
    /// lazily and reads the worker count once); a no-op afterwards for worker
    /// count, though capacity is read per-enqueue and so still takes effect.
    public func configureObserverPool(workerCount: Int? = nil, queueCapacity: Int? = nil) {
        if let workerCount { observerWorkerCountOverride = workerCount }
        if let queueCapacity { observerQueueCapacityOverride = queueCapacity }
    }

    /// Shared instance
    public static let shared = EventBus()

    public init() {}

    // MARK: - Publishing

    /// Issue #229 Phase 3 — the event-breakpoint hook, for every publish path.
    ///
    /// This used to live inline in `publish(_:)` and nowhere else. An ARO
    /// `Emit` statement does not go through `publish` — `EmitAction` calls
    /// `publishAndTrack` — so `be <EventName>` registered a breakpoint the
    /// runtime could never match, for the only kind of event a user writes
    /// (GitLab #557). `publishAndWait` and `publishInternalBackpressured` had
    /// no hook either.
    ///
    /// Fast path when no debugger is attached: a TaskLocal pointer load and a
    /// nil check.
    static func eventBreakpointCheckpoint(for event: any RuntimeEvent) async {
        guard let controller = Debug.controller else { return }
        // `eventName`, not `type(of: event).eventType`: every ARO `Emit`
        // produces a `DomainEvent` whose static type is the routing prefix
        // "domain", so matching on the static name compared every user event
        // against one constant (GitLab #557).
        let name = event.eventName
        await controller.eventCheckpoint(
            name: name,
            featureSetName: "",
            businessActivity: "",
            payloadPreview: "(\(name))"
        )
    }

    /// Publish an event to all subscribers (fire-and-forget)
    /// This is nonisolated for compatibility with existing synchronous code
    /// - Parameter event: The event to publish
    nonisolated public func publish(_ event: any RuntimeEvent) {
        publish(event, checkpointed: false)
    }

    /// `publish(_:)` for a caller that has already run the event-breakpoint
    /// checkpoint itself, at the statement that produced the event — which is
    /// what `Emit` does, so a pause happens before the emitter moves on
    /// rather than whenever the hand-over Task gets scheduled.
    nonisolated func publish(_ event: any RuntimeEvent, checkpointed: Bool) {
        // Nobody to deliver to and nobody to pause for: do nothing at all.
        //
        // Every feature-set execution publishes `FeatureSetStartedEvent`,
        // `FeatureSetCompletedEvent` and, for a `Store`, `DataStoredEvent`
        // before any user event is considered. A program with no subscriber
        // for those — which is every program that does not ask for metrics or
        // observers — paid a Task spawn, an actor hop and two counter
        // round-trips per event to deliver them to nobody (GitLab #708).
        //
        // The three things the Task does are all covered: the debugger's
        // checkpoint (`Debug.controller` is nil unless one is attached), the
        // callback subscribers, and the `AsyncStream` continuations.
        if Debug.controller == nil,
           !store.hasSubscribers(for: type(of: event).eventType),
           !streamContinuationCount.isPositive {
            return
        }

        // Pre-increment a synchronously-visible counter so awaitPendingEvents
        // cannot exit between publish() returning and publishInternal running.
        pendingFireAndForgetPublishes.increment()
        Task {
            // **Ordering caveat, for callers that did not checkpoint (#230
            // follow-up):** here the checkpoint and `publishInternal` both run
            // inside this detached Task, so a pause is ordered before the
            // fan-out in practice, but `publish` has already returned and the
            // caller has moved on.
            //
            // An ARO `Emit` is not such a caller. Since `Emit` stopped waiting
            // for its handlers (GitLab #905) it takes this path rather than
            // `publishAndTrack`, and it checkpoints at its own statement before
            // handing the event over (`checkpointed: true`) — so the pause
            // names the `Emit`'s line and stops the emitter there, as GitLab
            // #557 requires. `publishAndTrack` (`Deliver`) and `publishAndWait`
            // checkpoint at their top and await their handlers.
            if !checkpointed {
                await Self.eventBreakpointCheckpoint(for: event)
            }
            await self.publishInternal(event)
            let drained = self.pendingFireAndForgetPublishes.decrement()
            if drained {
                await self.checkFlushReadiness()
            }
        }
    }

    /// Internal async publish implementation.
    ///
    /// Each subscription gets a Task. Tracks `inFlightHandlers` so
    /// `awaitPendingEvents` waits for fire-and-forget work as well as
    /// publishAndTrack work. The pending-publish counter on `publish()`
    /// (incremented before this Task is even scheduled) bridges the race
    /// between publish() returning and this Task starting to run.
    ///
    /// There is no cap here by default: most fire-and-forget publishes are
    /// lightweight system events (FeatureSetStarted, etc.) with no
    /// subscribers, and a global cap would backpressure those and blow up
    /// the queue. A program that asks for one — `Configure the
    /// <application: concurrency> with N.` (ARO-0088 §10a) — gets it applied
    /// per *subscribed handler*, so an event nobody handles still costs
    /// nothing. Resource-heavy work is additionally bounded at the action
    /// layer (see `HTTPClient.sharedLimiter`).
    private func publishInternal(_ event: any RuntimeEvent) async {
        let eventType = type(of: event).eventType
        let matchingSubscriptions = store.matching(for: eventType).filter {
            $0.accepts?(event) ?? true
        }
        let allContinuations = Array(continuations.values)

        // Notify async stream subscribers
        for continuation in allContinuations {
            continuation.yield(event)
        }

        // Notify callback subscribers
        for subscription in matchingSubscriptions {
            inFlightHandlers += 1
            Task {
                // Fire-and-forget: nobody awaits this handler, so it takes an
                // application slot of its own rather than inheriting the
                // emitter's (ARO-0088 §10a, GitLab #862). That is the whole
                // point — a handler woken by an `Emit` inside a bounded loop
                // used to run outside every bound. The awaited path
                // (`publishAndTrack`, repository observers) deliberately keeps
                // the inherited slot: a caller waiting on a handler that is
                // waiting for the caller's slot is a deadlock.
                await ApplicationLimits.$holdsSlot.withValue(false) {
                    await ApplicationLimits.withSlot {
                        await subscription.handler(event)
                    }
                }
                self.fireForgetHandlerCompleted()
            }
        }
    }

    /// Decrement in-flight tracking after a fire-and-forget handler completes.
    private func fireForgetHandlerCompleted() {
        inFlightHandlers -= 1
        if inFlightHandlers == 0 && pendingFireAndForgetPublishes.isZero {
            let pending = flushContinuations
            flushContinuations.removeAll()
            for (_, entry) in pending { entry.continuation.resumeOnce() }
        }
    }

    /// Wake any waiting flush continuations if both counters have drained.
    /// Called from the publish() task path after the pending-publish counter
    /// reaches zero, so the actor can recheck and signal completion.
    private func checkFlushReadiness() {
        if inFlightHandlers == 0 && pendingFireAndForgetPublishes.isZero {
            let pending = flushContinuations
            flushContinuations.removeAll()
            for (_, entry) in pending { entry.continuation.resumeOnce() }
        }
    }

    // MARK: - Backpressured publish (bounded worker pool, #227)

    /// Publish fire-and-forget through the bounded observer worker pool.
    ///
    /// Use for high-fan-out, observer-routed events (`RepositoryChangedEvent`
    /// from a `Store` under `RuntimeDefaults.asyncObserverDispatch`) where
    /// awaiting the whole observer chain (`publishAndTrack`) would pin the
    /// caller's locals on the await stack, and running every handler
    /// concurrently (the naive `publish`) would exhaust memory. The pool caps
    /// how many observer bodies run at once while the queue absorbs bursts.
    ///
    /// Liveness tracking matches `publish()`: the pending-publish counter is
    /// raised synchronously so `awaitPendingEvents` / `isQuiescent` cannot exit
    /// between this call and the queued handlers draining.
    nonisolated public func publishBackpressured(_ event: any RuntimeEvent) {
        pendingFireAndForgetPublishes.increment()
        Task {
            await self.publishInternalBackpressured(event)
            let drained = self.pendingFireAndForgetPublishes.decrement()
            if drained { await self.checkFlushReadiness() }
        }
    }

    /// Route each matching callback subscription through the worker queue,
    /// counting it in `inFlightHandlers` exactly like the Task-per-subscription
    /// path so `awaitPendingEvents` waits for the full cascade to drain.
    private func publishInternalBackpressured(_ event: any RuntimeEvent) async {
        await Self.eventBreakpointCheckpoint(for: event)

        let eventType = type(of: event).eventType
        let matchingSubscriptions = store.matching(for: eventType).filter {
            $0.accepts?(event) ?? true
        }

        // Stream subscribers are unbuffered fan-out — deliver inline, same as
        // the normal path; only callback handlers are pooled.
        for continuation in continuations.values {
            continuation.yield(event)
        }

        guard !matchingSubscriptions.isEmpty else { return }
        startObserverWorkersIfNeeded()

        for subscription in matchingSubscriptions {
            inFlightHandlers += 1
            await enqueueObserverWork(ObserverWork(subscription: subscription, event: event))
        }
    }

    /// Spawn the persistent worker pool once, on the first backpressured
    /// publish. Programs that never opt in pay nothing.
    private func startObserverWorkersIfNeeded() {
        guard !observerWorkersStarted else { return }
        observerWorkersStarted = true
        let count = effectiveObserverWorkerCount
        for _ in 0..<count {
            observerWorkers.append(Task { await self.observerWorkerLoop() })
        }
    }

    /// The worker tasks, kept so they can be cancelled.
    ///
    /// They used to be spawned and forgotten, and their loop had no
    /// cancellation check, so `ARO_ASYNC_OBSERVERS` workers outlived the
    /// application that started them (GitLab #708). That is invisible for
    /// `aro run`, which exits, and not for the REPL, the Jupyter kernel, or a
    /// test suite that creates many buses.
    private var observerWorkers: [Task<Void, Never>] = []

    /// Each worker pulls one item (parking while the queue is empty), runs its
    /// handler to completion, then accounts for it. A worker only ever *drains*
    /// — producers park in `observerSpaceWaiters`, never workers — so the pool
    /// cannot deadlock under recursive observer → store → observer.
    private func observerWorkerLoop() async {
        while !Task.isCancelled {
            let work = await takeObserverWork()
            await work.subscription.handler(work.event)
            observerHandlerCompleted()
        }
    }

    /// Stop the worker pool. The next backpressured publish starts a fresh
    /// one, so this is a teardown rather than a permanent shutdown.
    private func stopObserverWorkers() {
        for worker in observerWorkers { worker.cancel() }
        observerWorkers.removeAll()
        observerWorkersStarted = false
    }

    /// Dequeue the next item, or suspend until one is enqueued. Frees a queue
    /// slot and wakes one blocked producer on success. Actor isolation makes
    /// the "saw empty → park" transition atomic w.r.t. `enqueueObserverWork`,
    /// so there is no lost-wakeup window.
    private func takeObserverWork() async -> ObserverWork {
        while true {
            if observerQueueHead < observerQueue.count {
                let work = observerQueue[observerQueueHead]
                observerQueueHead += 1
                // Compact the consumed prefix so the backing array can't grow
                // without bound across a long-running drain.
                if observerQueueHead >= 512 && observerQueueHead * 2 >= observerQueue.count {
                    observerQueue.removeFirst(observerQueueHead)
                    observerQueueHead = 0
                }
                if !observerSpaceWaiters.isEmpty {
                    observerSpaceWaiters.removeFirst().resume()
                }
                return work
            }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                idleObserverWorkers.append(c)
            }
        }
    }

    /// Append work, applying backpressure: while the queue is at capacity,
    /// suspend the caller (always the fire-and-forget publish Task, never a
    /// pool worker) until a worker frees a slot. Wakes one idle worker after
    /// appending.
    private func enqueueObserverWork(_ work: ObserverWork) async {
        let capacity = effectiveObserverQueueCapacity
        while (observerQueue.count - observerQueueHead) >= capacity {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                observerSpaceWaiters.append(c)
            }
        }
        observerQueue.append(work)
        if !idleObserverWorkers.isEmpty {
            idleObserverWorkers.removeFirst().resume()
        }
    }

    /// After a pooled observer handler finishes — mirrors
    /// `fireForgetHandlerCompleted` so flush waiters wake once all work drains.
    private func observerHandlerCompleted() {
        inFlightHandlers -= 1
        if inFlightHandlers == 0 && pendingFireAndForgetPublishes.isZero {
            let pending = flushContinuations
            flushContinuations.removeAll()
            for (_, entry) in pending { entry.continuation.resumeOnce() }
        }
    }

    /// Publish an event and wait for all handlers to complete
    /// - Parameter event: The event to publish
    public func publishAndWait(_ event: any RuntimeEvent) async {
        // Same happens-before guarantee as publishAndTrack (GitLab #557).
        await Self.eventBreakpointCheckpoint(for: event)

        let eventType = type(of: event).eventType
        let matchingSubscriptions = store.matching(for: eventType).filter {
            $0.accepts?(event) ?? true
        }

        await withTaskGroup(of: Void.self) { group in
            for subscription in matchingSubscriptions {
                group.addTask {
                    await subscription.handler(event)
                }
            }
        }
    }

    /// Publish an event, wait for handlers to complete, and track in-flight status
    ///
    /// This is what `Deliver` takes (GitLab #905); `Emit` takes `publish`.
    public func publishAndTrack(_ event: any RuntimeEvent) async {
        // Strictly happens-before the fan-out: this path is already async and
        // already awaits its handlers, so the ordering caveat documented on
        // `publish(_:)` does not apply here. A pause genuinely stops the
        // program before any subscriber runs (GitLab #557).
        await Self.eventBreakpointCheckpoint(for: event)

        let eventType = type(of: event).eventType
        let matchingSubscriptions = store.matching(for: eventType).filter {
            $0.accepts?(event) ?? true
        }

        // Execute all handlers and wait for completion
        await withTaskGroup(of: Void.self) { group in
            for subscription in matchingSubscriptions {
                // Increment counter when spawning each task
                inFlightHandlers += 1

                group.addTask {
                    await subscription.handler(event)

                    // Decrement counter when handler completes
                    await self.handlerCompleted()
                }
            }
        }
    }

    /// Called when a handler completes - decrements counter and notifies waiters
    private func handlerCompleted() {
        inFlightHandlers -= 1
        if inFlightHandlers == 0 && pendingFireAndForgetPublishes.isZero {
            let pending = flushContinuations
            flushContinuations.removeAll()
            for (_, entry) in pending { entry.continuation.resumeOnce() }
        }
    }

    /// Wait for all in-flight event handlers to complete
    /// - Parameter timeout: Maximum time to wait in seconds (default: AROEventHandlerDefaultTimeout)
    /// - Returns: true if all handlers completed, false if timeout occurred
    @discardableResult
    public func awaitPendingEvents(timeout: TimeInterval = AROEventHandlerDefaultTimeout) async -> Bool {
        let id = UUID()
        return await withTaskGroup(of: Bool.self) { group in
            // Task 1: Wait for handlers to complete
            group.addTask {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    Task {
                        await self.registerFlushContinuation(continuation, id: id)
                    }
                }
                // The timeout below also resumes this continuation (so it never
                // leaks), and the group returns whichever child finishes first.
                // A constant `true` here let a timeout race in as "drained" —
                // on Linux it often won (GitLab #947, MR !700). Report the
                // state the bus is actually in.
                return await self.isQuiescent()
            }

            // Task 2: Timeout — remove the specific continuation so the list never leaks
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                await self.removeFlushContinuation(id: id)
                return false
            }

            // Return first result (completion or timeout)
            if let result = await group.next() {
                group.cancelAll()
                return result
            }
            return false
        }
    }

    /// Register a continuation waiting for handlers to complete
    private func registerFlushContinuation(_ continuation: CheckedContinuation<Void, Never>, id: UUID) {
        let safe = SafeContinuation(continuation)
        if inFlightHandlers == 0 && pendingFireAndForgetPublishes.isZero {
            safe.resumeOnce()
        } else {
            let deadline = Date().addingTimeInterval(flushContinuationStaleness)
            flushContinuations[id] = (deadline: deadline, continuation: safe)
        }
    }

    /// Remove and resume a specific flush continuation (called on per-call timeout)
    private func removeFlushContinuation(id: UUID) {
        if let entry = flushContinuations.removeValue(forKey: id) {
            entry.continuation.resumeOnce()
        }
    }

    /// Resume and remove all flush continuations whose deadline has passed.
    /// Called automatically from awaitPendingEvents but can also be triggered manually.
    public func cleanupStaleContinuations() {
        let now = Date()
        let stale = flushContinuations.filter { $0.value.deadline < now }
        for (id, entry) in stale {
            flushContinuations.removeValue(forKey: id)
            entry.continuation.resumeOnce()
        }
    }


    /// Get the count of pending event handlers currently in flight
    /// - Returns: The number of event handlers currently executing
    nonisolated public func getPendingHandlerCount() async -> Int {
        await self.inFlightHandlersCount
    }

    private var inFlightHandlersCount: Int {
        inFlightHandlers
    }

    /// True iff there is no in-flight or pending event work whatsoever —
    /// neither tracked handlers (`inFlightHandlers`) nor fire-and-forget
    /// publishes that haven't yet reached `publishInternal`. The shutdown
    /// loop in ExecutionEngine uses this instead of the raw handler count
    /// to avoid exiting during a brief lull between fan-out waves.
    nonisolated public func isQuiescent() async -> Bool {
        return await self.computeQuiescent()
    }

    private func computeQuiescent() -> Bool {
        return inFlightHandlers == 0 && pendingFireAndForgetPublishes.isZero
    }

    /// Register a pending handler (for fire-and-forget tasks)
    /// Call before spawning a task that will execute event handlers
    nonisolated public func registerPendingHandler() {
        Task {
            await self.registerPendingHandlerInternal()
        }
    }

    private func registerPendingHandlerInternal() {
        inFlightHandlers += 1
    }

    /// Unregister a pending handler (for fire-and-forget tasks)
    /// Call when a fire-and-forget task completes
    nonisolated public func unregisterPendingHandler() {
        Task {
            await self.unregisterPendingHandlerInternal()
        }
    }

    private func unregisterPendingHandlerInternal() {
        assert(inFlightHandlers > 0, "EventBus: unregisterPendingHandler called with no handlers in flight — mismatched register/unregister pair")
        guard inFlightHandlers > 0 else {
            // Release: log and bail rather than underflow
            FileHandle.standardError.write(Data("EventBus warning: unregisterPendingHandler called with no handlers in flight\n".utf8))
            return
        }
        inFlightHandlers -= 1
        if inFlightHandlers == 0 && pendingFireAndForgetPublishes.isZero {
            let pending = flushContinuations
            flushContinuations.removeAll()
            for (_, entry) in pending { entry.continuation.resumeOnce() }
        }
    }

    // MARK: - Active Event Sources

    /// Register an active event source (e.g., HTTP server, file monitor, socket server)
    /// Active event sources are long-lived services that can generate events asynchronously
    public func registerEventSource() {
        activeEventSources += 1
    }

    /// Unregister an active event source
    public func unregisterEventSource() {
        activeEventSources = max(0, activeEventSources - 1)
    }

    /// Check if there are active event sources that can generate events
    public var hasActiveEventSources: Bool {
        get async {
            activeEventSources > 0
        }
    }

    /// Synchronous wrapper for C bridge compatibility
    /// WARNING: Blocks the calling thread - use only from C bridge layer
    nonisolated public func hasActiveEventSourcesSync() -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        let box = EventBusResultBox(false)

        Task {
            box.value = await self.hasActiveEventSources
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }

    /// Synchronous wrapper for C bridge compatibility
    /// WARNING: Blocks the calling thread - use only from C bridge layer
    nonisolated public func getPendingHandlerCountSync() -> Int {
        let semaphore = DispatchSemaphore(value: 0)
        let box = EventBusResultBox(0)

        Task {
            box.value = await self.getPendingHandlerCount()
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }

    // MARK: - Subscribing

    /// Subscribe to events of a specific type.
    /// The subscription is registered asynchronously via a Task into the
    /// SubscriptionStore actor. This is nonisolated for compatibility with
    /// existing synchronous call sites.
    /// - Parameters:
    ///   - eventType: The event type to subscribe to (or "*" for all events)
    ///   - handler: The handler to call when events occur
    /// - Returns: A subscription ID that can be used to unsubscribe
    @discardableResult
    nonisolated public func subscribe(to eventType: String, handler: @escaping EventHandler) -> UUID {
        subscribe(to: eventType, accepts: nil, handler: handler)
    }

    /// Subscribe with a pre-dispatch test — see `Subscription.accepts`.
    @discardableResult
    nonisolated public func subscribe(
        to eventType: String,
        accepts: (@Sendable (any RuntimeEvent) -> Bool)?,
        handler: @escaping EventHandler
    ) -> UUID {
        let subscription = Subscription(
            id: UUID(),
            eventType: eventType,
            handler: handler,
            accepts: accepts
        )
        store.add(subscription)
        return subscription.id
    }

    /// Subscribe to the `DomainEvent`s an `Emit` of `named` produces.
    ///
    /// The routing key stays `"domain"`; what this adds is the name test,
    /// evaluated before a task is spawned (GitLab #704).
    @discardableResult
    nonisolated public func subscribe(
        toDomainEventNamed named: String,
        handler: @escaping @Sendable (DomainEvent) async -> Void
    ) -> UUID {
        subscribe(
            to: DomainEvent.eventType,
            accepts: { ($0 as? DomainEvent)?.domainEventType == named }
        ) { event in
            if let domain = event as? DomainEvent { await handler(domain) }
        }
    }

    /// Subscribe to events of a specific type with a typed handler
    /// - Parameters:
    ///   - type: The event type to subscribe to
    ///   - handler: The typed handler to call when events occur
    /// - Returns: A subscription ID that can be used to unsubscribe
    @discardableResult
    nonisolated public func subscribe<E: RuntimeEvent>(to type: E.Type, handler: @escaping @Sendable (E) async -> Void) -> UUID {
        subscribe(to: E.eventType) { event in
            if let typedEvent = event as? E {
                await handler(typedEvent)
            }
        }
    }

    /// Create an async stream of events
    /// - Parameter eventType: The event type to filter (or "*" for all events)
    /// - Returns: An async stream of events
    public func stream(for eventType: String = "*") -> AsyncStream<any RuntimeEvent> {
        let id = UUID()

        return AsyncStream { continuation in
            Task {
                self.registerContinuation(id, continuation)
            }

            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                Task {
                    await self.removeContinuation(id)
                }
            }
        }
    }

    /// Create a typed async stream of events
    /// - Parameter type: The event type to subscribe to
    /// - Returns: An async stream of typed events
    public func stream<E: RuntimeEvent>(for type: E.Type) -> AsyncStream<E> {
        AsyncStream { continuation in
            Task {
                let id = self.subscribe(to: type) { event in
                    continuation.yield(event)
                }

                continuation.onTermination = { [weak self] _ in
                    guard let self else { return }
                    Task {
                        self.unsubscribe(id)
                    }
                }
            }
        }
    }

    private func removeContinuation(_ id: UUID) {
        if continuations.removeValue(forKey: id) != nil {
            _ = streamContinuationCount.decrement()
        }
    }

    // MARK: - Unsubscribing

    /// Unsubscribe from events
    /// - Parameter id: The subscription ID returned from subscribe
    nonisolated public func unsubscribe(_ id: UUID) {
        store.remove(id)
        Task {
            await self.removeContinuation(id)
        }
    }

    /// Remove all subscriptions
    nonisolated public func unsubscribeAll() {
        store.removeAll()
        Task {
            await self.finishAndClearContinuations()
            await self.stopObserverWorkers()
        }
    }

    private func registerContinuation(
        _ id: UUID,
        _ continuation: AsyncStream<any RuntimeEvent>.Continuation
    ) {
        if continuations.updateValue(continuation, forKey: id) == nil {
            streamContinuationCount.increment()
        }
    }

    private func finishAndClearContinuations() {
        for continuation in continuations.values {
            continuation.finish()
        }
        for _ in continuations { _ = streamContinuationCount.decrement() }
        continuations.removeAll()
    }

    // MARK: - Inspection

    /// Number of active subscriptions
    public var subscriptionCount: Int {
        get async {
            store.count + continuations.count
        }
    }
}
