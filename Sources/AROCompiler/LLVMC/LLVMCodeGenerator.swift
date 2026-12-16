// ============================================================
// LLVMCodeGenerator.swift
// ARO Compiler - LLVM Code Generator using Swifty-LLVM API
// ============================================================

#if !os(Windows)
import Foundation
import SwiftyLLVM
import AROParser

/// Result of LLVM code generation
public struct LLVMCodeGenerationResult {
    /// The generated LLVM IR text
    public let irText: String

    /// Path to the emitted file (if applicable)
    public var filePath: String?

    public init(irText: String, filePath: String? = nil) {
        self.irText = irText
        self.filePath = filePath
    }
}

/// Metadata for a statically-linked plugin passed to LLVM IR generation.
/// The object files are linked separately; the code generator only needs
/// the plugin name, YAML, and which symbols exist.
public struct StaticPluginIRInfo {
    public let name: String
    public let yaml: String
    public let availableSymbols: Set<String>

    public init(name: String, yaml: String, availableSymbols: Set<String>) {
        self.name = name
        self.yaml = yaml
        self.availableSymbols = availableSymbols
    }
}

/// Metadata for an embedded Python plugin passed to LLVM IR generation.
public struct EmbeddedPythonPluginIRInfo {
    public let name: String
    public let yaml: String
    public let source: String

    public init(name: String, yaml: String, source: String) {
        self.name = name
        self.yaml = yaml
        self.source = source
    }
}

/// Embedded Python bundle data for LLVM IR generation.
public struct PythonBundleIRInfo {
    /// Zipped Python stdlib (nil if no Python plugins)
    public let stdlibZipPath: String?
    /// Zipped pip dependencies (nil if no requirements)
    public let depsZipPath: String?

    public init(stdlibZipPath: String? = nil, depsZipPath: String? = nil) {
        self.stdlibZipPath = stdlibZipPath
        self.depsZipPath = depsZipPath
    }
}

/// LLVM Code Generator using the Swifty-LLVM API for type-safe IR generation
/// with source-location-aware error messages
public final class LLVMCodeGenerator {
    // MARK: - Components

    private var ctx: LLVMCodeGenContext!
    private var types: LLVMTypeMapper!
    private var externals: LLVMExternalDeclEmitter!

    /// Pure AST → JSON serialization (issue #334). Stateless, so it can be
    /// created up-front and shared with the modifier binder.
    private let serializer = ExpressionSerializer()

    /// Builds result/object descriptor structs for action calls (issue #334).
    private var descriptors: DescriptorBuilder!

    /// Binds query/range modifiers and value sources into the runtime
    /// context before an action call (issue #334).
    private var binder: ModifierBinder!
    /// Issue #231 — DWARF emitter. Populated only when the host LLVM
    /// install accepts the DI setup; nil means "emit IR without
    /// debug info" (compatible with what AROCompiler shipped before).
    private var debugInfo: LLVMDebugInfoEmitter?

    /// Issue #231 — source-file provenance for DWARF. `sourceDirectory`
    /// is the app's absolute source directory (`DW_AT_comp_dir`);
    /// `sourceFileMap` maps each feature-set name to the basename of the
    /// `.aro` file it came from; `entryFilename` is the basename of the
    /// file holding `Application-Start` and is the fallback for any name
    /// not in the map. These thread the real origin file through to the
    /// emitter — without them lldb attributes code to a synthesized
    /// `Entry Point.aro` instead of the true source file.
    private var sourceDirectory: String = ""
    private var sourceFileMap: [String: String] = [:]
    private var entryFilename: String = "aro_program.aro"

    // MARK: - State

    private var globalRuntime: GlobalVariable?

    /// Emit a test-harness `main` instead of the application's (GitLab #694).
    ///
    /// Set by `aro build --tests`, which is how `aro test --compiled` gets a
    /// binary that runs the program's colocated tests. The feature-set bodies
    /// are generated identically in both modes — that is the point: a test has
    /// to exercise the same code the shipped binary runs. Only `main` differs.
    private var testHarness = false
    /// Stack of break target blocks for nested loops (top = innermost loop)
    private var breakBlockStack: [BasicBlock] = []

    /// Every `aro_fs_*` function emitted for this module, in emission order,
    /// paired with the ARO name it was generated from.
    ///
    /// The ARO name is the operationId an HTTP route dispatches on, so the
    /// pair is what `emitFeatureSetRegistration` needs (GitLab #607): the
    /// generated `main` hands both to `aro_register_feature_set`, and route
    /// dispatch reads the table instead of calling `dlsym`.
    ///
    /// They are also anchored in `llvm.used` at the end of `generate()`
    /// (GitLab #616). That is still needed and for a subtler reason than
    /// before: registration takes each function's *address*, which does make
    /// it reachable — but only from `main`, and a linker is free to notice
    /// that the address is stored into a table it cannot see through. The
    /// anchor states the guarantee outright rather than relying on that
    /// analysis going a particular way.
    private var featureSetFunctions: [(aroName: String, symbol: String)] = []

    /// Just the symbols, for `anchorFeatureSetFunctions`.
    private var featureSetFunctionNames: [String] { featureSetFunctions.map(\.symbol) }

    /// Whether the loop at the matching depth of `breakBlockStack` entered a
    /// mutable scope that a `break` has to leave.
    ///
    /// Only `generateWhileLoop` enters one; for-each and range loops do not.
    /// `generateBreakStatement` used to emit `exitMutableScope` unconditionally
    /// (GitLab #664), so a `break` inside a for-each either popped an empty
    /// scope stack or popped the *enclosing* while loop's scope — after which
    /// that loop's rebinds were refused and its variables leaked outward.
    private var breakEntersMutableScope: [Bool] = []

    // MARK: - Initialization

    /// The triple to emit for, when it is not the host's — the musl
    /// target (GitLab #606, #615). nil emits for the host, as always.
    public var targetTriple: String?

    public init() {}

    // MARK: - Main Entry Point

    /// Generates LLVM IR for the given analyzed program
    /// - Parameters:
    ///   - program: The analyzed ARO program
    ///   - openAPISpecJSON: Optional OpenAPI specification as JSON string
    ///   - templatesJSON: Optional templates dictionary as JSON string (ARO-0050)
    ///   - storesJSON: Optional .store seed dictionary as JSON string (ARO-0073 §6)
    ///   - embeddedPlugins: Optional array of plugin libraries to embed in the binary (legacy base64)
    ///   - staticPlugins: Optional array of statically-linked plugin metadata (native plugins)
    ///   - pythonPlugins: Optional array of embedded Python plugin metadata
    ///   - pythonBundle: Optional Python stdlib/deps bundle paths
    ///   - linkMode: How the binary will be linked ("static" / "dynamic"),
    ///     baked into `main` so the runtime can answer "may I dlopen a plugin?"
    ///     from the build's decision rather than probing the loader (GitLab #618)
    /// - Returns: Code generation result with IR text
    /// - Throws: LLVMCodeGenError if generation fails
    public func generate(
        program: AnalyzedProgram,
        openAPISpecJSON: String? = nil,
        templatesJSON: String? = nil,
        storesJSON: String? = nil,
        embeddedPlugins: [(name: String, yaml: String, base64Library: String)]? = nil,
        staticPlugins: [StaticPluginIRInfo]? = nil,
        pythonPlugins: [EmbeddedPythonPluginIRInfo]? = nil,
        pythonBundle: PythonBundleIRInfo? = nil,
        linkMode: String? = nil,
        sourceFilename: String? = nil,
        sourceDirectory: String? = nil,
        sourceFileMap: [String: String]? = nil,
        testHarness: Bool = false
    ) throws -> LLVMCodeGenerationResult {
        self.testHarness = testHarness

        // Issue #231 — capture source-file provenance for DWARF emission.
        self.sourceDirectory = sourceDirectory ?? ""
        self.sourceFileMap = sourceFileMap ?? [:]
        self.entryFilename = sourceFilename ?? "aro_program.aro"

        // Initialize components
        featureSetFunctions = []
        ctx = LLVMCodeGenContext(moduleName: "aro_program")
        types = LLVMTypeMapper(context: ctx)
        externals = LLVMExternalDeclEmitter(context: ctx, types: types)
        descriptors = DescriptorBuilder(context: ctx, types: types)
        binder = ModifierBinder(context: ctx, externals: externals, serializer: serializer)

        // Issue #231 — DWARF emitter. Function-level debug info: each
        // feature set gets a DISubprogram. lldb backtraces report
        // `.aro` filenames + lines instead of raw addresses. Optional
        // by virtue of failable init — if LLVM rejects the metadata
        // setup we fall back to a no-DI emit rather than failing the
        // whole compile.
        debugInfo = LLVMDebugInfoEmitter(
            swiftyModule: ctx.module,
            primaryFilename: entryFilename,
            directory: self.sourceDirectory,
            producerVersion: "ARO compiler"
        )

        // Set up module target
        setupModuleTarget()

        // Declare external functions
        externals.declareAllExternals()

        // Create global runtime variable
        createGlobalRuntime()

        // Validate entry point
        try validateEntryPoint(program)

        // Collect and emit string constants
        let stringCollector = StringConstantCollector(context: ctx)
        stringCollector.collect(from: program, openAPISpecJSON: openAPISpecJSON, templatesJSON: templatesJSON, storesJSON: storesJSON, embeddedPlugins: embeddedPlugins, staticPlugins: staticPlugins, pythonPlugins: pythonPlugins)

        // Generate feature set functions
        for analyzedFS in program.featureSets {
            generateFeatureSet(analyzedFS)
        }

        // Generate main function
        generateMainFunction(program: program, openAPISpecJSON: openAPISpecJSON, templatesJSON: templatesJSON, storesJSON: storesJSON, embeddedPlugins: embeddedPlugins, staticPlugins: staticPlugins, pythonPlugins: pythonPlugins, pythonBundle: pythonBundle, linkMode: linkMode)

        // GitLab #616 — keep the linker from deleting feature sets that only
        // `dlsym` ever names. Must run after every feature set exists.
        anchorFeatureSetFunctions()

        // Fail explicitly if any errors were recorded during generation
        if ctx.hasErrors {
            let messages = ctx.errors.map(\.description).joined(separator: "\n")
            throw LLVMCodeGenError.llvmInternalError(
                message: "Code generation failed with \(ctx.errors.count) error(s):\n\(messages)"
            )
        }

        // Issue #231 — flush pending DI metadata before module
        // verification reads it. Must run exactly once; subsequent
        // passes through `generate()` create a fresh emitter above.
        debugInfo?.finalize()
        debugInfo = nil

        // Verify module
        try verifyModule()

        // Get IR text
        let irText = ctx.module.description

        return LLVMCodeGenerationResult(irText: irText)
    }

    // MARK: - Module Setup

    private func setupModuleTarget() {
        // An explicit target wins: a musl object carries the musl triple,
        // never the host's gnu or darwin one (GitLab #606).
        if let targetTriple {
            // A cross triple whose target this process never initialised
            // leaves the module unstamped; the emitter passes the same
            // triple to `llc -mtriple` / `clang -target`, which decides the
            // object either way.
            if let target = try? Target(triple: targetTriple) {
                ctx.module.target = target
            }
            return
        }
        // Set target triple based on platform
        // The version comes from `MacOSDeploymentTarget`, not a literal: it
        // has to match the runtime archive this object is linked against, and
        // `14.0.0` did not (GitLab #601). See ARO-0093 §macOS.
        #if arch(arm64) && os(macOS)
        if let target = try? Target(triple: MacOSDeploymentTarget.triple(arch: "arm64")) {
            ctx.module.target = target
        }
        #elseif arch(x86_64) && os(macOS)
        if let target = try? Target(triple: MacOSDeploymentTarget.triple(arch: "x86_64")) {
            ctx.module.target = target
        }
        #elseif os(Linux) && arch(x86_64)
        if let target = try? Target(triple: "x86_64-unknown-linux-gnu") {
            ctx.module.target = target
        }
        #elseif os(Linux) && arch(arm64)
        if let target = try? Target(triple: "aarch64-unknown-linux-gnu") {
            ctx.module.target = target
        }
        #endif
    }

    private func createGlobalRuntime() {
        globalRuntime = ctx.module.addGlobalVariable("global_runtime", ctx.ptrType)
        ctx.module.setLinkage(.internal, for: globalRuntime!)
        // Initialize to null
        ctx.module.setInitializer(ctx.ptrType.null, for: globalRuntime!)
    }

    // MARK: - Validation

    private func validateEntryPoint(_ program: AnalyzedProgram) throws {
        // A test-harness binary's entry point is the test list, not
        // `Application-Start` — which it never calls, because a test run must
        // not start the application's servers and watchers (GitLab #694). So a
        // directory holding only test feature sets builds as a harness, and the
        // test feature sets are what must not be empty.
        if testHarness {
            let tests = program.featureSets.filter {
                TestFeatureSetNaming.isTest(activity: $0.featureSet.businessActivity)
            }
            if tests.isEmpty {
                throw LLVMCodeGenError.noEntryPoint
            }
            return
        }

        let entryPoints = program.featureSets.filter {
            $0.featureSet.name == "Application-Start"
        }

        if entryPoints.isEmpty {
            throw LLVMCodeGenError.noEntryPoint
        }
        // Allow multiple Application-Start for module imports
        // The last one is the main application's entry point
    }

    private func verifyModule() throws {
        do {
            try ctx.module.verify()
        } catch {
            throw LLVMCodeGenError.moduleVerificationFailed(message: "\(error)")
        }
    }

    // MARK: - Feature Set Generation

