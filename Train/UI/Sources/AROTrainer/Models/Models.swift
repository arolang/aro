import Foundation
import SwiftUI

// MARK: - Train tree

/// Where a pipeline tree keeps everything — mirrors `Train/lib/paths.py`.
///
/// A rehearsal (`training.sh --rehearse`) writes its whole run under
/// `output/rehearsal/`, logs included, so the app can show either tree.
struct TrainTree: Hashable, Sendable {
    enum Mode: String, CaseIterable, Identifiable, Sendable {
        case live, rehearsal
        var id: String { rawValue }
        var title: String { self == .live ? "Live" : "Rehearsal" }
        var symbol: String { self == .live ? "bolt.horizontal.circle" : "theatermasks" }
    }

    let trainDir: URL
    let mode: Mode

    var repoRoot: URL { trainDir.deletingLastPathComponent() }
    var outputDir: URL {
        mode == .live ? trainDir.appending(path: "output")
                      : trainDir.appending(path: "output/rehearsal")
    }
    var workDir: URL { outputDir.appending(path: "work") }
    var modelsDir: URL { outputDir.appending(path: "models") }
    var releaseDir: URL { outputDir.appending(path: "release") }
    var logsDir: URL { mode == .live ? trainDir.appending(path: "logs") : outputDir.appending(path: "logs") }
    var stageLogsDir: URL { logsDir.appending(path: "stages") }
    var chartsDir: URL { logsDir.appending(path: "charts") }
    var experimentsDB: URL { logsDir.appending(path: "experiments.db") }
    var stateDir: URL { workDir.appending(path: ".stage_state") }
    var pairsFile: URL { workDir.appending(path: "02_knowledge/knowledge_pairs.jsonl") }
    var evalPromptsFile: URL { trainDir.appending(path: "data/eval/eval_prompts.json") }

    /// `config.ARO_APPLICATION_ROOT`: `$ARO_APPLICATION_PATH`, else the
    /// checkout next to ARO-Lang.
    var applicationRoot: URL {
        if let env = ProcessInfo.processInfo.environment["ARO_APPLICATION_PATH"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        return repoRoot.deletingLastPathComponent().appending(path: "ARO-Application")
    }

    /// A `lib/stage_graph.py` spec to a path on disk, or nil when the spec
    /// names something that is not a path (pairs, env, git, the binary).
    func resolve(_ rawSpec: String) -> URL? {
        let spec = rawSpec.hasSuffix("?") ? String(rawSpec.dropLast()) : rawSpec
        if spec == "app:" { return applicationRoot }
        guard let colon = spec.firstIndex(of: ":") else { return nil }
        let prefix = String(spec[..<colon])
        let rel = String(spec[spec.index(after: colon)...])
        let base: URL
        switch prefix {
        case "repo": base = repoRoot
        case "train": base = trainDir
        case "work": base = workDir
        case "models": base = modelsDir
        case "release": base = releaseDir
        case "app": base = applicationRoot
        default: return nil
        }
        return rel.isEmpty ? base : base.appending(path: rel)
    }
}

// MARK: - Stage status

enum StageStatus: String, Sendable {
    case notStarted, running, completed, failed, queued

    var title: String {
        switch self {
        case .notStarted: "Not run"
        case .running: "Running"
        case .completed: "Completed"
        case .failed: "Incomplete"
        case .queued: "Queued"
        }
    }

    var symbol: String {
        switch self {
        case .notStarted: "circle.dashed"
        case .running: "progress.indicator"
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .queued: "clock.fill"
        }
    }

    var color: Color {
        switch self {
        case .notStarted: .secondary
        case .running: .blue
        case .completed: .green
        case .failed: .orange
        case .queued: .purple
        }
    }
}

// MARK: - Phases

/// The six phases the pipeline's stages fall into, in run order.
enum Phase: Int, CaseIterable, Identifiable, Sendable, Comparable {
    case foundation, generation, curation, training, evaluation, release

