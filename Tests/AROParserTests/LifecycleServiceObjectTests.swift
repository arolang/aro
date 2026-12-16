// ============================================================
// LifecycleServiceObjectTests.swift
// ARO Parser Tests - lifecycle verbs act on a service, they do not bind it
// ============================================================
//
// Two documented Application-Start patterns were rejected with
// "Cannot rebind variable":
//
//     Configure the <application: concurrency> with 8.      (ARO-0088 §10a)
//     Keepalive the <application> for the <events>.
//
//     Configure the <http-server: max-body> with "1MB".      (ARO-0090)
//     Start the <http-server> with <contract>.
//
// `Keepalive` and `Start` name the service they act on. They produce no new
// value under that name, so they cannot rebind it. Two Configures of one
// category are still reported, with the object-form hint (GitLab #564).

import Testing
@testable import AROParser

@Suite("Lifecycle verbs on service objects are not rebindings")
struct LifecycleServiceObjectTests {

    private func errors(_ body: String) -> [Diagnostic] {
        let source = "(Application-Start: Demo) {\n\(body)\n    Return an <OK: status> for the <startup>.\n}\n"
        return Compiler().compile(source).diagnostics.filter { $0.severity == .error }
    }

    @Test("Configure the application, then Keepalive the application")
    func configureThenKeepalive() {
        #expect(errors("""
            Configure the <application: concurrency> with 8.
            Keepalive the <application> for the <events>.
        """).isEmpty)
    }

    @Test("Configure the http-server, then Start it")
    func configureThenStart() {
        #expect(errors("""
            Configure the <http-server: max-body> with "1MB".
            Start the <http-server> with <contract>.
        """).isEmpty)
    }

    @Test("Start and Stop the same server in one feature set")
    func startThenStop() {
        #expect(errors("""
            Start the <http-server> with <contract>.
            Stop the <http-server> with <application>.
        """).isEmpty)
    }

    @Test("Two Configures of one category are still an error (GitLab #564)")
    func twoConfiguresStillRejected() {
        let found = errors("""
            Configure the <application: concurrency> with 8.
            Configure the <application: timeout> with 8.
        """)
        #expect(found.contains { $0.message.contains("Cannot rebind variable 'application'") })
    }

    @Test("A lifecycle verb cannot rebind a user variable")
    func userVariableStillProtected() {
        let found = errors("""
            Create the <total> with 1.
            Start the <total> with <contract>.
        """)
        #expect(found.contains { $0.message.contains("Cannot rebind variable 'total'") })
    }
}