    private func generateFeatureSet(_ analyzed: AnalyzedFeatureSet) {
        let fs = analyzed.featureSet
        // Use unique function name for Application-Start/End to support module imports
        // and avoid collisions between Success/Error variants
        let funcName: String
        if fs.name == "Application-Start" {
            funcName = applicationStartFunctionName(fs.businessActivity)
        } else if fs.name == "Application-End" {
            funcName = applicationEndFunctionName(fs.businessActivity)
        } else {
            funcName = featureSetFunctionName(fs.name)
        }

        // Create function
        let funcType = types.featureSetFunctionType
        let function = ctx.module.declareFunction(funcName, funcType)
        ctx.currentFunction = function
        // Remembered for two jobs: registering the feature set by name so
        // HTTP dispatch can find it (GitLab #607), and anchoring it against
        // dead-stripping (GitLab #616).
        featureSetFunctions.append((aroName: fs.name, symbol: funcName))

        // Issue #231 — attach a DISubprogram so lldb can map this
        // function back to its `.aro` source location. Use the real
        // origin file for this feature set (threaded via sourceFileMap);
        // fall back to the entry file for any name not in the map.
        if let debugInfo {
            let sourceFile = sourceFileMap[fs.name] ?? entryFilename
            let line = fs.span.start.line
            debugInfo.beginFunction(
                function: function,
                name: fs.name,
                linkageName: funcName,
                file: sourceFile,
                line: line
            )
        }

        // Create entry block
        let entryBlock = ctx.module.appendBlock(named: "entry", to: function)
        ctx.setInsertionPoint(atEndOf: entryBlock)

        // Get context parameter
        let ctxParam = function.parameters[0]
        ctx.currentContextVar = ctxParam

        // Allocate result storage — always in entry block via atEntryOf.
        let resultPtr = ctx.module.insertAlloca(ctx.ptrType, atEntryOf: function)
        ctx.currentResultPtr = resultPtr

        // Initialize result to null
        ctx.module.insertStore(ctx.ptrType.null, to: resultPtr, at: ctx.insertionPoint)

        // Feature-set-level when/where guard: if present, skip execution when condition is false.
        // This implements `(Name: Event Handler) where <event: field> == "value" { ... }`.
        // The guard is evaluated at runtime against the handler's context (which has event bound).
        if let guardCond = fs.whenCondition {
            let guardTrueBlock = ctx.module.appendBlock(named: "guard_true", to: function)
            let guardFalseBlock = ctx.module.appendBlock(named: "guard_false", to: function)

            let condJSON = ctx.stringConstant(serializer.serializeExpression(guardCond))
            let guardResult = ctx.module.insertCall(
                externals.evaluateWhenGuard,
                on: [ctxParam, condJSON],
                at: ctx.insertionPoint
            )
            let guardPassed = ctx.module.insertIntegerComparison(
                .ne, guardResult, ctx.i32Type.zero, at: ctx.insertionPoint
            )
            ctx.module.insertCondBr(if: guardPassed, then: guardTrueBlock, else: guardFalseBlock, at: ctx.insertionPoint)

            // Guard false: return null immediately (skip this handler)
            ctx.setInsertionPoint(atEndOf: guardFalseBlock)
            ctx.module.insertReturn(ctx.ptrType.null, at: ctx.insertionPoint)

            // Guard true: continue with body
            ctx.setInsertionPoint(atEndOf: guardTrueBlock)
        }

        // Create control flow blocks
        let normalReturnBlock = ctx.module.appendBlock(named: "normal_return", to: function)
        let errorExitBlock = ctx.module.appendBlock(named: "error_exit", to: function)

        // A `Return` ends the feature set here, exactly as it does in the
        // interpreter — see `currentEarlyReturnBlock`.
        ctx.currentEarlyReturnBlock = normalReturnBlock
        defer { ctx.currentEarlyReturnBlock = nil }

        // Generate statements
        for (index, statement) in fs.statements.enumerated() {
            ctx.currentSourceSpan = statement.span
            // Issue #231 phase 2 — push the source line onto the IR
            // builder so every instruction emitted for this statement
            // carries a `!dbg` reference back to the .aro line. lldb
            // uses this metadata for `breakpoint set --file --line`
            // resolution in compiled binaries.
            debugInfo?.setLocation(
                at: ctx.insertionPoint,
                line: statement.span.start.line,
                column: statement.span.start.column
            )
            generateStatement(statement, index: index, errorBlock: errorExitBlock)
        }
        // Clear before the epilogue so return/cleanup instructions
        // don't claim a line that doesn't exist in source.
        debugInfo?.clearLocation(at: ctx.insertionPoint)

        // Branch to normal return
        ctx.module.insertBr(to: normalReturnBlock, at: ctx.insertionPoint)

        // Normal return block
        ctx.setInsertionPoint(atEndOf: normalReturnBlock)
        // Feature-set exit is a force point (ARO-0088 §3): anything deferred and
        // never read still has to run, and a failure has to reach the context's
        // error slot — the per-statement check ran while it was still in flight.
        _ = ctx.module.insertCall(externals.contextDrainDeferred, on: [ctxParam], at: ctx.insertionPoint)
        let finalResult = ctx.module.insertLoad(ctx.ptrType, from: resultPtr, at: ctx.insertionPoint)
        ctx.module.insertReturn(finalResult, at: ctx.insertionPoint)

        // Error exit block
        ctx.setInsertionPoint(atEndOf: errorExitBlock)
        _ = ctx.module.insertCall(externals.contextDrainDeferred, on: [ctxParam], at: ctx.insertionPoint)
        _ = ctx.module.insertCall(externals.contextPrintError, on: [ctxParam], at: ctx.insertionPoint)
        ctx.module.insertReturn(ctx.ptrType.null, at: ctx.insertionPoint)
    }

    /// Registers every compiled feature set by its ARO name (GitLab #607).
    ///
    /// One `aro_register_feature_set(name, &aro_fs_name)` per feature set,
    /// emitted into `main` during bootstrap. The name is the feature set's
    /// own — which for an HTTP handler is the `operationId` the contract
    /// names — so dispatch is a dictionary lookup on exactly the string the
    /// route table already holds, with no mangling to keep in sync between
    /// the compiler and the runtime. That agreement was previously
    /// maintained by hand in two places, and the comment in `ServiceBridge`
    /// saying "must match LLVMCodeGenerator.mangleFeatureSetName()" is the
    /// kind of instruction that is only ever read after it has been broken.
    private func emitFeatureSetRegistration(at ip: InsertionPoint) {
        for entry in featureSetFunctions {
            guard let function = ctx.module.function(named: entry.symbol) else { continue }
            let nameStr = ctx.stringConstant(entry.aroName)
            _ = ctx.module.insertCall(
                externals.registerFeatureSet,
                on: [nameStr, function],
                at: ip
            )
        }
    }

    /// Anchors every compiled feature set in `llvm.used` (GitLab #616).
    ///
    /// A compiled binary calls `aro_fs_application_start_*` from `main` and
    /// nothing else: HTTP routes arrive at `ServiceBridge`'s
    /// `dlsym(dlopen(nil), "aro_fs_<operationId>")`, which is a lookup no
    /// linker can see. With link-time dead-code elimination on, `-dead_strip`
    /// deleted three of the four feature sets in `Examples/HTTPServer` and the
    /// server answered 501 for every route it had been asked to serve.
    ///
    /// `llvm.used` is the portable way to say "a symbol is reachable by a
    /// mechanism the compiler cannot model": it lowers to `.no_dead_strip` on
    /// Mach-O and to `SHF_GNU_RETAIN` on ELF, so `-dead_strip` and
    /// `--gc-sections` both leave these functions alone while still collecting
    /// the runtime code around them.
    private func anchorFeatureSetFunctions() {
        let anchored: [IRValue] = featureSetFunctionNames.compactMap { ctx.module.function(named: $0) }
        guard !anchored.isEmpty else { return }

        let arrayType = types.pointerArrayType(count: anchored.count)
        let used = ctx.module.addGlobalVariable("llvm.used", arrayType)
        ctx.module.setLinkage(.appending, for: used)
        ctx.module.setInitializer(
            ArrayConstant(of: ctx.ptrType, containing: anchored, in: &ctx.module),
            for: used
        )
    }

    private func featureSetFunctionName(_ name: String) -> String {
        let sanitized = name
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        return "aro_fs_\(sanitized)"
    }

    /// Generate unique function name for Application-Start using business activity
    private func applicationStartFunctionName(_ businessActivity: String) -> String {
        let sanitized = businessActivity
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        return "aro_fs_application_start_\(sanitized)"
    }

    /// Generate unique function name for Application-End using business activity
    private func applicationEndFunctionName(_ businessActivity: String) -> String {
        let sanitized = businessActivity
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        return "aro_fs_application_end_\(sanitized)"
    }

    // MARK: - Statement Generation

    /// Handler for a single concrete `Statement` subtype. Each handler performs
    /// the (checked) downcast and delegates to the corresponding `generate...`
    /// method on the generator instance it is given.
    ///
    /// Using a method-reference-style table (`(LLVMCodeGenerator) -> (...) -> Void`)
    /// lets the dispatch stay a stored `static let` with no captured `self`,
    /// no reference cycles, and no per-instance setup work — while still giving
    /// us a single place to register new statement types (issue #170).
    typealias StatementHandler = (LLVMCodeGenerator) -> (Statement, Int, BasicBlock) -> Void

    // Invariant — held by inspection, not by the compiler (#351):
    //   1. The dictionary is initialised once in this `let`
    //      declaration and never mutated afterwards.
    //   2. The closure values capture *no* state. Each one only
    //      forwards to an instance method on the
    //      `LLVMCodeGenerator` argument passed in at dispatch
    //      time — there is no shared `self`, no `gen` reference
    //      stored in the outer closure beyond the curry, and no
    //      static mutable storage they reach into.
    //
    // With that, concurrent reads from any thread are race-free
    // and `nonisolated(unsafe)` is sound under Swift 6 strict
    // concurrency. (We can't drop the annotation: the closure
    // type can't be `@Sendable` because `LLVMCodeGenerator` is a
    // mutable class.)
    //
    // If a future change wants per-instance handler tables or
    // mutable registration, restructure this into an instance
    // member and remove `nonisolated(unsafe)`.
    nonisolated(unsafe) private static let statementHandlers: [ObjectIdentifier: StatementHandler] = [
        ObjectIdentifier(AROStatement.self): { gen in
            { stmt, index, errorBlock in
                guard let aroStmt = stmt as? AROStatement else { return }
                gen.generateAROStatement(aroStmt, index: index, errorBlock: errorBlock)
            }
        },
        ObjectIdentifier(MatchStatement.self): { gen in
            { stmt, index, errorBlock in
                guard let matchStmt = stmt as? MatchStatement else { return }
                gen.generateMatchStatement(matchStmt, index: index, errorBlock: errorBlock)
            }
        },
        ObjectIdentifier(ForEachLoop.self): { gen in
            { stmt, index, errorBlock in
                guard let forEachStmt = stmt as? ForEachLoop else { return }
                gen.generateForEachLoop(forEachStmt, index: index, errorBlock: errorBlock)
            }
        },
        ObjectIdentifier(RangeLoop.self): { gen in
            { stmt, index, errorBlock in
                guard let rangeStmt = stmt as? RangeLoop else { return }
                gen.generateRangeLoop(rangeStmt, index: index, errorBlock: errorBlock)
            }
        },
        ObjectIdentifier(WhileLoop.self): { gen in
            { stmt, index, errorBlock in
                guard let whileStmt = stmt as? WhileLoop else { return }
                gen.generateWhileLoop(whileStmt, index: index, errorBlock: errorBlock)
            }
        },
        ObjectIdentifier(BreakStatement.self): { gen in
            { _, index, _ in
                gen.generateBreakStatement(index: index)
            }
        },
        ObjectIdentifier(PublishStatement.self): { gen in
            { stmt, index, errorBlock in
                guard let publishStmt = stmt as? PublishStatement else { return }
                gen.generatePublishStatement(publishStmt, index: index, errorBlock: errorBlock)
            }
        },
        ObjectIdentifier(RequireStatement.self): { gen in
            { stmt, index, errorBlock in
                guard let requireStmt = stmt as? RequireStatement else { return }
                gen.generateRequireStatement(requireStmt, index: index, errorBlock: errorBlock)
            }
        },
        ObjectIdentifier(WhenStatement.self): { gen in
            { stmt, index, errorBlock in
                guard let whenStmt = stmt as? WhenStatement else { return }
                gen.generateWhenStatement(whenStmt, index: index, errorBlock: errorBlock)
            }
        },
        ObjectIdentifier(PipelineStatement.self): { gen in
            { stmt, index, errorBlock in
                // ARO-0067: A pipeline is just a sequence of ARO statements where
                // each stage's object is the previous stage's result. The parser
                // has already rewritten the stages to reference the chained names,
                // so we can emit them sequentially like plain statements.
                guard let pipeline = stmt as? PipelineStatement else { return }
                for (stageOffset, stage) in pipeline.stages.enumerated() {
                    gen.generateAROStatement(stage, index: index * 1000 + stageOffset, errorBlock: errorBlock)
                }
            }
        },
    ]

    /// Return the set of statement metatypes that have a registered handler.
    /// Used by the test suite to guard against regressions when new statement
    /// types are added to the AST without a corresponding code-gen entry.
    internal static var supportedStatementTypeIdentifiers: Set<ObjectIdentifier> {
        Set(statementHandlers.keys)
    }

    private func generateStatement(_ statement: Statement, index: Int, errorBlock: BasicBlock) {
        let key = ObjectIdentifier(type(of: statement))
        if let handler = Self.statementHandlers[key] {
            handler(self)(statement, index, errorBlock)
            return
        }
        // Unsupported statement type — record a fatal compilation error.
        // This will cause generation to abort before LLVM module verification.
        let typeName = String(describing: type(of: statement))
        ctx.recordError(.invalidExpression(
            description: "Statement type '\(typeName)' is not supported in compiled mode (aro build). "
                + "Use interpreter mode (aro run) or add codegen support for this statement type.",
            span: statement.span
        ))
    }

