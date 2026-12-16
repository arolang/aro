// ============================================================
// LLVMExternalDeclEmitter.swift
// ARO Compiler - External Function Declaration Emitter
// ============================================================

#if !os(Windows)
import SwiftyLLVM
import AROParser

/// Declares external functions from the ARO runtime bridge
public final class LLVMExternalDeclEmitter {
    private let ctx: LLVMCodeGenContext
    private let types: LLVMTypeMapper

    // MARK: - Cached Function References

    // Runtime lifecycle
    private var _runtimeInit: Function?
    private var _runtimeShutdown: Function?
    private var _runtimeAwaitPendingEvents: Function?
    private var _runtimeRegisterHandler: Function?
    private var _parseArguments: Function?
    private var _declarePositionalParameters: Function?
    private var _hasKeepAlive: Function?
    private var _registerRepositoryObserver: Function?
    private var _registerRepositoryObserverWithGuard: Function?
    private var _registerStateTransitionHandler: Function?
    private var _registerNotificationHandler: Function?
    private var _registerUserAction: Function?
    private var _registerFeatureSetMetadata: Function?
    // Test-harness binaries only (GitLab #694) — see `aro build --tests`.
    private var _registerFeatureSetBody: Function?
    private var _testRunCase: Function?
    private var _testReport: Function?
    private var _logWarning: Function?
    private var _contextCreate: Function?
    private var _contextCreateNamed: Function?
    private var _contextCreateChild: Function?
    private var _contextRequireEnvironment: Function?
    private var _contextHasResponse: Function?
    private var _contextDestroy: Function?
    private var _contextPrintResponse: Function?
    private var _contextHasError: Function?
    private var _contextPrintError: Function?
    private var _contextDrainDeferred: Function?
    private var _setBuildLinkMode: Function?
    private var _registerFeatureSet: Function?
    private var _loadPrecompiledPlugins: Function?
    private var _setEmbeddedOpenapi: Function?
    private var _httpSetBodyPolicy: Function?
    private var _setEmbeddedTemplates: Function?
    private var _setEmbeddedStores: Function?
    private var _registerEmbeddedPlugin: Function?
    private var _registerStaticPlugin: Function?
    private var _registerEmbeddedPythonPlugin: Function?
    private var _setPythonStdlib: Function?
    private var _setPythonDeps: Function?

    // Cached per-plugin static function declarations
    private var staticPluginFunctions: [String: StaticPluginFunctions] = [:]

    // Variable operations
    private var _variableBindString: Function?
    private var _variableBindInt: Function?
    private var _variableBindDouble: Function?
    private var _variableBindBool: Function?
    private var _variableBindDict: Function?
    private var _variableBindArray: Function?
    private var _variableBindValue: Function?
    private var _variableUnbind: Function?
    private var _contextClearTransients: Function?
    private var _variableResolve: Function?
    private var _variableResolveString: Function?
    private var _variableResolveInt: Function?
    private var _copyValueToExpression: Function?
    private var _valueFree: Function?
    private var _valueAsString: Function?
    private var _valueAsInt: Function?
    private var _stringConcat: Function?
    private var _interpolateString: Function?
    private var _evaluateWhenGuard: Function?
    private var _evaluateExpression: Function?
    private var _enterMutableScope: Function?
    private var _exitMutableScope: Function?
    private var _evaluateAndBind: Function?
    private var _evaluateFilter: Function?
    private var _matchPattern: Function?
    private var _valueCreateInt: Function?

    // Collection operations
    private var _arrayCount: Function?
    private var _arrayGet: Function?
    private var _arrayGetNext: Function?
    private var _arrayGetNextCtx: Function?
    private var _dictGet: Function?
    private var _parallelForEachExecute: Function?
    private var _isStream: Function?
    private var _foreachStream: Function?

    // Standard library
    private var _strcmp: Function?

    // Action functions cache
    private var actionFunctions: [String: Function] = [:]

    // Dynamic action function for plugin-provided actions
    private var _actionDynamic: Function?

    // MARK: - Initialization

    public init(context: LLVMCodeGenContext, types: LLVMTypeMapper) {
        self.ctx = context
        self.types = types
    }