    var id: Int { rawValue }
    static func < (a: Phase, b: Phase) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .foundation: "Foundation"
        case .generation: "Data Generation"
        case .curation: "Curation"
        case .training: "Training"
        case .evaluation: "Evaluation"
        case .release: "Release"
        }
    }

    var blurb: String {
        switch self {
        case .foundation: "Catalogs, corpus and knowledge base"
        case .generation: "Training pairs from every source"
        case .curation: "Validation and dataset assembly"
        case .training: "Fine-tunes, distillation, boosters"
        case .evaluation: "Benchmarks and served-path checks"
        case .release: "Quantize, gate and publish"
        }
    }

    var symbol: String {
        switch self {
        case .foundation: "building.columns"
        case .generation: "wand.and.sparkles"
        case .curation: "line.3.horizontal.decrease.circle"
        case .training: "brain"
        case .evaluation: "checklist"
        case .release: "shippingbox"
        }
    }

    var color: Color {
        switch self {
        case .foundation: .blue
        case .generation: .teal
        case .curation: .indigo
        case .training: .purple
        case .evaluation: .orange
        case .release: .green
        }
    }

    static func of(stageID id: String) -> Phase {
        switch id.prefix(2) {
        case "01", "02", "03", "04": .foundation
        case "15", "17": .curation
        case "07", "18", "19", "21", "22", "23", "24", "25": .training
        case "20", "26": .evaluation
        case "27": .release
        default: .generation
        }
    }
}

// MARK: - Log lines

struct LogLine: Identifiable, Sendable, Hashable {
    let id: Int
    let text: String
    let level: Level

    enum Level: String, Sendable, CaseIterable {
        case info, success, warning, error

        var color: Color {
            switch self {
            case .info: .primary
            case .success: .green
            case .warning: .orange
            case .error: .red
            }
        }

        static func infer(_ line: String) -> Level {
            let lower = line.lowercased()
            if lower.contains("error") || lower.contains("traceback") || lower.contains("exception")
                || lower.contains("❌") || lower.contains(" failed") {
                return .error
            }
            if lower.contains("warning") || lower.contains("deprecat") || lower.contains("⚠️") {
                return .warning
            }
            if lower.contains("✅") || lower.contains("✓") || lower.contains(" done")
                || lower.contains("success") || lower.contains("completed") {
                return .success
            }
            return .info
        }
    }
}

// MARK: - Metric kinds parsed out of stage logs

enum MetricKind: String, CaseIterable, Identifiable, Sendable {
    case loss, valLoss, progress, speed, tokens

    var id: String { rawValue }

    var label: String {
        switch self {
        case .loss: "Train loss"
        case .valLoss: "Val loss"
        case .progress: "Progress"
        case .speed: "Speed"
        case .tokens: "Tokens / report"
        }
    }

    var color: Color {
        switch self {
        case .loss: .pink
        case .valLoss: .purple
        case .progress: .blue
        case .speed: .orange
        case .tokens: .teal
        }
    }
}

struct MetricSample: Identifiable, Hashable, Sendable {
    let index: Int
    let value: Double
    var id: Int { index }
}

// MARK: - Formatting

enum Fmt {
    static func bytes(_ n: Int64?) -> String {
        guard let n else { return "—" }
        return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static func count(_ n: Int?) -> String {
        guard let n else { return "—" }
        return n.formatted(.number.notation(.compactName))
    }

    static func exact(_ n: Int?) -> String {
        guard let n else { return "—" }
        return n.formatted()
    }

    static func percent(_ v: Double?) -> String {
        guard let v else { return "—" }
        return v.formatted(.percent.precision(.fractionLength(0...1)))
    }

    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "—" }
        if seconds < 60 { return String(format: "%.0fs", seconds) }
        let f = DateComponentsFormatter()
        f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        f.unitsStyle = .abbreviated
        return f.string(from: seconds) ?? "—"
    }

    static func relative(_ date: Date?) -> String {
        guard let date else { return "never" }
        return date.formatted(.relative(presentation: .named))
    }

    static func number(_ v: Double?, digits: Int = 3) -> String {
        guard let v, v.isFinite else { return "—" }
        return v.formatted(.number.precision(.significantDigits(1...digits)))
    }
}

extension String {
    /// "18_finetune" → "Finetune", "36_full_application_pairs" → "Full application pairs".
    var stageShortName: String {
        let parts = split(separator: "_", maxSplits: 1)
        let rest = parts.count == 2 ? String(parts[1]) : self
        let words = rest.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}
