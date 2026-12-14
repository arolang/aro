// ============================================================
// ActionBridge.swift
// ARORuntime - C-callable Action Interface
// ============================================================
//
// This file provides thin @_cdecl wrappers that delegate to
// ActionRunner.shared for unified action execution.
// All action logic lives in Actions/BuiltIn/*.swift

import Foundation
import AROParser

// MARK: - Descriptor Types for C Interop

/// C-compatible result descriptor (defined in C header)
/// struct AROResultDescriptor {
///     const char* base;
///     const char** specifiers;
///     int specifier_count;
/// };

/// C-compatible object descriptor (defined in C header)
/// struct AROObjectDescriptor {
///     const char* base;
///     int preposition;
///     const char** specifiers;
///     int specifier_count;
/// };

// MARK: - Helper Functions

// Note: AROCValue and AROCContextHandle are defined in RuntimeBridge.swift

/// Convert Sendable dictionary to JSON-compatible format for serialization
func convertDictToJSONCompatible(_ dict: [String: any Sendable]) -> [String: Any] {
    var result: [String: Any] = [:]
    for (key, value) in dict {
        result[key] = convertValueToJSON(value)
    }
    return result
}

private func convertValueToJSON(_ value: any Sendable) -> Any {
    switch value {
    case let s as String:
        return s
    case let n as Int:
        return n
    case let n as Double:
        return n
    case let n as Float:
        return n
    case let b as Bool:
        return b
    case let date as Date:
        return AROISO8601.string(from: date)
    case let dict as [String: any Sendable]:
        return convertDictToJSONCompatible(dict)
    case let arr as [any Sendable]:
        return arr.map { convertValueToJSON($0) }
    default:
        return String(describing: value)
    }
}

/// Convert C result descriptor to Swift ResultDescriptor
///
/// `asType` is NOT in the C struct — it has three fields and the LLVM type
/// mirrors them — so the statement's `as <Type>` annotation arrives as the
/// `_as_type_` modifier instead, and `asType:` reads it from the context
/// (GitLab #906). Without it `result.asType` was always `nil` in compiled
/// code, which made `ResultTypeCoercion` a guaranteed no-op there: `as Float`,
/// `as Integer` and `as Currency` all worked under `aro run` and did nothing
/// under `aro build`.
func toResultDescriptor(
    _ ptr: UnsafeRawPointer, asType: String? = nil
) -> ResultDescriptor {
    // Read raw C struct with proper alignment:
    // struct AROResultDescriptor {
    //     const char* base;        // offset 0, 8 bytes
    //     const char** specifiers; // offset 8, 8 bytes
    //     int specifier_count;     // offset 16, 4 bytes
    // };
    let basePtr = ptr.load(as: UnsafePointer<CChar>?.self)
    let base = basePtr.map { String(cString: $0) } ?? ""

    let specsPtr = ptr.load(fromByteOffset: 8, as: UnsafeMutablePointer<UnsafePointer<CChar>?>?.self)
    let specCount = ptr.load(fromByteOffset: 16, as: Int32.self)

    var specifiers: [String] = []
    if let specs = specsPtr {
        for i in 0..<Int(specCount) {
            if let spec = specs[i] {
                let specStr = String(cString: spec)
                specifiers.append(specStr)
            }
        }
    }

    let dummyLocation = SourceLocation(line: 0, column: 0, offset: 0)
    let dummySpan = SourceSpan(at: dummyLocation)
    return ResultDescriptor(
        base: base, specifiers: specifiers, span: dummySpan, asType: asType)
}

/// The statement's `as <Type>` annotation, from the `_as_type_` modifier the
/// code generator binds before the action call (GitLab #906).
func compiledAsType(_ context: ExecutionContext) -> String? {
    guard let value = context.resolveAny("_as_type_") as? String,
          !value.isEmpty else { return nil }
    return value
}