    // MARK: - Declare All External Functions

    /// Declares all external functions needed by the generated code
    public func declareAllExternals() {
        declareRuntimeLifecycle()
        declareVariableOperations()
        declareCollectionOperations()
        declareAllActionFunctions()
        declareStandardLibrary()
    }

    // MARK: - Runtime Lifecycle

    private func declareRuntimeLifecycle() {
        let ptr = ctx.ptrType
        let i32 = ctx.i32Type
        let double = ctx.doubleType

        // ptr @aro_runtime_init()
        _runtimeInit = ctx.module.declareFunction(
            "aro_runtime_init",
            types.functionType(parameters: [], returning: ptr)
        )

        // void @aro_runtime_shutdown(ptr)
        _runtimeShutdown = ctx.module.declareFunction(
            "aro_runtime_shutdown",
            types.voidFunctionType(parameters: [ptr])
        )

        // i32 @aro_runtime_await_pending_events(ptr, double)
        _runtimeAwaitPendingEvents = ctx.module.declareFunction(
            "aro_runtime_await_pending_events",
            types.functionType(parameters: [ptr, double], returning: i32)
        )

        // void @aro_runtime_register_handler(ptr, ptr, ptr)
        _runtimeRegisterHandler = ctx.module.declareFunction(
            "aro_runtime_register_handler",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )

        // void @aro_parse_arguments(i32, ptr) - ARO-0047
        _parseArguments = ctx.module.declareFunction(
            "aro_parse_arguments",
            types.voidFunctionType(parameters: [i32, ptr])
        )

        // void @aro_declare_positional_parameters(ptr) - ARO-0047, GitLab #857
        _declarePositionalParameters = ctx.module.declareFunction(
            "aro_declare_positional_parameters",
            types.voidFunctionType(parameters: [ptr])
        )

        // i32 @aro_has_keep_alive() - Check for --keep-alive flag
        _hasKeepAlive = ctx.module.declareFunction(
            "aro_has_keep_alive",
            types.functionType(parameters: [], returning: i32)
        )

        // void @aro_register_repository_observer(ptr, ptr, ptr)
        _registerRepositoryObserver = ctx.module.declareFunction(
            "aro_register_repository_observer",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )

        // void @aro_register_repository_observer_with_guard(ptr, ptr, ptr, ptr)
        _registerRepositoryObserverWithGuard = ctx.module.declareFunction(
            "aro_register_repository_observer_with_guard",
            types.voidFunctionType(parameters: [ptr, ptr, ptr, ptr])
        )

        // void @aro_runtime_register_state_transition_handler(ptr, ptr, ptr, ptr)
        // Parameters: runtime, guardKey (e.g. "toState"), guardValue (e.g. "submitted"), handlerFunc
        _registerStateTransitionHandler = ctx.module.declareFunction(
            "aro_runtime_register_state_transition_handler",
            types.voidFunctionType(parameters: [ptr, ptr, ptr, ptr])
        )

        // void @aro_register_user_action(ptr, ptr, ptr, ptr)
        // Parameters: runtime, name (cstr), bodyFunc, takesField (cstr, nullable)
        _registerUserAction = ctx.module.declareFunction(
            "aro_register_user_action",
            types.voidFunctionType(parameters: [ptr, ptr, ptr, ptr])
        )

        // void @aro_runtime_register_notification_handler(ptr, ptr, ptr)
        // Parameters: runtime, handlerFunc, whenConditionJSON (nullable)
        _registerNotificationHandler = ctx.module.declareFunction(
            "aro_runtime_register_notification_handler",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )

        // void @aro_register_feature_set_metadata(ptr, ptr)
        _registerFeatureSetMetadata = ctx.module.declareFunction(
            "aro_register_feature_set_metadata",
            types.voidFunctionType(parameters: [ptr, ptr])
        )

        // The three entry points a test-harness binary's main calls
        // (GitLab #694). Declared unconditionally — an unused declaration costs
        // nothing in the IR, and keeping the externals table free of build-mode
        // branches is worth more than the three lines it would save.
        //
        // void @aro_register_feature_set_body(ptr runtime, ptr name, ptr body)
        _registerFeatureSetBody = ctx.module.declareFunction(
            "aro_register_feature_set_body",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )

        // i32 @aro_test_run_case(ptr ctx, ptr name, ptr activity, ptr body)
        _testRunCase = ctx.module.declareFunction(
            "aro_test_run_case",
            types.functionType(parameters: [ptr, ptr, ptr, ptr], returning: i32)
        )

        // i32 @aro_test_report()
        _testReport = ctx.module.declareFunction(
            "aro_test_report",
            types.functionType(parameters: [], returning: i32)
        )

        // void @aro_log_warning(ptr)
        _logWarning = ctx.module.declareFunction(
            "aro_log_warning",
            types.voidFunctionType(parameters: [ptr])
        )

        // ptr @aro_context_create(ptr)
        _contextCreate = ctx.module.declareFunction(
            "aro_context_create",
            types.functionType(parameters: [ptr], returning: ptr)
        )

        // ptr @aro_context_create_named(ptr name, ptr activity) — GitLab #692
        _contextCreateNamed = ctx.module.declareFunction(
            "aro_context_create_named",
            types.functionType(parameters: [ptr, ptr, ptr], returning: ptr)
        )

        // i32 @aro_context_has_response(ptr) - GitLab #665
        _contextHasResponse = ctx.module.declareFunction(
            "aro_context_has_response",
            types.functionType(parameters: [ptr], returning: i32)
        )

        // void @aro_context_require_environment(ptr, ptr) - GitLab #854
        _contextRequireEnvironment = ctx.module.declareFunction(
            "aro_context_require_environment",
            types.voidFunctionType(parameters: [ptr, ptr])
        )

        // ptr @aro_context_create_child(ptr, ptr)
        _contextCreateChild = ctx.module.declareFunction(
            "aro_context_create_child",
            types.functionType(parameters: [ptr, ptr], returning: ptr)
        )

        // void @aro_context_destroy(ptr)
        _contextDestroy = ctx.module.declareFunction(
            "aro_context_destroy",
            types.voidFunctionType(parameters: [ptr])
        )

        // void @aro_context_print_response(ptr)
        _contextPrintResponse = ctx.module.declareFunction(
            "aro_context_print_response",
            types.voidFunctionType(parameters: [ptr])
        )

        // i32 @aro_context_has_error(ptr)
        _contextHasError = ctx.module.declareFunction(
            "aro_context_has_error",
            types.functionType(parameters: [ptr], returning: i32)
        )

        // void @aro_context_print_error(ptr)
        _contextPrintError = ctx.module.declareFunction(
            "aro_context_print_error",
            types.voidFunctionType(parameters: [ptr])
        )

        // void @aro_context_drain_deferred(ptr) — ARO-0088 §3 feature-set exit
        _contextDrainDeferred = ctx.module.declareFunction(
            "aro_context_drain_deferred",
            types.voidFunctionType(parameters: [ptr])
        )

        // void @aro_set_build_link_mode(ptr mode) — GitLab #618
        // Records how this binary was linked, so the runtime answers "may I
        // dlopen a plugin?" from the build's own decision instead of probing
        // the loader for something else.
        _setBuildLinkMode = ctx.module.declareFunction(
            "aro_set_build_link_mode",
            types.voidFunctionType(parameters: [ptr])
        )

        // void @aro_register_feature_set(i8* operationId, i8* function)
        //
        // Route dispatch used to resolve the entry point with
        // `dlsym(dlopen(nil), "aro_fs_<opId>")`, which returns NULL in a
        // fully static binary — no dynamic symbol table — so every route
        // 500'd (GitLab #607). `main` registers them by name instead.
        _registerFeatureSet = ctx.module.declareFunction(
            "aro_register_feature_set",
            types.voidFunctionType(parameters: [ptr, ptr])
        )

        // i32 @aro_load_precompiled_plugins()
        _loadPrecompiledPlugins = ctx.module.declareFunction(
            "aro_load_precompiled_plugins",
            types.functionType(parameters: [], returning: i32)
        )

        // void @aro_set_embedded_openapi(ptr)
        _setEmbeddedOpenapi = ctx.module.declareFunction(
            "aro_set_embedded_openapi",
            types.voidFunctionType(parameters: [ptr])
        )

        // void @aro_http_set_body_policy(ptr operationId, i32 streams, ptr limit)
        // GitLab #477: the materialization analysis, baked into the binary.
        _httpSetBodyPolicy = ctx.module.declareFunction(
            "aro_http_set_body_policy",
            types.voidFunctionType(parameters: [ptr, i32, ptr])
        )

        // void @aro_set_embedded_templates(ptr) - ARO-0050
        _setEmbeddedTemplates = ctx.module.declareFunction(
            "aro_set_embedded_templates",
            types.voidFunctionType(parameters: [ptr])
        )

        // void @aro_set_embedded_stores(ptr) - ARO-0073 §6
        _setEmbeddedStores = ctx.module.declareFunction(
            "aro_set_embedded_stores",
            types.voidFunctionType(parameters: [ptr])
        )

        // void @aro_register_embedded_plugin(ptr name, ptr yaml, ptr base64so)
        // Registers a compiled plugin library (base64-encoded) embedded in the binary
        _registerEmbeddedPlugin = ctx.module.declareFunction(
            "aro_register_embedded_plugin",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )

        // void @aro_register_static_plugin(ptr name, ptr yaml, ptr info, ptr execute, ptr free, ptr qualifier, ptr init, ptr shutdown)
        // Registers a statically-linked plugin with function pointers (no dlopen)
        _registerStaticPlugin = ctx.module.declareFunction(
            "aro_register_static_plugin",
            types.voidFunctionType(parameters: [ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr])
        )

        // void @aro_register_embedded_python_plugin(ptr name, ptr yaml, ptr source)
        // Registers an embedded Python plugin with its source code
        _registerEmbeddedPythonPlugin = ctx.module.declareFunction(
            "aro_register_embedded_python_plugin",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )

        // void @aro_set_python_stdlib(ptr data, i64 length)
        // Sets the embedded Python stdlib zip data
        let i64 = ctx.i64Type
        _setPythonStdlib = ctx.module.declareFunction(
            "aro_set_python_stdlib",
            types.voidFunctionType(parameters: [ptr, i64])
        )

        // void @aro_set_python_deps(ptr data, i64 length)
        // Sets the embedded Python deps zip data
        _setPythonDeps = ctx.module.declareFunction(
            "aro_set_python_deps",
            types.voidFunctionType(parameters: [ptr, i64])
        )
    }

