// ============================================================
// FeatureSetExecutor.swift
// ARO Runtime - Feature Set Executor
// ============================================================
//
// ARO-0011: Data-Flow Driven Execution
// ------------------------------------
// The executor supports two modes:
// 1. Sequential (default): Statements execute one after another
// 2. Optimized: I/O operations run in parallel based on data dependencies
//
// The optimized mode maintains sequential semantics from the programmer's
// perspective while overlapping I/O operations under the hood.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import AROParser

/// Executes a single feature set
///
/// The FeatureSetExecutor processes statements within a feature set,
/// managing variable bindings and action execution.
///
/// Statements execute sequentially by source order, but action results
/// are produced lazily under the lazy-handle model (issue #55): each
/// non-effectful action returns an AROFuture that the next consumer
/// transparently forces. This subsumes the older `enableParallelIO`
/// data-flow scheduler — independent I/O calls overlap automatically
/// when their futures are forced by downstream consumers, with no need
/// for a separate DAG-builder.
public final class FeatureSetExecutor: Sendable {

    /// What `<terminal>` binds to when no `TerminalService` is registered.
    private static let defaultTerminalCapabilities: [String: any Sendable] = [
        "rows": 24, "columns": 80, "width": 80, "height": 24,
        "supports_color": false, "supports_true_color": false,
        "is_tty": false, "encoding": "UTF-8"
    ]

    /// The same dictionary derived from a live `TerminalService`, computed on
    /// first use and kept (GitLab #703). `TerminalService.detectCapabilities`
    /// already memoizes, so the answer cannot change under us.
    private static let terminalCapabilities = AsyncOnce<[String: any Sendable]>()

    /// Compute-once box for an async value.
    ///
    /// Two feature sets starting at the same moment may both compute; the
    /// first stored answer wins and both see it. That is fine here — the
    /// computation is idempotent and the alternative, a lock held across an
    /// `await`, is not.
    final class AsyncOnce<Value: Sendable>: @unchecked Sendable {
        private let lock = AROLock()
        private var stored: Value?

        private func read() -> Value? {
            lock.withLock { stored }
        }

        private func write(_ value: Value) -> Value {
            lock.withLock {
                if let raced = stored { return raced }
                stored = value
                return value
            }
        }

        func value(_ compute: () async throws -> Value) async rethrows -> Value {
            if let cached = read() { return cached }
            return write(try await compute())
        }
    }
    // MARK: - Properties

    private let actionRegistry: ActionRegistry
    private let eventBus: EventBus
    private let globalSymbols: GlobalSymbolStorage
    private let expressionEvaluator: ExpressionEvaluator

    // Cached VerbSets — copied once at init to avoid repeated static-property indirection
    private let testVerbs: Set<String>
    private let requestVerbs: Set<String>
    private let updateVerbs: Set<String>
    private let createVerbs: Set<String>
    private let mergeVerbs: Set<String>
    private let computeVerbs: Set<String>
    private let transformVerbs: Set<String>
    private let extractVerbs: Set<String>
    private let queryVerbs: Set<String>
    private let deleteVerbs: Set<String>
    private let responseVerbs: Set<String>
    private let serverVerbs: Set<String>

    // MARK: - Initialization

    public init(
        actionRegistry: ActionRegistry,
        eventBus: EventBus,
        globalSymbols: GlobalSymbolStorage
    ) {
        self.actionRegistry = actionRegistry
        self.eventBus = eventBus
        self.globalSymbols = globalSymbols
        self.expressionEvaluator = ExpressionEvaluator()
        self.testVerbs = VerbSets.testVerbs
        self.requestVerbs = VerbSets.requestVerbs
        self.updateVerbs = VerbSets.updateVerbs
        self.createVerbs = VerbSets.createVerbs
        self.mergeVerbs = VerbSets.mergeVerbs
        self.computeVerbs = VerbSets.computeVerbs
        self.transformVerbs = VerbSets.transformVerbs
        self.extractVerbs = VerbSets.extractVerbs
        self.queryVerbs = VerbSets.queryVerbs
        self.deleteVerbs = VerbSets.deleteVerbs
        self.responseVerbs = VerbSets.responseVerbs
        self.serverVerbs = VerbSets.serverVerbs
    }

    // MARK: - Execution

    /// Execute an analyzed feature set
    /// - Parameters:
    ///   - analyzedFeatureSet: The feature set to execute
    ///   - context: The execution context
    /// - Returns: The response from the feature set
    public func execute(
        _ analyzedFeatureSet: AnalyzedFeatureSet,
        context: ExecutionContext
    ) async throws -> Response {
        // The application concurrency ceiling (ARO-0088 §10a, GitLab #862).
        // One choke point, so every triggered feature set is counted — an HTTP
        // request, an event handler, a file change — and not just the loop that
        // `with <concurrency: N>` happens to bound. A no-op unless a ceiling is
        // configured, and a no-op for a feature set already running inside one.
        try await ApplicationLimits.withSlot {
            try await self.executeGated(analyzedFeatureSet, context: context)
        }
    }

    private func executeGated(
        _ analyzedFeatureSet: AnalyzedFeatureSet,
        context: ExecutionContext
    ) async throws -> Response {
        let featureSet = analyzedFeatureSet.featureSet
        let startTime = Date()

        // Determine whether this is an application-lifecycle feature set.
        // Symbols published by Application-Start and Application-End must persist
        // for the entire process lifetime and are therefore excluded from eviction.
        let isLifecycleFeatureSet = featureSet.name == "Application-Start"
            || featureSet.name.hasPrefix("Application-End")

        // Emit start event
        eventBus.publish(FeatureSetStartedEvent(
            featureSetName: featureSet.name,
            businessActivity: featureSet.businessActivity,
            executionId: context.executionId
        ))

        // Bind external dependencies from global symbols in a
        // single actor hop instead of three per dependency
        // (`isAccessDenied`, `businessActivity`, `resolveAny`).
        // For a feature set with N published-symbol dependencies
        // this saves 2N actor turns of overhead (#332).
        //
        // A lifecycle handler resolves without the business-activity check
        // (GitLab #629). `Publish as` scopes a symbol to its activity, and
        // `Application-End`'s activity is `Success` or `Error` — which differs
        // from every other feature set's by construction. So a shutdown
        // handler could never read anything Application-Start published, and
        // the documented "graceful shutdown reads startup state" pattern was
        // unreachable rather than merely awkward. Passing an empty activity
        // uses the existing "no scope to violate" path rather than inventing
        // a second rule.
        let resolutions = await globalSymbols.resolveDependencies(
            analyzedFeatureSet.dependencies,
            forBusinessActivity: isLifecycleFeatureSet ? "" : context.businessActivity
        )
        for resolution in resolutions {
            switch resolution {
            case .resolved(let name, let value):
                context.bind(name, value: value)
            case .denied(let name, let sourceActivity):
                throw ActionError.scopeViolation(
                    variable: name,
                    sourceActivity: sourceActivity,
                    accessedFrom: context.businessActivity
                )
            case .notFound:
                continue
            }
        }

        // Also eagerly bind all other published variables for this business activity
        // This handles cases where semantic analyzer misses dependencies in map literals.
        //
        // Indexed by activity rather than scanned (GitLab #703): this ran on
        // every HTTP request, event and observer invocation, and walked every
        // published symbol in the application to find the handful that belong
        // to this activity.
        //
        // The already-bound test goes through `resolveAnyRaw` where the
        // context allows it, for a reason beyond cost: `resolveAny` *forces* a
        // pending future when a parent holds one, so asking "is this name
        // taken?" could block on I/O that nothing in this feature set had
        // asked for.
        for (name, value) in await globalSymbols.symbols(
            forBusinessActivity: context.businessActivity
        ) {
            if let runtime = context as? RuntimeContext {
                if runtime.resolveAnyRaw(name) != nil { continue }
            } else if context.resolveAny(name) != nil {
                continue
            }
            context.bind(name, value: value)
        }

        // Bind terminal capabilities dict so ARO code can use <terminal: columns> etc.
        //
        // Built once, not per execution (GitLab #703). `detectCapabilities()`
        // memoizes its answer, so the eight-key dictionary derived from it was
        // the same object's worth of work on every HTTP request, event and
        // observer invocation, plus an actor hop to ask for a cached value.
        if let terminalService = context.service(TerminalService.self) {
            let terminalDict = try await Self.terminalCapabilities.value {
                let caps = await terminalService.detectCapabilities()
                return [
                    "rows": caps.rows, "columns": caps.columns,
                    "width": caps.columns, "height": caps.rows,
                    "supports_color": caps.supportsColor,
                    "supports_true_color": caps.supportsTrueColor,
                    "is_tty": caps.isTTY, "encoding": caps.encoding
                ]
            }
            context.bind("terminal", value: terminalDict, allowRebind: true)
        } else {
            context.bind("terminal", value: Self.defaultTerminalCapabilities, allowRebind: true)
        }

        // Execute statements sequentially by source order. Independent I/O
        // overlaps automatically: non-effectful actions return AROFutures
        // that the next consumer forces, so the runtime parallelises at
        // the action level without a separate scheduler.
        do {
            // A frame with a tail-call slot is a user-defined action being run
            // by `UserDefinedActionHost`'s trampoline. When the statement in
            // tail position dispatches, it parks the next call instead of
            // nesting one, and this loop stops so the host can reuse the frame
            // (ARO-0081, GitLab #473).
            let frame = context as? RuntimeContext
            let tailCallIndex = frame?.enclosingTailCallSlot == nil
                ? nil
                : TailCallAnalysis.tailCallStatementIndex(of: featureSet)

            for (index, statement) in featureSet.statements.enumerated() {
                if index == tailCallIndex {
                    frame?.setExecutingTailCallStatement(true)
                }
                defer { frame?.setExecutingTailCallStatement(false) }

                try await executeStatement(statement, context: context)

                // A parked tail call replaces both the rest of this frame and
                // the frame itself — there is nothing left to run here.
                if frame?.enclosingTailCallSlot?.isParked == true {
                    break
                }

                // Check if we have a response (Return was called)
                if context.getResponse() != nil {
                    break
                }
            }

            // Feature-set exit is a force point (ARO-0088 §3). Without it a
            // deferred action nobody read would be cancelled when its handle is
            // released, so a failing statement could leave no trace at all.
            try await drainDeferredResults(context: context)

            // Check for response (either from sequential or scheduled execution)
            if let response = context.getResponse() {
                let duration = Date().timeIntervalSince(startTime) * 1000

                eventBus.publish(FeatureSetCompletedEvent(
                    featureSetName: featureSet.name,
                    businessActivity: featureSet.businessActivity,
                    executionId: context.executionId,
                    success: true,
                    durationMs: duration
                ))

                if !isLifecycleFeatureSet {
                    await globalSymbols.evict(executionId: context.executionId)
                }

                return response
            }

            // No explicit return - create default response
            let duration = Date().timeIntervalSince(startTime) * 1000

            eventBus.publish(FeatureSetCompletedEvent(
                featureSetName: featureSet.name,
                businessActivity: featureSet.businessActivity,
                executionId: context.executionId,
                success: true,
                durationMs: duration
            ))

            if !isLifecycleFeatureSet {
                await globalSymbols.evict(executionId: context.executionId)
            }

            return Response.ok()

        } catch {
            let duration = Date().timeIntervalSince(startTime) * 1000

            eventBus.publish(FeatureSetCompletedEvent(
                featureSetName: featureSet.name,
                businessActivity: featureSet.businessActivity,
                executionId: context.executionId,
                success: false,
                durationMs: duration
            ))

            if !isLifecycleFeatureSet {
                await globalSymbols.evict(executionId: context.executionId)
            }

            throw error
        }
    }