/// Convert C object descriptor to Swift ObjectDescriptor
func toObjectDescriptor(_ ptr: UnsafeRawPointer) -> ObjectDescriptor {
    // Read raw C struct with proper alignment:
    // struct AROObjectDescriptor {
    //     const char* base;        // offset 0, 8 bytes
    //     int preposition;         // offset 8, 4 bytes
    //     // 4 bytes padding for pointer alignment
    //     const char** specifiers; // offset 16, 8 bytes
    //     int specifier_count;     // offset 24, 4 bytes
    // };
    let basePtr = ptr.load(as: UnsafePointer<CChar>?.self)
    let base = basePtr.map { String(cString: $0) } ?? ""

    let prepInt = ptr.load(fromByteOffset: 8, as: Int32.self)
    let preposition = intToPreposition(Int(prepInt)) ?? .from

    // Account for padding: specifiers is at offset 16, not 12
    let specsPtr = ptr.load(fromByteOffset: 16, as: UnsafeMutablePointer<UnsafePointer<CChar>?>?.self)
    let specCount = ptr.load(fromByteOffset: 24, as: Int32.self)

    var specifiers: [String] = []
    if let specs = specsPtr {
        for i in 0..<Int(specCount) {
            if let spec = specs[i] {
                specifiers.append(String(cString: spec))
            }
        }
    }

    let dummyLocation = SourceLocation(line: 0, column: 0, offset: 0)
    let dummySpan = SourceSpan(at: dummyLocation)
    return ObjectDescriptor(preposition: preposition, base: base, specifiers: specifiers, span: dummySpan)
}

/// Convert integer to Preposition enum.
/// Codes must stay in sync with `LLVMTypeMapper.prepositionValue(_:)`
/// in AROCompiler so the LLVM-compiled binary and the interpreter
/// agree on the wire format for preposition tags.
func intToPreposition(_ value: Int) -> Preposition? {
    switch value {
    case 1: return .from
    case 2: return .for
    case 3: return .with
    case 4: return .to
    case 5: return .into
    case 6: return .via
    case 7: return .against
    case 8: return .on
    case 9: return .by
    case 10: return .at
    default: return nil
    }
}

/// Get context handle from opaque pointer
func getContext(_ contextPtr: UnsafeMutableRawPointer?) -> AROCContextHandle? {
    guard let ptr = contextPtr else { return nil }
    return Unmanaged<AROCContextHandle>.fromOpaque(ptr).takeUnretainedValue()
}

/// Box a value for return to C
func boxResult(_ value: any Sendable) -> UnsafeMutableRawPointer {
    let boxed = AROCValue(value: value)
    return UnsafeMutableRawPointer(Unmanaged.passRetained(boxed).toOpaque())
}

// MARK: - Unified Action Execution