    // MARK: - Variable Operations

    private func declareVariableOperations() {
        let ptr = ctx.ptrType
        let i32 = ctx.i32Type
        let i64 = ctx.i64Type
        let double = ctx.doubleType

        // void @aro_variable_bind_string(ptr, ptr, ptr)
        _variableBindString = ctx.module.declareFunction(
            "aro_variable_bind_string",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )

        // void @aro_variable_bind_int(ptr, ptr, i64)
        _variableBindInt = ctx.module.declareFunction(
            "aro_variable_bind_int",
            types.voidFunctionType(parameters: [ptr, ptr, i64])
        )

        // void @aro_variable_bind_double(ptr, ptr, double)
        _variableBindDouble = ctx.module.declareFunction(
            "aro_variable_bind_double",
            types.voidFunctionType(parameters: [ptr, ptr, double])
        )

        // void @aro_variable_bind_bool(ptr, ptr, i32)
        _variableBindBool = ctx.module.declareFunction(
            "aro_variable_bind_bool",
            types.voidFunctionType(parameters: [ptr, ptr, i32])
        )

        // void @aro_variable_bind_dict(ptr, ptr, ptr)
        _variableBindDict = ctx.module.declareFunction(
            "aro_variable_bind_dict",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )

        // void @aro_variable_bind_array(ptr, ptr, ptr)
        _variableBindArray = ctx.module.declareFunction(
            "aro_variable_bind_array",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )

        // void @aro_variable_bind_value(ptr, ptr, ptr)
        _variableBindValue = ctx.module.declareFunction(
            "aro_variable_bind_value",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )

        // void @aro_variable_unbind(ptr, ptr)
        _variableUnbind = ctx.module.declareFunction(
            "aro_variable_unbind",
            types.voidFunctionType(parameters: [ptr, ptr])
        )

        // void @aro_context_clear_transients(ptr)
        _contextClearTransients = ctx.module.declareFunction(
            "aro_context_clear_transients",
            types.voidFunctionType(parameters: [ptr])
        )

        // ptr @aro_variable_resolve(ptr, ptr)
        _variableResolve = ctx.module.declareFunction(
            "aro_variable_resolve",
            types.functionType(parameters: [ptr, ptr], returning: ptr)
        )

        // ptr @aro_variable_resolve_string(ptr, ptr)
        _variableResolveString = ctx.module.declareFunction(
            "aro_variable_resolve_string",
            types.functionType(parameters: [ptr, ptr], returning: ptr)
        )

        // i32 @aro_variable_resolve_int(ptr, ptr, ptr)
        _variableResolveInt = ctx.module.declareFunction(
            "aro_variable_resolve_int",
            types.functionType(parameters: [ptr, ptr, ptr], returning: i32)
        )

        // void @aro_copy_value_to_expression(ptr, ptr)
        _copyValueToExpression = ctx.module.declareFunction(
            "aro_copy_value_to_expression",
            types.voidFunctionType(parameters: [ptr, ptr])
        )

        // void @aro_value_free(ptr)
        _valueFree = ctx.module.declareFunction(
            "aro_value_free",
            types.voidFunctionType(parameters: [ptr])
        )

        // ptr @aro_value_as_string(ptr)
        _valueAsString = ctx.module.declareFunction(
            "aro_value_as_string",
            types.functionType(parameters: [ptr], returning: ptr)
        )

        // i32 @aro_value_as_int(ptr, ptr)
        _valueAsInt = ctx.module.declareFunction(
            "aro_value_as_int",
            types.functionType(parameters: [ptr, ptr], returning: i32)
        )

        // ptr @aro_string_concat(ptr, ptr)
        _stringConcat = ctx.module.declareFunction(
            "aro_string_concat",
            types.functionType(parameters: [ptr, ptr], returning: ptr)
        )

        // ptr @aro_interpolate_string(ptr, ptr)
        _interpolateString = ctx.module.declareFunction(
            "aro_interpolate_string",
            types.functionType(parameters: [ptr, ptr], returning: ptr)
        )

        // i32 @aro_evaluate_when_guard(ptr, ptr)
        _evaluateWhenGuard = ctx.module.declareFunction(
            "aro_evaluate_when_guard",
            types.functionType(parameters: [ptr, ptr], returning: i32)
        )

        // void @aro_runtime_enter_mutable_scope(ptr)
        _enterMutableScope = ctx.module.declareFunction(
            "aro_runtime_enter_mutable_scope",
            types.voidFunctionType(parameters: [ptr])
        )

        // void @aro_runtime_exit_mutable_scope(ptr)
        _exitMutableScope = ctx.module.declareFunction(
            "aro_runtime_exit_mutable_scope",
            types.voidFunctionType(parameters: [ptr])
        )

        // void @aro_evaluate_expression(ptr, ptr)
        _evaluateExpression = ctx.module.declareFunction(
            "aro_evaluate_expression",
            types.voidFunctionType(parameters: [ptr, ptr])
        )

        // void @aro_evaluate_and_bind(ptr, ptr, ptr)
        _evaluateAndBind = ctx.module.declareFunction(
            "aro_evaluate_and_bind",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )

        // i32 @aro_evaluate_filter(ptr, ptr)
        _evaluateFilter = ctx.module.declareFunction(
            "aro_evaluate_filter",
            types.functionType(parameters: [ptr, ptr], returning: i32)
        )

        // i32 @aro_match_pattern(ptr, ptr, ptr)
        _matchPattern = ctx.module.declareFunction(
            "aro_match_pattern",
            types.functionType(parameters: [ptr, ptr, ptr], returning: i32)
        )

        // ptr @aro_value_create_int(i64)
        _valueCreateInt = ctx.module.declareFunction(
            "aro_value_create_int",
            types.functionType(parameters: [i64], returning: ptr)
        )
    }