    // MARK: - Trace Replay (#447 — time-travel branch & edit)

    /// One recorded step of a replay: the statement's source line + verb and
    /// the symbol snapshot captured just before it ran.
    public struct ReplayStep: Sendable {
        public let index: Int          // statement index within the feature set
        public let line: Int
        public let verb: String
        public let symbols: [SymbolSnapshot]
        public init(index: Int, line: Int, verb: String, symbols: [SymbolSnapshot]) {
            self.index = index; self.line = line; self.verb = verb; self.symbols = symbols
        }
    }

    public struct ReplayResult: Sendable {
        public let steps: [ReplayStep]
        public let responseSummary: String?
        public let error: String?
    }

    /// Re-run a feature set's statements from `startIndex` onward against a
    /// pre-seeded context, capturing a per-statement symbol snapshot. Powers
    /// SOLARO's time-travel "branch & edit" (#447): seed the context with a
    /// recorded tick's state (one value mutated), replay downstream, and diff
    /// the forked trace against the original.
    ///
    /// Unlike `execute`, this skips dependency/global binding — the caller owns
    /// the seeded state — emits no lifecycle events, and evicts nothing. It is
    /// deliberately side-effect-bearing at the action level (a replayed Store
    /// still writes to its repository), so callers that want an isolated sandbox
    /// should pass a context backed by throwaway storage.
    public func replayTrace(
        _ analyzedFeatureSet: AnalyzedFeatureSet,
        seededContext context: ExecutionContext,
        from startIndex: Int
    ) async -> ReplayResult {
        let statements = analyzedFeatureSet.featureSet.statements
        let start = max(0, min(startIndex, statements.count))
        var steps: [ReplayStep] = []
        func snapshotStep(index: Int, line: Int, verb: String) async {
            let symbols = await Self.snapshotSymbols(from: context)
            steps.append(ReplayStep(index: index, line: line, verb: verb, symbols: symbols))
        }
        do {
            for i in start..<statements.count {
                let stmt = statements[i]
                let verb = (stmt as? AROStatement)?.action.verb ?? String(describing: type(of: stmt))
                await snapshotStep(index: i, line: stmt.span.start.line, verb: verb)
                try await executeStatement(stmt, context: context)
                if context.getResponse() != nil { break }
            }
            // Post-state snapshot after the last executed statement.
            await snapshotStep(index: statements.count, line: -1, verb: "(end)")
            let resp = context.getResponse()
            let summary = resp.map { "\($0.status): \($0.reason)" }
            return ReplayResult(steps: steps, responseSummary: summary, error: nil)
        } catch {
            await snapshotStep(index: statements.count, line: -1, verb: "(error)")
            return ReplayResult(steps: steps, responseSummary: nil, error: String(describing: error))
        }
    }

    // MARK: - Statement Execution

    private func executeStatement(
        _ statement: Statement,
        context: ExecutionContext
    ) async throws {
        // Issue #229 Phase 1: statement-boundary debug hook.
        // Cheap fast-path: TaskLocal pointer load + nil check when no
        // debugger is attached.
        if let controller = Debug.controller {
            let symbols = await Self.snapshotSymbols(from: context)
            try await controller.checkpoint(
                statement: statement,
                featureSetName: context.featureSetName,
                businessActivity: context.businessActivity,
                sourceFile: Debug.sourceFile(forFeatureSet: context.featureSetName),
                symbols: symbols,
                context: context
            )
        }

        do {
            if let aroStatement = statement as? AROStatement {
                try await executeAROStatement(aroStatement, context: context)
            } else if let publishStatement = statement as? PublishStatement {
                try await executePublishStatement(publishStatement, context: context)
            } else if let matchStatement = statement as? MatchStatement {
                try await executeMatchStatement(matchStatement, context: context)
            } else if let whenStatement = statement as? WhenStatement {
                try await executeWhenStatement(whenStatement, context: context)
            } else if let requireStatement = statement as? RequireStatement {
                try await executeRequireStatement(requireStatement, context: context)
            } else if let forEachLoop = statement as? ForEachLoop {
                try await executeForEachLoop(forEachLoop, context: context)
            } else if let whileLoop = statement as? WhileLoop {
                try await executeWhileLoop(whileLoop, context: context)
            } else if statement is BreakStatement {
                throw BreakSignal()
            } else if let rangeLoop = statement as? RangeLoop {
                try await executeRangeLoop(rangeLoop, context: context)
            } else if let pipelineStatement = statement as? PipelineStatement {
                try await executePipelineStatement(pipelineStatement, context: context)
            }

            // GitLab #495: `executeAROStatement` attributes a refused rebind
            // to its own statement; this catches the ones the statement forms
            // above don't check themselves (Publish, loop result bindings).
            try throwRefusedRebind(context: context)
        } catch let observed as ObservedDeferredFailure {
            // A read found a deferred action that had failed (GitLab #960).
            // Pause once, at the statement that created the future rather
            // than the one that read it, and rethrow the failure itself — the
            // wrapper exists only to carry that line here.
            await fireErrorCheckpoint(
                error: observed.underlying,
                context: context,
                line: observed.line
            )
            throw observed.underlying
        } catch {
            // Issue #229 / SOLARO error border (#?). The runtime
            // declares `errorCheckpoint` on `DebugController` so a
            // frontend can paint the failing statement red, but no
            // call site ever fired it — SOLARO's `.errorAny`
            // breakpoint was effectively dead. Fire it here so the
            // frontend learns about the failure with the most-recent
            // statement's source position still on its lookback. The
            // hook is gated on the breakpoint being installed, so
            // headless `aro run` pays only the TaskLocal load.
            //
            // BreakSignal isn't a real error — it's the control-flow
            // signal for `break inner` etc. — so we skip it.
            if !(error is BreakSignal),
               let controller = Debug.controller {
                // Pass the failing statement's line directly — the
                // frontend's lookback only sees lines from
                // checkpoints that actually called `didPause`, and a
                // .continue / sampled run skips most of them.
                let span = statement.span
                let resolvedSourceFile = Debug.sourceFile(forFeatureSet: context.featureSetName)
                let basename = resolvedSourceFile.isEmpty
                    ? "" : URL(fileURLWithPath: resolvedSourceFile).lastPathComponent
                await controller.errorCheckpoint(
                    message: "\(error)",
                    featureSetName: context.featureSetName,
                    businessActivity: context.businessActivity,
                    line: span.start.line,
                    file: basename
                )
            }
            throw error
        }
    }

    /// Fire `.errorAny` for a failure, if a debugger is attached.
    ///
    /// Shared by the statement catch and the deferred-failure drain so both
    /// kinds of failure reach the same breakpoint (GitLab #561). `BreakSignal`
    /// is control flow for `break inner`, not an error, and never fires.
    private func fireErrorCheckpoint(
        error: Error,
        context: ExecutionContext,
        line: Int?
    ) async {
        guard !(error is BreakSignal), let controller = Debug.controller else { return }
        let resolved = Debug.currentSourceFile
        let basename = resolved.isEmpty
            ? "" : URL(fileURLWithPath: resolved).lastPathComponent
        await controller.errorCheckpoint(
            message: "\(error)",
            featureSetName: context.featureSetName,
            businessActivity: context.businessActivity,
            line: line ?? 0,
            file: basename
        )
    }

