// ============================================================
// ShutdownDrain.swift
// ARO Runtime — waiting for the event cascade at exit (GitLab #947)
// ============================================================
//
// When `Application-Start` returns, handlers it set off with `Emit` may still
// be running. The process must not exit under them (ARO-0088 §7). It used to
// wait in 10-second windows and give up when the in-flight handler count was
// the same at the end of two windows — so one handler running one long step
// (a training command through `Execute`, five slow HTTP calls in a row) was
// "stalled" after 20 s, abandoned mid-statement, and the process exited **0**.
//
// The drain now waits for as long as the cascade is making progress, and the
// measure of progress is the work itself rather than the handler count:
//
// - any action finishing, anywhere (`RuntimeProgress.tick`), and
// - any statement that is visibly busy with its own deadline — a child
//   process `Execute` is waiting on (`RuntimeProgress.beginBusy`). That
//   statement has a timeout of its own (or was told to have none), so the
//   drain defers to it instead of second-guessing it.
//
// The drain gives up only after `ARO_EVENT_HANDLER_TIMEOUT` seconds (default
// 10) in which none of that happened, and `0` means it never gives up while a
// handler is still in flight. Giving up is a failure of the run: it is
// recorded here, and both `aro run` and a compiled binary exit non-zero.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// A progress signal for the shutdown drain: finished work (`tick`) and
/// statements visibly busy with work that ends on its own (`beginBusy`).
///
/// Cheap enough to call on every action: one uncontended lock and an add.
public final class ProgressMeter: @unchecked Sendable {
    private let lock = AROLock()
    private var ticks: UInt64 = 0
    private var busy: Int = 0

    public init() {}

    /// Record that a unit of work (an action) finished.
    public func tick() {
        lock.lock(); defer { lock.unlock() }
        ticks &+= 1
    }

    /// A statement is about to wait on work that is demonstrably alive and
    /// ends on its own (a child process, a `Sleep`). Pair with `endBusy()`.
    public func beginBusy() {
        lock.lock(); defer { lock.unlock() }
        busy += 1
    }

    public func endBusy() {
        lock.lock(); defer { lock.unlock() }
        busy = max(0, busy - 1)
        ticks &+= 1
    }

    /// `(ticks, busy)` — read together so the drain sees one moment.
    var snapshot: (ticks: UInt64, busy: Int) {
        lock.lock(); defer { lock.unlock() }
        return (ticks, busy)
    }
}

/// The process-wide `ProgressMeter` every action reports to.
public enum RuntimeProgress {
    public static let shared = ProgressMeter()

    public static func tick() { shared.tick() }
    public static func beginBusy() { shared.beginBusy() }
    public static func endBusy() { shared.endBusy() }

    /// Run `body` counted as busy.
    public static func whileBusy<T>(_ body: () throws -> T) rethrows -> T {
        shared.beginBusy()
        defer { shared.endBusy() }
        return try body()
    }
}

/// The exit-time wait for in-flight event handlers, shared by the interpreter
/// (`ExecutionEngine`) and compiled binaries (`aro_runtime_await_pending_events`).
public enum ShutdownDrain {

    public enum Outcome: Sendable, Equatable {
        case drained
        /// The drain stopped waiting with `pending` handlers still in flight.
        case abandoned(pending: Int)
    }

    private static let lock = AROLock()
    nonisolated(unsafe) private static var abandonedHandlers: Int = 0

    /// How many handlers the last drain left behind, or 0 if none did.
    /// `aro run` and the compiled binary's shutdown read this for the exit code.
    public static var abandonedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return abandonedHandlers
    }

    /// Forget a recorded abandonment — the keep-alive loop calls this when it
    /// later sees the same handlers finish, and tests call it between runs.
    public static func reset() {
        lock.lock(); defer { lock.unlock() }
        abandonedHandlers = 0
    }

    private static func record(_ pending: Int) {
        lock.lock(); defer { lock.unlock() }
        abandonedHandlers = max(pending, 1)
    }

    /// Wait for the event cascade to finish.
    ///
    /// - Parameter stallTimeout: seconds without progress before giving up;
    ///   `0` waits for as long as any handler is in flight.
    /// - Parameter meter: where progress is read from; the process-wide one
    ///   unless a test isolates itself from every other action in the process.
    public static func run(
        on bus: EventBus,
        stallTimeout: TimeInterval = RuntimeDefaults.shutdownDrainTimeout,
        meter: ProgressMeter = RuntimeProgress.shared
    ) async -> Outcome {
        // Poll in short slices so progress is noticed promptly; each slice
        // returns at once if the cascade drains.
        let slice: TimeInterval = stallTimeout > 0 ? min(1.0, stallTimeout) : 1.0
        var last = meter.snapshot
        var lastPending = -1
        var lastProgressAt = Date()

        while true {
            if await bus.awaitPendingEvents(timeout: slice) { return .drained }
            if await bus.isQuiescent() { return .drained }

            let now = meter.snapshot
            let pending = await bus.getPendingHandlerCount()
            if now.ticks != last.ticks || now.busy > 0 || pending != lastPending {
                last = now
                lastPending = pending
                lastProgressAt = Date()
                continue
            }
            guard stallTimeout > 0,
                  Date().timeIntervalSince(lastProgressAt) >= stallTimeout else { continue }

            record(pending)
            let plural = pending == 1 ? "handler" : "handlers"
            // `AROStandardError`, not `FileHandle`: this file imports
            // `FoundationEssentials` on Linux, which has no `FileHandle`.
            AROStandardError.write(
                "[WARNING] \(pending) event \(plural) still running after \(formatSeconds(stallTimeout)) "
                + "without progress — abandoned at shutdown. Set ARO_EVENT_HANDLER_TIMEOUT "
                + "to wait longer (0 waits indefinitely), or use Deliver to await the handlers.\n"
            )
            return .abandoned(pending: pending)
        }
    }

    private static func formatSeconds(_ s: TimeInterval) -> String {
        s == s.rounded() ? "\(Int(s))s" : "\(s)s"
    }
}