    // MARK: - Collection Operations

    private func declareCollectionOperations() {
        let ptr = ctx.ptrType
        let i32 = ctx.i32Type
        let i64 = ctx.i64Type

        // i64 @aro_array_count(ptr)
        _arrayCount = ctx.module.declareFunction(
            "aro_array_count",
            types.functionType(parameters: [ptr], returning: i64)
        )

        // ptr @aro_array_get(ptr, i64)
        _arrayGet = ctx.module.declareFunction(
            "aro_array_get",
            types.functionType(parameters: [ptr, i64], returning: ptr)
        )

        // ptr @aro_array_get_next(ptr collection, ptr stateI64)
        // Returns the next passRetained element or NULL; updates *stateI64 in-place.
        // Works for both eagerly-materialised arrays and LazyDirectoryList.
        _arrayGetNext = ctx.module.declareFunction(
            "aro_array_get_next",
            types.functionType(parameters: [ptr, ptr], returning: ptr)
        )

        // ptr @aro_array_get_next_ctx(ptr context, ptr collection, ptr stateI64)
        // Context-aware cooperative variant: uses PipelinedDirectoryIterator + driver channel.
        // Fast path (item buffered): returns immediately like aro_array_get_next.
        // Slow path (buffer empty): submits to driver channel for cooperative await.
        _arrayGetNextCtx = ctx.module.declareFunction(
            "aro_array_get_next_ctx",
            types.functionType(parameters: [ptr, ptr, ptr], returning: ptr)
        )

        // ptr @aro_dict_get(ptr, ptr)
        _dictGet = ctx.module.declareFunction(
            "aro_dict_get",
            types.functionType(parameters: [ptr, ptr], returning: ptr)
        )

        // i32 @aro_parallel_for_each_execute(ptr, ptr, ptr, ptr, i64, ptr, ptr)
        _parallelForEachExecute = ctx.module.declareFunction(
            "aro_parallel_for_each_execute",
            types.functionType(parameters: [ptr, ptr, ptr, ptr, i64, ptr, ptr], returning: i32)
        )

        // i32 @aro_runtime_is_stream(ptr ctx, ptr varName)
        _isStream = ctx.module.declareFunction(
            "aro_runtime_is_stream",
            types.functionType(parameters: [ptr, ptr], returning: i32)
        )

        // void @aro_runtime_foreach_stream(ptr ctx, ptr varName, ptr loopBodyFn)
        _foreachStream = ctx.module.declareFunction(
            "aro_runtime_foreach_stream",
            types.voidFunctionType(parameters: [ptr, ptr, ptr])
        )
    }

