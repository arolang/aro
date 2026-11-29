// BuiltinCommands.swift
// ARO REPL Built-in Meta-Commands
//
// Implementation of all built-in REPL commands

import Foundation
import AROParser
import ARORuntime
import AROPackageManager

// MARK: - Help Command

public struct HelpCommand: MetaCommand {
    public static let name = "help"
    public static let aliases = ["h", "?"]
    public static let help = "Show this help message"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        let helpText = """
        ARO REPL Commands (use : or / prefix):

        Session:
          :help, :h, :?           Show this help message
          :vars, :v               List all session variables
          :vars <name>            Show details of a specific variable
          :type <name>, :t        Show the type of a variable
          :clear, :c              Clear all session state
          :history, :hist         Show input history
          :history <n>            Show last n entries

        Feature Sets:
          :fs                     List defined feature sets
          :invoke <name>, :i      Invoke a feature set
          :invoke <name> <json>   Invoke with input data

        Data:
          :set <name> <value>     Set a variable to a value
          :load <file>            Load and execute a .aro file
          :export, :e             Print session as .aro code
          :export <file>          Save session to file
          :export --test <file>   Export as test file

        Plugins:
          :plugin add <git-url>   Install and load a plugin from Git
          :plugin add <url> --ref <ref>  Install specific version
          :plugin update <name>   Update plugin to latest version
          :plugin update <name> --ref <ref>  Update to specific version
          :plugin list            List loaded plugins
          :plugin remove <name>   Unload a plugin

        Control:
          :quit, :q, :exit        Exit the REPL

        All commands work with both : and / prefix (e.g. /plugin add ...)

        Direct Mode:
          Type ARO statements directly, ending with .
          Example: Set the <x> to 42.

        Feature Set Definition:
          Start with (Name: Activity) {
          End with }
          Example:
            (Calculate Sum: Math) {
                Compute the <sum> from <a> + <b>.
                Return an <OK: status> with <sum>.
            }

        Keyboard Shortcuts:
          Up/Down                 Navigate history
          Ctrl+C                  Cancel current input
          Ctrl+D                  Exit REPL (on empty line)
        """
        return .output(helpText)
    }
}

// MARK: - Vars Command

public struct VarsCommand: MetaCommand {
    public static let name = "vars"
    public static let aliases = ["v", "variables"]
    public static let help = "List all variables in session"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        if let specificVar = args.first {
            // Show details of specific variable
            guard let value = session.getVariable(specificVar) else {
                return .output("Variable '\(specificVar)' not found")
            }
            let typeStr = typeName(of: value)
            let formatted = formatValue(value, indent: 2)
            return .output("""
            \(specificVar)
              Type:  \(typeStr)
              Value: \(formatted)
            """)
        }

        // List all variables
        let names = session.variableNames
        if names.isEmpty {
            return .output("No variables defined")
        }

        var table: [[String]] = [["Name", "Type", "Value"]]
        for name in names {
            if let value = session.getVariable(name) {
                let typeStr = typeName(of: value)
                let valueStr = truncate(formatValueShort(value), to: 40)
                table.append([name, typeStr, valueStr])
            }
        }
        return .table(table)
    }

    private func typeName(of value: any Sendable) -> String {
        switch value {
        case is String: return "String"
        case is Int: return "Integer"
        case is Double: return "Double"
        case is Bool: return "Boolean"
        case is [Any]: return "List"
        case is [String: Any]: return "Object"
        default: return String(describing: type(of: value))
        }
    }

    private func formatValue(_ value: any Sendable, indent: Int = 0) -> String {
        let indentStr = String(repeating: " ", count: indent)
        if let dict = value as? [String: any Sendable] {
            if dict.isEmpty { return "{}" }
            var lines = ["{"]
            for (key, val) in dict.sorted(by: { $0.key < $1.key }) {
                lines.append("\(indentStr)  \(key): \(formatValueShort(val))")
            }
            lines.append("\(indentStr)}")
            return lines.joined(separator: "\n")
        }
        if let array = value as? [any Sendable] {
            if array.isEmpty { return "[]" }
            let items = array.map { formatValueShort($0) }
            return "[\(items.joined(separator: ", "))]"
        }
        return formatValueShort(value)
    }

    private func formatValueShort(_ value: any Sendable) -> String {
        if let str = value as? String {
            return "\"\(str)\""
        }
        if let dict = value as? [String: any Sendable] {
            if dict.isEmpty { return "{}" }
            let preview = dict.keys.prefix(2).joined(separator: ", ")
            return "{ \(preview)\(dict.count > 2 ? ", ..." : "") }"
        }
        if let array = value as? [any Sendable] {
            return "[\(array.count) items]"
        }
        return String(describing: value)
    }

    private func truncate(_ s: String, to length: Int) -> String {
        if s.count <= length { return s }
        return String(s.prefix(length - 3)) + "..."
    }
}

