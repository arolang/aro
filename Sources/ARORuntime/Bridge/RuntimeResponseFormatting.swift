// ============================================================
// RuntimeResponseFormatting.swift
// ARORuntime - C-callable response/error formatting for compiled binaries
// ============================================================
//
// Owns the C-ABI bridge for surfacing a context's outcome to the CLI:
// printing the response, checking for an execution error, and printing the
// error in interpreter-compatible form (plus the throw-message parser helper).
// Extracted from RuntimeBridge.swift (issue #313) — pure move, no behaviour change.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import AROParser

/// Print the response from the context (for compiled binaries)
/// - Parameter contextPtr: Context handle
@_cdecl("aro_context_print_response")
public func aro_context_print_response(_ contextPtr: UnsafeMutableRawPointer?) {
    guard let ptr = contextPtr else { return }

    let contextHandle = Unmanaged<AROCContextHandle>.fromOpaque(ptr).takeUnretainedValue()

    // A feature set that failed has no response to report, even if a
    // `Return` ran before the failure surfaced. A deferred action that failed
    // is drained at exit, after `Return` has set `[OK] startup`. Printing it
    // under the error made a failed start look finished, which `aro run`
    // never does (GitLab #963).
    if contextHandle.context.hasExecutionError() { return }

    if let response = contextHandle.context.getResponse() {
        // Don't print lifecycle exit response (e.g., "Return ... for the <application>")
        if response.reason != "application" {
            // Use human-readable format for CLI output
            print(response.format(for: .human))
        }
    }
}

/// Check if the context has an execution error
/// - Parameter contextPtr: Context handle
/// - Returns: 1 if there's an error, 0 otherwise
@_cdecl("aro_context_has_error")
public func aro_context_has_error(_ contextPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard let ptr = contextPtr else { return 0 }

    let contextHandle = Unmanaged<AROCContextHandle>.fromOpaque(ptr).takeUnretainedValue()
    return contextHandle.context.hasExecutionError() ? 1 : 0
}

/// Force every deferred action still outstanding on this context (ARO-0088 §3).
///
/// Emitted by the code generator at each feature set's exit, before the result
/// is loaded. Deferred work that nobody read must still run — and if it failed,
/// the failure has to reach the context's error slot here, because the
/// per-statement `aro_context_has_error` check ran while the action was still
/// in flight and saw nothing.
/// - Parameter contextPtr: Context handle
@_cdecl("aro_context_drain_deferred")
public func aro_context_drain_deferred(_ contextPtr: UnsafeMutableRawPointer?) {
    guard let ptr = contextPtr else { return }

    let contextHandle = Unmanaged<AROCContextHandle>.fromOpaque(ptr).takeUnretainedValue()
    guard let runtime = contextHandle.context as? RuntimeContext else { return }

    let drainError = runtime.drainPendingFutures()
    if let observed = runtime.takeDeferredFailure() {
        runtime.setExecutionError(deferredFailureAsExecutionError(observed))
    } else if let drainError {
        runtime.setExecutionError(deferredFailureAsExecutionError(drainError))
    } else if let violation = runtime.takeRebindViolation() {
        // GitLab #495: an immutable rebind `bindTyped` refused during a
        // deferred action or event-driven bind — no per-statement check saw
        // it, so feature-set exit reports it, same as the interpreter.
        runtime.setExecutionError(ActionError.statementFailed(violation))
    }
}

/// A deferred action's failure, as the error a compiled statement reports.
///
/// A deferred future fails with whatever the action threw, which in a compiled
/// binary is often a bare Swift error. `aro_context_print_error` prints those
/// with `localizedDescription`, so a failed git `Retrieve` read "The operation
/// couldn't be completed. (ARORuntime.GitServiceError error 0.)" where the
/// stderr line one above it said "Not a Git repository: …" (GitLab #960).
/// ARO's own error types keep their shape; anything else is reported by its
/// description.
func deferredFailureAsExecutionError(_ error: Error) -> Error {
    if error is AROError || error is ActionError { return error }
    return ActionError.runtimeError(String(describing: error))
}

/// Print the execution error from the context (for compiled binaries)
/// - Parameter contextPtr: Context handle
@_cdecl("aro_context_print_error")
public func aro_context_print_error(_ contextPtr: UnsafeMutableRawPointer?) {
    guard let ptr = contextPtr else { return }

    // A test-harness binary (`aro test --compiled`, GitLab #694) reports every
    // outcome through `TestReporter`, which reads the same error off the context
    // a moment later. Printing it here too would put a bare `Runtime error: …`
    // above every `FAIL` line and make the two modes' output impossible to
    // compare — which is the whole purpose of the compiled mode.
    if CompiledTestHarness.isActive { return }

    let contextHandle = Unmanaged<AROCContextHandle>.fromOpaque(ptr).takeUnretainedValue()

    if let error = contextHandle.context.getExecutionError() {
        // Format error message similar to interpreter
        if let actionError = error as? ActionError {
            switch actionError {
            case .thrown(let type, let reason, _):
                // Match interpreter format: "Runtime error: Runtime Error: Cannot throw the <Type> for the <reason> when <condition>."
                print("Runtime error: Runtime Error: Cannot throw the \(type) for the \(reason) when <condition>.")
            case .runtimeError(let message):
                // The error message might be from ActionError.thrown that was stringified
                // Format: "<type> in <context>: <reason>"
                // We need to convert it to: "Runtime Error: Cannot throw the <type> for the <reason> when <condition>."
                if let match = parseThrowErrorMessage(message) {
                    print("Runtime error: Runtime Error: Cannot throw the \(match.type) for the \(match.reason) when <condition>.")
                } else {
                    print("Runtime error: \(message)")
                }
            case .statementFailed(let aroError):
                // The interpreter's own rendering — feature set, business
                // activity, statement and trace (GitLab #692). `AROError`
                // already knows how to print itself; the compiled path just
                // has to stop paraphrasing.
                print("Runtime error: \(aroError.description)")
            default:
                print("Runtime error: \(error.localizedDescription)")
            }
        } else {
            print("Runtime error: \(error.localizedDescription)")
        }
    }
}

/// Parse a throw error message in format "<type> in <context>: <reason>"
/// Returns the type and reason components, or nil if format doesn't match
func parseThrowErrorMessage(_ message: String) -> (type: String, reason: String)? {
    // Pattern: "<type> in <context>: <reason>"
    // Example: "InputError in Application-Start: negative-value"
    guard let inRange = message.range(of: " in "),
          let colonRange = message.range(of: ": ", range: inRange.upperBound..<message.endIndex) else {
        return nil
    }

    let type = String(message[..<inRange.lowerBound])
    let reason = String(message[colonRange.upperBound...])

    return (type: type, reason: reason)
}