    // MARK: - Action Functions

    /// All action function names. Source of truth is
    /// `AROParser.ActionCatalog.allActionVerbs` so the codegen list
    /// and the runtime dispatch table can't silently diverge (#336).
    private static let actionNames: [String] = ActionCatalog.allActionVerbs

    private func declareAllActionFunctions() {
        let actionType = types.actionFunctionType

        for name in Self.actionNames {
            let funcName = "aro_action_\(name)"
            let func_ = ctx.module.declareFunction(funcName, actionType)
            actionFunctions[name] = func_
        }

        // Dynamic action function for plugin-provided custom actions
        // ptr @aro_action_dynamic(ptr verb, ptr ctx, ptr result_desc, ptr object_desc)
        let ptr = ctx.ptrType
        let dynamicActionType = types.functionType(
            parameters: [ptr, ptr, ptr, ptr],
            returning: ptr
        )
        _actionDynamic = ctx.module.declareFunction("aro_action_dynamic", dynamicActionType)
    }

    // MARK: - Standard Library

    private func declareStandardLibrary() {
        let ptr = ctx.ptrType
        let i32 = ctx.i32Type

        // i32 @strcmp(ptr, ptr)
        _strcmp = ctx.module.declareFunction(
            "strcmp",
            types.functionType(parameters: [ptr, ptr], returning: i32)
        )
    }

