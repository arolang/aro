// ============================================================
// GuardedEventCycleTests.swift
// AROParser — Deliver cycles and when-guarded cycles
// GitLab #948
// ============================================================
//
// `EventChainAnalyzer` looked only at `Emit`. A cycle written with `Deliver`
// was not analysed at all, and an `Emit` cycle that a `when` guard bounds —
// a round loop that stops after N rounds — was rejected as an error, leaving
// `Handler<dedupe:…>` as the only way to write one.

import Foundation
import Testing
@testable import AROParser

@Suite("Guarded and Deliver event cycles (#948)")
struct GuardedEventCycleTests {

    private func cycleErrors(_ source: String) -> [Diagnostic] {
        Compiler().compile(source).diagnostics.filter {
            $0.severity == .error && $0.message.contains("Circular event chain")
        }
    }

    private func cycleWarnings(_ source: String) -> [Diagnostic] {
        Compiler().compile(source).diagnostics.filter {
            $0.severity == .warning && $0.message.contains("Circular event chain")
        }
    }

    @Test("An unguarded Deliver cycle is an error, as the Emit one is")
    func deliverCycleIsAnError() {
        let source = """
        (Handle Alpha: EventAlpha Handler) {
            Deliver the <EventBeta: event> for the <trigger>.
            Return an <OK: status> for the <handler>.
        }

        (Handle Beta: EventBeta Handler) {
            Deliver the <EventAlpha: event> for the <trigger>.
            Return an <OK: status> for the <handler>.
        }
        """
        #expect(cycleErrors(source).count == 1)
    }

    @Test("A cycle mixing Emit and Deliver is an error")
    func mixedCycleIsAnError() {
        let source = """
        (Handle Alpha: EventAlpha Handler) {
            Emit the <EventBeta: event> for the <trigger>.
            Return an <OK: status> for the <handler>.
        }

        (Handle Beta: EventBeta Handler) {
            Deliver the <EventAlpha: event> for the <trigger>.
            Return an <OK: status> for the <handler>.
        }
        """
        #expect(cycleErrors(source).count == 1)
    }

    @Test("A self-cycle guarded on the statement is a warning, not an error",
          arguments: ["Emit", "Deliver"])
    func statementGuardedSelfCycleWarns(_ verb: String) {
        let source = """
        (Next Round: Round Handler) {
            Extract the <round> from the <event: round>.
            Compute the <next> from <round> + 1.
            \(verb) a <Round: event> with { round: <next> } when <next> < 5.
            Return an <OK: status> for the <round>.
        }
        """
        #expect(cycleErrors(source).isEmpty, "a bounded round loop is legal")
        #expect(cycleWarnings(source).count == 1)
    }

    @Test("An Emit inside a when block counts as guarded")
    func whenBlockGuardedCycleWarns() {
        let source = """
        (Handle Alpha: EventAlpha Handler) {
            Extract the <n> from the <event: n>.
            when <n> > 0 {
                Emit the <EventBeta: event> with { n: <n> }.
            }
            Return an <OK: status> for the <handler>.
        }

        (Handle Beta: EventBeta Handler) {
            Extract the <n> from the <event: n>.
            Compute the <m> from <n> - 1.
            Emit the <EventAlpha: event> with { n: <m> }.
            Return an <OK: status> for the <handler>.
        }
        """
        #expect(cycleErrors(source).isEmpty)
        #expect(cycleWarnings(source).count == 1)
    }

    @Test("One unguarded emission of the same event keeps the cycle an error")
    func unguardedTwinKeepsTheError() {
        let source = """
        (Next Round: Round Handler) {
            Extract the <round> from the <event: round>.
            Emit a <Round: event> with { round: <round> } when <round> < 5.
            Emit a <Round: event> with { round: <round> }.
            Return an <OK: status> for the <round>.
        }
        """
        #expect(cycleErrors(source).count == 1)
        #expect(cycleWarnings(source).isEmpty)
    }

    @Test("A for-each body is not a guard")
    func loopBodyIsNotAGuard() {
        let source = """
        (Next Round: Round Handler) {
            Extract the <items> from the <event: items>.
            for each <item> in <items> {
                Emit a <Round: event> with { items: <items> }.
            }
            Return an <OK: status> for the <round>.
        }
        """
        #expect(cycleErrors(source).count == 1)
    }

    @Test("A guarded cycle does not hide an unguarded one through a shared node")
    func guardedCycleDoesNotMaskUnguarded() {
        // A → B is guarded, A → C → B → A is not. A single DFS that reached
        // B first from A would report only the bounded A → B → A.
        let source = """
        (Handle A: EventA Handler) {
            Extract the <n> from the <event: n>.
            Emit the <EventB: event> with { n: <n> } when <n> > 0.
            Emit the <EventC: event> with { n: <n> }.
            Return an <OK: status> for the <handler>.
        }

        (Handle C: EventC Handler) {
            Emit the <EventB: event> for the <trigger>.
            Return an <OK: status> for the <handler>.
        }

        (Handle B: EventB Handler) {
            Emit the <EventA: event> for the <trigger>.
            Return an <OK: status> for the <handler>.
        }
        """
        let errors = cycleErrors(source)
        #expect(errors.count == 1)
        #expect(errors.first?.message.contains("EventC") == true)
        #expect(cycleWarnings(source).count == 1)
    }

    @Test("The graph records Deliver edges and which edges are guarded")
    func graphRecordsGuardedEdges() throws {
        let source = """
        (Handle Alpha: EventAlpha Handler) {
            Deliver the <EventBeta: event> for the <trigger>.
            Emit the <EventGamma: event> for the <trigger> when <x> > 1.
            Return an <OK: status> for the <handler>.
        }
        """
        let analyzed = try SemanticAnalyzer.analyze(source, diagnostics: DiagnosticCollector())
        let graph = EventChainAnalyzer().buildEventGraph(in: analyzed.featureSets)
        #expect(graph.graph["EventAlpha"] == ["EventBeta", "EventGamma"])
        #expect(graph.guardedEdges["EventAlpha"] == ["EventGamma"])
    }
}
