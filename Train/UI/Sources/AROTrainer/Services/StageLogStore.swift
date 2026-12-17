import Foundation
import Combine

/// Reads, parses and watches the on-disk stage logs (`Train/logs/stages/*.log`).
///
/// This is the single source of truth for the log and metrics views: it works
/// whether the run was started from the app or from a terminal, and it keeps
/// refreshing while a stage is still writing. A 2 s timer re-reads only the
/// files whose size or modification time changed, then bumps `revision` so
/// observers re-render.
class StageLogStore: ObservableObject {
    /// Bumped whenever the underlying files change, so views re-render.
    @Published private(set) var revision: Int = 0

    private let trainDir: URL
    private var logsDir: URL { trainDir.appendingPathComponent("logs/stages") }
    private var stateDir: URL { trainDir.appendingPathComponent("output/work/.stage_state") }

    private var lineCache: [String: [LogLine]] = [:]
    private var rawCache: [String: String] = [:]
    private var stamps: [String: FileStamp] = [:]
    private var timer: Timer?

    private struct FileStamp: Equatable {
        let size: Int
        let modified: Date
    }

    init(trainDir: URL) {
        self.trainDir = trainDir
        refreshIfChanged()
        start()
    }

    deinit {
        timer?.invalidate()
    }

    // MARK: - Watching

    private func start() {
        let t = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshIfChanged()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Re-read any log files that changed since the last pass.
    /// Returns true if anything changed, so observers know to re-render.
    @discardableResult
    func refreshIfChanged() -> Bool {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: logsDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }

        var changed = false
        var nowStamps: [String: FileStamp] = [:]

        for url in urls where url.pathExtension == "log" {
            let stage = url.deletingPathExtension().lastPathComponent
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let stamp = FileStamp(size: values?.fileSize ?? 0, modified: values?.contentModificationDate ?? .distantPast)
            nowStamps[stage] = stamp

            if stamps[stage] != stamp {
                changed = true
                load(stage, from: url, modified: stamp.modified)
            }
        }

        // Files that disappeared (e.g. after a reset) drop out of the cache.
        if Set(stamps.keys) != Set(nowStamps.keys) {
            changed = true
        }

        stamps = nowStamps
        if changed {
            revision += 1
        }
        return changed
    }

    /// Force a full re-read of every log file (the Reload button).
    func reloadNow() {
        lineCache = [:]
        rawCache = [:]
        stamps = [:]
        _ = refreshIfChanged()
        revision += 1
    }

    // MARK: - Discovery

    /// Stage names that have a log file on disk, in pipeline order.
    var stageNames: [String] {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(at: logsDir, includingPropertiesForKeys: nil) else {
            return []
        }
        return urls
            .filter { $0.pathExtension == "log" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
    }

    /// The stage whose log was written most recently — the running (or last
    /// attempted) stage. Used as the default selection.
    var mostRecentStage: String? {
        stamps.max(by: { $0.value.modified < $1.value.modified })?.key
    }

    // MARK: - Reading

    func lines(for stage: String) -> [LogLine] {
        lineCache[stage] ?? []
    }

    private func load(_ stage: String, from url: URL, modified: Date) {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            lineCache[stage] = []
            rawCache[stage] = ""
            return
        }
        rawCache[stage] = content

        var lines: [LogLine] = []
        lines.reserveCapacity(content.split(whereSeparator: hasNewline).count)

        // A tqdm line carries many \r-updated snapshots; show the final state
        // of each logical line, like a terminal would.
        for logical in content.split(whereSeparator: hasNewline) {
            let segment = logical.split(
                omittingEmptySubsequences: true,
                whereSeparator: hasCarriageReturn
            ).last.map(String.init) ?? ""

            guard !segment.isEmpty else { continue }

            lines.append(LogLine(
                timestamp: modified,
                stage: stage,
                text: segment,
                level: inferLevel(from: segment)
            ))
        }

        lineCache[stage] = lines
    }

    // MARK: - Status

    /// Completed when the pipeline recorded a success state for the stage;
    /// running while its log is still being written; otherwise failed.
    func status(for stage: String) -> StageStatus {
        let stateFile = stateDir.appendingPathComponent("\(stage).json")
        if FileManager.default.fileExists(atPath: stateFile.path) {
            return .completed
        }
        if let stamp = stamps[stage], Date().timeIntervalSince(stamp.modified) < 10 {
            return .running
        }
        return .failed
    }

    // MARK: - Metrics