    // MARK: - Public Accessors

    // Runtime lifecycle
    public var runtimeInit: Function { _runtimeInit! }
    public var runtimeShutdown: Function { _runtimeShutdown! }
    public var runtimeAwaitPendingEvents: Function { _runtimeAwaitPendingEvents! }
    public var runtimeRegisterHandler: Function { _runtimeRegisterHandler! }
    public var parseArguments: Function { _parseArguments! }
    public var declarePositionalParameters: Function { _declarePositionalParameters! }
    public var hasKeepAlive: Function { _hasKeepAlive! }
    public var registerRepositoryObserver: Function { _registerRepositoryObserver! }
    public var registerRepositoryObserverWithGuard: Function { _registerRepositoryObserverWithGuard! }
    public var registerStateTransitionHandler: Function { _registerStateTransitionHandler! }
    public var registerNotificationHandler: Function { _registerNotificationHandler! }
    public var registerUserAction: Function { _registerUserAction! }
    public var registerFeatureSetMetadata: Function { _registerFeatureSetMetadata! }
    public var registerFeatureSetBody: Function { _registerFeatureSetBody! }
    public var testRunCase: Function { _testRunCase! }
    public var testReport: Function { _testReport! }
    public var logWarning: Function { _logWarning! }
    public var contextCreate: Function { _contextCreate! }
    public var contextCreateNamed: Function { _contextCreateNamed! }
    public var contextRequireEnvironment: Function { _contextRequireEnvironment! }
    public var contextHasResponse: Function { _contextHasResponse! }
    public var contextCreateChild: Function { _contextCreateChild! }
    public var contextDestroy: Function { _contextDestroy! }
    public var contextPrintResponse: Function { _contextPrintResponse! }
    public var contextHasError: Function { _contextHasError! }
    public var contextPrintError: Function { _contextPrintError! }
    public var contextDrainDeferred: Function { _contextDrainDeferred! }
    public var setBuildLinkMode: Function { _setBuildLinkMode! }
    public var registerFeatureSet: Function { _registerFeatureSet! }
    public var loadPrecompiledPlugins: Function { _loadPrecompiledPlugins! }
    public var setEmbeddedOpenapi: Function { _setEmbeddedOpenapi! }
    public var httpSetBodyPolicy: Function { _httpSetBodyPolicy! }
    public var setEmbeddedTemplates: Function { _setEmbeddedTemplates! }
    public var setEmbeddedStores: Function { _setEmbeddedStores! }
    public var registerEmbeddedPlugin: Function { _registerEmbeddedPlugin! }
    public var registerStaticPlugin: Function { _registerStaticPlugin! }
    public var registerEmbeddedPythonPlugin: Function { _registerEmbeddedPythonPlugin! }
    public var setPythonStdlib: Function { _setPythonStdlib! }
    public var setPythonDeps: Function { _setPythonDeps! }