    private func generateAROStatement(_ statement: AROStatement, index: Int, errorBlock: BasicBlock) {
        let prefix = "s\(index)"
        let ip = ctx.insertionPoint

        // Track merge block for when guard
        var guardMergeBlock: BasicBlock?

        // Handle when guard if present
        if let condition = statement.statementGuard.condition {
            let skipBlock = ctx.module.appendBlock(named: "\(prefix)_skip", to: ctx.currentFunction!)
            let bodyBlock = ctx.module.appendBlock(named: "\(prefix)_body", to: ctx.currentFunction!)
            let mergeBlock = ctx.module.appendBlock(named: "\(prefix)_merge", to: ctx.currentFunction!)

            guardMergeBlock = mergeBlock

            // Evaluate guard condition
            let conditionJSON = ctx.stringConstant(serializer.serializeExpression(condition))
            let guardResult = ctx.module.insertCall(
                externals.evaluateWhenGuard,
                on: [ctx.currentContextVar!, conditionJSON],
                at: ip
            )

            // Check if guard passed
            let guardPassed = ctx.module.insertIntegerComparison(
                .ne, guardResult, ctx.i32Type.zero, at: ip
            )

            ctx.module.insertCondBr(if: guardPassed, then: bodyBlock, else: skipBlock, at: ip)

            // Add terminator to skip block - branch directly to merge
            ctx.setInsertionPoint(atEndOf: skipBlock)
            ctx.module.insertBr(to: mergeBlock, at: ctx.insertionPoint)

            // Continue in body block
            ctx.setInsertionPoint(atEndOf: bodyBlock)
        }

        // Build result descriptor
        let resultDesc = descriptors.buildResultDescriptor(statement.result, prefix: prefix)

        // Build object descriptor
        let objectDesc = descriptors.buildObjectDescriptor(statement.object, prefix: prefix)

        // Clear this statement's framework variables before binding fresh ones.
        // Without this, a modifier from an earlier statement persists and
        // contaminates the next one — "Retrieve all" after "Retrieve where key
        // is X" would still filter by key = X, and a `join` with no `with`
        // clause would reuse the previous `join`'s separator (GitLab #552).
        // `_with_` carries the same risk for payloads: Store reads it to decide
        // whether the statement named an inline record, so a leftover binding
        // would make the next `Store the <x> into the <repo>.` store the wrong
        // value (GitLab #515).
        //
        // One bridge call, not one per name. The sweep lives on the runtime
        // side in `aro_context_clear_transients`, over
        // `FrameworkVariables.transientKeys` — the same constant
        // `FeatureSetExecutor.executeAROStatement` iterates, so the two modes
        // clear exactly the same names. (That list used to be written out here
        // by hand and covered 14 of the interpreter's 21, so seven modifiers
        // leaked in compiled mode only.)
        //
        // Emitting it as 21 `aro_variable_unbind` calls put 21 C-ABI
        // crossings, string conversions and dictionary removals in front of
        // every statement, inside loop bodies included — 21 million of them
        // for a ten-statement loop over 100 000 elements, almost all finding
        // nothing to remove (GitLab #714).
        _ = ctx.module.insertCall(
            externals.contextClearTransients,
            on: [ctx.currentContextVar!],
            at: ctx.insertionPoint)

        // GitLab #906: the `as <Type>` annotation, as a modifier. It has no
        // slot in the C result descriptor, so this is how it reaches both the
        // expression evaluator (which must pick its arithmetic *before*
        // evaluating) and the action (which coerces afterwards).
        binder.bindResultTypeAnnotation(statement.result.asType)

        // Bind query modifiers if present
        binder.bindQueryModifiers(statement.queryModifiers)

        // Bind range modifiers if present
        binder.bindRangeModifiers(statement.rangeModifiers)

        // Bind value source if present
        binder.bindValueSource(
            statement.valueSource, prefix: prefix, asType: statement.result.asType)

        // `Start the <socket-server> with { port: 9123 }.` has nowhere to put
        // the map except the object slot, so it parses as `with the
        // <_expression_>` rather than as a `rangeModifiers.withClause`. The
        // interpreter binds that value to `_with_` as well as `_expression_`
        // (`FeatureSetExecutor.executeAROStatement`); this path bound only
        // `_expression_`, so every action that reads `_with_` saw nothing once
        // compiled — the socket server above bound its default 9000 and
        // reported success (GitLab #887).
        //
        // An alias of the value already computed, not a second evaluation:
        // re-serialising the expression here would run its side effects twice.
        if statement.object.preposition == .with,
           statement.object.noun.base == "_expression_" {
            let expressionName = ctx.stringConstant("_expression_")
            let withName = ctx.stringConstant("_with_")
            let expressionValue = ctx.module.insertCall(
                externals.variableResolve,
                on: [ctx.currentContextVar!, expressionName],
                at: ctx.insertionPoint
            )
            _ = ctx.module.insertCall(
                externals.variableBindValue,
                on: [ctx.currentContextVar!, withName, expressionValue],
                at: ctx.insertionPoint
            )
            // `aro_variable_resolve` hands back a passRetained box; the inner
            // value is now in the context under both names, so the wrapper goes.
            _ = ctx.module.insertCall(
                externals.valueFree, on: [expressionValue], at: ctx.insertionPoint)
        }

        // Call action function
        let verb = statement.action.verb.lowercased()
        let actionResult: IRValue

        if let actionFunc = externals.actionFunction(for: verb) {
            // Known built-in action
            actionResult = ctx.module.insertCall(
                actionFunc,
                on: [ctx.currentContextVar!, resultDesc, objectDesc],
                at: ctx.insertionPoint
            )
        } else {
            // Unknown verb - use dynamic action for plugin-provided custom actions
            let verbStr = ctx.stringConstant(verb)
            actionResult = ctx.module.insertCall(
                externals.actionDynamic,
                on: [verbStr, ctx.currentContextVar!, resultDesc, objectDesc],
                at: ctx.insertionPoint
            )
        }

        // Free the PREVIOUS result box before overwriting resultPtr.
        // aro_value_free handles null safely (initial value is null).
        // The final result stored here is returned by the function and freed by the caller.
        let prevResult = ctx.module.insertLoad(ctx.ptrType, from: ctx.currentResultPtr!, at: ctx.insertionPoint)
        _ = ctx.module.insertCall(externals.valueFree, on: [prevResult], at: ctx.insertionPoint)

        // Store new result
        ctx.module.insertStore(actionResult, to: ctx.currentResultPtr!, at: ctx.insertionPoint)

        // Check for action errors - halt execution if any action fails
        // This matches interpreter behavior where errors stop execution
        let hasError = ctx.module.insertCall(
            externals.contextHasError,
            on: [ctx.currentContextVar!],
            at: ctx.insertionPoint
        )
        let errorOccurred = ctx.module.insertIntegerComparison(
            .ne, hasError, ctx.i32Type.zero, at: ctx.insertionPoint
        )

        let continueBlock = ctx.module.appendBlock(
            named: "\(prefix)_continue",
            to: ctx.currentFunction!
        )

        ctx.module.insertCondBr(
            if: errorOccurred,
            then: errorBlock,
            else: continueBlock,
            at: ctx.insertionPoint
        )

        ctx.setInsertionPoint(atEndOf: continueBlock)

        // `Return` ends the feature set. The interpreter stops at the first
        // response it sees; a compiled binary used to run every remaining
        // statement, so a guarded base case like
        // `Return … with { depth: <v> } when <v> <= 0.` set the response and
        // then fell through into the recursive call below it — which is why a
        // recursive action never terminated in a binary (GitLab #473).
        if isFeatureSetTerminator(statement), let earlyReturn = ctx.currentEarlyReturnBlock {
            ctx.module.insertBr(to: earlyReturn, at: ctx.insertionPoint)

            // Guarded: carry on in the merge block, which the skip path reaches
            // when the guard does not fire. Unguarded: whatever follows is dead
            // code, but it still has to land in a block with no terminator.
            let continuation = guardMergeBlock
                ?? ctx.module.appendBlock(named: "\(prefix)_after_return", to: ctx.currentFunction!)
            ctx.setInsertionPoint(atEndOf: continuation)
            return
        }

        // If we had a when guard, branch to merge block and continue from there
        if let mergeBlock = guardMergeBlock {
            ctx.module.insertBr(to: mergeBlock, at: ctx.insertionPoint)
            ctx.setInsertionPoint(atEndOf: mergeBlock)
        }
    }

    /// Whether this statement ends the feature set when it executes.
    ///
    /// `Return` only — `Throw` already routes through the error path, and the
    /// other verbs `ActionSemanticRole` files under `.response` (`Render`,
    /// `Repaint`) paint a terminal and carry on.
    private func isFeatureSetTerminator(_ statement: AROStatement) -> Bool {
        statement.action.verb.lowercased() == "return"
    }

    // MARK: - Control Flow (Stubs)

    private func generateMatchStatement(_ statement: MatchStatement, index: Int, errorBlock: BasicBlock) {
        let prefix = "match\(index)"

        // Create end block for after the match
        let endBlock = ctx.module.appendBlock(named: "\(prefix)_end", to: ctx.currentFunction!)

        // Create subject JSON for pattern matching
        let subjectJSON = ctx.stringConstant(serializer.serializeMatchSubject(statement.subject))

        // Generate code for each case
        for (caseIndex, caseClause) in statement.cases.enumerated() {
            let casePrefix = "\(prefix)_case\(caseIndex)"

            // Create blocks for this case
            let caseBodyBlock = ctx.module.appendBlock(named: "\(casePrefix)_body", to: ctx.currentFunction!)
            let caseNextBlock = ctx.module.appendBlock(named: "\(casePrefix)_next", to: ctx.currentFunction!)

            // Evaluate if pattern matches
            let patternJSON = ctx.stringConstant(serializer.serializePattern(caseClause.pattern))
            let matchResult = ctx.module.insertCall(
                externals.matchPattern,
                on: [ctx.currentContextVar!, subjectJSON, patternJSON],
                at: ctx.insertionPoint
            )

            // Check if matched
            let matched = ctx.module.insertIntegerComparison(
                .ne, matchResult, ctx.i32Type.zero, at: ctx.insertionPoint
            )

            // Branch based on match result
            ctx.module.insertCondBr(if: matched, then: caseBodyBlock, else: caseNextBlock, at: ctx.insertionPoint)

            // Generate case body
            ctx.setInsertionPoint(atEndOf: caseBodyBlock)

            // Generate statements in the case body
            for (stmtIndex, stmt) in caseClause.body.enumerated() {
                generateStatement(stmt, index: index * 100 + caseIndex * 10 + stmtIndex, errorBlock: errorBlock)
            }

            // Branch to end after case body
            ctx.module.insertBr(to: endBlock, at: ctx.insertionPoint)

            // Continue from next block for subsequent cases
            ctx.setInsertionPoint(atEndOf: caseNextBlock)
        }

        // Handle otherwise clause if present
        if let otherwiseStmts = statement.otherwise {
            for (stmtIndex, stmt) in otherwiseStmts.enumerated() {
                generateStatement(stmt, index: index * 100 + statement.cases.count * 10 + stmtIndex, errorBlock: errorBlock)
            }
        }

        // Branch to end block
        ctx.module.insertBr(to: endBlock, at: ctx.insertionPoint)

        // Continue from end block
        ctx.setInsertionPoint(atEndOf: endBlock)
    }

    // MARK: - Loop Body Variable Collection

    /// Collects all variable names that will be bound by statements in the loop body.
    /// This is used to unbind them at the start of each iteration, simulating the
    /// child context behavior of the interpreter.
    ///
    /// GitLab #723: the descent is `AROStatementWalk`'s, so this sees every
    /// body the loop body can contain. The private recursion it replaces
    /// never entered a `when { … }` block, so a binding made inside one was
    /// not unbound between iterations — an immutability error on the second
    /// pass through a loop whose body guards a binding with `when`, in
    /// compiled mode only.
    ///
    /// The item and index variables of a nested `for each` stay out: the
    /// nested loop manages its own. A `RangeLoop`'s variable does not — it
    /// lives in this scope and has to be unbound with the rest, which is why
    /// the containers are walked too rather than only the actions.
    private func collectBoundVariables(from statements: [any Statement]) -> Set<String> {
        var variables = Set<String>()
        for statement in AROStatementWalk.flattenAll(statements) {
            if let aroStatement = statement as? AROStatement {
                variables.insert(aroStatement.result.base)
            } else if let rangeLoop = statement as? RangeLoop {
                variables.insert(rangeLoop.variable)
            }
            // Publish, Require and Break bind nothing; a pipeline's stages
            // arrive as the `AROStatement`s they are (ARO-0067).
        }
        return variables
    }

    /// The name the compiled loop resolves its collection from, plus the
    /// specifiers to walk after resolving it.
    ///
    /// A noun collection resolves its own name. An expression collection
    /// (GitLab #519) has no name, so it is evaluated once — before the loop
    /// blocks, matching the interpreter — and bound to a per-loop framework
    /// variable the rest of the codegen then treats as an ordinary name.
    /// The `_` prefix marks it as a framework variable, which is what makes
    /// re-entering the loop (an outer loop, a re-triggered feature set) legal
    /// under immutability.
    private func bindForEachCollection(_ loop: ForEachLoop, index: Int) -> (base: String, specifiers: [String]) {
        if let noun = loop.collection {
            return (noun.base, noun.specifiers)
        }
        let temp = "_foreach\(index)_collection_"
        if let expression = loop.collectionExpression {
            let tempName = ctx.stringConstant(temp)
            // A range in the collection slot is bound as the span rather than
            // as its elements, so the loop walks `1->10_000_000` in O(1)
            // memory here exactly as the interpreter does (ARO-0089 §3.3,
            // GitLab #546). Everywhere else a range serialises to its
            // elements, which is why this is the only call site that asks for
            // the lazy form.
            let serialized = (expression as? RangeExpression).map(serializer.serializeLazyRange)
                ?? serializer.serializeExpression(expression)
            let exprJSON = ctx.stringConstant(serialized)
            _ = ctx.module.insertCall(
                externals.evaluateAndBind,
                on: [ctx.currentContextVar!, tempName, exprJSON],
                at: ctx.insertionPoint
            )
        }
        return (temp, [])
    }