/// Execute an action through ActionRunner
/// This is the single point of execution for all compiled actions
private func executeAction(
    verb: String,
    contextPtr: UnsafeMutableRawPointer?,
    resultPtr: UnsafeRawPointer?,
    objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    guard let ctxHandle = getContext(contextPtr),
          let result = resultPtr,
          let object = objectPtr else { return nil }

    // A read before this statement found a deferred action that failed and got
    // an empty value back (reads are total). Don't run the statement on that
    // value: report the failure as this statement's error, so the generated
    // per-statement check takes the error path (ARO-0088 §3, GitLab #960).
    // Without this check a compiled binary printed "Recent commits: 0" and
    // exited 0, because the failed Retrieve was only recorded and never
    // surfaced.
    if let runtime = ctxHandle.context as? RuntimeContext,
       let observed = runtime.takeDeferredFailure() {
        ctxHandle.context.setExecutionError(deferredFailureAsExecutionError(observed))
        return nil
    }

    let resultDesc = toResultDescriptor(
        result, asType: compiledAsType(ctxHandle.context))
    let objectDesc = toObjectDescriptor(object)

    // Deferred execution in compiled binaries (ARO-0088 §2, §7).
    //
    // The generated code stores this call's boxed return value and reads
    // bindings through the C accessors, both of which materialize an AROFuture
    // on access — so handing back a handle is transparent to the caller. The
    // per-statement error check can't see a failure that hasn't happened yet,
    // which is what `aro_context_drain_deferred` at feature-set exit is for.
    let canonicalVerb = ActionRunner.canonicalizeVerb(verb)
    if LazyActionPolicy.deferrable(canonicalVerb),
       let runtime = ctxHandle.context as? RuntimeContext {
        let scope = runtime.createStatementScope()
        // Take the modifiers now: they are cleared a few lines below, long
        // before a deferred action gets to read them.
        runtime.copyFrameworkVariables(to: scope)
        scope.markDeferredScope()

        let future = ActionRunner.shared.executeLazy(
            verb: verb,
            result: resultDesc,
            object: objectDesc,
            context: scope
        )
        runtime.registerPendingFuture(future)

        let semanticRole = ActionSemanticRole.classify(verb: verb)
        if semanticRole != .response && semanticRole != .export {
            // Same atomic placement as the interpreter: the action may already
            // have bound its own result (a wrapped lazy stream, a handle) and
            // that binding must win over the placeholder.
            runtime.bindDeferredPlaceholder(resultDesc.base, future: future)
        }

        runtime.unbind("_expression_")
        runtime.unbind("_literal_")
        return boxResult(future)
    }

    // Execute through ActionRunner with error handling
    let actionResult = ActionRunner.shared.executeSyncWithResult(
        verb: verb,
        result: resultDesc,
        object: objectDesc,
        context: ctxHandle.context
    )

    // A `Configure` statement marks its category, so a later read of an UNSET
    // setting answers nil instead of the happy-path error — configuration is
    // optional by definition (ARO-0035 §3.2, GitLab #506).
    //
    // `FeatureSetExecutor` did this for the interpreter and nothing did it
    // here, so a compiled binary never recorded that a setting was configured
    // and the optional read was unreachable in compiled code (GitLab #853).
    // The divergence is silent in the direction that matters: the interpreter
    // is the permissive one, so the program is developed and tested under
    // `aro run`, behaves correctly, and fails only after `aro build` — in
    // front of whoever the binary was shipped to.
    if actionResult.succeeded, ConfigureAction.handles(verb) {
        (ctxHandle.context as? RuntimeContext)?.markConfigured(resultDesc.base)
    }

    // Clear temporary expression/literal bindings after action execution
    // These are statement-scoped and should not persist to subsequent statements
    ctxHandle.context.unbind("_expression_")
    ctxHandle.context.unbind("_literal_")

    // If action failed, store error in context.
    //
    // Wrapped in an `AROError` carrying the statement, exactly as
    // `FeatureSetExecutor` does for the interpreter (GitLab #692). Storing the
    // bare message meant a compiled binary printed whatever Foundation said —
    //
    //   Runtime error: Error Domain=NSCocoaErrorDomain Code=642 "You can't
    //   save the file …" UserInfo={NSFilePath=…}
    //
    // where `aro run` printed
    //
    //   Runtime Error: Cannot write the _sink_ to the file: /nope/out.txt.
    //     Feature: … / Business Activity: … / Statement: …
    //
    // "The code is the error message" (ARO-0006) is a language promise, and
    // the compiled half was leaking a Swift type name and dropping the frame
    // that says which statement failed.
    if !actionResult.succeeded, let errorMsg = actionResult.error {
        // A `Throw` already carries ARO's own shape — the formatter
        // reconstructs `Cannot throw the <Type> for the <reason> when
        // <condition>` from it. Wrapping that would replace a message the
        // language composed with one composed from descriptors, losing the
        // guard clause. Everything else has no shape of its own and gets one.
        if parseThrowErrorMessage(errorMsg) != nil {
            ctxHandle.context.setExecutionError(ActionError.runtimeError(errorMsg))
        } else {
        ctxHandle.context.setExecutionError(
            ActionError.statementFailed(AROError.fromStatement(
                // Capitalised to match the interpreter, which renders the verb
                // as the statement wrote it; the bridge only has the canonical
                // lowercase form.
                verb: verb.prefix(1).uppercased() + verb.dropFirst(),
                result: resultDesc.fullName,
                preposition: objectDesc.preposition.rawValue,
                object: objectDesc.fullName,
                featureSet: ctxHandle.context.featureSetName,
                businessActivity: ctxHandle.context.businessActivity,
                // Only ARO's own curated hints (`AROError.curatedHint`), never
                // the raw message — that is whatever Foundation said, an
                // `NSCocoaErrorDomain` dump with a file URL in it, and
                // appending it is the leak GitLab #692 removed. The
                // interpreter applies the same allowlist, so an unresolvable
                // repository scope now explains itself in both modes.
                hint: actionResult.hint
            )))
        }
    }

    // GitLab #495: an immutable rebind the action attempted internally was
    // refused by `RuntimeContext.bindTyped` (previously a fatalError that
    // killed the compiled binary). Surface it as this statement's execution
    // error so the codegen'd error block reports it and the process survives.
    if actionResult.succeeded,
       let runtime = ctxHandle.context as? RuntimeContext,
       let violation = runtime.takeRebindViolation() {
        ctxHandle.context.setExecutionError(ActionError.statementFailed(violation))
    }

    // Special handling for Publish action in binary mode:
    // Store published variable in globalSymbols so it's accessible across feature sets
    if verb == "publish", actionResult.succeeded {
        let externalName = resultDesc.base
        let internalName = objectDesc.base
        if let value = ctxHandle.context.resolveAny(internalName) {
            let runtime = ctxHandle.runtime.runtime
            let businessActivity = ctxHandle.context.businessActivity
            let featureSetName = ctxHandle.context.featureSetName
            let executionId = ctxHandle.context.executionId

            // Store in globalSymbols asynchronously
            Task { @Sendable in
                let globalSymbols = await runtime.globalSymbols
                await globalSymbols.publish(
                    name: externalName,
                    value: value,
                    fromFeatureSet: featureSetName,
                    businessActivity: businessActivity,
                    executionId: executionId
                )
            }
        }
    }

    // Check semantic role - response/export actions don't bind their results
    let semanticRole = ActionSemanticRole.classify(verb: verb)
    let shouldBindResult = semanticRole != .response && semanticRole != .export

    // Bind the result, unbinding first if it already exists (for loop rebinding)
    // This allows variables to be updated in loop iterations
    if let value = actionResult.value {
        if shouldBindResult {
            // Skip rebind if the action already performed a bindLazy (e.g. StreamAction).
            // In that case the context holds AnyStreamingValue; overwriting with the raw
            // return value would lose the lazy-stream wrapper and break aro_runtime_is_stream.
            let alreadyBoundAsStream = ctxHandle.context.resolveAny(resultDesc.base) is AnyStreamingValue
            if !alreadyBoundAsStream {
                if ctxHandle.context.exists(resultDesc.base) {
                    ctxHandle.context.unbind(resultDesc.base)
                }
                // Store the result as an AROFuture so consumers exercise the
                // future-resolution path (resolveAny / resolve<T> auto-force).
                // Force-at-site verbs (Log, Return, branch consumers) bind the
                // raw value so their effects are observable at the call site.
                let canonicalVerb = ActionRunner.canonicalizeVerb(verb)
                if LazyActionPolicy.forceAtSite(canonicalVerb) {
                    ctxHandle.context.bind(resultDesc.base, value: value)
                } else {
                    let future = AROFuture(resolved: value, bindingName: resultDesc.base)
                    ctxHandle.context.bind(resultDesc.base, value: future)
                }
            }
        }
        return boxResult(value)
    }

    // Return empty string on failure
    let fallback = ""
    if shouldBindResult {
        if ctxHandle.context.exists(resultDesc.base) {
            ctxHandle.context.unbind(resultDesc.base)
        }
        ctxHandle.context.bind(resultDesc.base, value: fallback)
    }
    return boxResult(fallback)
}