    /// Declare external symbols for a statically-linked plugin and return references.
    ///
    /// Each plugin's C ABI symbols are renamed with a unique prefix during compilation
    /// (e.g., `aro_plugin_info` → `aro_static_GreetingService__aro_plugin_info`).
    /// This method declares only the symbols that actually exist in the plugin.
    public func declareStaticPluginExternals(pluginName: String, availableSymbols: Set<String>) -> StaticPluginFunctions {
        if let cached = staticPluginFunctions[pluginName] { return cached }

        let ptr = ctx.ptrType
        let prefix = "aro_static_\(pluginName)__"

        // Declare only symbols that actually exist; return null for the rest
        var info: Function?
        var execute: Function?
        var free: Function?
        var qualifier: Function?
        var initFn: Function?
        var shutdown: Function?

        if availableSymbols.contains("aro_plugin_info") {
            info = ctx.module.declareFunction("\(prefix)aro_plugin_info", types.functionType(parameters: [], returning: ptr))
        }
        if availableSymbols.contains("aro_plugin_execute") {
            execute = ctx.module.declareFunction("\(prefix)aro_plugin_execute", types.functionType(parameters: [ptr, ptr], returning: ptr))
        }
        if availableSymbols.contains("aro_plugin_free") {
            free = ctx.module.declareFunction("\(prefix)aro_plugin_free", types.voidFunctionType(parameters: [ptr]))
        }
        if availableSymbols.contains("aro_plugin_qualifier") {
            qualifier = ctx.module.declareFunction("\(prefix)aro_plugin_qualifier", types.functionType(parameters: [ptr, ptr], returning: ptr))
        }
        // Prefer aro_plugin_register over aro_plugin_init (SDK plugins need register first)
        if availableSymbols.contains("aro_plugin_register") {
            initFn = ctx.module.declareFunction("\(prefix)aro_plugin_register", types.voidFunctionType(parameters: []))
        } else if availableSymbols.contains("aro_plugin_init") {
            initFn = ctx.module.declareFunction("\(prefix)aro_plugin_init", types.voidFunctionType(parameters: []))
        }
        if availableSymbols.contains("aro_plugin_shutdown") {
            shutdown = ctx.module.declareFunction("\(prefix)aro_plugin_shutdown", types.voidFunctionType(parameters: []))
        }

        let funcs = StaticPluginFunctions(
            info: info,
            execute: execute,
            free: free,
            qualifier: qualifier,
            initFn: initFn,
            shutdown: shutdown
        )
        staticPluginFunctions[pluginName] = funcs
        return funcs
    }