    private func generateForEachLoop(_ loop: ForEachLoop, index: Int, errorBlock: BasicBlock) {
        let prefix = "foreach\(index)"

        // Evaluate an expression collection into a temporary before any loop
        // block exists, so it runs exactly once on entry.
        let source = bindForEachCollection(loop, index: index)

        // Create loop blocks
        let condBlock = ctx.module.appendBlock(named: "\(prefix)_cond", to: ctx.currentFunction!)
        let bodyBlock = ctx.module.appendBlock(named: "\(prefix)_body", to: ctx.currentFunction!)
        let incrBlock = ctx.module.appendBlock(named: "\(prefix)_incr", to: ctx.currentFunction!)
        let endBlock  = ctx.module.appendBlock(named: "\(prefix)_end",  to: ctx.currentFunction!)

        // Stream path: if the collection variable holds a lazy stream, use the callback-based
        // stream iterator (O(1) memory) instead of the index-based array loop.
        // Only applies when iterating a plain variable (no specifiers).
        //
        // When the stream dispatch is active, `collection` (from aro_variable_resolve) is only
        // defined in the array path. To satisfy LLVM dominance, we introduce a dedicated
        // `arrayEndBlock` that frees `collection` and then falls through to `endBlock`.
        // The stream path jumps directly to `endBlock` (no collection box to free).
        //
        // Not taken when the body contains a `Break` (GitLab #664). The
        // streaming body is generated as its own LLVM function and handed to
        // `aro_runtime_foreach_stream`, which returns `void` — so there is no
        // channel to tell the driver to stop, and no way to branch to the
        // loop's `endBlock` from inside another function. `Break` therefore
        // hit an empty break-target stack and the whole build failed with
        // "break used outside of loop", for a program `aro run` executes
        // happily.
        //
        // The array path supports `Break` today, so choosing it when the body
        // needs one is correct and costs only the O(1) memory property, for
        // exactly the loops that cannot use it anyway. Giving the streaming
        // body a stop signal means changing that C ABI, which is a bigger
        // change than a bug fix should carry.
        let bodyBreaks = containsBreakStatement(loop.body)
        var arrayEndBlock: BasicBlock? = nil
        if source.specifiers.isEmpty && !bodyBreaks {
            arrayEndBlock = ctx.module.appendBlock(named: "\(prefix)_aend", to: ctx.currentFunction!)

            let collVarName = ctx.stringConstant(source.base)
            let isStreamResult = ctx.module.insertCall(
                externals.isStream,
                on: [ctx.currentContextVar!, collVarName],
                at: ctx.insertionPoint
            )
            let isStreamBool = ctx.module.insertIntegerComparison(
                .ne, isStreamResult, ctx.i32Type.zero, at: ctx.insertionPoint
            )
            let streamPath = ctx.module.appendBlock(named: "\(prefix)_stream", to: ctx.currentFunction!)
            let arrayPath  = ctx.module.appendBlock(named: "\(prefix)_array",  to: ctx.currentFunction!)
            ctx.module.insertCondBr(if: isStreamBool, then: streamPath, else: arrayPath, at: ctx.insertionPoint)

            // === Stream path ===
            ctx.setInsertionPoint(atEndOf: streamPath)
            generateStreamForEachLoop(loop, collectionName: source.base, index: index, endBlock: endBlock, errorBlock: errorBlock)

            // === Array path (fall-through to existing logic) ===
            ctx.setInsertionPoint(atEndOf: arrayPath)
        }

        // Resolve collection (with optional specifier for nested properties like <team: members>)
        let collectionName = ctx.stringConstant(source.base)
        var collection = ctx.module.insertCall(
            externals.variableResolve,
            on: [ctx.currentContextVar!, collectionName],
            at: ctx.insertionPoint
        )

        // Handle specifiers to access nested properties.
        // Each aro_dict_get call returns a NEW passRetained box wrapping the nested value,
        // making the previous box unreachable — free it before reassigning.
        for spec in source.specifiers {
            let specName = ctx.stringConstant(spec)
            let prevCollection = collection
            collection = ctx.module.insertCall(
                externals.dictGet,
                on: [collection, specName],
                at: ctx.insertionPoint
            )
            _ = ctx.module.insertCall(externals.valueFree, on: [prevCollection], at: ctx.insertionPoint)
        }

        // Iterator state: a stack-allocated i64 initialised to 0.
        // For arrays: aro_array_get_next uses it as a 0-based index.
        // For LazyDirectoryList: aro_array_get_next increments it as a monotonic counter;
        // the enumerator tracks the actual position internally.
        let statePtr = ctx.module.insertAlloca(ctx.i64Type, at: ctx.insertionPoint)
        ctx.module.insertStore(ctx.i64Type.zero, to: statePtr, at: ctx.insertionPoint)

        // If the caller wants a 0-based iteration index variable, track it separately.
        let iterIndexPtr: IRValue?
        if loop.indexVariable != nil {
            let p = ctx.module.insertAlloca(ctx.i64Type, at: ctx.insertionPoint)
            ctx.module.insertStore(ctx.i64Type.zero, to: p, at: ctx.insertionPoint)
            iterIndexPtr = p
        } else {
            iterIndexPtr = nil
        }

        // Jump to condition check
        ctx.module.insertBr(to: condBlock, at: ctx.insertionPoint)

        // === Condition Block ===
        // Call aro_array_get_next_ctx — context-aware cooperative variant that uses
        // PipelinedDirectoryIterator + driver channel for zero-overhead pipelined iteration.
        // Falls back to synchronous aro_array_get_next for eager arrays.
        ctx.setInsertionPoint(atEndOf: condBlock)

        let nextElem = ctx.module.insertCall(
            externals.arrayGetNextCtx,
            on: [ctx.currentContextVar!, collection, statePtr],
            at: ctx.insertionPoint
        )
        let isNull = ctx.module.insertIntegerComparison(
            .eq, nextElem, ctx.ptrType.null, at: ctx.insertionPoint
        )
        // When stream dispatch is active, jump to arrayEndBlock (frees collection) then endBlock.
        // Otherwise jump directly to endBlock (collection freed there, as before).
        let arrayDoneBlock = arrayEndBlock ?? endBlock
        ctx.module.insertCondBr(if: isNull, then: arrayDoneBlock, else: bodyBlock, at: ctx.insertionPoint)

        // === Body Block ===
        ctx.setInsertionPoint(atEndOf: bodyBlock)

        // Unbind and rebind item variable for this iteration
        let itemVarName = ctx.stringConstant(loop.itemVariable)
        _ = ctx.module.insertCall(
            externals.variableUnbind,
            on: [ctx.currentContextVar!, itemVarName],
            at: ctx.insertionPoint
        )
        _ = ctx.module.insertCall(
            externals.variableBindValue,
            on: [ctx.currentContextVar!, itemVarName, nextElem],
            at: ctx.insertionPoint
        )

        // Bind index variable if specified (0-based).
        // The boxed integer is freed immediately after binding — the inner Int value
        // was already copied into the context, so the AROCValue wrapper is not needed.
        if let indexVar = loop.indexVariable, let iterIndexPtr = iterIndexPtr {
            let indexVarName = ctx.stringConstant(indexVar)
            _ = ctx.module.insertCall(
                externals.variableUnbind,
                on: [ctx.currentContextVar!, indexVarName],
                at: ctx.insertionPoint
            )
            let curIterIdx = ctx.module.insertLoad(ctx.i64Type, from: iterIndexPtr, at: ctx.insertionPoint)
            let indexValue = ctx.module.insertCall(
                externals.valueCreateInt,
                on: [curIterIdx],
                at: ctx.insertionPoint
            )
            _ = ctx.module.insertCall(
                externals.variableBindValue,
                on: [ctx.currentContextVar!, indexVarName, indexValue],
                at: ctx.insertionPoint
            )
            // Free the passRetained box — the Int was extracted into the context by variableBindValue.
            _ = ctx.module.insertCall(externals.valueFree, on: [indexValue], at: ctx.insertionPoint)
        }

        // Check filter if present — failed filter jumps to incrBlock (freeing nextElem there)
        if let filter = loop.filter {
            let filterJSON = ctx.stringConstant(serializer.serializeExpression(filter))
            let filterResult = ctx.module.insertCall(
                externals.evaluateWhenGuard,
                on: [ctx.currentContextVar!, filterJSON],
                at: ctx.insertionPoint
            )
            let passed = ctx.module.insertIntegerComparison(
                .ne, filterResult, ctx.i32Type.zero, at: ctx.insertionPoint
            )
            let filterBodyBlock = ctx.module.appendBlock(named: "\(prefix)_filter_body", to: ctx.currentFunction!)
            ctx.module.insertCondBr(if: passed, then: filterBodyBlock, else: incrBlock, at: ctx.insertionPoint)
            ctx.setInsertionPoint(atEndOf: filterBodyBlock)
        }

        // Pre-unbind all body-bound variables to simulate child-context isolation,
        // allowing rebinding on each iteration. Item/index variables are excluded —
        // they are managed by the dedicated unbind+rebind code above.
        var managedByLoop = Set([loop.itemVariable])
        if let indexVar = loop.indexVariable { managedByLoop.insert(indexVar) }
        let bodyVariables = collectBoundVariables(from: loop.body)
        for varName in bodyVariables where !managedByLoop.contains(varName) {
            let varNameConst = ctx.stringConstant(varName)
            _ = ctx.module.insertCall(
                externals.variableUnbind,
                on: [ctx.currentContextVar!, varNameConst],
                at: ctx.insertionPoint
            )
        }

        // Push break target so inner BreakStatement knows where to jump
        breakBlockStack.append(endBlock)
        breakEntersMutableScope.append(false)

        // Generate body statements
        for (stmtIndex, stmt) in loop.body.enumerated() {
            generateStatement(stmt, index: index * 100 + stmtIndex, errorBlock: errorBlock)
        }

        // Pop break target when leaving this loop
        breakBlockStack.removeLast()
        breakEntersMutableScope.removeLast()

        // Branch to increment
        ctx.module.insertBr(to: incrBlock, at: ctx.insertionPoint)

        // === Increment Block ===
        ctx.setInsertionPoint(atEndOf: incrBlock)

        // Free the element box returned passRetained by aro_array_get_next.
        // The inner Swift value was already bound to the context; only the wrapper is released.
        _ = ctx.module.insertCall(externals.valueFree, on: [nextElem], at: ctx.insertionPoint)

        // Advance the iteration index (used for the user-facing index variable, if any).
        if let iterIndexPtr = iterIndexPtr {
            let cur = ctx.module.insertLoad(ctx.i64Type, from: iterIndexPtr, at: ctx.insertionPoint)
            let next = ctx.module.insertAdd(cur, ctx.i64Type.constant(1), at: ctx.insertionPoint)
            ctx.module.insertStore(next, to: iterIndexPtr, at: ctx.insertionPoint)
        }

        ctx.module.insertBr(to: condBlock, at: ctx.insertionPoint)

        // === Array End Block (only present when stream dispatch is active) ===
        // Frees `collection` before falling through to endBlock. This keeps `collection`
        // within the array-only control-flow path, satisfying LLVM dominance.
        if let aEnd = arrayEndBlock {
            ctx.setInsertionPoint(atEndOf: aEnd)
            _ = ctx.module.insertCall(externals.valueFree, on: [collection], at: ctx.insertionPoint)
            ctx.module.insertBr(to: endBlock, at: ctx.insertionPoint)
        }

        // === End Block ===
        ctx.setInsertionPoint(atEndOf: endBlock)

        // Free the collection box from aro_variable_resolve (or the final aro_dict_get).
        // Only inserted when there is no stream dispatch (array-only path); when stream
        // dispatch is active the free is done in arrayEndBlock above.
        if arrayEndBlock == nil {
            _ = ctx.module.insertCall(externals.valueFree, on: [collection], at: ctx.insertionPoint)
        }
    }

    // MARK: - Stream For-Each Loop Generation (lazy O(1) path)

    /// Generates a stream-based for-each loop that processes elements one at a time
    /// via a callback function, preserving O(1) memory usage.
    ///
    /// Creates a separate LLVM loop-body function and passes it to `aro_runtime_foreach_stream`,
    /// which drives iteration from within a Task while blocking the calling thread.
    /// Whether a loop body contains a `Break`, at any nesting depth that still
    /// belongs to *this* loop.
    ///
    /// A nested loop's own `Break` belongs to that loop, so `while` and
    /// `for each` bodies are not descended into — only the branching forms
    /// that a `Break` can sit inside without changing which loop it leaves.
    private func containsBreakStatement(_ body: [any Statement]) -> Bool {
        for statement in body {
            if statement is BreakStatement { return true }
            if let when = statement as? WhenStatement,
               containsBreakStatement(when.body) { return true }
            if let match = statement as? MatchStatement {
                for caseClause in match.cases where containsBreakStatement(caseClause.body) {
                    return true
                }
                if let otherwise = match.otherwise, containsBreakStatement(otherwise) {
                    return true
                }
            }
        }
        return false
    }

    private func generateStreamForEachLoop(
        _ loop: ForEachLoop,
        collectionName: String,
        index: Int,
        endBlock: BasicBlock,
        errorBlock: BasicBlock
    ) {
        let prefix = "stream\(index)"

        // --- Build the loop body function ---
        let bodyFuncName = ctx.uniqueLoopBodyName()
        // signature: (ptr ctx, ptr element, i64 index) -> ptr
        let bodyFunc = ctx.module.declareFunction(bodyFuncName, types.loopBodyFunctionType)

        // Save outer function state
        let outerFunction   = ctx.currentFunction
        let outerContextVar = ctx.currentContextVar
        let outerResultPtr  = ctx.currentResultPtr
        let outerIP         = ctx.currentInsertionPoint
        // The body is its own function: an early-return block belonging to the
        // enclosing feature set is not a valid branch target from here. A block
        // inside the body function is installed below (GitLab #665).
        let outerEarlyReturn = ctx.currentEarlyReturnBlock
        ctx.currentEarlyReturnBlock = nil

        // Switch to body function
        ctx.currentFunction = bodyFunc
        let bodyEntry = ctx.module.appendBlock(named: "entry", to: bodyFunc)
        ctx.setInsertionPoint(atEndOf: bodyEntry)

        let bodyCtxParam     = bodyFunc.parameters[0]  // ptr %ctx
        let bodyElementParam = bodyFunc.parameters[1]  // ptr %element
        let bodyIndexParam   = bodyFunc.parameters[2]  // i64 %index

        ctx.currentContextVar = bodyCtxParam

        // Allocate result storage for actions inside the body
        let bodyResultPtr = ctx.module.insertAlloca(ctx.ptrType, at: ctx.insertionPoint)
        ctx.module.insertStore(ctx.ptrType.null, to: bodyResultPtr, at: ctx.insertionPoint)
        ctx.currentResultPtr = bodyResultPtr

        // Error block: action failed → return null (error stored in context; caller checks it)
        let bodyErrorBlock = ctx.module.appendBlock(named: "\(prefix)_error", to: bodyFunc)
        ctx.setInsertionPoint(atEndOf: bodyErrorBlock)
        ctx.module.insertReturn(ctx.ptrType.null, at: ctx.insertionPoint)

        // `Return` inside the body ends the feature set (GitLab #665). The body
        // is its own function, so it cannot branch to the enclosing feature
        // set's early-return block — it returns a NON-NULL sentinel instead,
        // and `aro_runtime_foreach_stream` reads that as "stop". The sentinel
        // is the body's own context parameter: non-null by construction and
        // owned by nobody, so the driver has nothing to free.
        //
        // Without this the loop kept iterating and each later iteration
        // overwrote the response the `Return` had set. The array path has
        // always branched; only the stream path was deaf.
        let bodyReturnBlock = ctx.module.appendBlock(named: "\(prefix)_ret", to: bodyFunc)
        ctx.setInsertionPoint(atEndOf: bodyReturnBlock)
        ctx.module.insertReturn(bodyCtxParam, at: ctx.insertionPoint)
        ctx.currentEarlyReturnBlock = bodyReturnBlock

        // Continue generating in the entry block
        ctx.setInsertionPoint(atEndOf: bodyEntry)

        // Bind item variable to current element
        let itemVarName = ctx.stringConstant(loop.itemVariable)
        _ = ctx.module.insertCall(externals.variableUnbind, on: [bodyCtxParam, itemVarName], at: ctx.insertionPoint)
        _ = ctx.module.insertCall(externals.variableBindValue, on: [bodyCtxParam, itemVarName, bodyElementParam], at: ctx.insertionPoint)

        // Bind index variable (if requested)
        if let indexVar = loop.indexVariable {
            let indexVarName = ctx.stringConstant(indexVar)
            _ = ctx.module.insertCall(externals.variableUnbind, on: [bodyCtxParam, indexVarName], at: ctx.insertionPoint)
            let indexValue = ctx.module.insertCall(externals.valueCreateInt, on: [bodyIndexParam], at: ctx.insertionPoint)
            _ = ctx.module.insertCall(externals.variableBindValue, on: [bodyCtxParam, indexVarName, indexValue], at: ctx.insertionPoint)
        }

        // Apply filter (if present)
        if let filter = loop.filter {
            let filterJSON = ctx.stringConstant(serializer.serializeExpression(filter))
            let filterResult = ctx.module.insertCall(
                externals.evaluateWhenGuard, on: [bodyCtxParam, filterJSON], at: ctx.insertionPoint)
            let passed = ctx.module.insertIntegerComparison(
                .ne, filterResult, ctx.i32Type.zero, at: ctx.insertionPoint)
            let filterBodyBlock = ctx.module.appendBlock(named: "\(prefix)_fb", to: bodyFunc)
            let filterSkipBlock = ctx.module.appendBlock(named: "\(prefix)_fs", to: bodyFunc)
            ctx.module.insertCondBr(if: passed, then: filterBodyBlock, else: filterSkipBlock, at: ctx.insertionPoint)
            // Skip: return null (continue iteration)
            ctx.setInsertionPoint(atEndOf: filterSkipBlock)
            ctx.module.insertReturn(ctx.ptrType.null, at: ctx.insertionPoint)
            ctx.setInsertionPoint(atEndOf: filterBodyBlock)
        }

        // Pre-unbind body variables (mirrors inline for-each behaviour)
        var managedByLoop = Set([loop.itemVariable])
        if let iv = loop.indexVariable { managedByLoop.insert(iv) }
        for varName in collectBoundVariables(from: loop.body) where !managedByLoop.contains(varName) {
            let vn = ctx.stringConstant(varName)
            _ = ctx.module.insertCall(externals.variableUnbind, on: [bodyCtxParam, vn], at: ctx.insertionPoint)
        }

        // Generate body statements (errors branch to bodyErrorBlock)
        for (stmtIndex, stmt) in loop.body.enumerated() {
            generateStatement(stmt, index: index * 100 + stmtIndex, errorBlock: bodyErrorBlock)
        }

        // Normal exit: return null (continue iteration)
        ctx.module.insertReturn(ctx.ptrType.null, at: ctx.insertionPoint)

        // --- Restore outer function state ---
        ctx.currentFunction    = outerFunction
        ctx.currentContextVar  = outerContextVar
        ctx.currentResultPtr   = outerResultPtr
        ctx.currentInsertionPoint = outerIP
        ctx.currentEarlyReturnBlock = outerEarlyReturn

        // --- Call aro_runtime_foreach_stream in the outer function ---
        let collVarName = ctx.stringConstant(collectionName)
        _ = ctx.module.insertCall(
            externals.foreachStream,
            on: [ctx.currentContextVar!, collVarName, bodyFunc],
            at: ctx.insertionPoint
        )

        // After stream iteration: check for errors
        let hasError = ctx.module.insertCall(
            externals.contextHasError, on: [ctx.currentContextVar!], at: ctx.insertionPoint)
        let errorOccurred = ctx.module.insertIntegerComparison(
            .ne, hasError, ctx.i32Type.zero, at: ctx.insertionPoint)
        let continueBlock = ctx.module.appendBlock(named: "\(prefix)_cont", to: ctx.currentFunction!)
        ctx.module.insertCondBr(if: errorOccurred, then: errorBlock, else: continueBlock, at: ctx.insertionPoint)
        ctx.setInsertionPoint(atEndOf: continueBlock)

        // A `Return` in the body stopped the stream. The body could only say
        // "stop"; whether that was a Return is answered here, and the feature
        // set ends rather than running the statements after the loop
        // (GitLab #665).
        if let earlyReturn = ctx.currentEarlyReturnBlock {
            let hasResponse = ctx.module.insertCall(
                externals.contextHasResponse, on: [ctx.currentContextVar!], at: ctx.insertionPoint)
            let returned = ctx.module.insertIntegerComparison(
                .ne, hasResponse, ctx.i32Type.zero, at: ctx.insertionPoint)
            let noReturnBlock = ctx.module.appendBlock(named: "\(prefix)_noret", to: ctx.currentFunction!)
            ctx.module.insertCondBr(if: returned, then: earlyReturn, else: noReturnBlock,
                                    at: ctx.insertionPoint)
            ctx.setInsertionPoint(atEndOf: noReturnBlock)
        }

        // Jump to endBlock (shared with array path)
        ctx.module.insertBr(to: endBlock, at: ctx.insertionPoint)
    }