// MARK: - Type Command

public struct TypeCommand: MetaCommand {
    public static let name = "type"
    public static let aliases = ["t"]
    public static let help = "Show the type of a variable"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        guard let name = args.first else {
            return .error("Usage: :type <variable-name>")
        }

        guard let value = session.getVariable(name) else {
            return .output("Variable '\(name)' not found")
        }

        let typeStr = detailedTypeName(of: value)
        return .output(typeStr)
    }

    private func detailedTypeName(of value: any Sendable) -> String {
        switch value {
        case is String: return "String"
        case is Int: return "Integer"
        case is Double: return "Double"
        case is Bool: return "Boolean"
        case let array as [any Sendable]:
            if array.isEmpty { return "List" }
            let elementType = detailedTypeName(of: array[0])
            return "List<\(elementType)>"
        case let dict as [String: any Sendable]:
            if dict.isEmpty { return "Object" }
            let fields = dict.map { "\($0.key): \(detailedTypeName(of: $0.value))" }
            return "Object { \(fields.joined(separator: ", ")) }"
        default:
            return String(describing: type(of: value))
        }
    }
}

// MARK: - Clear Command

public struct ClearCommand: MetaCommand {
    public static let name = "clear"
    public static let aliases = ["c", "reset"]
    public static let help = "Clear all session state"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        session.clear()
        return .output("Session cleared")
    }
}

// MARK: - History Command

public struct HistoryCommand: MetaCommand {
    public static let name = "history"
    public static let aliases = ["hist"]
    public static let help = "Show input history"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        let count = args.first.flatMap { Int($0) } ?? session.history.count
        let entries = session.history.suffix(count)

        if entries.isEmpty {
            return .output("No history")
        }

        var output = ""
        for (index, entry) in entries.enumerated() {
            let status: String
            if let result = entry.result {
                switch result {
                case .error: status = "[err]"
                case .ok, .value: status = "[ok] "
                default: status = "     "
                }
            } else {
                status = "[?]  "
            }

            let duration = entry.duration.map { String(format: "%.1fms", $0 * 1000) } ?? ""
            let input = truncate(entry.input, to: 50)
            output += "\(index + 1). \(status) \(input) \(duration)\n"
        }
        return .output(output.trimmingCharacters(in: .newlines))
    }

    private func truncate(_ s: String, to length: Int) -> String {
        let oneLine = s.replacingOccurrences(of: "\n", with: " ")
        if oneLine.count <= length { return oneLine }
        return String(oneLine.prefix(length - 3)) + "..."
    }
}

// MARK: - FS Command

public struct FSCommand: MetaCommand {
    public static let name = "fs"
    public static let aliases = ["featuresets"]
    public static let help = "List defined feature sets"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        let names = session.featureSetNames

        if names.isEmpty {
            return .output("No feature sets defined")
        }

        var output = "Feature Sets:\n"
        for name in names {
            if let fs = session.featureSets[name] {
                output += "  - \(name) (\(fs.featureSet.businessActivity))\n"
            }
        }
        return .output(output.trimmingCharacters(in: .newlines))
    }
}

// MARK: - Invoke Command

public struct InvokeCommand: MetaCommand {
    public static let name = "invoke"
    public static let aliases = ["i", "run"]
    public static let help = "Invoke a feature set"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        guard !args.isEmpty else {
            return .error("Usage: :invoke <feature-set-name> [json-input]")
        }

