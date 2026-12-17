import Foundation

/// The lifecycle status of a pipeline stage
enum StageStatus {
    case notStarted   // no state file, no log
    case completed    // state file exists (recorded success)
    case failed       // log exists but no state file (attempted, didn't finish)
    case running      // currently running (tracked by the manager)
}

/// A single pipeline stage (notebook or script)
struct Stage: Identifiable, Hashable {
    let id: String          // e.g. "01_init"
    let name: String        // e.g. "01_init"
    let kind: StageKind     // .notebook or .script
    let logPath: String     // absolute path to .log
    let notebookPath: String? // absolute path to .ipynb (if notebook)

    enum StageKind: String {
        case notebook
        case script
    }

    var displayName: String {
        // "01_init" → "01 · init"
        if let underscoreIndex = name.firstIndex(of: "_") {
            let number = String(name[..<underscoreIndex])
            let rest = String(name[name.index(after: underscoreIndex)...])
            return "\(number) · \(rest)"
        }
        return name
    }
}

/// A single parsed log line with metadata
struct LogLine: Identifiable {
    let id = UUID()
    let timestamp: Date
    let stage: String
    let text: String
    let level: LogLevel

    enum LogLevel: String {
        case info
        case warning
        case error
        case success
    }
}

/// A metric sample: the value observed at a given update index in a stage log.
struct MetricSample: Identifiable, Hashable {
    let index: Int
    let value: Double
    var id: Int { index }
}

/// A kind of metric that can be extracted from a stage log.
enum MetricKind: String, CaseIterable, Identifiable {
    case pairs
    case tokens
    case calls
    case speed
    case loss

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pairs:    return "Pairs"
        case .tokens:   return "Tokens"
        case .calls:    return "Calls"
        case .speed:    return "Speed"
        case .loss:     return "Loss"
        }
    }

    var axisLabel: String {
        switch self {
        case .pairs:    return "Pairs generated"
        case .tokens:   return "Tokens per report"
        case .calls:    return "Calls per report"
        case .speed:    return "Seconds per pair"
        case .loss:     return "Loss"
        }
    }
}

/// Aggregate counts for a single stage log.
struct StageSummary {
    let pairs: Int
    let tokens: Int
    let calls: Int
    let reports: Int
    let lines: Int

    static let empty = StageSummary(pairs: 0, tokens: 0, calls: 0, reports: 0, lines: 0)
}