    // MARK: - Range Loop Generation (for <var> from <low> to <high>)

    private func generateRangeLoop(_ loop: RangeLoop, index: Int, errorBlock: BasicBlock) {
        let prefix = "range\(index)"

        // Create loop blocks
        let condBlock = ctx.module.appendBlock(named: "\(prefix)_cond", to: ctx.currentFunction!)
        let bodyBlock = ctx.module.appendBlock(named: "\(prefix)_body", to: ctx.currentFunction!)
        let incrBlock = ctx.module.appendBlock(named: "\(prefix)_incr", to: ctx.currentFunction!)
        let endBlock  = ctx.module.appendBlock(named: "\(prefix)_end",  to: ctx.currentFunction!)

        // Evaluate `from` and `to` expressions into temp variables
        let fromTempName = ctx.stringConstant("_rng_from_\(index)_")
        let toTempName   = ctx.stringConstant("_rng_to_\(index)_")

        let fromJSON = ctx.stringConstant(serializer.serializeExpression(loop.from))
        _ = ctx.module.insertCall(externals.evaluateAndBind, on: [ctx.currentContextVar!, fromTempName, fromJSON], at: ctx.insertionPoint)

        let toJSON = ctx.stringConstant(serializer.serializeExpression(loop.to))
        _ = ctx.module.insertCall(externals.evaluateAndBind, on: [ctx.currentContextVar!, toTempName, toJSON], at: ctx.insertionPoint)

        // Extract integer values into stack-allocated i64 storage
        let fromIntPtr = ctx.module.insertAlloca(ctx.i64Type, at: ctx.insertionPoint)
        let toIntPtr   = ctx.module.insertAlloca(ctx.i64Type, at: ctx.insertionPoint)
        ctx.module.insertStore(ctx.i64Type.zero, to: fromIntPtr, at: ctx.insertionPoint)
        ctx.module.insertStore(ctx.i64Type.zero, to: toIntPtr,   at: ctx.insertionPoint)
        _ = ctx.module.insertCall(externals.variableResolveInt, on: [ctx.currentContextVar!, fromTempName, fromIntPtr], at: ctx.insertionPoint)
        _ = ctx.module.insertCall(externals.variableResolveInt, on: [ctx.currentContextVar!, toTempName,   toIntPtr],   at: ctx.insertionPoint)

        let toInt   = ctx.module.insertLoad(ctx.i64Type, from: toIntPtr,   at: ctx.insertionPoint)
        let fromInt = ctx.module.insertLoad(ctx.i64Type, from: fromIntPtr, at: ctx.insertionPoint)

        // Allocate loop counter starting at fromInt
        let counterPtr = ctx.module.insertAlloca(ctx.i64Type, at: ctx.insertionPoint)
        ctx.module.insertStore(fromInt, to: counterPtr, at: ctx.insertionPoint)

        // Jump to condition check
        ctx.module.insertBr(to: condBlock, at: ctx.insertionPoint)

        // === Condition Block: loop while counter < toInt ===
        ctx.setInsertionPoint(atEndOf: condBlock)
        let curCount = ctx.module.insertLoad(ctx.i64Type, from: counterPtr, at: ctx.insertionPoint)
        let done = ctx.module.insertIntegerComparison(.sge, curCount, toInt, at: ctx.insertionPoint)
        ctx.module.insertCondBr(if: done, then: endBlock, else: bodyBlock, at: ctx.insertionPoint)

        // === Body Block ===
        ctx.setInsertionPoint(atEndOf: bodyBlock)

        let bodyCount = ctx.module.insertLoad(ctx.i64Type, from: counterPtr, at: ctx.insertionPoint)

        // Bind loop variable as boxed integer (unbind first to allow rebinding).
        // Free the box immediately after binding — the Int was extracted into the context.
        let varNameStr = ctx.stringConstant(loop.variable)
        _ = ctx.module.insertCall(externals.variableUnbind, on: [ctx.currentContextVar!, varNameStr], at: ctx.insertionPoint)
        let varValue = ctx.module.insertCall(externals.valueCreateInt, on: [bodyCount], at: ctx.insertionPoint)
        _ = ctx.module.insertCall(externals.variableBindValue, on: [ctx.currentContextVar!, varNameStr, varValue], at: ctx.insertionPoint)
        _ = ctx.module.insertCall(externals.valueFree, on: [varValue], at: ctx.insertionPoint)

        // Unbind all body-bound variables to allow rebinding on each iteration
        let bodyVars = collectBoundVariables(from: loop.body)
        for varName in bodyVars where varName != loop.variable {
            let bodyVarName = ctx.stringConstant(varName)
            _ = ctx.module.insertCall(externals.variableUnbind, on: [ctx.currentContextVar!, bodyVarName], at: ctx.insertionPoint)
        }

        // Push break target so inner BreakStatement knows where to jump
        breakBlockStack.append(endBlock)
        breakEntersMutableScope.append(false)

        // Generate body statements.
        //
        // `errorBlock`, not `incrBlock` (GitLab #654). Passing the loop's own
        // increment block made a failing action inside `for <i> from a to b`
        // advance to the *next iteration* instead of aborting the feature set:
        // every remaining iteration then ran its first action before
        // `contextHasError` was consulted, so side effects kept happening
        // after the error and the program only stopped when the loop ended.
        // The interpreter stops at the first error, and `generateForEachLoop`
        // and `generateWhileLoop` both already pass `errorBlock` — this was
        // the one loop form out of step.
        for (stmtIndex, stmt) in loop.body.enumerated() {
            generateStatement(stmt, index: index * 100 + stmtIndex, errorBlock: errorBlock)
        }

        // Pop break target when leaving this loop
        breakBlockStack.removeLast()
        breakEntersMutableScope.removeLast()

        // Branch to increment
        ctx.module.insertBr(to: incrBlock, at: ctx.insertionPoint)

        // === Increment Block ===
        ctx.setInsertionPoint(atEndOf: incrBlock)
        let nextCount = ctx.module.insertLoad(ctx.i64Type, from: counterPtr, at: ctx.insertionPoint)
        let incremented = ctx.module.insertAdd(nextCount, ctx.i64Type.constant(1), at: ctx.insertionPoint)
        ctx.module.insertStore(incremented, to: counterPtr, at: ctx.insertionPoint)
        ctx.module.insertBr(to: condBlock, at: ctx.insertionPoint)

        // === End Block ===
        ctx.setInsertionPoint(atEndOf: endBlock)
    }

    // MARK: - While Loop Generation (GitLab #131)

    private func generateWhileLoop(_ loop: WhileLoop, index: Int, errorBlock: BasicBlock) {
        let prefix = "while\(index)"

        // Create loop blocks
        let condBlock = ctx.module.appendBlock(named: "\(prefix)_cond", to: ctx.currentFunction!)
        let bodyBlock = ctx.module.appendBlock(named: "\(prefix)_body", to: ctx.currentFunction!)
        let endBlock  = ctx.module.appendBlock(named: "\(prefix)_end",  to: ctx.currentFunction!)

        // Enter mutable scope so variable rebinds are allowed inside the loop
        _ = ctx.module.insertCall(
            externals.enterMutableScope,
            on: [ctx.currentContextVar!],
            at: ctx.insertionPoint
        )

        // Jump to condition block
        ctx.module.insertBr(to: condBlock, at: ctx.insertionPoint)

        // === Condition Block ===
        ctx.setInsertionPoint(atEndOf: condBlock)

        let condJSON = ctx.stringConstant(serializer.serializeExpression(loop.condition))
        let condResult = ctx.module.insertCall(
            externals.evaluateWhenGuard,
            on: [ctx.currentContextVar!, condJSON],
            at: ctx.insertionPoint
        )
        let isTrue = ctx.module.insertIntegerComparison(
            .ne, condResult, ctx.i32Type.zero, at: ctx.insertionPoint
        )
        ctx.module.insertCondBr(if: isTrue, then: bodyBlock, else: endBlock, at: ctx.insertionPoint)

        // === Body Block ===
        ctx.setInsertionPoint(atEndOf: bodyBlock)

        // Push break target so inner BreakStatement knows where to jump
        breakBlockStack.append(endBlock)
        breakEntersMutableScope.append(true)

        // Generate body statements
        for (stmtIndex, stmt) in loop.body.enumerated() {
            generateStatement(stmt, index: index * 100 + stmtIndex, errorBlock: errorBlock)
        }

        // Pop break target when leaving this loop
        breakBlockStack.removeLast()
        breakEntersMutableScope.removeLast()

        // Loop back to condition (unless we already have a terminator)
        ctx.module.insertBr(to: condBlock, at: ctx.insertionPoint)

        // === End Block ===
        ctx.setInsertionPoint(atEndOf: endBlock)

        // Exit mutable scope
        _ = ctx.module.insertCall(
            externals.exitMutableScope,
            on: [ctx.currentContextVar!],
            at: ctx.insertionPoint
        )
    }

    private func generateBreakStatement(index: Int) {
        guard let breakBlock = breakBlockStack.last else {
            ctx.recordError(.invalidExpression(
                description: "break used outside of loop",
                span: SourceSpan.unknown
            ))
            return
        }

        // Leave the mutable scope only if this loop entered one (GitLab #664).
        // A while loop does; for-each and range loops do not.
        if breakEntersMutableScope.last == true {
            _ = ctx.module.insertCall(
                externals.exitMutableScope,
                on: [ctx.currentContextVar!],
                at: ctx.insertionPoint
            )
        }

        ctx.module.insertBr(to: breakBlock, at: ctx.insertionPoint)

        // Append an unreachable continuation block so remaining code has a home
        let contBlock = ctx.module.appendBlock(named: "break_cont\(index)", to: ctx.currentFunction!)
        ctx.setInsertionPoint(atEndOf: contBlock)
    }

    // MARK: - Publish Statement Generation

    /// A bare `<name>` with no qualifier, for the statements whose descriptors
    /// name a variable rather than a noun the author wrote.
    ///
    /// `Publish` and `Require` used to open-code both descriptor structs field
    /// by field — alloca, base, specifiers, count — although `DescriptorBuilder`
    /// does exactly that for every other statement. Handing it a synthetic noun
    /// keeps the layout in one place.
    private static func plainNoun(_ name: String) -> QualifiedNoun {
        QualifiedNoun(base: name, span: .unknown)
    }

    private func generatePublishStatement(_ statement: PublishStatement, index: Int, errorBlock: BasicBlock) {
        // A `when` guard on Publish (GitLab #830 item 14), emitted the same
        // way `generateAROStatement` emits one: branch past the whole
        // publish when the condition is false. Interpreter and binary have
        // to agree here — a publish that happens in one mode and not the
        // other changes what every reader of that name sees.
        var guardMergeBlock: BasicBlock?
        if let condition = statement.statementGuard.condition {
            let prefix = "pub\(index)"
            let skipBlock = ctx.module.appendBlock(named: "\(prefix)_skip", to: ctx.currentFunction!)
            let bodyBlock = ctx.module.appendBlock(named: "\(prefix)_body", to: ctx.currentFunction!)
            let mergeBlock = ctx.module.appendBlock(named: "\(prefix)_merge", to: ctx.currentFunction!)
            guardMergeBlock = mergeBlock

            let conditionJSON = ctx.stringConstant(serializer.serializeExpression(condition))
            let guardResult = ctx.module.insertCall(
                externals.evaluateWhenGuard,
                on: [ctx.currentContextVar!, conditionJSON],
                at: ctx.insertionPoint
            )
            let guardPassed = ctx.module.insertIntegerComparison(
                .ne, guardResult, ctx.i32Type.zero, at: ctx.insertionPoint
            )
            ctx.module.insertCondBr(if: guardPassed, then: bodyBlock, else: skipBlock,
                                    at: ctx.insertionPoint)

            ctx.setInsertionPoint(atEndOf: skipBlock)
            ctx.module.insertBr(to: mergeBlock, at: ctx.insertionPoint)

            ctx.setInsertionPoint(atEndOf: bodyBlock)
        }
        defer {
            if let mergeBlock = guardMergeBlock {
                ctx.module.insertBr(to: mergeBlock, at: ctx.insertionPoint)
                ctx.setInsertionPoint(atEndOf: mergeBlock)
            }
        }

        let ip = ctx.insertionPoint

        // Bind the publish alias
        let aliasName = ctx.stringConstant("_publish_alias_")
        let aliasValue = ctx.stringConstant(statement.externalName)
        _ = ctx.module.insertCall(
            externals.variableBindString,
            on: [ctx.currentContextVar!, aliasName, aliasValue],
            at: ip
        )

        // Bind the internal variable name
        let varName = ctx.stringConstant("_publish_variable_")
        let varValue = ctx.stringConstant(statement.internalVariable)
        _ = ctx.module.insertCall(
            externals.variableBindString,
            on: [ctx.currentContextVar!, varName, varValue],
            at: ip
        )

        // Descriptors for the publish action: the alias is the result, the
        // internal variable the object. Neither carries specifiers.
        let prefix = "pub\(index)"
        let resultDesc = descriptors.buildResultDescriptor(
            Self.plainNoun(statement.externalName), prefix: prefix
        )
        let objectDesc = descriptors.buildObjectDescriptor(
            ObjectClause(preposition: .from, noun: Self.plainNoun(statement.internalVariable)),
            prefix: prefix
        )

        // Call publish action
        if let publishFunc = externals.actionFunction(for: "publish") {
            let actionResult = ctx.module.insertCall(
                publishFunc,
                on: [ctx.currentContextVar!, resultDesc, objectDesc],
                at: ip
            )
            let prevResult = ctx.module.insertLoad(ctx.ptrType, from: ctx.currentResultPtr!, at: ip)
            _ = ctx.module.insertCall(externals.valueFree, on: [prevResult], at: ip)
            ctx.module.insertStore(actionResult, to: ctx.currentResultPtr!, at: ip)
        }
    }