        // Parse feature set name (may contain spaces)
        var name = ""
        var jsonStart = -1

        for (i, arg) in args.enumerated() {
            if arg.hasPrefix("{") || arg.hasPrefix("[") {
                jsonStart = i
                break
            }
            if !name.isEmpty { name += " " }
            name += arg
        }

        // Parse JSON input if provided
        var input: [String: any Sendable]? = nil
        if jsonStart >= 0 {
            let jsonStr = args[jsonStart...].joined(separator: " ")
            guard let json = Self.parseInputObject(jsonStr) else {
                return .error("Invalid JSON input: \(jsonStr)")
            }
            input = json.mapValues { convertToSendable($0) }
        }

        let result = try await session.invokeFeatureSet(named: name, input: input)
        return convertResult(result)
    }

    /// Parse `:invoke`'s JSON argument, accepting both spellings.
    ///
    /// Plain JSON is what a user types and what now reaches here, since the
    /// meta-command tokenizer passes a `{`-led argument through verbatim
    /// (GitLab #578).
    ///
    /// The backslash-escaped form is accepted too. Before that fix the
    /// tokenizer ate the quotes, so `{\"width\": 3}` was *the only spelling
    /// that worked* — the issue says as much — and anyone who learned that
    /// workaround has it in their notes. Unescaping on the retry keeps it
    /// working rather than trading one broken spelling for another.
    static func parseInputObject(_ text: String) -> [String: Any]? {
        func object(_ candidate: String) -> [String: Any]? {
            guard let data = candidate.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }

        if let parsed = object(text) { return parsed }
        // Retry with the escaped quotes unescaped.
        let unescaped = text.replacingOccurrences(of: "\\\"", with: "\"")
        guard unescaped != text else { return nil }
        return object(unescaped)
    }

    private func convertResult(_ result: REPLResult) -> MetaCommandResult {
        switch result {
        case .value(let v):
            return .output("=> \(formatValue(v))")
        case .ok:
            return .output("=> OK")
        case .error(let msg):
            return .error(msg)
        default:
            return .none
        }
    }

    private func formatValue(_ value: any Sendable) -> String {
        if let str = value as? String {
            return "\"\(str)\""
        }
        if let dict = value as? [String: Any] {
            if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
               let json = String(data: data, encoding: .utf8) {
                return json
            }
        }
        return String(describing: value)
    }
}

// MARK: - Set Command

public struct SetCommand: MetaCommand {
    public static let name = "set"
    public static let aliases: [String] = []
    public static let help = "Set a variable to a value"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        guard args.count >= 2 else {
            return .error("Usage: :set <name> <value>")
        }

        let name = args[0]
        let valueStr = args[1...].joined(separator: " ")

        // Try to parse as JSON
        if let data = valueStr.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            session.setVariable(name, value: convertToSendable(json))
            return .output("=> OK")
        }

        // Try to parse as number
        if let intVal = Int(valueStr) {
            session.setVariable(name, value: intVal)
            return .output("=> OK")
        }
        if let doubleVal = Double(valueStr) {
            session.setVariable(name, value: doubleVal)
            return .output("=> OK")
        }

        // Try to parse as boolean
        if valueStr.lowercased() == "true" {
            session.setVariable(name, value: true)
            return .output("=> OK")
        }
        if valueStr.lowercased() == "false" {
            session.setVariable(name, value: false)
            return .output("=> OK")
        }

        // Treat as string (remove quotes if present)
        var str = valueStr
        if str.hasPrefix("\"") && str.hasSuffix("\"") && str.count >= 2 {
            str = String(str.dropFirst().dropLast())
        }
        session.setVariable(name, value: str)
        return .output("=> OK")
    }
}

// MARK: - Export Command

public struct ExportCommand: MetaCommand {
    public static let name = "export"
    public static let aliases = ["e"]
    public static let help = "Export session as .aro file"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        let exporter = SessionExporter()