    /// Build a `SymbolSnapshot` array from the visible bindings on a
    /// context. Values are previewed with truncation so the TUI / DAP
    /// frontend can print them safely. Internal underscore-prefixed
    /// bookkeeping bindings are filtered out — they are noise to a
    /// debugger user.
    private static func snapshotSymbols(from context: ExecutionContext) async -> [SymbolSnapshot] {
        var out: [SymbolSnapshot] = []
        var emittedRepoNames = Set<String>()
        let names = context.variableNames.filter { !$0.hasPrefix("_") }
        for name in names.sorted() {
            let typed = context.resolveTyped(name)
            let typeName = typed.map { "\($0.type)" } ?? "?"
            let preview: String
            if let raw = context.resolveAny(name) {
                preview = Self.previewValue(raw, maxLength: 80)
            } else {
                preview = "nil"
            }
            let records: [[String: String]]? = await Self.snapshotRecords(
                forSymbol: name, context: context
            )
            if records != nil { emittedRepoNames.insert(name) }
            out.append(SymbolSnapshot(
                name: name,
                typeName: typeName,
                valuePreview: preview,
                records: records
            ))
        }
        // Repositories are global state, not symbol-table entries —
        // a feature set that only writes to (or never references)
        // a repo won't have it in `context.variableNames`. To keep
        // SOLARO's repository cards live regardless of which feature
        // set fired the checkpoint, walk every known repo and emit
        // a synthetic snapshot for any we haven't already covered
        // via the symbol-table path above (#284 step 3).
        // Prefer the context-scoped storage override when one is
        // registered (mirrors how Store/Retrieve actions resolve it
        // — without that fallback, a test that swaps in a custom
        // storage would see the canvas reading from the wrong one).
        let storage = context.service(RepositoryStorageService.self)
            ?? context.container.repositoryStorage
        let knownRepos = await storage.knownRepositoryNames()
        for repoName in knownRepos where !emittedRepoNames.contains(repoName) {
            let rows = await storage.retrieve(
                from: repoName,
                businessActivity: context.businessActivity
            )
            let projected = rows.map { Self.flattenRow($0) }
            out.append(SymbolSnapshot(
                name: repoName,
                typeName: "Repository",
                valuePreview: "\(projected.count) row\(projected.count == 1 ? "" : "s")",
                records: projected
            ))
        }
        return out
    }

    private static func previewValue(_ value: any Sendable, maxLength: Int) -> String {
        let s = String(describing: value)
        if s.count <= maxLength { return s }
        let idx = s.index(s.startIndex, offsetBy: maxLength)
        return String(s[..<idx]) + "…"
    }

    /// Snapshot the current contents of a repository for symbols
    /// whose name ends in `-repository` / `-repo` / `-store`. Rows
    /// are flattened to `[String: String]` so the wire format stays
    /// flat-strings (see `DebugEventLog.swift` and SOLARO's repo
    /// card, which renders the result as a table). Returns nil for
    /// non-repository symbols so the snapshot stays compact.
    private static func snapshotRecords(
        forSymbol name: String,
        context: ExecutionContext
    ) async -> [[String: String]]? {
        let lower = name.lowercased()
        guard lower.hasSuffix("-repository")
            || lower.hasSuffix("-repo")
            || lower.hasSuffix("-store")
        else { return nil }
        let storage = context.container.repositoryStorage
        let rows = await storage.retrieve(
            from: name,
            businessActivity: context.businessActivity
        )
        return rows.map { Self.flattenRow($0) }
    }

    /// Project a single repository row to flat string values. Top-level
    /// dictionaries keep their keys; other shapes collapse into a
    /// single `value` column so the table view always has something to
    /// render.
    private static func flattenRow(_ row: any Sendable) -> [String: String] {
        if let dict = row as? [String: any Sendable] {
            var out: [String: String] = [:]
            for (k, v) in dict {
                out[k] = Self.previewValue(v, maxLength: 120)
            }
            return out
        }
        return ["value": Self.previewValue(row, maxLength: 120)]
    }

    /// ARO-0067: Execute pipeline statement
    /// Each stage receives the result from the previous stage
    private func executePipelineStatement(
        _ pipeline: PipelineStatement,
        context: ExecutionContext
    ) async throws {
        guard !pipeline.stages.isEmpty else { return }

        // Execute all stages sequentially
        // Each stage's result becomes available as the next stage's object
        for stage in pipeline.stages {
            try await executeAROStatement(stage, context: context)
        }

        // No special binding needed - each stage explicitly names its object
        // which should match the previous stage's result variable name
    }