    // MARK: - Require Statement Generation

    /// `when <condition> { … }` — the guarded *block* of GitLab #516.
    ///
    /// It had no handler at all, so `generateStatement` recorded "Statement
    /// type 'WhenStatement' is not supported in compiled mode" and the build
    /// failed (GitLab #655). The spelling compiles under `aro run` and is
    /// taught by the Language Guide, so this was a documented construct that
    /// `aro build` rejected outright.
    ///
    /// The shape is the per-statement `when` guard from `generateAROStatement`,
    /// with a body of statements instead of one: evaluate the condition, branch
    /// to the body or past it, and merge. The body's statements keep the
    /// feature set's own `errorBlock`, so a failure inside the block aborts the
    /// feature set rather than falling out of the block — the same rule
    /// GitLab #654 fixed for range loops.
    private func generateWhenStatement(_ statement: WhenStatement, index: Int, errorBlock: BasicBlock) {
        let prefix = "when\(index)"
        let ip = ctx.insertionPoint

        let bodyBlock = ctx.module.appendBlock(named: "\(prefix)_body", to: ctx.currentFunction!)
        let mergeBlock = ctx.module.appendBlock(named: "\(prefix)_merge", to: ctx.currentFunction!)

        let conditionJSON = ctx.stringConstant(serializer.serializeExpression(statement.condition))
        let guardResult = ctx.module.insertCall(
            externals.evaluateWhenGuard,
            on: [ctx.currentContextVar!, conditionJSON],
            at: ip
        )
        let guardPassed = ctx.module.insertIntegerComparison(
            .ne, guardResult, ctx.i32Type.zero, at: ip
        )
        ctx.module.insertCondBr(if: guardPassed, then: bodyBlock, else: mergeBlock, at: ip)

        ctx.setInsertionPoint(atEndOf: bodyBlock)
        for (stmtIndex, stmt) in statement.body.enumerated() {
            generateStatement(stmt, index: index * 100 + stmtIndex, errorBlock: errorBlock)
        }
        ctx.module.insertBr(to: mergeBlock, at: ctx.insertionPoint)

        ctx.setInsertionPoint(atEndOf: mergeBlock)
    }

    private func generateRequireStatement(_ statement: RequireStatement, index: Int, errorBlock: BasicBlock) {
        // Framework dependencies are auto-bound by the runtime (console, http-server, etc.)
        // and don't need extraction — matching interpreter behavior where .framework is a no-op.
        if case .framework = statement.source {
            return
        }

        let ip = ctx.insertionPoint

        // `from the <environment>` reads the process environment, exactly as
        // the interpreter's `executeRequireStatement` does (GitLab #854).
        //
        // It used to fall through to the `extract` below, whose object was the
        // bare noun `environment` — a name no action understands. The
        // statement failed with `Undefined variable: 'environment'` and the
        // binary still exited `[OK]`, so a service reading its token from the
        // environment started and then behaved as though it were unset.
        if case .environment = statement.source {
            let envName = ctx.stringConstant(statement.variableName)
            _ = ctx.module.insertCall(
                externals.contextRequireEnvironment,
                on: [ctx.currentContextVar!, envName],
                at: ip
            )
            return
        }

        // Bind the required variable name
        let varNameStr = ctx.stringConstant("_require_variable_")
        let varValue = ctx.stringConstant(statement.variableName)
        _ = ctx.module.insertCall(
            externals.variableBindString,
            on: [ctx.currentContextVar!, varNameStr, varValue],
            at: ip
        )

        // Bind the source type
        let sourceName = ctx.stringConstant("_require_source_")
        let sourceValue: String
        switch statement.source {
        case .framework:
            sourceValue = "framework" // unreachable due to early return above
        case .environment:
            sourceValue = "environment"
        case .featureSet(let name):
            sourceValue = name
        }
        let sourceStr = ctx.stringConstant(sourceValue)
        _ = ctx.module.insertCall(
            externals.variableBindString,
            on: [ctx.currentContextVar!, sourceName, sourceStr],
            at: ip
        )

        // Descriptors for the require action: the required name is the result,
        // the source the object. Neither carries specifiers.
        let prefix = "req\(index)"
        let resultDesc = descriptors.buildResultDescriptor(
            Self.plainNoun(statement.variableName), prefix: prefix
        )
        let objectDesc = descriptors.buildObjectDescriptor(
            ObjectClause(preposition: .from, noun: Self.plainNoun(sourceValue)),
            prefix: prefix
        )

        // Call require action (extract)
        if let extractFunc = externals.actionFunction(for: "extract") {
            let actionResult = ctx.module.insertCall(
                extractFunc,
                on: [ctx.currentContextVar!, resultDesc, objectDesc],
                at: ip
            )
            let prevResult = ctx.module.insertLoad(ctx.ptrType, from: ctx.currentResultPtr!, at: ip)
            _ = ctx.module.insertCall(externals.valueFree, on: [prevResult], at: ip)
            ctx.module.insertStore(actionResult, to: ctx.currentResultPtr!, at: ip)
        }
    }

    // MARK: - Main Function Generation

    /// Emit the program's `main` function.
    ///
    /// This orchestrates the fixed sequence of runtime bring-up phases. Each
    /// phase is a private `emit*` helper below; the emission order here is the
    /// contract — the helpers only move cohesive blocks of IR emission out of
    /// this method, they must never reorder it.
    private func generateMainFunction(program: AnalyzedProgram, openAPISpecJSON: String?, templatesJSON: String? = nil, storesJSON: String? = nil, embeddedPlugins: [(name: String, yaml: String, base64Library: String)]? = nil, staticPlugins: [StaticPluginIRInfo]? = nil, pythonPlugins: [EmbeddedPythonPluginIRInfo]? = nil, pythonBundle: PythonBundleIRInfo? = nil, linkMode: String? = nil) {
        let mainFunc = ctx.module.declareFunction("main", types.mainFunctionType)

        let entryBlock = ctx.module.appendBlock(named: "entry", to: mainFunc)
        ctx.setInsertionPoint(atEndOf: entryBlock)
        let ip = ctx.insertionPoint

        // Initialize runtime
        let runtime = ctx.module.insertCall(externals.runtimeInit, on: [], at: ip)

        // Store runtime in global
        ctx.module.insertStore(runtime, to: globalRuntime!, at: ip)

        // Phase 0: record how this binary was linked (GitLab #618). It has to
        // run before any plugin is registered or loaded, because that is what
        // consults it — and it is a fact only the build knows. The interpreter
        // never reaches this code and keeps its own default.
        if let linkMode {
            let modeStr = ctx.stringConstant(linkMode)
            _ = ctx.module.insertCall(externals.setBuildLinkMode, on: [modeStr], at: ip)
        }

        // Parse command-line arguments (ARO-0047)
        //
        // The entry point's `takes` clause goes first: the AST is gone by run
        // time, so the positional names have to be baked in here (GitLab #857).
        let positionals = program.featureSets
            .first { $0.featureSet.name == "Application-Start" }?
            .featureSet.positionalParameters ?? []
        if !positionals.isEmpty {
            let namesStr = ctx.stringConstant(positionals.joined(separator: ","))
            _ = ctx.module.insertCall(externals.declarePositionalParameters, on: [namesStr], at: ip)
        }
        let argc = mainFunc.parameters[0]
        let argv = mainFunc.parameters[1]
        _ = ctx.module.insertCall(externals.parseArguments, on: [argc, argv], at: ip)

        // Phase 1: embed OpenAPI spec + templates metadata into the runtime.
        emitRuntimeMetadataSetup(openAPISpecJSON: openAPISpecJSON, templatesJSON: templatesJSON, storesJSON: storesJSON, at: ip)

        // Phase 1b: bake in each route's request-body policy (GitLab #477).
        emitBodyPolicies(program: program, openAPISpecJSON: openAPISpecJSON, at: ip)

        // Phase 2: register embedded / static / Python / precompiled plugins.
        emitPluginRegistration(embeddedPlugins: embeddedPlugins, staticPlugins: staticPlugins, pythonPlugins: pythonPlugins, pythonBundle: pythonBundle, at: ip)

        // Phase 2b: make every feature set findable by name (GitLab #607).
        //
        // Before any server starts, and before handler registration, because
        // this is the table HTTP route dispatch reads. It replaces
        // `dlsym(dlopen(nil), "aro_fs_<opId>")`, which cannot work in a fully
        // static binary — there is no dynamic symbol table to search — and
        // which is the only reason `-rdynamic` was on the link line.
        emitFeatureSetRegistration(at: ip)

        // Phase 3: register feature-set metadata, event/observer handlers, and
        // user-defined actions.
        emitHandlerRegistration(program: program, runtime: runtime, at: ip)

        // A test harness stops here and runs the tests instead of the
        // application (GitLab #694). Phases 0-3 still ran, so a test sees the
        // same contract, plugins, event handlers and user-defined actions the
        // application would — and `Application-Start` is deliberately not
        // called, because a test run must not bind ports or start watchers.
        if testHarness {
            emitTestHarness(program: program, runtime: runtime, at: ip)
            return
        }

        // Phase 4: invoke all Application-Start feature sets; the last one's
        // context is retained for response printing and teardown.
        let start = emitApplicationStart(program: program, runtime: runtime, at: ip)

        // Phase 5: drain pending events, then run the Application-End handler.
        emitApplicationEnd(program: program, runtime: runtime, at: ip)

        // Phase 6: print the response (unless --keep-alive) and tear down.
        emitCleanup(
            mainFunc: mainFunc,
            runtime: runtime,
            mainCtx: start.mainCtx,
            importedFailures: start.importedFailures,
            at: ip
        )
    }

    /// Emit the body of a test-harness `main` (GitLab #694).
    ///
    /// Three steps, all straight-line:
    ///
    ///   1. register every feature-set body by name, so a test's
    ///      `When the <len> from the <get-length>.` can reach its target. The
    ///      interpreter resolves that through the AST; a compiled binary has no
    ///      AST, so the names have to travel as a table of function pointers.
    ///   2. one `aro_test_run_case` per test feature set, in source order, each
    ///      with its own context — the isolation `TestRunner` gives each test.
    ///   3. `aro_test_report`, whose return value is the process exit code, so
    ///      `aro test --compiled` fails the way `aro test` does.
    private func emitTestHarness(program: AnalyzedProgram, runtime: IRValue, at ip: InsertionPoint) {
        for analyzed in program.featureSets {
            let fs = analyzed.featureSet
            // `Application-Start` / `Application-End` get activity-qualified
            // symbol names and are not callable targets for `When`, so they are
            // not in the table.
            guard fs.name != "Application-Start", fs.name != "Application-End" else { continue }
            guard let bodyFunc = ctx.module.function(named: featureSetFunctionName(fs.name)) else { continue }
            let nameStr = ctx.stringConstant(fs.name)
            _ = ctx.module.insertCall(
                externals.registerFeatureSetBody,
                on: [runtime, nameStr, bodyFunc],
                at: ip
            )
        }

        let tests = program.featureSets.filter {
            TestFeatureSetNaming.isTest(activity: $0.featureSet.businessActivity)
        }

        for analyzed in tests {
            let fs = analyzed.featureSet
            guard let bodyFunc = ctx.module.function(named: featureSetFunctionName(fs.name)) else { continue }

            let nameStr = ctx.stringConstant(fs.name)
            let activityStr = ctx.stringConstant(fs.businessActivity)
            let testCtx = ctx.module.insertCall(
                externals.contextCreateNamed,
                on: [runtime, nameStr, activityStr],
                at: ip
            )
            _ = ctx.module.insertCall(
                externals.testRunCase,
                on: [testCtx, nameStr, activityStr, bodyFunc],
                at: ip
            )
            _ = ctx.module.insertCall(externals.contextDestroy, on: [testCtx], at: ip)
        }

        let exitCode = ctx.module.insertCall(externals.testReport, on: [], at: ip)
        _ = ctx.module.insertCall(externals.runtimeShutdown, on: [runtime], at: ip)
        ctx.module.insertReturn(exitCode, at: ip)
    }

    /// Phase 1 — embed the OpenAPI spec, template bundle, and .store seeds into
    /// the runtime.
    private func emitRuntimeMetadataSetup(openAPISpecJSON: String?, templatesJSON: String?, storesJSON: String?, at ip: InsertionPoint) {
        // Set embedded OpenAPI spec if provided
        if let spec = openAPISpecJSON {
            let specStr = ctx.stringConstant(spec)
            _ = ctx.module.insertCall(externals.setEmbeddedOpenapi, on: [specStr], at: ip)
        }

        // Set embedded templates if provided (ARO-0050)
        if let templates = templatesJSON {
            let templatesStr = ctx.stringConstant(templates)
            _ = ctx.module.insertCall(externals.setEmbeddedTemplates, on: [templatesStr], at: ip)
        }

        // Set embedded .store seeds if provided (ARO-0073 §6)
        if let stores = storesJSON {
            let storesStr = ctx.stringConstant(stores)
            _ = ctx.module.insertCall(externals.setEmbeddedStores, on: [storesStr], at: ip)
        }
    }

