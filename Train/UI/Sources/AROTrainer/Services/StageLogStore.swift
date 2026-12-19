import Foundation
import Observation

/// One stage log, read from disk and parsed off the main thread.
struct ParsedLog: Sendable {
    var lines: [LogLine] = []
    var samples: [MetricKind: [MetricSample]] = [:]
    var size: Int64 = 0
    var modified: Date?

    static func parse(_ url: URL) -> ParsedLog {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return ParsedLog() }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        var out = ParsedLog()
        out.size = (attrs?[.size] as? NSNumber)?.int64Value ?? Int64(data.count)
        out.modified = attrs?[.modificationDate] as? Date
        let text = String(decoding: data, as: UTF8.self)

        var samples: [MetricKind: [MetricSample]] = [:]
        func add(_ kind: MetricKind, _ v: Double?) {
            guard let v, v.isFinite else { return }
            var arr = samples[kind, default: []]
            arr.append(MetricSample(index: arr.count, value: v))
            samples[kind] = arr
        }
        var lines: [LogLine] = []
        lines.reserveCapacity(4096)
        for logical in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let segments = logical.split(separator: "\r", omittingEmptySubsequences: true)
            // Every \r-redrawn tqdm frame is a sample; the last one is the line.
            for seg in segments {
                let s = String(seg)
                add(.progress, progressValue(s))
                add(.speed, number(beforeAny: ["s/pair", "s/it", "it/s"], in: s))
                if let v = number(before: " tokens", in: s), s.contains("calls") { add(.tokens, v) }
            }
            guard let last = segments.last else { continue }
            let line = String(last)
            // mlx-lm: "Iter 10: Train loss 2.345, …" / "Iter 10: Val loss 2.301, …"
            if line.contains("Val loss") { add(.valLoss, number(after: "Val loss", in: line)) }
            else if line.contains("Train loss") { add(.loss, number(after: "Train loss", in: line)) }
            else if let r = line.range(of: "loss", options: .caseInsensitive), !line.contains("val_loss") {
                add(.loss, number(after: String(line[r]), in: line))
            }
            lines.append(LogLine(id: lines.count, text: line, level: .infer(line)))
        }
        out.lines = lines
        out.samples = samples
        return out
    }

    private static func progressValue(_ s: String) -> Double? {
        // tqdm: "…| 147/350 [00:12<…" → 147/350
        guard let bracket = s.firstIndex(of: "["), s.contains("|") else { return nil }
        let token = s[..<bracket].split(separator: " ").last ?? ""
        let parts = token.split(separator: "/")
        guard parts.count == 2, let a = Double(parts[0]), let b = Double(parts[1]), b > 0 else { return nil }
        return a / b * 100
    }

    private static func number(before keyword: String, in line: String) -> Double? {
        guard let r = line.range(of: keyword) else { return nil }
        let token = line[..<r.lowerBound].split(separator: " ").last.map(String.init) ?? ""
        return Double(token.trimmingCharacters(in: CharacterSet(charactersIn: ",")))
    }

    private static func number(beforeAny keywords: [String], in line: String) -> Double? {
        for k in keywords { if let v = number(before: k, in: line) { return v } }
        return nil
    }

    private static func number(after keyword: String, in line: String) -> Double? {
        guard let r = line.range(of: keyword) else { return nil }
        let rest = line[r.upperBound...].drop { $0 == " " || $0 == ":" || $0 == "=" }
        let token = rest.prefix { $0.isNumber || $0 == "." || $0 == "-" || $0 == "e" }
        return Double(token)
    }
}

/// Watches stage logs: which ones exist and when each was last written
/// (cheap, every poll), and the parsed contents of the ones being viewed.
@MainActor
@Observable
final class StageLogStore {
    private(set) var stamps: [String: Date] = [:]
    private(set) var parsed: [String: ParsedLog] = [:]
    @ObservationIgnored private var loading: Set<String> = []

    var stageNames: [String] { stamps.keys.sorted() }
    var mostRecent: String? { stamps.max { $0.value < $1.value }?.key }

    func scan(_ dir: URL) {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var next: [String: Date] = [:]
        for url in urls where url.pathExtension == "log" {
            next[url.deletingPathExtension().lastPathComponent] =
                (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        }
        if next != stamps { stamps = next }
        // Drop parsed logs that went away; refresh the ones that changed.
        for (stage, log) in parsed {
            if let m = next[stage] {
                if m != log.modified { load(stage, dir: dir) }
            } else {
                parsed[stage] = nil
            }
        }
    }

    /// Parse a stage's log (once, then again whenever it changes).
    func load(_ stage: String, dir: URL) {
        guard !loading.contains(stage) else { return }
        loading.insert(stage)
        let url = dir.appending(path: "\(stage).log")
        Task {
            let log = await Task.detached(priority: .utility) { ParsedLog.parse(url) }.value
            self.parsed[stage] = log
            self.loading.remove(stage)
        }
    }

    func log(_ stage: String, dir: URL) -> ParsedLog? {
        if parsed[stage] == nil, stamps[stage] != nil { load(stage, dir: dir) }
        return parsed[stage]
    }

    func reset() { stamps = [:]; parsed = [:] }
}