        var asTest = false
        var filename: String? = nil

        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--test" {
                asTest = true
            } else if !arg.hasPrefix("-") {
                filename = arg
            }
            i += 1
        }

        let code: String
        if asTest {
            code = exporter.exportAsTest(session: session)
        } else {
            code = exporter.export(session: session)
        }

        if let filename = filename {
            do {
                try code.write(toFile: filename, atomically: true, encoding: .utf8)
                return .output("Exported to \(filename)")
            } catch {
                return .error("Failed to write file: \(error.localizedDescription)")
            }
        }

        return .output(code)
    }
}

// MARK: - Load Command

public struct LoadCommand: MetaCommand {
    public static let name = "load"
    public static let aliases: [String] = []
    public static let help = "Load and execute a .aro file"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        guard let filename = args.first else {
            return .error("Usage: :load <filename>")
        }

        let path = (filename as NSString).expandingTildeInPath

        guard FileManager.default.fileExists(atPath: path) else {
            return .error("File not found: \(filename)")
        }

        do {
            let source = try String(contentsOfFile: path, encoding: .utf8)

            // Compile and load feature sets
            let compiler = Compiler()
            let result = compiler.compile(source)

            if !result.isSuccess {
                let errors = result.diagnostics.map { $0.message }.joined(separator: "\n")
                return .error("Compilation failed:\n\(errors)")
            }

            var loadedCount = 0
            for analyzedFS in result.analyzedProgram.featureSets {
                let name = analyzedFS.featureSet.name
                // Skip Application-Start/End handlers
                if name.hasPrefix("Application-") {
                    continue
                }
                session.addFeatureSet(name: name, featureSet: analyzedFS)
                loadedCount += 1
            }

            return .output("Loaded \(loadedCount) feature set(s) from \(filename)")
        } catch {
            return .error("Failed to read file: \(error.localizedDescription)")
        }
    }
}

// MARK: - Plugin Command

public struct PluginCommand: MetaCommand {
    public static let name = "plugin"
    public static let aliases = ["plugins"]
    public static let help = "Manage plugins (:plugin add <url>, :plugin list, :plugin update <name>, :plugin remove <name>)"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        guard let subcommand = args.first else {
            return .error("""
                Usage:
                  :plugin add <git-url> [--ref <ref>]   Install and load a plugin
                  :plugin update <name> [--ref <ref>]   Update a plugin to latest (or specific ref)
                  :plugin list                          List loaded plugins
                  :plugin remove <name>                 Unload a plugin
                """)
        }