    // Variable operations
    public var variableBindString: Function { _variableBindString! }
    public var variableBindInt: Function { _variableBindInt! }
    public var variableBindDouble: Function { _variableBindDouble! }
    public var variableBindBool: Function { _variableBindBool! }
    public var variableBindDict: Function { _variableBindDict! }
    public var variableBindArray: Function { _variableBindArray! }
    public var variableBindValue: Function { _variableBindValue! }
    public var variableUnbind: Function { _variableUnbind! }
    public var contextClearTransients: Function { _contextClearTransients! }
    public var variableResolve: Function { _variableResolve! }
    public var variableResolveString: Function { _variableResolveString! }
    public var variableResolveInt: Function { _variableResolveInt! }
    public var copyValueToExpression: Function { _copyValueToExpression! }
    public var valueFree: Function { _valueFree! }
    public var valueAsString: Function { _valueAsString! }
    public var valueAsInt: Function { _valueAsInt! }
    public var stringConcat: Function { _stringConcat! }
    public var interpolateString: Function { _interpolateString! }
    public var evaluateWhenGuard: Function { _evaluateWhenGuard! }
    public var evaluateExpression: Function { _evaluateExpression! }
    public var enterMutableScope: Function { _enterMutableScope! }
    public var exitMutableScope: Function { _exitMutableScope! }
    public var evaluateAndBind: Function { _evaluateAndBind! }
    public var evaluateFilter: Function { _evaluateFilter! }
    public var matchPattern: Function { _matchPattern! }
    public var valueCreateInt: Function { _valueCreateInt! }

    // Collection operations
    public var arrayCount: Function { _arrayCount! }
    public var arrayGet: Function { _arrayGet! }
    public var arrayGetNext: Function { _arrayGetNext! }
    public var arrayGetNextCtx: Function { _arrayGetNextCtx! }
    public var dictGet: Function { _dictGet! }
    public var parallelForEachExecute: Function { _parallelForEachExecute! }
    public var isStream: Function { _isStream! }
    public var foreachStream: Function { _foreachStream! }

    // Standard library
    public var strcmp: Function { _strcmp! }

    /// Gets the function for the given action name
    public func actionFunction(for name: String) -> Function? {
        actionFunctions[name.lowercased()]
    }

    /// Dynamic action function for plugin-provided custom actions
    public var actionDynamic: Function { _actionDynamic! }
}

/// References to declared LLVM functions for a single statically-linked plugin.
/// nil fields mean the plugin does not export that symbol.
public struct StaticPluginFunctions {
    public let info: Function?
    public let execute: Function?
    public let free: Function?
    public let qualifier: Function?
    public let initFn: Function?
    public let shutdown: Function?
}

#endif