    private func executeAROStatement(
        _ statement: AROStatement,
        context outerContext: ExecutionContext
    ) async throws {
        // Every statement gets its own scope for the `_`-prefixed framework
        // variables below (ARO-0088 §2). A deferred action runs after later
        // statements have rebound them, so reading them from a shared context
        // would hand it the wrong `_with_`, `_where_value_`, or `_literal_`.
        // Non-framework binds — including the action's own result — write
        // through to `outerContext`, so consumers are unaffected.
        let context: ExecutionContext
        let scopeIsFresh: Bool
        if let runtime = outerContext as? RuntimeContext {
            context = runtime.createStatementScope()
            scopeIsFresh = true
        } else {
            context = outerContext
            scopeIsFresh = false
        }

        // Clear transient bindings from previous statements. These are
        // statement-local and must not persist between statements — a `with`
        // clause nobody cleared is a modifier the next statement inherits.
        //
        // The names come from `FrameworkVariables.transientKeys` rather than a
        // list written out here, because the compiled path
        // (`LLVMCodeGenerator.generateAROStatement`) has to sweep exactly the
        // same set and a second hand-maintained copy drifted for seven of them
        // (GitLab #552).
        //
        // Skipped when we just built the scope above, because then there is
        // provably nothing to clear: a fresh `RuntimeContext` has empty
        // `variables` and `immutableVariables`, and `unbind` touches only those
        // two — it cannot shadow an inherited binding, which is exactly why
        // `_expression_name_` needs the explicit shadow below. So the sweep was
        // 21 lock/unlock pairs and 42 hash lookups per statement against an
        // empty dictionary: 13.6% of the CPU of a 300 000-row loop with a
        // three-statement body (GitLab #702). The non-fresh branch is the one
        // that can hold a previous statement's modifiers, and still sweeps.
        if !scopeIsFresh {
            context.clearTransientFrameworkVariables()
        }
        // `unbind` only removes a binding from this scope, so it cannot hide an
        // inherited one. `_expression_name_` is the one name a parent scope may
        // legitimately still hold (EmitAction reads it to key its payload), so
        // it is additionally shadowed with an empty value.
        context.bind("_expression_name_", value: "")

        // ARO-0004: Evaluate when condition before processing statement
        // If condition is present and evaluates to false, skip this statement entirely
        if let whenCondition = statement.statementGuard.condition {
            let conditionResult = try await expressionEvaluator.evaluate(whenCondition, context: context)
            guard asBool(conditionResult) else {
                return  // Condition is false - skip this statement
            }
        }

        let verb = statement.action.verb
        let resultDescriptor = ResultDescriptor(from: statement.result)
        let objectDescriptor = ObjectDescriptor(from: statement.object)

        // ARO-0002: Evaluate expression if present
        if case .expression(let expression) = statement.valueSource {
            // GitLab #475: an `as Float` / `as Double` result annotation puts the
            // expression in floating-point mode, so `<x> / 2 as Float` is 3.5
            // instead of truncating to 3. Coercing after the fact cannot work —
            // by then the integer division has already happened.
            let evaluator = ResultTypeCoercion.evaluator(
                for: statement.result.asType,
                default: expressionEvaluator
            )
            let expressionValue = try await evaluator.evaluate(expression, context: context)
            context.bind("_expression_", value: expressionValue)

            // ARO-0042: If preposition is "with" and object is expression, also bind to _with_
            // This handles: <Start> the <http-server> with {}.
            if statement.object.preposition == .with && statement.object.noun.base == "_expression_" {
                context.bind("_with_", value: expressionValue)
            }

            // Store the original expression name if it's a simple variable reference
            // This allows EmitAction to use the variable name as payload key
            if let varRef = expression as? VariableRefExpression {
                context.bind("_expression_name_", value: varRef.noun.base)
            }

            // For expressions, directly bind the result to the expression value
            // This handles cases like: <Set> the <x> to 30 * 2.
            // or: <Compute> the <total> from <price> * <quantity>.
            // NOTE: We only do early return for simple assignment actions, NOT for
            // comparison/assertion actions like Then/Assert that need to run.
            if statement.object.noun.base == "_expression_" {
                // Check if the action needs to be executed (see VerbSets.swift for rationale per category)
                // Check if there's a dynamic handler registered for this verb (plugin-provided action)
                let hasDynamicHandler = actionRegistry.dynamicHandler(for: verb) != nil
                // #316: lowercase the verb once instead of 11 times.
                // `String.lowercased()` allocates a fresh String each
                // call; this loop runs per statement at execution rate.
                let lowerVerb = verb.lowercased()
                let needsExecution = testVerbs.contains(lowerVerb) ||
                    requestVerbs.contains(lowerVerb) ||
                    mergeVerbs.contains(lowerVerb) ||
                    responseVerbs.contains(lowerVerb) ||
                    queryVerbs.contains(lowerVerb) ||
                    deleteVerbs.contains(lowerVerb) ||  // GitLab #493: file deletion takes its path as an expression
                    serverVerbs.contains(lowerVerb) ||
                    hasDynamicHandler ||  // Dynamic plugin actions always need execution
                    updateVerbs.contains(lowerVerb) ||  // Update always needs execution (handles rebind internally)
                    (createVerbs.contains(lowerVerb) && !resultDescriptor.specifiers.isEmpty) ||
                    (computeVerbs.contains(lowerVerb) && !resultDescriptor.specifiers.isEmpty) ||
                    // GitLab #643 made an unknown Transform format an error
                    // instead of the identity — but only inside the action,
                    // which a qualified `Transform` over an expression object
                    // never reached. `Transform the <price: float> from
                    // <text>.` bound the string unchanged and answered OK, so
                    // the conversion silently did not happen and `<price> +
                    // 0.4` failed as a type mismatch two lines later. Same
                    // shape as #501, one verb along.
                    (transformVerbs.contains(lowerVerb) && !resultDescriptor.specifiers.isEmpty) ||
                    (extractVerbs.contains(lowerVerb) && !resultDescriptor.specifiers.isEmpty)
                if !needsExecution {
                    // The fast path bypasses the action — and used to bypass
                    // the `as <Type>` annotation with it, so
                    // `Compute the <n> as Float from <s>.` bound the raw
                    // string and `<n> * 2` did string repetition
                    // (GitLab #501). Coerce exactly like the action path
                    // would (ResultTypeCoercion, GitLab #475).
                    context.bind(
                        resultDescriptor.base,
                        value: ResultTypeCoercion.coerce(
                            expressionValue, to: resultDescriptor.asType))
                    // GitLab #495: the bind above is refused (not fatal) when
                    // the name is already immutable — e.g. a REPL cell
                    // rebinding an earlier cell's variable, which the
                    // per-program analyzer cannot see. Surface it here as this
                    // statement's error.
                    try throwRefusedRebind(
                        context: context,
                        statementText: Self.statementText(statement, verb: verb)
                    )

                    // Still need to run the action for side effects (like Return, Log, etc.).
                    // Goes through the registry so middleware sees it too (#107).
                    //
                    // Asks the predicate directly rather than
                    // `semanticRole == .response`. The role is a taxonomy for
                    // *data flow*; "must run for its effect" is a different
                    // question, and using the role as a proxy is why correcting
                    // `emit` to EXPORT — which is what the registry has always
                    // said — would otherwise have stopped an Emit running here
                    // (GitLab #585). Same verb set as before, named for what it
                    // means.
                    if ActionRoleCatalog.mustRunForEffect(verb),
                       actionRegistry.isRegistered(verb) {
                        _ = try await actionRegistry.execute(
                            verb: verb,
                            result: resultDescriptor,
                            object: objectDescriptor,
                            context: context
                        )
                    }
                    return
                }
                // For test verbs (then, assert), fall through to normal execution
                // The _expression_ binding is already set for ThenAction/AssertAction to use
            }
        }

        // Bind everything else the statement carries — literal, where, by,
        // matching, to, with, against, default, sink expression — into this
        // statement's scope (StatementModifiers.swift).
        try await StatementModifiers.bind(statement, into: context, evaluator: expressionEvaluator)

        // An unread request body reaching a verb that needs a value (GitLab
        // #477). Extract, Write, Send and Return take the stream as it is;
        // anything else has to look inside, so the body is read here — bounded
        // by the route's limit, and reported against the statement that asked.
        // The materialization analysis normally prevents a streamed route from
        // ever reaching this, so it is the safety net rather than the path.
        //
        // This call is also where a deferred input to *this* statement stops
        // being pending, which is what keeps `force()` off the cooperative pool
        // (GitLab #707) — see the function's own note.
        try await materializeRequestBodyIfNeeded(
            statement: statement,
            verb: verb,
            objectDescriptor: objectDescriptor,
            context: context
        )

        // The statement has read its inputs. If a read found a deferred action
        // that failed, it got an empty value back — reads are total — and this
        // statement must not run on it (ARO-0088 §3, GitLab #960).
        try await throwObservedDeferredFailure(context: outerContext)

        // Deferred execution (ARO-0088 §2): the action starts here, but the wait
        // for its result moves to the first read of the binding. Statements that
        // follow run while it is in flight; a read forces it.
        let canonicalVerb = ActionRunner.canonicalizeVerb(verb)
        if LazyActionPolicy.deferrable(canonicalVerb),
           // `deferrableVerbs` is already an allowlist, so this is
           // belt-and-braces — but it is the effect question, not the role
           // one, so it asks the predicate (GitLab #585).
           !ActionRoleCatalog.mustRunForEffect(canonicalVerb),
           !testVerbs.contains(canonicalVerb),
           let owner = outerContext as? RuntimeContext,
           let scope = context as? RuntimeContext,
           !runsWithoutSuspending(canonicalVerb: canonicalVerb,
                                  resultDescriptor: resultDescriptor,
                                  objectDescriptor: objectDescriptor,
                                  scope: scope) {
            scope.markDeferredScope()
            let future = deferredResult(
                statement: statement,
                verb: verb,
                resultDescriptor: resultDescriptor,
                objectDescriptor: objectDescriptor,
                statementScope: context
            )
            owner.registerPendingFuture(future)

            // Atomic: the future is already running, so the action can finish
            // and bind its own result between any separate check and bind.
            owner.bindDeferredPlaceholder(resultDescriptor.base, future: future)
            return
        }

        // Execute action with ARO-0008 error wrapping
        do {
            // Dispatch through the registry rather than resolving built-in and
            // dynamic handlers here. The registry performs the identical lookup
            // (`action(for:)` then `dynamicHandler(for:)`, else `unknownAction`)
            // and is the single place middleware wraps (#107) — resolving locally
            // meant `aro run` bypassed every registered hook.
            let result = try await actionRegistry.execute(
                verb: verb,
                result: resultDescriptor,
                object: objectDescriptor,
                context: context
            )

            // A Configure statement marks its category, so a later read of
            // an UNSET setting answers nil instead of the happy-path error —
            // configuration is optional by definition (ARO-0035 §3.2,
            // GitLab #506). The mark lives here rather than in the action
            // because it has to outlive the statement scope the action runs
            // in; which verbs mean "configure" is the action's own business.
            if ConfigureAction.handles(verb) {
                (outerContext as? RuntimeContext)?.markConfigured(resultDescriptor.base)
            }

            // `Publish the <alias> with <value>.` publishes (GitLab #635).
            //
            // The verb form emitted a `VariablePublishedEvent` and bound the
            // alias locally, and stopped there — only the *statement* form
            // (`Publish as <alias> <var>.`) reached `GlobalSymbolStorage`. So
            // `Publish`, `Export`, `Expose` and `Share` as verbs looked like
            // they worked, produced an event a subscriber could see, and left
            // the symbol invisible to every other feature set. Nothing failed;
            // the reader simply found nothing.
            //
            // Lives here for the same reason the `Configure` mark does: the
            // action has a context but no global storage, and the write has to
            // outlive the statement scope.
            if PublishAction.verbs.contains(verb.lowercased()),
               let published = context.resolveAny(resultDescriptor.base) {
                await globalSymbols.publish(
                    name: resultDescriptor.base,
                    value: published,
                    fromFeatureSet: context.featureSetName,
                    businessActivity: context.businessActivity,
                    executionId: context.executionId
                )
            }

            // Bind result to context (unless the action is an effect that
            // already set the response) and skip binding if the action already
            // bound the result, to avoid double-binding.
            //
            // The predicate, not the role — see the note at the side-effect
            // re-run above (GitLab #585).
            if !ActionRoleCatalog.mustRunForEffect(verb) {
                // Check if this is a rebinding action (accept, update, delete, merge, etc.)
                // Also include REQUEST actions (retrieve, fetch, etc.) since they always get fresh data
                // and should override parent context values (fixes event handler variable shadowing)
                let allowRebind = allowsRebinding(verb)

                // Only bind if variable doesn't exist LOCALLY or if this is a rebinding/request action.
                // We check existsLocally (not exists) so event handlers can create local shadow
                // bindings even when a parent context has already bound the same variable name.
                // Without this, e.g. Transform/Compute in a handler would silently skip the bind
                // if Application-Start already bound the same variable in the root context.
                // Against the owning feature-set context, not the statement
                // scope: the scope holds only framework variables, so asking it
                // whether a result already exists always answers "no" and every
                // rebind would trip the immutability check.
                let existsLocally = (outerContext as? RuntimeContext)?.existsLocally(resultDescriptor.base)
                    ?? outerContext.exists(resultDescriptor.base)
                if allowRebind || !existsLocally {
                    context.bind(resultDescriptor.base, value: result, allowRebind: allowRebind)
                }
            }
        } catch let assertionError as AssertionError {
            // Re-throw assertion errors directly for test framework
            throw assertionError
        } catch let templateError as TemplateError {
            // Re-throw template errors directly for proper HTTP status codes (404 for not found)
            throw templateError
        } catch let aroError as AROError {
            // Already an AROError, re-throw
            throw ActionError.statementFailed(aroError)
        } catch ActionError.callDepthExceeded(let message) {
            // Runaway recursion: every frame on the way out is a call site of
            // the same recursion, so wrapping it here would report the last
            // statement that noticed instead of what happened (GitLab #473).
            throw ActionError.callDepthExceeded(message)
        } catch {
            // Wrap other errors with statement context (ARO-0008: Code Is The Error Message)
            let aroError = AROError.fromStatement(
                verb: verb,
                result: resultDescriptor.fullName,
                preposition: statement.object.preposition.rawValue,
                object: objectDescriptor.fullName,
                condition: statement.statementGuard.isPresent ? "when <condition>" : nil,
                featureSet: context.featureSetName,
                businessActivity: context.businessActivity,
                resolvedValues: gatherResolvedValues(for: statement, context: context),
                hint: Self.statementHint(for: error)
            )
            throw ActionError.statementFailed(aroError)
        }

        // GitLab #495: covers both the executor's own result bind above and
        // any bind the action performed internally (plugins included) that
        // `RuntimeContext.bindTyped` refused as an immutable rebind.
        try throwRefusedRebind(
            context: context,
            statementText: Self.statementText(statement, verb: verb)
        )
    }

    /// The statement in the form `AROError.fromStatement` renders it, for
    /// attributing an error that was detected outside the action's own throw
    /// path (GitLab #495).
    private static func statementText(_ statement: AROStatement, verb: String) -> String {
        let result = ResultDescriptor(from: statement.result).fullName
        let object = ObjectDescriptor(from: statement.object).fullName
        let condition = statement.statementGuard.isPresent ? " when <condition>" : ""
        return "<\(verb)> the <\(result)> \(statement.object.preposition.rawValue) the <\(object)>\(condition)."
    }