        switch subcommand.lowercased() {
        case "add":
            return try await handleAdd(args: Array(args.dropFirst()), session: session)
        case "update", "upgrade":
            return try await handleUpdate(args: Array(args.dropFirst()))
        case "list", "ls":
            return handleList()
        case "remove", "rm":
            return await handleRemove(args: Array(args.dropFirst()))
        default:
            return .error("Unknown subcommand '\(subcommand)'. Use: add, update, list, remove")
        }
    }

    // MARK: - Add

    /// The persistent plugin directory for interactive sessions.
    /// `ARO_REPL_PLUGINS_DIR` overrides it — tests and sandboxed CI
    /// must not install into the real home directory.
    static var replPluginsDirectory: URL {
        replPluginsDirectory(environment: ProcessInfo.processInfo.environment)
    }

    /// `replPluginsDirectory`, resolved against an explicit environment so
    /// tests do not have to `setenv` — which races every other suite's read of
    /// `environ` on Linux (GitLab #916).
    static func replPluginsDirectory(environment: [String: String]) -> URL {
        if let override = environment["ARO_REPL_PLUGINS_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".aro/repl-plugins")
    }

    private func handleAdd(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        guard let url = args.first else {
            return .error("Usage: :plugin add <git-url> [--ref <ref>]")
        }

        // Parse optional --ref
        var ref: String? = nil
        if let refIndex = args.firstIndex(of: "--ref"), refIndex + 1 < args.count {
            ref = args[refIndex + 1]
        }

        let replPluginsDir = Self.replPluginsDirectory

        // Create directory if needed
        try FileManager.default.createDirectory(at: replPluginsDir, withIntermediateDirectories: true)

        // Use PackageManager to clone, validate, and build
        let pm = AROPackageManager.PackageManager(
            applicationDirectory: replPluginsDir,
            pluginsDirectory: replPluginsDir.appendingPathComponent("Plugins")
        )

        // Install the plugin
        let result: AROPackageManager.InstallResult
        do {
            result = try pm.add(url: url, ref: ref, currentAROVersion: nil)
        } catch {
            return .error("Failed to install plugin: \(error)")
        }

        // Build status
        var buildMessages: [String] = []
        for buildResult in result.buildResults {
            let icon = buildResult.success ? "+" : "x"
            buildMessages.append("  [\(icon)] \(buildResult.message)")
        }

        // Load into the running session — from the directory the
        // installer actually created. Reconstructing the path from
        // the manifest name used to miss whenever the repository was
        // named differently than the plugin ("installed but failed
        // to load").
        do {
            try UnifiedPluginLoader.shared.loadPluginFromDirectory(result.path)
        } catch {
            return .error("Plugin installed but failed to load: \(error)")
        }

        // Collect info about what was loaded
        var output = "Plugin '\(result.name)' v\(result.version) installed and loaded"
        if let commitPrefix = result.commit?.prefix(7) {
            output += " (commit: \(commitPrefix))"
        }
        if !buildMessages.isEmpty {
            output += "\n" + buildMessages.joined(separator: "\n")
        }

        // Show what the session just gained: actions come from the
        // manifest, qualifiers from the live registry (their access
        // spelling — `handle.qualifier` — is decided at registration).
        let manifest = UnifiedPluginLoader.shared.getPlugin(name: result.name)
        if let provides = manifest?.provides {
            let actionNames = provides.flatMap { $0.actions ?? [] }.map { $0.name }
            if !actionNames.isEmpty {
                output += "\nActions: \(actionNames.joined(separator: ", "))"
            }
        }
        let qualifierNames = QualifierRegistry.shared.allRegistrations()
            .filter { $0.pluginName == result.name }
            .map { "\($0.namespace).\($0.qualifier)" }
            .sorted()
        if !qualifierNames.isEmpty {
            output += "\nQualifiers: \(qualifierNames.joined(separator: ", "))"
        }

        return .output(output)
    }

    /// Where the installed plugin named `name` lives on disk, tried
    /// in order of certainty: the running loader's directory map,
    /// the directory that shares the manifest name, then a manifest
    /// scan (installs from before the manifest-named-directory fix
    /// may sit in a repository-named directory).
    static func installedPluginDirectory(
        named name: String,
        in replRoot: URL = replPluginsDirectory
    ) -> URL? {
        if let loaded = UnifiedPluginLoader.shared.pluginDirectory(named: name) {
            return loaded
        }
        let pluginsDir = replRoot.appendingPathComponent("Plugins")
        let fm = FileManager.default

        let direct = pluginsDir.appendingPathComponent(name)
        if fm.fileExists(atPath: direct.appendingPathComponent("plugin.yaml").path) {
            return direct
        }

        guard let entries = try? fm.contentsOfDirectory(
            at: pluginsDir, includingPropertiesForKeys: nil) else { return nil }
        for entry in entries {
            let manifest = entry.appendingPathComponent("plugin.yaml")
            guard let text = try? String(contentsOf: manifest, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("name:") else { continue }
                let value = trimmed.dropFirst("name:".count)
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if value == name { return entry }
                break
            }
        }
        return nil
    }

    // MARK: - Update

    private func handleUpdate(args: [String]) async throws -> MetaCommandResult {
        guard let name = args.first else {
            return .error("Usage: :plugin update <plugin-name> [--ref <ref>]")
        }

        // Parse optional --ref
        var ref: String? = nil
        if let refIndex = args.firstIndex(of: "--ref"), refIndex + 1 < args.count {
            ref = args[refIndex + 1]
        }

        let replPluginsDir = Self.replPluginsDirectory

        // Verify plugin is installed — by manifest name, wherever its
        // directory actually is.
        guard Self.installedPluginDirectory(named: name) != nil else {
            return .error("Plugin '\(name)' is not installed. Use :plugin add to install it first.")
        }

        let pm = AROPackageManager.PackageManager(
            applicationDirectory: replPluginsDir,
            pluginsDirectory: replPluginsDir.appendingPathComponent("Plugins")
        )

        let result: AROPackageManager.UpdateResult
        do {
            result = try pm.update(name: name, ref: ref)
        } catch {
            return .error("Failed to update plugin: \(error)")
        }

        if !result.hasChanges {
            return .output("Plugin '\(name)' is already up to date (v\(result.newVersion), commit: \(result.newCommit.prefix(7)))")
        }

        // Build status
        var buildMessages: [String] = []
        for buildResult in result.buildResults {
            let icon = buildResult.success ? "+" : "x"
            buildMessages.append("  [\(icon)] \(buildResult.message)")
        }

        // Reload the plugin in the running session
        do {
            try UnifiedPluginLoader.shared.reload(pluginName: name)
        } catch {
            return .error("Plugin updated on disk but failed to reload: \(error)")
        }

        var output = "Plugin '\(name)' updated: v\(result.oldVersion) -> v\(result.newVersion)"
        output += " (commit: \(result.oldCommit.prefix(7)) -> \(result.newCommit.prefix(7)))"
        if !buildMessages.isEmpty {
            output += "\n" + buildMessages.joined(separator: "\n")
        }

        return .output(output)
    }

    // MARK: - List

    private func handleList() -> MetaCommandResult {
        let plugins = UnifiedPluginLoader.shared.getLoadedPlugins()

        if plugins.isEmpty {
            return .output("No plugins loaded")
        }

        var table: [[String]] = [["Name", "Version", "Handle", "Status"]]
        for (name, manifest) in plugins.sorted(by: { $0.key < $1.key }) {
            let handle = manifest.handle ?? "-"
            let loaded = UnifiedPluginLoader.shared.isPluginLoaded(name: name) ? "loaded" : "stub"
            table.append([name, manifest.version, handle, loaded])
        }
        return .table(table)
    }

    // MARK: - Remove

    private func handleRemove(args: [String]) async -> MetaCommandResult {
        guard let name = args.first else {
            return .error("Usage: :plugin remove <plugin-name>")
        }

        // Resolve the directory BEFORE unloading — the loader's
        // directory map is the most reliable name→path source, and
        // unload clears it.
        let pluginDir = Self.installedPluginDirectory(named: name)

        // Unload from runtime
        let removed = UnifiedPluginLoader.shared.unload(pluginName: name)

        // Remove from disk so :plugin add works again in future sessions.
        // Deleting a built plugin tree (.build artifacts etc.) can be slow,
        // so run it off the REPL thread (issue #365).
        var removedFromDisk = false
        if let pluginDir, FileManager.default.fileExists(atPath: pluginDir.path) {
            removedFromDisk = true
            await FileOps.removeItemIfPresent(at: pluginDir)
        }

        if removed || removedFromDisk {
            return .output("Plugin '\(name)' removed")
        } else {
            return .error("Plugin '\(name)' is not installed")
        }
    }
}

// MARK: - Quit Command

public struct QuitCommand: MetaCommand {
    public static let name = "quit"
    public static let aliases = ["q", "exit"]
    public static let help = "Exit the REPL"

    public init() {}

    public func execute(args: [String], session: REPLSession) async throws -> MetaCommandResult {
        return .exit
    }
}

// MARK: - Sendable Conversion Helper

/// Convert Any to Sendable-safe values (for JSON parsing results)
private func convertToSendable(_ value: Any) -> any Sendable {
    switch value {
    case let str as String:
        return str
    case let num as NSNumber:
        // Check if it's an integer
        if floor(num.doubleValue) == num.doubleValue {
            return num.intValue
        }
        return num.doubleValue
    case let dict as [String: Any]:
        return dict.mapValues { convertToSendable($0) }
    case let array as [Any]:
        return array.map { convertToSendable($0) }
    case is NSNull:
        return Optional<String>.none as any Sendable
    default:
        return String(describing: value)
    }
}