// MARK: - REQUEST Actions

@_cdecl("aro_action_extract")
public func aro_action_extract(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "extract", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_fetch")
public func aro_action_fetch(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "fetch", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_retrieve")
public func aro_action_retrieve(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "retrieve", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_parse")
public func aro_action_parse(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "parse", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_parsehtml")
public func aro_action_parsehtml(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "parsehtml", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_read")
public func aro_action_read(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "read", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_request")
public func aro_action_request(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "request", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_probe")
public func aro_action_probe(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "probe", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_receive")
public func aro_action_receive(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "receive", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - OWN Actions

@_cdecl("aro_action_compute")
public func aro_action_compute(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "compute", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_validate")
public func aro_action_validate(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "validate", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_compare")
public func aro_action_compare(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "compare", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_transform")
public func aro_action_transform(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "transform", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_create")
public func aro_action_create(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "create", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_update")
public func aro_action_update(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "update", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_configure")
public func aro_action_configure(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "configure", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

/// The catalog and the bridge move together: `LLVMExternalDeclEmitter` emits an
/// extern per catalog verb, so a catalog entry without a shim does not link.
@_cdecl("aro_action_attach")
public func aro_action_attach(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "attach", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_accept")
public func aro_action_accept(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "accept", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_sleep")
public func aro_action_sleep(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "sleep", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - RESPONSE Actions

@_cdecl("aro_action_return")
public func aro_action_return(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "return", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_throw")
public func aro_action_throw(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "throw", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_emit")
public func aro_action_emit(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    // `Emit` hands the event over and continues; it does not wait for handlers
    // (ARO-0088 §7, GitLab #905). The waiting it used to do lives in `Deliver`.
    //
    // The comment here used to justify the waiting with a program that needed
    // it — a timeline emitting `PostReceived` and relying on each `Store`
    // handler having finished before it read the total. That program is
    // exactly what `Deliver` is for, and saying so in one verb is better than
    // every emitter paying for it.
    return executeAction(verb: "emit", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_deliver")
public func aro_action_deliver(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    // The awaited delivery (GitLab #905). Both verbs reach the same action
    // table as the interpreter, so neither mode can drift from the other
    // about which of the two waits.
    return executeAction(verb: "deliver", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_send")
public func aro_action_send(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "send", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_log")
public func aro_action_log(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "log", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_store")
public func aro_action_store(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "store", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_write")
public func aro_action_write(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "write", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_publish")
public func aro_action_publish(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "publish", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - SERVER Actions

@_cdecl("aro_action_start")
public func aro_action_start(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "start", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_listen")
public func aro_action_listen(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "listen", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_stop")
public func aro_action_stop(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "stop", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_broadcast")
public func aro_action_broadcast(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    guard let ctxHandle = getContext(contextPtr),
          let result = resultPtr else { return nil }

    let resultDesc = toResultDescriptor(result)

    // Get data to broadcast
    guard let data = ctxHandle.context.resolveAny(resultDesc.base) else {
        return nil
    }

    // Convert data to string for WebSocket / JSON-friendly format
    let dataString: String
    if let s = data as? String {
        dataString = s
    } else if let sendableDict = data as? [String: any Sendable] {
        // Convert to JSON
        let jsonCompatible = convertDictToJSONCompatible(sendableDict)
        if let jsonData = try? JSONSerialization.data(withJSONObject: jsonCompatible),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            dataString = jsonString
        } else {
            dataString = String(describing: data)
        }
    } else {
        dataString = String(describing: data)
    }

    // Check if target is WebSocket
    let objectDesc = objectPtr != nil ? toObjectDescriptor(objectPtr!) : nil
    let objectBase = (objectDesc?.base ?? "").lowercased()

    if objectBase.contains("websocket") || objectBase == "ws" {
        // Broadcast via WebSocket - emit event to EventBus
        EventBus.shared.publish(WebSocketBroadcastRequestedEvent(message: dataString))
        return boxResult(BroadcastResult(success: true, clientCount: 0))
    }

    // Fallback to native socket broadcast
    let dataToSend = dataString.data(using: .utf8) ?? Data()
    let count = dataToSend.withUnsafeBytes { buffer -> Int32 in
        guard let ptr = buffer.baseAddress else { return -1 }
        return aro_native_socket_broadcast(ptr.assumingMemoryBound(to: UInt8.self), dataToSend.count)
    }

    let broadcastResult = BroadcastResult(success: count >= 0, clientCount: Int(count))
    return boxResult(broadcastResult)
}

@_cdecl("aro_action_connect")
public func aro_action_connect(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "connect", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_keepalive")
public func aro_action_keepalive(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    guard let ctxHandle = getContext(contextPtr),
          let result = resultPtr else { return nil }

    let resultDesc = toResultDescriptor(result)

    // Set up signal handling
    KeepaliveSignalHandler.shared.setup()

    // Enter wait state
    ctxHandle.context.enterWaitState()

    // Emit event
    ctxHandle.context.emit(WaitStateEnteredEvent())

    // Busy for the shutdown drain while waiting, as in the interpreter's
    // WaitForEventsAction (GitLab #956): a Keepalive inside an event handler
    // is blocking on purpose, and the drain abandoned it as a stall.
    RuntimeProgress.beginBusy()
    defer { RuntimeProgress.endBusy() }

    if EventBus.shared.hasActiveEventSourcesSync() {
        // Long-running service mode (HTTP server, file monitor, socket):
        // wait for explicit shutdown signal only (SIGINT/SIGTERM)
        ShutdownCoordinator.shared.waitForShutdownSync()
    } else {
        // Batch processor mode (crawler, etc.):
        // monitor event bus for sustained idle state, then auto-exit
        Thread.sleep(forTimeInterval: 0.5) // initial delay for events to start

        var consecutiveIdleChecks = 0
        let idleThreshold = 20 // 20 × 100ms = 2 seconds of idle

        while !ShutdownCoordinator.shared.isShuttingDownNow {
            // Process events via RunLoop
            _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))

            let pendingCount = EventBus.shared.getPendingHandlerCountSync()
            if pendingCount == 0 {
                consecutiveIdleChecks += 1
                if consecutiveIdleChecks >= idleThreshold {
                    ShutdownCoordinator.shared.signalShutdown()
                    break
                }
            } else {
                consecutiveIdleChecks = 0
            }
        }
    }

    // Return result
    let waitResult = WaitResult(completed: true, reason: "shutdown")
    ctxHandle.context.bind(resultDesc.base, value: waitResult)
    return boxResult(waitResult)
}

// MARK: - External Service Actions

@_cdecl("aro_action_call")
public func aro_action_call(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "call", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - Data Pipeline Actions (ARO-0018)

@_cdecl("aro_action_filter")
public func aro_action_filter(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "filter", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_reduce")
public func aro_action_reduce(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "reduce", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_map")
public func aro_action_map(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "map", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_group")
public func aro_action_group(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "group", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - Sort Actions

@_cdecl("aro_action_sort")
public func aro_action_sort(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "sort", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_order")
public func aro_action_order(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "order", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_arrange")
public func aro_action_arrange(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "arrange", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - System Exec Action (ARO-0010)

@_cdecl("aro_action_exec")
public func aro_action_exec(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "exec", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_shell")
public func aro_action_shell(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "shell", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - Repository Actions

@_cdecl("aro_action_delete")
public func aro_action_delete(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "delete", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_merge")
public func aro_action_merge(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "merge", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_combine")
public func aro_action_combine(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "combine", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_join")
public func aro_action_join(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "join", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_close")
public func aro_action_close(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "close", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - File Operations (ARO-0036)

@_cdecl("aro_action_list")
public func aro_action_list(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "list", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_stat")
public func aro_action_stat(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "stat", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_exists")
public func aro_action_exists(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "exists", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_createdirectory")
public func aro_action_createdirectory(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "createdirectory", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_make")
public func aro_action_make(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "make", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

/// `Touch the <marker> for the <file: "./stamp">.` in a compiled binary
/// (ARO-0036 §3.4, GitLab #679, #861).
///
/// `touch`, `mkdir` and `rename` are documented aliases of `make`, `make` and
/// `move` — `ActionCatalog` lists all three and `FileActions` implements them —
/// but no bridge export existed. `LLVMCodeGenerator` therefore emitted a call
/// to a symbol that was not there, and a valid program became a **linker
/// error** with no ARO-level diagnostic, while `aro run` worked:
///
///     Undefined symbols for architecture arm64:
///       "_aro_action_touch", referenced from: _aro_fs_application_start_entry
///
/// Nothing caught it because the interpreter never asks. GitLab #336 tied the
/// code generator to the catalog; nothing tied the catalog to these exports.
/// `ActionBridgeCoverageTests` does that now.
@_cdecl("aro_action_touch")
public func aro_action_touch(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "touch", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_mkdir")
public func aro_action_mkdir(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "mkdir", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_rename")
public func aro_action_rename(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "rename", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_copy")
public func aro_action_copy(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "copy", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_move")
public func aro_action_move(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "move", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_append")
public func aro_action_append(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "append", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - String Actions (ARO-0037)

@_cdecl("aro_action_split")
public func aro_action_split(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "split", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - Notification Actions

@_cdecl("aro_action_notify")
public func aro_action_notify(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "notify", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_alert")
public func aro_action_alert(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "alert", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_signal")
public func aro_action_signal(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "signal", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - Terminal UI Actions

@_cdecl("aro_action_render")
public func aro_action_render(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "render", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_clear")
public func aro_action_clear(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "clear", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_show")
public func aro_action_show(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "show", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - Streaming Actions

@_cdecl("aro_action_stream")
public func aro_action_stream(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "stream", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

@_cdecl("aro_action_subscribe")
public func aro_action_subscribe(
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    return executeAction(verb: "subscribe", contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}

// MARK: - Dynamic Plugin Actions

/// Execute a dynamic action by verb name
/// This is used for plugin-provided custom actions that aren't known at compile time
@_cdecl("aro_action_dynamic")
public func aro_action_dynamic(
    _ verbPtr: UnsafePointer<CChar>?,
    _ contextPtr: UnsafeMutableRawPointer?,
    _ resultPtr: UnsafeRawPointer?,
    _ objectPtr: UnsafeRawPointer?
) -> UnsafeMutableRawPointer? {
    guard let verbPtr = verbPtr else { return nil }
    let verb = String(cString: verbPtr)
    return executeAction(verb: verb, contextPtr: contextPtr, resultPtr: resultPtr, objectPtr: objectPtr)
}