    /// Phase 1b — bake in each route's request-body policy (GitLab #477).
    ///
    /// A compiled binary has no AST at startup, so the answer to "does this
    /// route read its body?" has to travel with it. It is computed here, from
    /// the same `BodyMaterializationAnalyzer` the interpreter uses, and paired
    /// with the route's declared `x-aro-max-body` — copied through as written,
    /// so the size is parsed in exactly one place at runtime.
    ///
    /// Without this the two modes would disagree about the same program, which
    /// is the failure ARO-0009's dual-mode parity exists to prevent.
    private func emitBodyPolicies(program: AnalyzedProgram, openAPISpecJSON: String?, at ip: InsertionPoint) {
        guard let json = openAPISpecJSON,
              let data = json.data(using: .utf8),
              let spec = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let paths = spec["paths"] as? [String: Any] else { return }

        let summaries = BodyMaterializationAnalyzer.analyze(program.featureSets.map(\.featureSet))

        for (_, pathItem) in paths.sorted(by: { $0.key < $1.key }) {
            guard let operations = pathItem as? [String: Any] else { continue }
            for (_, operation) in operations.sorted(by: { $0.key < $1.key }) {
                guard let op = operation as? [String: Any],
                      let operationId = op["operationId"] as? String else { continue }

                // Unknown operations count as reading, the same way the
                // analysis treats anything it cannot see through.
                let streams = summaries[operationId].map { !$0.materializes } ?? false

                let declared: String
                if let text = op["x-aro-max-body"] as? String {
                    declared = text
                } else if let number = op["x-aro-max-body"] as? Int {
                    declared = String(number)
                } else {
                    declared = ""
                }

                let idStr = ctx.stringConstant(operationId)
                let limitStr = ctx.stringConstant(declared)
                _ = ctx.module.insertCall(
                    externals.httpSetBodyPolicy,
                    on: [idStr, ctx.i32Type.constant(streams ? 1 : 0), limitStr],
                    at: ip
                )
            }
        }
    }

    /// Phase 2 — register all bundled plugins and load precompiled plugins.
    private func emitPluginRegistration(embeddedPlugins: [(name: String, yaml: String, base64Library: String)]?, staticPlugins: [StaticPluginIRInfo]?, pythonPlugins: [EmbeddedPythonPluginIRInfo]?, pythonBundle: PythonBundleIRInfo?, at ip: InsertionPoint) {
        // Register embedded plugins (base64-encoded .so files compiled into the binary — Python only)
        if let plugins = embeddedPlugins {
            for plugin in plugins {
                let nameStr = ctx.stringConstant(plugin.name)
                let yamlStr = ctx.stringConstant(plugin.yaml)
                let base64Str = ctx.stringConstant(plugin.base64Library)
                _ = ctx.module.insertCall(externals.registerEmbeddedPlugin, on: [nameStr, yamlStr, base64Str], at: ip)
            }
        }

        // Register statically-linked plugins (function pointers, no dlopen)
        if let plugins = staticPlugins {
            let nullPtr = ctx.ptrType.null
            for plugin in plugins {
                let nameStr = ctx.stringConstant(plugin.name)
                let yamlStr = ctx.stringConstant(plugin.yaml)
                let funcs = externals.declareStaticPluginExternals(pluginName: plugin.name, availableSymbols: plugin.availableSymbols)

                // Pass function pointer or null for each slot
                let infoArg: IRValue = funcs.info ?? nullPtr
                let execArg: IRValue = funcs.execute ?? nullPtr
                let freeArg: IRValue = funcs.free ?? nullPtr
                let qualArg: IRValue = funcs.qualifier ?? nullPtr
                let initArg: IRValue = funcs.initFn ?? nullPtr
                let shutArg: IRValue = funcs.shutdown ?? nullPtr

                _ = ctx.module.insertCall(externals.registerStaticPlugin, on: [
                    nameStr, yamlStr, infoArg, execArg, freeArg, qualArg, initArg, shutArg
                ], at: ip)
            }
        }

        // Register embedded Python plugins (source code, executed in-process via libpython)
        if let plugins = pythonPlugins {
            for plugin in plugins {
                let nameStr = ctx.stringConstant(plugin.name)
                let yamlStr = ctx.stringConstant(plugin.yaml)
                let sourceStr = ctx.stringConstant(plugin.source)
                _ = ctx.module.insertCall(externals.registerEmbeddedPythonPlugin, on: [nameStr, yamlStr, sourceStr], at: ip)
            }
        }

        // TODO: Embed Python stdlib and deps as binary data when pythonBundle is provided
        // This requires LLVM IR binary constant support (not string constants)
        // For now, the runtime extracts from the cache or uses system Python stdlib
        _ = pythonBundle

        // Load precompiled plugins
        _ = ctx.module.insertCall(externals.loadPrecompiledPlugins, on: [], at: ip)
    }

    /// Phase 3 — register feature-set metadata, event/observer handlers, and
    /// user-defined actions.
    private func emitHandlerRegistration(program: AnalyzedProgram, runtime: IRValue, at ip: InsertionPoint) {
        // Register feature set metadata (name -> business activity) for HTTP routing
        for analyzed in program.featureSets {
            let fsName = ctx.stringConstant(analyzed.featureSet.name)
            let businessActivity = ctx.stringConstant(analyzed.featureSet.businessActivity)
            _ = ctx.module.insertCall(externals.registerFeatureSetMetadata, on: [fsName, businessActivity], at: ip)
        }

        // Register event handlers
        registerEventHandlers(program: program, runtime: runtime)

        // Register user-defined actions (`Application.<Name>`) so any
        // subsequent action call dispatched through `aro_action_dynamic`
        // can find the right compiled body.
        registerUserDefinedActions(program: program, runtime: runtime)
    }

    /// Phase 4 — create a context for each Application-Start feature set and
    /// invoke it. Returns the main application's context (the last one), which
    /// is retained for response printing and teardown, and — when modules were
    /// imported — the number of their `Application-Start`s that failed, read
    /// before their contexts are destroyed (GitLab #963).
    private func emitApplicationStart(
        program: AnalyzedProgram,
        runtime: IRValue,
        at ip: InsertionPoint
    ) -> (mainCtx: IRValue, importedFailures: IRValue?) {
        // Find all Application-Start feature sets
        let appStartFeatureSets = program.featureSets.filter {
            $0.featureSet.name == "Application-Start"
        }

        // Variable to hold the main context (last Application-Start)
        var mainCtx: IRValue!
        var importedFailures: IRValue?

        // Call all Application-Start functions in order
        // Imported modules come first, main application comes last
        for (index, analyzed) in appStartFeatureSets.enumerated() {
            let isMain = (index == appStartFeatureSets.count - 1)
            let activity = analyzed.featureSet.businessActivity

            // Create context for this Application-Start
            let contextName = ctx.stringConstant(isMain ? "Application-Start" : "Application-Start:\(activity)")
            let activityStr = ctx.stringConstant(activity)
            let appCtx = ctx.module.insertCall(
                externals.contextCreateNamed,
                on: [runtime, contextName, activityStr],
                at: ip
            )

            // Call the Application-Start function
            let funcName = applicationStartFunctionName(activity)
            if let appStartFunc = ctx.module.function(named: funcName) {
                _ = ctx.module.insertCall(appStartFunc, on: [appCtx], at: ip)
            }

            // Keep main context for response printing, destroy imported module contexts
            if isMain {
                mainCtx = appCtx
            } else {
                let failed = ctx.module.insertCall(externals.contextHasError, on: [appCtx], at: ip)
                importedFailures = importedFailures.map {
                    ctx.module.insertAdd($0, failed, at: ip)
                } ?? failed
                _ = ctx.module.insertCall(externals.contextDestroy, on: [appCtx], at: ip)
            }
        }

        return (mainCtx, importedFailures)
    }

    /// Phase 5 — wait for pending events to drain, then run the
    /// Application-End: Success handler if one is defined.
    private func emitApplicationEnd(program: AnalyzedProgram, runtime: IRValue, at ip: InsertionPoint) {
        // Wait for pending events. Must complete BEFORE Application-End so all
        // handlers finish first. The constant is no longer the stall window:
        // the runtime's drain reads ARO_EVENT_HANDLER_TIMEOUT and waits while
        // the cascade makes progress (ShutdownDrain.swift, GitLab #947).
        _ = ctx.module.insertCall(
            externals.runtimeAwaitPendingEvents,
            on: [runtime, ctx.doubleType.constant(10.0)],
            at: ip
        )

        // Execute Application-End: Success handler if defined
        let appEndSuccess = program.featureSets.first(where: {
            $0.featureSet.name == "Application-End" &&
            $0.featureSet.businessActivity == "Success"
        })
        if let endHandler = appEndSuccess {
            let endFuncName = applicationEndFunctionName(endHandler.featureSet.businessActivity)
            if let endFunc = ctx.module.function(named: endFuncName) {
                let endContextName = ctx.stringConstant("Application-End")
                let endActivity = ctx.stringConstant(endHandler.featureSet.businessActivity)
                let endCtx = ctx.module.insertCall(
                    externals.contextCreateNamed,
                    on: [runtime, endContextName, endActivity],
                    at: ip
                )
                _ = ctx.module.insertCall(endFunc, on: [endCtx], at: ip)
                _ = ctx.module.insertCall(externals.contextDestroy, on: [endCtx], at: ip)
            }
        }
    }

    /// Phase 6 — branch on the --keep-alive flag to optionally print the
    /// response, then destroy the main context, shut down the runtime, and
    /// return the exit status.
    ///
    /// The status is 1 when an `Application-Start` failed, as `aro run`'s is
    /// (GitLab #963). Its error block prints the error and returns to `main`,
    /// which used to end in `ret i32 0` regardless — so the failure was on the
    /// screen and nowhere a script could see it. The flag is read before the
    /// context is destroyed and acted on after shutdown, so stores still flush
    /// and `aro_runtime_shutdown`'s own exits (abandoned handlers, GitLab #947;
    /// failed handlers, GitLab #955) keep their messages.
    private func emitCleanup(
        mainFunc: Function,
        runtime: IRValue,
        mainCtx: IRValue,
        importedFailures: IRValue?,
        at ip: InsertionPoint
    ) {
        // Print response (unless --keep-alive flag is set)
        let keepAliveFlag = ctx.module.insertCall(externals.hasKeepAlive, on: [], at: ip)
        let isNotKeepAlive = ctx.module.insertIntegerComparison(.eq, keepAliveFlag, ctx.i32Type.zero, at: ip)

        let printBlock = ctx.module.appendBlock(named: "print_response", to: mainFunc)
        let cleanupBlock = ctx.module.appendBlock(named: "cleanup", to: mainFunc)

        ctx.module.insertCondBr(if: isNotKeepAlive, then: printBlock, else: cleanupBlock, at: ip)

        // Print block
        ctx.setInsertionPoint(atEndOf: printBlock)
        let printIP = ctx.insertionPoint
        _ = ctx.module.insertCall(externals.contextPrintResponse, on: [mainCtx], at: printIP)
        ctx.module.insertBr(to: cleanupBlock, at: printIP)

        // Cleanup block
        ctx.setInsertionPoint(atEndOf: cleanupBlock)
        let cleanupIP = ctx.insertionPoint

        // Did any Application-Start fail? Read before the context goes away.
        var failures = ctx.module.insertCall(externals.contextHasError, on: [mainCtx], at: cleanupIP)
        if let imported = importedFailures {
            failures = ctx.module.insertAdd(failures, imported, at: cleanupIP)
        }
        let startFailed = ctx.module.insertIntegerComparison(.ne, failures, ctx.i32Type.zero, at: cleanupIP)

        // Cleanup
        _ = ctx.module.insertCall(externals.contextDestroy, on: [mainCtx], at: cleanupIP)
        _ = ctx.module.insertCall(externals.runtimeShutdown, on: [runtime], at: cleanupIP)

        let failureBlock = ctx.module.appendBlock(named: "exit_start_failed", to: mainFunc)
        let successBlock = ctx.module.appendBlock(named: "exit_success", to: mainFunc)
        ctx.module.insertCondBr(if: startFailed, then: failureBlock, else: successBlock, at: cleanupIP)

        ctx.setInsertionPoint(atEndOf: failureBlock)
        ctx.module.insertReturn(ctx.i32Type.constant(1), at: ctx.insertionPoint)

        ctx.setInsertionPoint(atEndOf: successBlock)
        ctx.module.insertReturn(ctx.i32Type.zero, at: ctx.insertionPoint)
    }

    /// Emit a `aro_register_user_action` call for every feature set
     /// whose business activity is `Action`. The runtime side adds a
     /// dynamic handler for verb `Application.<Name>` that wraps the
     /// compiled body, so a later
     /// `Application.RenderElement the <X> with { … }` dispatches through
     /// `aro_action_dynamic` like any other plugin / dynamic action.
    private func registerUserDefinedActions(program: AnalyzedProgram, runtime: IRValue) {
        let ip = ctx.insertionPoint
        for analyzed in program.featureSets where analyzed.featureSet.isUserAction {
            let funcName = featureSetFunctionName(analyzed.featureSet.name)
            guard let bodyFunc = ctx.module.function(named: funcName) else { continue }
            let nameStr = ctx.stringConstant(analyzed.featureSet.name)
            let takesArg: IRValue
            if let takes = analyzed.featureSet.userActionTakesField {
                takesArg = ctx.stringConstant(takes)
            } else {
                takesArg = ctx.ptrType.null
            }
            _ = ctx.module.insertCall(
                externals.registerUserAction,
                on: [runtime, nameStr, bodyFunc, takesArg],
                at: ip
            )
        }
    }