    /// Extra sentence appended to a statement-shaped error when the
    /// statement alone can't convey what went wrong (GitLab #486).
    /// Whether this context is `Application-Start` or `Application-End`.
    ///
    /// Lifecycle handlers sit outside the business-activity scheme —
    /// `Application-End`'s activity is `Success` or `Error`, which differs
    /// from every other feature set's by construction — so they resolve
    /// published symbols without the cross-activity check (GitLab #629).
    private func isLifecycleFeatureSet(_ context: ExecutionContext) -> Bool {
        context.featureSetName == "Application-Start"
            || context.featureSetName.hasPrefix("Application-End")
    }

    private static func statementHint(for error: any Error) -> String? {
        // The allowlist lives on `AROError` so the compiled bridge applies the
        // same one — the two paths were separate, and only this one carried a
        // hint, so `aro run` explained an unresolvable repository scope and
        // `aro build` did not.
        AROError.curatedHint(for: error)
    }

    /// Fail this statement if a read has already observed a deferred failure
    /// (ARO-0088 §3, GitLab #960).
    ///
    /// Reads stay total: `resolveAny` hands back `""` for a deferred action
    /// that failed and records the failure. Only feature-set exit used to look
    /// at the record, so every statement between the read and the exit ran on
    /// the empty value. `Retrieve` of a git log failed, the `Compute … length`
    /// that read it got `""`, and `Log` printed "Recent commits: 0" before the
    /// error arrived. A statement now checks the record once it has read its
    /// inputs and throws the failure instead of running. The error names the
    /// statement that created the future, as the exit check does.
    ///
    /// The failure is thrown wrapped, so `executeStatement`'s catch fires the
    /// error checkpoint once, with the creating statement's line, instead of
    /// once here and again there with the reading statement's.
    private func throwObservedDeferredFailure(context: ExecutionContext) async throws {
        guard let runtime = context as? RuntimeContext,
              let observed = runtime.takeDeferredFailure() else { return }
        throw ObservedDeferredFailure(underlying: observed, line: runtime.deferredFailureLine)
    }

    /// A deferred failure a statement observed among its inputs, on its way to
    /// `executeStatement`'s catch, which unwraps it (GitLab #960).
    private struct ObservedDeferredFailure: Error {
        let underlying: Error
        let line: Int?
    }

    /// Force everything still outstanding and rethrow the first failure.
    ///
    /// Also surfaces a failure that a read already swallowed: `resolveAny` keeps
    /// reads total by handing back `""` when a deferred action failed, and this
    /// is where that gets reported instead of disappearing.
    private func drainDeferredResults(context: ExecutionContext) async throws {
        guard let runtime = context as? RuntimeContext else { return }
        // Awaiting, not forcing: exit drains everything still outstanding, so
        // the blocking variant parked the handler's own cooperative thread once
        // per unread future — at exactly the moment a loaded server has many
        // handlers finishing at once (GitLab #707). The compiled binary keeps
        // the blocking drain; `aro_context_drain_deferred` runs on a C thread.
        let drainError = await runtime.drainPendingFuturesAwaiting()
        if let observed = runtime.takeDeferredFailure() {
            // Fire the error-any checkpoint here too. Under ARO-0088 deferral a
            // value-producing action that fails does not throw at
            // `executeStatement`'s catch — the `AROFuture` carries the failure
            // and this is where it surfaces — so `.errorAny` never matched, and
            // `berror`, which the debugging guide bills as the breakpoint to
            // reach for when you do not yet know *where* the bug is, silently
            // did nothing for the majority of runtime failures (GitLab #561).
            //
            // The line is the statement that *created* the future, not the one
            // that noticed the empty value, so the pause points at the cause.
            await fireErrorCheckpoint(
                error: observed,
                context: context,
                line: runtime.deferredFailureLine
            )
            throw observed
        }
        if let drainError {
            await fireErrorCheckpoint(error: drainError, context: context, line: nil)
            throw drainError
        }
        // Backstop for a refused rebind no statement check observed — a
        // deferred action or event-driven bind that landed after its statement
        // was checked (GitLab #495). Less precise attribution than the
        // per-statement check, but the violation still surfaces as an error
        // instead of disappearing.
        try throwRefusedRebind(context: context)
    }

    /// Throw the rebind violation `RuntimeContext.bindTyped` refused during
    /// this statement, if there was one (GitLab #495).
    ///
    /// `bind` is non-throwing — it is called from every action, plugin bridge,
    /// and framework-variable site — so an immutable rebind is refused inside
    /// `bindTyped` (the existing value stays) and recorded on the feature-set
    /// context. This is where the record becomes a thrown error, attributed to
    /// the statement that attempted the rebind when the caller knows it.
    private func throwRefusedRebind(
        context: ExecutionContext,
        statementText: String? = nil
    ) throws {
        guard let runtime = context as? RuntimeContext,
              let violation = runtime.takeRebindViolation() else { return }
        guard let statementText else {
            throw ActionError.statementFailed(violation)
        }
        throw ActionError.statementFailed(AROError(
            message: violation.message,
            featureSet: violation.featureSet,
            businessActivity: violation.businessActivity,
            statement: statementText,
            resolvedValues: violation.resolvedValues
        ))
    }

    /// Verbs that may overwrite an existing binding rather than shadow it.
    ///
    /// Rebinding actions replace a value in place; REQUEST actions always
    /// produce fresh external data and must override a parent binding so an
    /// event handler doesn't read the value Application-Start left behind.
    /// Verbs whose result may replace an existing binding.
    ///
    /// `static let`, not two literals in the function body: this is called for
    /// every non-effect statement, and rebuilding two `Set<String>`s per call
    /// allocated for nothing (GitLab #709).
    ///
    /// The issue also suggested deriving the second list from
    /// `VerbSets.requestVerbs`. It is *not* the same set — `VerbSets` has
    /// `call`, `invoke`, `listen` and `exists`, this one has `load`, `find`,
    /// `extract`, `get`, `receive` and `read` — so sharing it would change
    /// which statements may rebind, which is a language change wearing an
    /// optimization's clothes. Kept separate and named for what it is.
    private static let rebindingVerbs: Set<String> = [
        "accept", "update", "modify", "change", "set", "configure",
        "delete", "remove", "destroy", "clear", "show",
        "merge", "combine", "join", "concat"
    ]

    /// Reading verbs whose result may replace an existing binding. Distinct
    /// from `VerbSets.requestVerbs`; see above.
    private static let rebindingRequestVerbs: Set<String> = [
        "retrieve", "fetch", "load", "find", "extract", "parse", "get",
        "request", "probe", "receive", "read"
    ]

    private func allowsRebinding(_ verb: String) -> Bool {
        let lowerVerb = verb.lowercased()
        return Self.rebindingVerbs.contains(lowerVerb)
            || Self.rebindingRequestVerbs.contains(lowerVerb)
    }

    /// Start a deferred action and hand back the handle to bind (ARO-0088 §2).
    ///
    /// The work begins immediately on `ActionTaskExecutor` — "eager start, lazy
    /// join". That matters for more than throughput: a `Retrieve` reads the
    /// repository at the point in time its statement implies, not at whatever
    /// later moment someone happens to read the binding.
    ///
    /// Failures are wrapped in the same `AROError` the eager path produces, at
    /// construction time, so the message names the statement that failed rather
    /// than the read that observed it (ARO-0088 §4).
    /// Whether this statement would run to completion on the calling thread,
    /// so deferring it could not overlap with anything.
    ///
    /// A `SynchronousAction` cannot suspend: `Compute the <len: length> from
    /// <s>` is a handful of instructions. Wrapping one in an `AROFuture` costs
    /// a task spawn on the action executor, a GCD dispatch, a lock, a
    /// `DispatchGroup` wait and a thread hand-off — roughly 10–30 µs of
    /// machinery around a nanosecond of work, and the next statement almost
    /// always reads the result and pays the force immediately (GitLab #706).
    ///
    /// The exception is the input such an action *can* suspend on. A stream or
    /// an unread request body makes `executeSynchronously` bail with
    /// `NeedsAsyncExecution` and the async body take over, and that body is
    /// worth overlapping — so a statement holding one still defers.
    ///
    /// Read with `resolveAnyRaw`: `resolveAny` forces a pending future, which
    /// would turn a question about this statement into a wait on the previous
    /// one.
    private func runsWithoutSuspending(
        canonicalVerb: String,
        resultDescriptor: ResultDescriptor,
        objectDescriptor: ObjectDescriptor,
        scope: RuntimeContext
    ) -> Bool {
        guard ActionRunner.shared.hasSynchronousImplementation(canonicalVerb) else { return false }
        for name in [objectDescriptor.base, resultDescriptor.base] {
            guard let value = scope.resolveAnyRaw(name) else { continue }
            if value is AnyStreamingValue { return false }
            if value is any UnreadBody { return false }
        }
        return true
    }

