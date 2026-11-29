// ============================================================
// ShutdownDrainTests.swift
// ARO Runtime — the exit-time drain waits for running handlers (GitLab #947)
// ============================================================
//
// The drain used to give up when the in-flight handler count was unchanged
// across two 10 s windows, so one handler running one long step was abandoned
// mid-statement and the process exited 0. These tests drive `ShutdownDrain`
// directly against a private bus, with short stall windows, and assert the
// three things the fix promises: progress keeps it waiting, `0` waits for as
// long as a handler is in flight, and giving up is recorded so the run fails.
// Each test reads progress from a meter of its own, so actions other suites
// run concurrently in this process cannot count as this bus's progress.

import Testing
import Foundation
@testable import ARORuntime

@Suite("Shutdown drain (#947)", .serialized)
struct ShutdownDrainTests {

    /// `registerPendingHandler` raises the count from a Task of its own;
    /// wait until the bus actually sees it.
    private func inFlight(_ bus: EventBus) async {
        bus.registerPendingHandler()
        for _ in 0..<200 where await bus.getPendingHandlerCount() == 0 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func finish(_ bus: EventBus, after seconds: Double) {
        Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            bus.unregisterPendingHandler()
        }
    }

    @Test("A handler that makes no progress is abandoned, and the abandonment is recorded")
    func stalledHandlerIsAbandoned() async {
        ShutdownDrain.reset()
        defer { ShutdownDrain.reset() }
        let bus = EventBus()
        let meter = ProgressMeter()
        await inFlight(bus)

        let outcome = await ShutdownDrain.run(on: bus, stallTimeout: 0.5, meter: meter)

        #expect(outcome == .abandoned(pending: 1))
        #expect(ShutdownDrain.abandonedCount == 1)
        bus.unregisterPendingHandler()
    }

    @Test("A handler busy in a long statement outlives the stall window")
    func busyHandlerIsAwaited() async {
        ShutdownDrain.reset()
        defer { ShutdownDrain.reset() }
        let bus = EventBus()
        let meter = ProgressMeter()
        await inFlight(bus)
        // What Execute does while its child runs.
        meter.beginBusy()
        Task.detached {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            meter.endBusy()
            bus.unregisterPendingHandler()
        }

        let outcome = await ShutdownDrain.run(on: bus, stallTimeout: 0.5, meter: meter)

        #expect(outcome == .drained)
        #expect(ShutdownDrain.abandonedCount == 0)
    }

    @Test("A handler finishing one action after another is progress, not a stall")
    func steadyProgressIsAwaited() async {
        ShutdownDrain.reset()
        defer { ShutdownDrain.reset() }
        let bus = EventBus()
        let meter = ProgressMeter()
        await inFlight(bus)
        Task.detached {
            // Six actions 0.3 s apart: never 0.5 s without one, 1.8 s in all —
            // longer than three stall windows end to end.
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 300_000_000)
                meter.tick()
            }
            bus.unregisterPendingHandler()
        }

        let outcome = await ShutdownDrain.run(on: bus, stallTimeout: 0.5, meter: meter)

        #expect(outcome == .drained)
    }

    @Test("A stall timeout of 0 waits for as long as a handler is in flight")
    func zeroWaitsIndefinitely() async {
        ShutdownDrain.reset()
        defer { ShutdownDrain.reset() }
        let bus = EventBus()
        let meter = ProgressMeter()
        await inFlight(bus)
        // No progress at all for 2.5 s — any finite window this short would
        // have given up.
        finish(bus, after: 2.5)

        let outcome = await ShutdownDrain.run(on: bus, stallTimeout: 0, meter: meter)

        #expect(outcome == .drained)
        #expect(ShutdownDrain.abandonedCount == 0)
    }

    @Test("An idle bus drains at once")
    func idleBusDrains() async {
        let started = Date()
        let outcome = await ShutdownDrain.run(on: EventBus(), stallTimeout: 5, meter: ProgressMeter())
        #expect(outcome == .drained)
        #expect(Date().timeIntervalSince(started) < 1)
    }
}