    private func registerEventHandlers(program: AnalyzedProgram, runtime: IRValue) {
        let ip = ctx.insertionPoint

        for analyzed in program.featureSets {
            let activity = analyzed.featureSet.businessActivity

            // NotificationSent Handler — must be checked BEFORE generic hasSuffix(" Handler").
            // Serializes the feature set's `whenCondition` expression as JSON for runtime evaluation.
            if activity.contains("NotificationSent Handler") {
                let funcName = featureSetFunctionName(analyzed.featureSet.name)
                if let handlerFunc = ctx.module.function(named: funcName) {
                    // Serialize whenCondition as JSON, or pass "" (empty = no condition guard)
                    let conditionJSON: String
                    if let whenCondition = analyzed.featureSet.whenCondition {
                        conditionJSON = serializer.serializeExpression(whenCondition)
                    } else {
                        conditionJSON = ""
                    }
                    let whenConditionStr = ctx.stringConstant(conditionJSON)
                    _ = ctx.module.insertCall(
                        externals.registerNotificationHandler,
                        on: [runtime, handlerFunc, whenConditionStr],
                        at: ip
                    )
                }
                continue
            }

            // StateTransition Handler<guardKey:guardValue> — activity ends with ">" not " Handler"
            // Must be checked BEFORE the hasSuffix(" Handler") block.
            if activity.contains("StateTransition Handler<") {
                // Parse the guard: e.g. "StateTransition Handler<toState:submitted>"
                if let openBracket = activity.firstIndex(of: "<"),
                   let closeBracket = activity.firstIndex(of: ">") {
                    let guardContent = String(activity[activity.index(after: openBracket)..<closeBracket])
                    let parts = guardContent.split(separator: ":", maxSplits: 1)
                    if parts.count == 2 {
                        let guardKey = String(parts[0])
                        let guardValue = String(parts[1])
                        let funcName = featureSetFunctionName(analyzed.featureSet.name)
                        if let handlerFunc = ctx.module.function(named: funcName) {
                            let guardKeyStr = ctx.stringConstant(guardKey)
                            let guardValueStr = ctx.stringConstant(guardValue)
                            _ = ctx.module.insertCall(
                                externals.registerStateTransitionHandler,
                                on: [runtime, guardKeyStr, guardValueStr, handlerFunc],
                                at: ip
                            )
                        }
                    }
                }
                continue
            }

            // Check for event handlers
            if activity.hasSuffix(" Handler") {
                if let handlerRange = activity.range(of: " Handler") {
                    let eventType = String(activity[..<handlerRange.lowerBound])
                        .trimmingCharacters(in: .whitespaces)

                    // Which kind of handler this is comes from `ActivityKind`
                    // (GitLab #724). The ordering hazard this block used to
                    // carry in a comment — "WebSocket Event MUST be checked
                    // before Socket Event, because one contains the other" —
                    // is the parser's job now, and is pinned by its tests.
                    // Which *event* of that kind, below, is still read from the
                    // feature set's name.
                    let kind = ActivityKind.parse(activity)
                    guard kind != .applicationEnd else {
                        continue
                    }

                    if kind == .webSocketEvent {
                        let featureName = analyzed.featureSet.name.lowercased()
                        let wsEventType: String
                        if featureName.contains("message") || featureName.contains("data") {
                            wsEventType = "websocket.message"
                        } else if featureName.contains("disconnect") {
                            wsEventType = "websocket.disconnected"
                        } else if featureName.contains("connect") {
                            wsEventType = "websocket.connected"
                        } else {
                            continue
                        }
                        let funcName = featureSetFunctionName(analyzed.featureSet.name)
                        if let handlerFunc = ctx.module.function(named: funcName) {
                            let eventTypeStr = ctx.stringConstant(wsEventType)
                            _ = ctx.module.insertCall(
                                externals.runtimeRegisterHandler,
                                on: [runtime, eventTypeStr, handlerFunc],
                                at: ip
                            )
                        }
                        continue
                    }

                    // TCP Socket Event Handlers: which event, from the feature set name.
                    // The DomainEvents are published by the socket client and,
                    // since GitLab #881, by the native server too.
                    if kind == .socketEvent {
                        let featureName = analyzed.featureSet.name.lowercased()
                        let socketEventType: String
                        if featureName.contains("data") || featureName.contains("message") || featureName.contains("received") {
                            socketEventType = "socket.data"
                        } else if featureName.contains("disconnect") {
                            socketEventType = "socket.disconnected"
                        } else if featureName.contains("connect") {
                            socketEventType = "socket.connected"
                        } else {
                            continue
                        }
                        let funcName = featureSetFunctionName(analyzed.featureSet.name)
                        if let handlerFunc = ctx.module.function(named: funcName) {
                            let eventTypeStr = ctx.stringConstant(socketEventType)
                            _ = ctx.module.insertCall(
                                externals.runtimeRegisterHandler,
                                on: [runtime, eventTypeStr, handlerFunc],
                                at: ip
                            )
                        }
                        continue
                    }

                    // File Event Handlers: which event, from the feature set name.
                    if kind == .fileEvent {
                        // Same rule as the interpreter's
                        // registerFileEventHandlers: each kind the name asks
                        // for, and all three when it asks for none. This used
                        // to take the first match only and skip a name with
                        // none — so `(File Changed: File Event Handler)`
                        // never ran in a binary while it ran in `aro run`
                        // (GitLab #570, #914).
                        let featureName = analyzed.featureSet.name.lowercased()
                        let allKinds = ["created", "modified", "deleted"]
                        let named = allKinds.filter { featureName.contains($0) }
                        let funcName = featureSetFunctionName(analyzed.featureSet.name)
                        if let handlerFunc = ctx.module.function(named: funcName) {
                            for fileKind in named.isEmpty ? allKinds : named {
                                let eventTypeStr = ctx.stringConstant("file.\(fileKind)")
                                _ = ctx.module.insertCall(
                                    externals.runtimeRegisterHandler,
                                    on: [runtime, eventTypeStr, handlerFunc],
                                    at: ip
                                )
                            }
                        }
                        continue
                    }

                    let funcName = featureSetFunctionName(analyzed.featureSet.name)
                    if let handlerFunc = ctx.module.function(named: funcName) {
                        let eventTypeStr = ctx.stringConstant(eventType)
                        _ = ctx.module.insertCall(
                            externals.runtimeRegisterHandler,
                            on: [runtime, eventTypeStr, handlerFunc],
                            at: ip
                        )
                    }
                }
            }

            // Check for repository observers
            if activity.hasSuffix(" Observer") {
                if let observerRange = activity.range(of: " Observer") {
                    let repoName = String(activity[..<observerRange.lowerBound])
                        .trimmingCharacters(in: .whitespaces)

                    let funcName = featureSetFunctionName(analyzed.featureSet.name)
                    if let observerFunc = ctx.module.function(named: funcName) {
                        let repoNameStr = ctx.stringConstant(repoName)

                        // Check for when condition on the feature set
                        if let whenCondition = analyzed.featureSet.whenCondition {
                            // Serialize the when condition to JSON
                            let conditionJSON = serializer.serializeExpression(whenCondition)
                            let conditionStr = ctx.stringConstant(conditionJSON)
                            _ = ctx.module.insertCall(
                                externals.registerRepositoryObserverWithGuard,
                                on: [runtime, repoNameStr, observerFunc, conditionStr],
                                at: ip
                            )
                        } else {
                            // No when condition, use the legacy function
                            _ = ctx.module.insertCall(
                                externals.registerRepositoryObserver,
                                on: [runtime, repoNameStr, observerFunc],
                                at: ip
                            )
                        }
                    }
                }
            }
        }
    }
}

// MARK: - String Constant Collector

/// Collects all string constants from the program
private final class StringConstantCollector {
    private let ctx: LLVMCodeGenContext

    init(context: LLVMCodeGenContext) {
        self.ctx = context
    }

    func collect(from program: AnalyzedProgram, openAPISpecJSON: String?, templatesJSON: String? = nil, storesJSON: String? = nil, embeddedPlugins: [(name: String, yaml: String, base64Library: String)]? = nil, staticPlugins: [StaticPluginIRInfo]? = nil, pythonPlugins: [EmbeddedPythonPluginIRInfo]? = nil) {
        // Register built-in variable names. The framework variables come from
        // `FrameworkVariables` — the same constant the statement generator
        // sweeps — so a name added there is pre-registered here without a
        // second list to remember (GitLab #552).
        let builtins = FrameworkVariables.transientKeys
            + FrameworkVariables.statementLocalKeys
            + ["true", "Application-Start"]
        for name in builtins {
            _ = ctx.stringConstant(name)
        }

        // Register OpenAPI spec if provided
        if let spec = openAPISpecJSON {
            _ = ctx.stringConstant(spec)
        }

        // Register templates JSON if provided (ARO-0050)
        if let templates = templatesJSON {
            _ = ctx.stringConstant(templates)
        }

        // Register .store seeds JSON if provided (ARO-0073 §6)
        if let stores = storesJSON {
            _ = ctx.stringConstant(stores)
        }

        // Pre-register embedded plugin strings
        if let plugins = embeddedPlugins {
            for plugin in plugins {
                _ = ctx.stringConstant(plugin.name)
                _ = ctx.stringConstant(plugin.yaml)
                _ = ctx.stringConstant(plugin.base64Library)
            }
        }

        // Pre-register static plugin strings (name + yaml only, no base64)
        if let plugins = staticPlugins {
            for plugin in plugins {
                _ = ctx.stringConstant(plugin.name)
                _ = ctx.stringConstant(plugin.yaml)
            }
        }

        // Pre-register embedded Python plugin strings (name + yaml + source)
        if let plugins = pythonPlugins {
            for plugin in plugins {
                _ = ctx.stringConstant(plugin.name)
                _ = ctx.stringConstant(plugin.yaml)
                _ = ctx.stringConstant(plugin.source)
            }
        }

        // Collect from feature sets
        for analyzed in program.featureSets {
            collectFromFeatureSet(analyzed.featureSet)
        }
    }

    private func collectFromFeatureSet(_ fs: FeatureSet) {
        _ = ctx.stringConstant(fs.name)
        _ = ctx.stringConstant(fs.businessActivity)

        collectFromStatements(fs.statements)
    }

    /// GitLab #723: interning is driven by `AROStatementWalk`, which reaches
    /// `when { … }`, `while` and range bodies — all three invisible to the
    /// private recursion that stood here. Interning is memoized and happens
    /// on demand anyway, so the old gaps cost a late allocation rather than a
    /// wrong program; the point of doing it here is to do it once.
    private func collectFromStatements(_ statements: [Statement]) {
        for statement in AROStatementWalk.flattenAll(statements) {
            collectFromStatement(statement)
        }
    }

    /// One statement, its own strings only — the walker supplies the nesting.
    private func collectFromStatement(_ statement: Statement) {
        if let aro = statement as? AROStatement {
            _ = ctx.stringConstant(aro.result.base)
            for spec in aro.result.specifiers {
                _ = ctx.stringConstant(spec)
            }
            _ = ctx.stringConstant(aro.object.noun.base)
            for spec in aro.object.noun.specifiers {
                _ = ctx.stringConstant(spec)
            }
            collectFromValueSource(aro.valueSource)
            collectFromQueryModifiers(aro.queryModifiers)
            collectFromRangeModifiers(aro.rangeModifiers)
        } else if let match = statement as? MatchStatement {
            _ = ctx.stringConstant(match.subject.base)
        } else if let loop = statement as? ForEachLoop {
            _ = ctx.stringConstant(loop.itemVariable)
            if let index = loop.indexVariable {
                _ = ctx.stringConstant(index)
            }
            // An expression collection has no name to intern; its temporary is
            // interned on demand when the loop is generated (GitLab #519).
            if let noun = loop.collection {
                _ = ctx.stringConstant(noun.base)
            }
        } else if let publish = statement as? PublishStatement {
            _ = ctx.stringConstant(publish.externalName)
            _ = ctx.stringConstant(publish.internalVariable)
        } else if let require = statement as? RequireStatement {
            _ = ctx.stringConstant(require.variableName)
            switch require.source {
            case .framework:
                _ = ctx.stringConstant("framework")
            case .environment:
                _ = ctx.stringConstant("environment")
            case .featureSet(let name):
                _ = ctx.stringConstant(name)
            }
        }
    }

    private func collectFromValueSource(_ source: ValueSource) {
        switch source {
        case .none:
            break
        case .literal(let lit):
            collectFromLiteral(lit)
        case .expression(let expr):
            collectFromExpression(expr)
        case .sinkExpression(let expr):
            collectFromExpression(expr)
        }
    }

    private func collectFromQueryModifiers(_ modifiers: QueryModifiers) {
        guard !modifiers.isEmpty else { return }

        if let whereCondition = modifiers.whereCondition {
            // Mirrors ModifierBinder.bindQueryModifiers (GitLab #498): a
            // compound condition needs the numbered framework-variable
            // names and the tree skeleton as constants too.
            if whereCondition.singlePredicate == nil {
                _ = ctx.stringConstant(whereCondition.treeSkeleton)
                for index in whereCondition.predicates.indices {
                    _ = ctx.stringConstant("_where_field_\(index)_")
                    _ = ctx.stringConstant("_where_op_\(index)_")
                    _ = ctx.stringConstant("_where_value_\(index)_")
                }
            }
            for predicate in whereCondition.predicates {
                _ = ctx.stringConstant(predicate.field)
                _ = ctx.stringConstant(predicate.op.rawValue)
                collectFromExpression(predicate.value)
            }
        }

        if let aggregation = modifiers.aggregation {
            _ = ctx.stringConstant(aggregation.type.rawValue)
            if let field = aggregation.field {
                _ = ctx.stringConstant(field)
            }
        }

        if let byClause = modifiers.byClause {
            _ = ctx.stringConstant(byClause.pattern)
            _ = ctx.stringConstant(byClause.flags)
        }

        // ARO-0036 §6 (GitLab #518): the listing glob is serialized as an
        // expression, so its string constants come from the expression walk.
        if let matchingExpr = modifiers.matchingPattern {
            collectFromExpression(matchingExpr)
        }
    }

    private func collectFromRangeModifiers(_ modifiers: RangeModifiers) {
        guard !modifiers.isEmpty else { return }

        if let toClause = modifiers.toClause {
            collectFromExpression(toClause)
        }

        if let withClause = modifiers.withClause {
            collectFromExpression(withClause)
        }

        // The `against` operand's string constants have to be in the module
        // too, or the binder emits a reference to one that was never created
        // (GitLab #663).
        if let againstClause = modifiers.againstClause {
            collectFromExpression(againstClause)
        }
    }

    private func collectFromLiteral(_ lit: LiteralValue) {
        switch lit {
        case .string(let s):
            _ = ctx.stringConstant(s)
        case .array(let elements):
            for elem in elements {
                collectFromLiteral(elem)
            }
        case .object(let entries):
            for (key, value) in entries {
                _ = ctx.stringConstant(key)
                collectFromLiteral(value)
            }
        case .regex(let pattern, _):
            _ = ctx.stringConstant(pattern)
        case .integer, .float, .boolean, .null:
            break
        }
    }

    private func collectFromExpression(_ expr: any AROParser.Expression) {
        if let literal = expr as? LiteralExpression {
            collectFromLiteral(literal.value)
        } else if let ref = expr as? VariableRefExpression {
            _ = ctx.stringConstant(ref.noun.base)
            for spec in ref.noun.specifiers {
                _ = ctx.stringConstant(spec)
            }
        } else if let binary = expr as? BinaryExpression {
            collectFromExpression(binary.left)
            collectFromExpression(binary.right)
        } else if let unary = expr as? UnaryExpression {
            collectFromExpression(unary.operand)
        } else if let interpolated = expr as? InterpolatedStringExpression {
            for part in interpolated.parts {
                switch part {
                case .literal(let s):
                    _ = ctx.stringConstant(s)
                case .interpolation(let e):
                    collectFromExpression(e)
                }
            }
        } else if let array = expr as? ArrayLiteralExpression {
            for elem in array.elements {
                collectFromExpression(elem)
            }
        } else if let map = expr as? MapLiteralExpression {
            for entry in map.entries {
                _ = ctx.stringConstant(entry.key)
                collectFromExpression(entry.value)
            }
        } else if let member = expr as? MemberAccessExpression {
            collectFromExpression(member.base)
            _ = ctx.stringConstant(member.member)
        } else if let subscript_ = expr as? SubscriptExpression {
            collectFromExpression(subscript_.base)
            collectFromExpression(subscript_.index)
        } else if let grouped = expr as? GroupedExpression {
            collectFromExpression(grouped.expression)
        } else if let existence = expr as? ExistenceExpression {
            collectFromExpression(existence.expression)
        } else if let typeCheck = expr as? TypeCheckExpression {
            collectFromExpression(typeCheck.expression)
            _ = ctx.stringConstant(typeCheck.typeName)
        }
    }
}

#endif