    private func deferredResult(
        statement: AROStatement,
        verb: String,
        resultDescriptor: ResultDescriptor,
        objectDescriptor: ObjectDescriptor,
        statementScope: ExecutionContext
    ) -> AROFuture {
        let registry = actionRegistry
        let resultName = resultDescriptor.fullName
        let objectName = objectDescriptor.fullName
        let preposition = statement.object.preposition.rawValue
        let condition = statement.statementGuard.isPresent ? "when <condition>" : nil
        let featureSet = statementScope.featureSetName
        let activity = statementScope.businessActivity
        return AROFuture(
            bindingName: resultDescriptor.base,
            // Unformatted: every deferred statement passes one and only a
            // slow-force warning ever reads it (GitLab #710).
            sourceLine: statement.span.start.line,
            sourceColumn: statement.span.start.column
        ) {
            do {
                return try await registry.execute(
                    verb: verb,
                    result: resultDescriptor,
                    object: objectDescriptor,
                    context: statementScope
                )
            } catch let assertionError as AssertionError {
                throw assertionError
            } catch let templateError as TemplateError {
                throw templateError
            } catch let aroError as AROError {
                throw ActionError.statementFailed(aroError)
            } catch {
                let aroError = AROError.fromStatement(
                    verb: verb,
                    result: resultName,
                    preposition: preposition,
                    object: objectName,
                    condition: condition,
                    featureSet: featureSet,
                    businessActivity: activity,
                    resolvedValues: [:],
                    // Lazy actions fail here rather than in the
                    // synchronous path above, so the unknown-qualifier
                    // sentence has to be attached in both places or the
                    // message depends on which path ran (#486 × ARO-0088).
                    hint: Self.statementHint(for: error)
                )
                throw ActionError.statementFailed(aroError)
            }
        }
    }

    /// Gather resolved variable values for error context
    private func gatherResolvedValues(
        for statement: AROStatement,
        context: ExecutionContext
    ) -> [String: String] {
        var values: [String: String] = [:]

        // Collect object base value
        let objectBase = statement.object.noun.base
        if let value = context.resolveAny(objectBase) {
            values[objectBase] = String(describing: value)
        }

        // Collect object specifier values
        for specifier in statement.object.noun.specifiers {
            if let value = context.resolveAny(specifier) {
                values[specifier] = String(describing: value)
            }
        }

        // Collect result base value
        let resultBase = statement.result.base
        if let value = context.resolveAny(resultBase) {
            values[resultBase] = String(describing: value)
        }

        // Collect result specifier values
        for specifier in statement.result.specifiers {
            if let value = context.resolveAny(specifier) {
                values[specifier] = String(describing: value)
            }
        }

        return values
    }

    private func executePublishStatement(
        _ statement: PublishStatement,
        context: ExecutionContext
    ) async throws {
        // A false guard skips the publish entirely — the name stays
        // unpublished rather than published with a sentinel, so a reader
        // that looks it up fails the way an absent binding always fails
        // (GitLab #830 item 14).
        if let whenCondition = statement.statementGuard.condition {
            let conditionResult = try await expressionEvaluator.evaluate(whenCondition, context: context)
            guard asBool(conditionResult) else { return }
        }

        // Get the internal value. Awaiting resolve, not `resolveAny`: publishing
        // a deferred result is a read of it, and a read must not park a
        // cooperative-pool thread (GitLab #707).
        guard var value = await context.resolveAnyAwaitingDeferred(statement.internalVariable) else {
            throw ActionError.undefinedVariable(statement.internalVariable)
        }

        // A published binding outlives the feature set that made it, so an
        // unread request body has to be anchored on the way out (GitLab #477):
        // drained to a file a chunk at a time, readable afterwards by anyone
        // who looks the name up. Publishing the live stream would hand out a
        // handle to a connection that is about to close.
        if let body = value as? RequestBodyValue {
            let statementText = "Publish as <\(statement.externalName)> <\(statement.internalVariable)>"
            value = try await AnchoredBody.anchor(body, statement: statementText)
            context.bind(statement.internalVariable, value: value, allowRebind: true)
        }

        // Publish to global symbols with business activity and execution owner
        await globalSymbols.publish(
            name: statement.externalName,
            value: value,
            fromFeatureSet: context.featureSetName,
            businessActivity: context.businessActivity,
            executionId: context.executionId
        )

        // Also bind the external name locally
        context.bind(statement.externalName, value: value)

        // Emit event
        eventBus.publish(VariablePublishedEvent(
            externalName: statement.externalName,
            internalName: statement.internalVariable,
            featureSet: context.featureSetName
        ))
    }

    // MARK: - Match Statement Execution (ARO-0004)

    private func executeMatchStatement(
        _ statement: MatchStatement,
        context: ExecutionContext
    ) async throws {
        // Resolve the subject value. Awaiting resolve: a `match` on a deferred
        // result is a read, and reading it must not park a cooperative-pool
        // thread (GitLab #707).
        guard var subjectValue = await context.resolveAnyAwaitingDeferred(statement.subject.base) else {
            throw ActionError.undefinedVariable(statement.subject.base)
        }

        // Apply field access specifiers (e.g. <state: mode> -> state.mode)
        for specifier in statement.subject.specifiers {
            subjectValue = try accessCollectionProperty(specifier, on: subjectValue)
        }

        // Try each case in order
        for caseClause in statement.cases {
            if try await matchesPattern(caseClause.pattern, against: subjectValue, context: context) {
                // Check guard condition if present
                if let guardCondition = caseClause.guardCondition {
                    let guardResult = try await expressionEvaluator.evaluate(guardCondition, context: context)
                    // The shared rule (GitLab #644). This site accepted a
                    // `Bool` and nothing else, so a guard that a compiled
                    // binary carried across the C ABI as 0/1 failed here and
                    // passed everywhere else.
                    guard Self.strictBool(guardResult) == true else {
                        continue // Guard failed, try next case
                    }
                }

                // Execute the case body
                for bodyStatement in caseClause.body {
                    try await executeStatement(bodyStatement, context: context)
                    // Check if we have a response
                    if context.getResponse() != nil {
                        return
                    }
                }
                return // Case matched, don't try other cases
            }
        }

        // No case matched, execute otherwise if present
        if let otherwiseBody = statement.otherwise {
            for bodyStatement in otherwiseBody {
                try await executeStatement(bodyStatement, context: context)
                if context.getResponse() != nil {
                    return
                }
            }
        }
    }

    /// Check if a pattern matches a value
    private func matchesPattern(
        _ pattern: Pattern,
        against value: any Sendable,
        context: ExecutionContext
    ) async throws -> Bool {
        switch pattern {
        case .literal(let literalValue):
            return matchesLiteral(literalValue, against: value)
        case .variable(let noun):
            // Resolve variable and compare
            if let varValue = context.resolveAny(noun.base) {
                return valuesEqual(varValue, value)
            }
            return false
        case .wildcard:
            return true
        case .regex(let pattern, let flags):
            guard let stringValue = value as? String else { return false }
            return regexMatches(stringValue, pattern: pattern, flags: flags)
        }
    }

    /// Check if a literal value matches a runtime value
    private func matchesLiteral(_ literal: LiteralValue, against value: any Sendable) -> Bool {
        switch literal {
        case .string(let s):
            if let valueString = value as? String {
                return s == valueString
            }
            return false
        case .integer(let i):
            if let valueInt = value as? Int {
                return i == valueInt
            }
            return false
        case .float(let f):
            if let valueFloat = value as? Double {
                return f == valueFloat
            }
            return false
        case .boolean(let b):
            if let valueBool = value as? Bool {
                return b == valueBool
            }
            return false
        case .null:
            // Check for nil-like values
            // Note: value is already any Sendable, so it can't be nil
            return false
        case .array, .object:
            // Structural comparison, not `String(describing:)` (GitLab #640).
            // Swift's `Dictionary` description has no defined order, so
            // `match <obj> { case { a: 1, b: 2 } … }` matched or failed from
            // run to run, and `[1, 2]` never matched `[1.0, 2.0]`.
            return AROValueEquality.equal(StatementModifiers.value(of: literal), value)
        case .regex(let pattern, let flags):
            guard let stringValue = value as? String else { return false }
            return regexMatches(stringValue, pattern: pattern, flags: flags)
        }
    }

    /// Check if a string matches a regex pattern with flags
    private func regexMatches(_ string: String, pattern: String, flags: String) -> Bool {
        var options: ARORegexOptions = []
        if flags.contains("i") { options.insert(.caseInsensitive) }
        if flags.contains("s") { options.insert(.dotMatchesLineSeparators) }
        if flags.contains("m") { options.insert(.anchorsMatchLines) }

        return RegexCache.shared.matches(pattern, in: string, options: options)
    }

    /// Check if two values are equal
    /// The same structural comparison `match` uses for literals (GitLab #640).
    ///
    /// This had the same `String(describing:)` fallback, so a `case <other>`
    /// comparing two records answered from how Swift happened to print them
    /// that run. It also missed `1` against `1.0`, which the shared version
    /// handles because which of the two a value is depends on whether it came
    /// from a literal, JSON or arithmetic — not on anything the author wrote.
    private func valuesEqual(_ a: any Sendable, _ b: any Sendable) -> Bool {
        AROValueEquality.equal(a, b)
    }

    // MARK: - Require Statement Execution (ARO-0003)

    private func executeRequireStatement(
        _ statement: RequireStatement,
        context: ExecutionContext
    ) async throws {
        // Require statements are typically handled at analysis/setup time
        // At runtime, we just verify the dependency is available
        switch statement.source {
        case .framework:
            // Framework dependencies are auto-bound (console, http-server, etc.)
            // These are typically already available in the context
            break
        case .environment:
            // Environment variables
            if let envValue = RuntimeEnvironment.programValue(statement.variableName) {
                context.bind(statement.variableName, value: envValue)
            }
        case .featureSet(let name):
            // Cross-feature-set dependency — resolve from global symbols,
            // subject to the same business-activity rule.
            //
            // Skipped when the name is already bound: `executeGated` resolves
            // the feature set's declared dependencies before the first
            // statement runs, so by the time the `Require` executes the value
            // is usually already there. Binding it a second time is an
            // immutable rebind, which the runtime's backstop reports as
            // "the semantic analyzer missed a duplicate binding. Please report
            // this as a compiler bug" — an alarming message for a program that
            // is doing exactly what the documentation says (GitLab #629).
            if context.resolveAny(statement.variableName) == nil,
               let value = await globalSymbols.resolveAny(
                   statement.variableName,
                   forBusinessActivity: isLifecycleFeatureSet(context) ? "" : context.businessActivity) {
                context.bind(statement.variableName, value: value)
            }
            // If not found, the dependency might be provided later
            _ = name // Suppress unused warning
        }
    }