    /// All samples for a stage and metric kind, in file order.
    func samples(for stage: String, kind: MetricKind) -> [MetricSample] {
        guard let raw = rawCache[stage] else { return [] }

        var samples: [MetricSample] = []

        // Every \r-terminated tqdm update and every report line is a sample.
        for logical in raw.split(whereSeparator: hasNewline) {
            for segment in logical.split(omittingEmptySubsequences: true, whereSeparator: hasCarriageReturn) {
                let line = String(segment)
                if let value = extract(value: kind, from: line) {
                    samples.append(MetricSample(index: samples.count, value: value))
                }
            }
        }
        return samples
    }

    /// Aggregate counts for the summary line.
    func summary(for stage: String) -> StageSummary {
        guard let raw = rawCache[stage] else { return .empty }

        var pairs = 0
        var tokens = 0
        var calls = 0
        var reports = 0
        var lineCount = 0

        for logical in raw.split(whereSeparator: hasNewline) {
            lineCount += 1
            let line = logical.split(omittingEmptySubsequences: true, whereSeparator: hasCarriageReturn).last.map(String.init) ?? ""

            if line.contains("generating") {
                reports += 1
            }

            // "[llm] generating — 19 calls, 3673 tokens since last report"
            if let space = line.range(of: "tokens")?.lowerBound {
                let before = line[line.startIndex..<space]
                if let number = before.split(separator: " ").last.map(String.init),
                   let value = Int(number) {
                    tokens += value
                }
            }

            if let space = line.range(of: "calls")?.lowerBound {
                let before = line[line.startIndex..<space]
                if let number = before.split(separator: " ").last.map(String.init),
                   let value = Int(number) {
                    calls += value
                }
            }

            // "Total action training pairs: 423"
            if line.contains("pairs:") {
                if let number = line.split(separator: " ").last.map(String.init),
                   let value = Int(number), value > pairs {
                    pairs = value
                }
            }
        }

        return StageSummary(pairs: pairs, tokens: tokens, calls: calls, reports: reports, lines: lineCount)
    }

    // MARK: - Parsing helpers

    private func extract(value kind: MetricKind, from line: String) -> Double? {
        switch kind {
        case .pairs:
            // tqdm progress: "…| 147/350 [00:12<1:10:08, 12.06s/pair, …]"
            // The cumulative count is the token immediately before the first
            // " [" (the elapsed-time bracket).
            guard let bracket = line.firstIndex(of: "[") else { return nil }
            let prefix = line[line.startIndex..<bracket]
            let lastToken = prefix.split(separator: " ").last.map(String.init) ?? ""
            let fraction = lastToken.split(separator: "/")
            guard fraction.count == 2, let completed = Int(fraction[0]) else { return nil }
            return Double(completed)

        case .tokens:
            return number(before: "tokens", in: line)

        case .calls:
            return number(before: "calls", in: line)

        case .speed:
            // "… 12.06s/pair …" or "… 8.54it/s …" — the rate is glued to its
            // unit, so scan for a known unit and take the number before it.
            for unit in ["s/pair", "it/s", "step/s"] {
                if let value = number(before: unit, in: line) {
                    return value
                }
            }
            return nil

        case .loss:
            // mlx-lm style: "loss: 2.3456" or "loss=2.3456"
            guard let lossRange = line.range(of: "loss", options: [.caseInsensitive]) else { return nil }
            var rest = String(line[lossRange.upperBound...])
            while let first = rest.first, first == ":" || first == "=" || first == " " {
                rest = String(rest.dropFirst())
            }
            return Double(rest.split(separator: " ").first.map(String.init) ?? "")
        }
    }

    /// Returns the numeric token immediately preceding the given keyword in
    /// the line, e.g. the "3673" in "… 3673 tokens …" or the "12.06" in
    /// "… 12.06s/pair …".
    private func number(before keyword: String, in line: String) -> Double? {
        guard let range = line.range(of: keyword)?.lowerBound else {
            return nil
        }
        let before = line[line.startIndex..<range]
        let token = before.split(separator: " ").last.map(String.init) ?? ""
        return Double(token)
    }

    private func inferLevel(from line: String) -> LogLine.LogLevel {
        let lower = line.lowercased()
        if lower.contains("error") || lower.contains("failed") || lower.contains("exception") {
            return .error
        }
        if lower.contains("warning") || lower.contains("deprecat") {
            return .warning
        }
        if lower.contains("done") || lower.contains("success") || lower.contains("completed") || lower.contains("✓") {
            return .success
        }
        return .info
    }
}

// MARK: - Character predicates

private func hasNewline(_ character: Character) -> Bool {
    character == "\n" || character == "\r"
}

private func hasCarriageReturn(_ character: Character) -> Bool {
    character == "\r"
}