    // MARK: - Property Access Helper

    /// Access a property on a collection value (for nested iteration like `<team: members>`)
    private func accessCollectionProperty(_ property: String, on value: any Sendable) throws -> any Sendable {
        // Handle [String: any Sendable] dictionary
        if let dict = value as? [String: any Sendable] {
            guard let propValue = dict[property] else {
                throw ActionError.propertyNotFound(property: property, on: "object")
            }
            return propValue
        }

        // Handle [String: AnySendable] dictionary
        if let dict = value as? [String: AnySendable] {
            guard let propValue = dict[property] else {
                throw ActionError.propertyNotFound(property: property, on: "object")
            }
            return propValue
        }

        throw ActionError.propertyNotFound(property: property, on: String(describing: type(of: value)))
    }

    // MARK: - Request body materialization (GitLab #477)

    /// Read an unread request body when the statement about to run needs it as
    /// a value.
    ///
    /// The classification is `StreamConsumptionPolicy`, the same table the
    /// compile-time analysis uses — one source of truth, so what the analyzer
    /// predicts and what the runtime does cannot drift apart.
    ///
    /// It carries a second duty, and the reads below must not be weakened to a
    /// non-forcing `resolveAnyRaw` without moving it: these two names are the
    /// statement's own result and object, so resolving them here is what the
    /// *action* then finds already materialized (GitLab #707).
    /// `resolveAnyAwaitingDeferred` rather than `resolveAny`, because this runs
    /// on Swift's cooperative pool,
    /// whose thread count is the core count — forcing here parked one of those
    /// threads on a `DispatchGroup` for the whole of the deferred action's I/O,
    /// and at as many concurrent handlers as cores the pool had none left to
    /// finish the work that would release them. Measured on an 18-core machine:
    /// 24 concurrent requests to a handler that reads a deferred `Request`
    /// deadlocked outright, 22 of them timing out at 60 s with all 18
    /// cooperative threads in `dispatch_group_wait`.
    ///
    /// Awaiting changes nothing about *what* is seen — the awaiting resolve
    /// keeps the `bindingProducedWhileForcing` preference and the
    /// `recordDeferredFailure` attribution — and nothing about *which* names are
    /// waited for. Only the thread stops being parked.
    private func materializeRequestBodyIfNeeded(
        statement: AROStatement,
        verb: String,
        objectDescriptor: ObjectDescriptor,
        context: ExecutionContext
    ) async throws {
        let consumption = StreamConsumptionPolicy.consumption(
            ofVerb: verb,
            resultQualifiers: statement.result.specifiers
        )
        // Built only when a body is actually present. This function runs for
        // every statement in the program; the description is read on the
        // branches below, which a request body reaches and nothing else does
        // (GitLab #710).
        func describeStatement() -> String {
            "\(statement.action.verb) the <\(statement.result.base)> "
                + "\(objectDescriptor.preposition.rawValue) the <\(objectDescriptor.fullName)>"
        }

        // The body can be in either slot: `Compute … from <upload>` puts it in
        // the object, `Log <upload> to the <console>` in the result.
        if let body = await context.resolveAnyAwaitingDeferred(objectDescriptor.base) as? any UnreadBody,
           !objectDescriptor.specifiers.isEmpty || consumption == .wholeValue {
            let value = try await body.materializedValue(statement: describeStatement())
            context.bind(objectDescriptor.base, value: value, allowRebind: true)
        }

        if let body = await context.resolveAnyAwaitingDeferred(statement.result.base) as? any UnreadBody,
           !statement.result.specifiers.isEmpty || consumption == .wholeValue {
            let value = try await body.materializedValue(statement: describeStatement())
            context.bind(statement.result.base, value: value, allowRebind: true)
        }
    }

    // MARK: - Range Loop Execution (ARO-0072)

    private func executeRangeLoop(_ loop: RangeLoop, context: ExecutionContext) async throws {
        let fromVal = try await expressionEvaluator.evaluate(loop.from, context: context)
        let toVal   = try await expressionEvaluator.evaluate(loop.to,   context: context)

        guard let fromInt = toInt(fromVal), let toInt = toInt(toVal) else {
            throw ActionError.typeMismatch(expected: "Int", actual: "\(type(of: fromVal))", variable: "range bounds")
        }

        // An inverted range is an error, not a crash (GitLab #639).
        //
        // `for i in fromInt..<toInt` hits Swift's `Range` precondition when
        // `lowerBound > upperBound` and aborts the process with an illegal
        // instruction. For a server that is the whole process, mid-request,
        // with no ARO error and no stack the author can act on — and the
        // bounds are often computed, so it fires on data rather than on the
        // source anyone reviewed.
        //
        // Reported rather than silently treated as empty: `from 10 to 1` is
        // a mistake in the program every time, and ARO-0006 says the runtime
        // reconstructs what failed instead of quietly doing nothing.
        guard fromInt <= toInt else {
            throw AROError(
                message: "Cannot loop from \(fromInt) to \(toInt): "
                       + "a range counts up, so the first bound must not be above the second",
                featureSet: context.featureSetName,
                businessActivity: context.businessActivity,
                statement: "for <\(loop.variable)> from \(fromInt) to \(toInt) { … }"
            )
        }

        for i in fromInt..<toInt {
            let iterationContext = context.createChild(featureSetName: context.featureSetName)
            iterationContext.bind(loop.variable, value: i)
            // `Break.` leaves the innermost loop, which CLAUDE.md says of
            // every loop and only `while` implemented — a `Break` in a range
            // or for-each body escaped as an uncaught `BreakSignal` and killed
            // the feature set with `Error: BreakSignal()` (GitLab #664).
            do {
                for stmt in loop.body {
                    try await executeStatement(stmt, context: iterationContext)
                    if iterationContext.getResponse() != nil { return }
                }
            } catch is BreakSignal {
                break
            }
        }
    }

    private func toInt(_ value: any Sendable) -> Int? {
        if let i = value as? Int    { return i }
        if let d = value as? Double { return Int(d) }
        if let s = value as? String { return Int(s) }
        return nil
    }

    // MARK: - For-Each Loop Execution (ARO-0005)

    private func executeForEachLoop(
        _ loop: ForEachLoop,
        context: ExecutionContext
    ) async throws {
        // Resolve the collection: either a noun (with specifier support for
        // property access) or a general expression (GitLab #519).
        var collectionValue: any Sendable
        if let noun = loop.collection {
            // Awaiting resolve: iterating a deferred collection is a read, and
            // the loop body cannot start before it anyway — so it is the same
            // wait, off the cooperative pool (GitLab #707).
            guard let resolved: any Sendable = await context.resolveAnyAwaitingDeferred(noun.base) else {
                throw ActionError.undefinedVariable(noun.base)
            }
            collectionValue = resolved

            // Lazy stream path: iterate without materialising the collection into memory (ARO-0051).
            // Specifiers are not supported on streams — they require an in-memory value.
            if let anyStream = collectionValue as? AnyStreamingValue, noun.specifiers.isEmpty {
                try await executeForEachLazy(loop, stream: anyStream.asStream(), context: context)
                return
            }

            // Handle specifiers as property access (e.g., <team: members> -> team.members)
            for specifier in noun.specifiers {
                collectionValue = try accessCollectionProperty(specifier, on: collectionValue)
            }
        } else if let rangeExpression = loop.collectionExpression as? RangeExpression, !loop.isParallel {
            // ARO-0089 §3.3: the collection slot is the one place a range is
            // *not* materialised. Driving the loop from the two endpoints is
            // what makes `for each <n> in 1->10_000_000` cost O(1) memory
            // instead of 10 million boxed Ints — which is the reason the
            // feature was asked for (GitLab #546).
            //
            // A `parallel for each` falls through to the eager path: it hands
            // items to a task group, which needs them as values. Same choice
            // the stream path makes below, and for the same reason.
            let range = try await expressionEvaluator.evaluateRange(rangeExpression, context: context)
            try await executeForEachRange(loop, range: range, context: context)
            return
        } else if let expression = loop.collectionExpression {
            // Evaluated exactly once, before the first iteration — re-evaluating
            // per element would change both the semantics and the cost.
            collectionValue = try await expressionEvaluator.evaluate(expression, context: context)
        } else {
            throw ActionError.undefinedVariable("for-each collection")
        }

        // ARO-0051: Streaming support — iterate lazy streams without materializing
        if let anyStreaming = collectionValue as? AnyStreamingValue, !anyStreaming.isMaterialized {
            if !loop.isParallel {
                try await executeForEachLazy(loop, stream: anyStreaming.asStream(), context: context)
                return
            }
            // Parallel loops must materialize (no streaming support for concurrent iteration)
            collectionValue = try await anyStreaming.materialize() as any Sendable
        }

        // Convert to array
        let items: [any Sendable]
        if let array = collectionValue as? [any Sendable] {
            items = array
        } else if let array = collectionValue as? [String] {
            items = array
        } else if let array = collectionValue as? [Int] {
            items = array
        } else if let array = collectionValue as? [Double] {
            items = array
        } else {
            // Single item
            items = [collectionValue]
        }

        // Execute loop body for each item
        if loop.isParallel {
            // Parallel execution.
            // Default cap prevents pathological fan-out — without an explicit
            // `with <concurrency: N>` clause this used to spawn one Task per
            // item, so a page with 500 links spawned 500 Tasks. Falls back to
            // a multiple of the core count when the program does not specify.
            let concurrency = loop.concurrency ?? min(items.count, max(4, ProcessInfo.processInfo.activeProcessorCount * 4))
            try await withThrowingTaskGroup(of: Void.self) { group in
                var activeCount = 0
                for (index, item) in items.enumerated() {
                    // One child context per iteration, holding the loop
                    // variables, used for the filter and then for the body.
                    //
                    // It used to be two: a `filterContext` built for every item
                    // whether or not the loop had a filter, discarded, and a
                    // second child built inside the task. That doubled the
                    // per-iteration allocation of the hottest loop form for
                    // nothing (GitLab #702) — the filter binds exactly the two
                    // names the body binds and evaluating an expression binds
                    // nothing else, which is why the sequential path below has
                    // always run filter and body in one context. Each iteration
                    // still gets its own, so immutability and concurrent bodies
                    // are unaffected; what changes is that the body's context is
                    // created on this (serial) side of `addTask` rather than
                    // inside it.
                    let iterationContext = context.createChild(featureSetName: context.featureSetName)
                    iterationContext.bind(loop.itemVariable, value: item)
                    if let indexVar = loop.indexVariable {
                        iterationContext.bind(indexVar, value: index)
                    }

                    // Check filter condition if present
                    if let filter = loop.filter {
                        let filterResult = try await expressionEvaluator.evaluate(filter, context: iterationContext)
                        guard let passes = filterResult as? Bool, passes else {
                            continue
                        }
                    }

                    group.addTask {
                        // The loop's own bound is `concurrency`; the
                        // application ceiling (ARO-0088 §10a, GitLab #862) is
                        // the one that also counts the handlers this body
                        // wakes. Nested work runs under this slot.
                        try await ApplicationLimits.withSlot {
                            for bodyStatement in loop.body {
                                try await self.executeStatement(bodyStatement, context: iterationContext)
                            }
                        }
                    }

                    activeCount += 1
                    if activeCount >= concurrency {
                        try await group.next()
                        activeCount -= 1
                    }
                }
            }
        } else {
            // Sequential execution
            for (index, item) in items.enumerated() {
                // Cooperative scheduling: yield every 500 iterations so other Swift tasks
                // can run and the process does not pin a single CPU core at 100%.
                if index % 500 == 0 { await Task.yield() }

                // Create fresh child context for this iteration
                // This gives us fresh immutable bindings per iteration
                let iterationContext = context.createChild(featureSetName: context.featureSetName)

                // Bind loop variables in iteration context
                iterationContext.bind(loop.itemVariable, value: item)
                if let indexVar = loop.indexVariable {
                    iterationContext.bind(indexVar, value: index)
                }

                // Check filter condition if present
                if let filter = loop.filter {
                    let filterResult = try await expressionEvaluator.evaluate(filter, context: iterationContext)
                    guard let passes = filterResult as? Bool, passes else {
                        continue
                    }
                }

                // Execute loop body in iteration context
                // `Break.` leaves the innermost loop (GitLab #664).
                do {
                    for bodyStatement in loop.body {
                        try await executeStatement(bodyStatement, context: iterationContext)
                        if let response = iterationContext.getResponse() {
                            // See `executeForEachLazy`: ending the loop is not
                            // ending the feature set unless the response travels
                            // with it (GitLab #665).
                            context.setResponse(response)
                            return
                        }
                    }
                } catch is BreakSignal {
                    break
                }
            }
        }
    }

    // MARK: - Range For-Each (ARO-0089)

    /// Iterate a range without materialising it: O(1) memory, whatever the
    /// span (ARO-0089 §3.3, GitLab #546).
    ///
    /// Deliberately a transcription of `executeForEachLazy` rather than a
    /// call into it — the element source is two integers, not a stream, and
    /// wrapping them in one would reintroduce the per-element allocation this
    /// path exists to avoid. The semantics it has to match are the loop's,
    /// not the stream's: `where` filtering, `at <index>`, `Break` leaving the
    /// loop (GitLab #664) and a `Return` inside the body reaching the feature
    /// set rather than only ending the loop (GitLab #665).
    private func executeForEachRange(
        _ loop: ForEachLoop,
        range: AROIntRange,
        context: ExecutionContext
    ) async throws {
        var index = 0
        var element = range.element(at: index)
        while let value = element {
            // Cooperative scheduling, exactly as the array path does it: a
            // 10-million-element range must not pin a core for its duration.
            if index % 500 == 0 { await Task.yield() }

            let iterationContext = context.createChild(featureSetName: context.featureSetName)
            iterationContext.bind(loop.itemVariable, value: value)
            if let indexVar = loop.indexVariable {
                iterationContext.bind(indexVar, value: index)
            }

            var passes = true
            if let filter = loop.filter {
                let filterResult = try await expressionEvaluator.evaluate(filter, context: iterationContext)
                passes = (filterResult as? Bool) == true
            }

            if passes {
                do {
                    for bodyStatement in loop.body {
                        try await executeStatement(bodyStatement, context: iterationContext)
                        if let response = iterationContext.getResponse() {
                            context.setResponse(response)
                            return
                        }
                    }
                } catch is BreakSignal {
                    break
                }
            }

            index += 1
            element = range.element(at: index)
        }
    }

    // MARK: - Lazy Streaming For-Each (ARO-0051)

    /// Iterate a lazy AROStream one element at a time without materializing the full collection.
    /// Memory footprint is O(1) — only the current iteration's child context is live.
    private func executeForEachLazy(
        _ loop: ForEachLoop,
        stream: AROStream<any Sendable>,
        context: ExecutionContext
    ) async throws {
        var index = 0
        for try await item in stream.stream {
            let iterationContext = context.createChild(featureSetName: context.featureSetName)
            iterationContext.bind(loop.itemVariable, value: item)
            if let indexVar = loop.indexVariable {
                iterationContext.bind(indexVar, value: index)
            }

            if let filter = loop.filter {
                let filterResult = try await expressionEvaluator.evaluate(filter, context: iterationContext)
                guard let passes = filterResult as? Bool, passes else {
                    index += 1
                    continue
                }
            }

            // `Break.` leaves the innermost loop (GitLab #664).
            do {
                for bodyStatement in loop.body {
                    try await executeStatement(bodyStatement, context: iterationContext)
                    if let response = iterationContext.getResponse() {
                        // The response has to reach the FEATURE SET, not just
                        // end the loop (GitLab #665). An iteration context is a
                        // plain child, not a statement scope, so `setResponse`
                        // stored it on the child and `getResponse` never
                        // propagated it — the loop stopped and the statements
                        // after it ran anyway.
                        context.setResponse(response)
                        return
                    }
                }
            } catch is BreakSignal {
                break
            }
            index += 1
        }
    }

    // MARK: - When Clause Helpers

    /// `AROTruthiness.strict` under the name the guard sites here call it by.
    ///
    /// The rule and the reasoning live in `AROTruthiness` (GitLab #644),
    /// because five copies of it is what the bug was.
    static func strictBool(_ value: any Sendable) -> Bool? {
        AROTruthiness.strict(value)
    }

    /// Report a guard that could not be evaluated (GitLab #644).
    ///
    /// Every guard path swallowed this, so a misspelt field in a guard made
    /// the handler silently cease to exist. Recoverable, because one broken
    /// guard should not take the application down — but visible, because the
    /// alternative is a program that does nothing and says nothing.
    ///
    /// `nonisolated`, and the bus is passed in: the subscription closures that
    /// call this deliberately stay off the engine actor — the actor may itself
    /// be blocked waiting for handlers, so hopping back would deadlock.
    nonisolated static func reportGuardFailure(
        _ featureSet: String, _ error: any Error, kind: String, bus: EventBus
    ) {
        bus.publish(ErrorOccurredEvent(
            error: "guard of \(featureSet) could not be evaluated: \(error)",
            context: featureSet,
            recoverable: true
        ))
        // `AROStandardError`, not `FileHandle`: this file is flipped to
        // `FoundationEssentials`, which has no `FileHandle`
        // (Compat/README.md). Arrived from `main` with GitLab #644, where
        // the file is not flipped and the idiom is correct.
        AROStandardError.write(
            "[ARO] Guard of \(featureSet) could not be evaluated: \(error) — "
            + "the \(kind) did not run.\n")
    }

    private func asBool(_ value: any Sendable) -> Bool {
        Self.strictBool(value) ?? false
    }

    // MARK: - While Loop Execution (GitLab #131)

    /// `when <condition> { … }` — the block spelling of the guard
    /// ARO has always had as a statement suffix (GitLab #516).
    ///
    /// The body runs in the enclosing scope, not a child one: a
    /// guarded block groups statements, it does not introduce a new
    /// place for names to live, so what it binds is visible after it
    /// exactly as if the statements had carried the guard each.
    private func executeWhenStatement(
        _ statement: WhenStatement,
        context: ExecutionContext
    ) async throws {
        let condition = try await expressionEvaluator.evaluate(statement.condition, context: context)
        guard asBool(condition) else { return }

        for bodyStatement in statement.body {
            try await executeStatement(bodyStatement, context: context)
            // A response inside the block ends the feature set, the
            // same way it does inside a loop body.
            if context.getResponse() != nil { return }
        }
    }

    private func executeWhileLoop(
        _ loop: WhileLoop,
        context: ExecutionContext
    ) async throws {
        context.enterMutableScope()
        defer { context.exitMutableScope() }

        while true {
            // Evaluate condition
            let condValue = try await expressionEvaluator.evaluate(loop.condition, context: context)
            guard asBool(condValue) else { break }

            // Execute body statements
            do {
                for statement in loop.body {
                    try await executeStatement(statement, context: context)
                    // Stop body early if a response was set
                    if context.getResponse() != nil { return }
                }
            } catch is BreakSignal {
                break
            }
        }
    }
}

/// Thrown by `break` statements to exit the enclosing while loop
struct BreakSignal: Error {}
