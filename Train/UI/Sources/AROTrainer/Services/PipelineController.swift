import Foundation
import SwiftUI

/// Central state manager for the pipeline.
///
/// Runs `Train/training.sh` as a child process and streams its output.
/// Individual stages are launched with `--exact <stage>`, one at a time,
/// so a run never executes stages after the ones the user asked for.
class PipelineManager: ObservableObject {
    @Published var isRunning = false
    @Published var currentStage: String?
    @Published var finished = false
    @Published var failed = false
    @Published var exitCode: Int32?
    @Published var logLines: [LogLine] = []

    /// Stages whose log files are being actively written right now.
    @Published var runningStages: Set<String> = []

    /// Stage names waiting to run (each becomes its own `--exact` invocation).
    @Published private(set) var queue: [String] = []

    private var process: Process?
    private var outputPipe: Pipe?
    private let trainDir: URL
    private let scriptPath: URL
    private var logWatchTimer: Timer?
    private var lastExitCode: Int32 = 0

    private var logsDir: URL { trainDir.appendingPathComponent("logs/stages") }

    init(trainDir: URL) {
        self.trainDir = trainDir
        self.scriptPath = trainDir.appendingPathComponent("training.sh")
    }

    // MARK: - Log watcher

    /// Scan stage log files and update which stages are actively running.
    /// A stage counts as running if its log file was modified in the last few seconds.
    private func updateRunningStages() {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: logsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            runningStages = []
            currentStage = nil
            return
        }

        var running: [String: Date] = [:]

        for file in files where file.pathExtension == "log" {
            guard let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
            // Log written to within the last 5 seconds → stage is alive
            if Date().timeIntervalSince(modified) < 5 {
                let stage = file.deletingPathExtension().lastPathComponent
                running[stage] = modified
            }
        }

        runningStages = Set(running.keys)
        // The stage with the most recently touched log is "current"
        currentStage = running.max(by: { $0.value < $1.value })?.key
    }

    private func startLogWatcher() {
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.updateRunningStages()
        }
        RunLoop.main.add(timer, forMode: .common)
        logWatchTimer = timer
        updateRunningStages()
    }

    private func stopLogWatcher() {
        logWatchTimer?.invalidate()
        logWatchTimer = nil
    }

    // MARK: - Controls

    /// Run the whole pipeline (training.sh with no stage flags).
    func start() {
        queue = []
        launch(args: [])
    }

    /// Run the given stages in order, each via `--exact`, never anything else.
    func run(stages names: [String]) {
        queue = names
        finished = false
        failed = false
        exitCode = nil
        runNext()
    }

    func stop() {
        queue = []
        process?.terminate()
        process = nil
        outputPipe = nil
        isRunning = false
        finished = true
        stopLogWatcher()
    }

    /// Return the manager to a pristine state (after on-disk logs/state were removed).
    func reset() {
        stop()
        logLines = []
        finished = false
        failed = false
        exitCode = nil
        currentStage = nil
        runningStages = []
    }

    // MARK: - Private

    /// Launch the next stage in the queue, if any.
    private func runNext() {
        guard !queue.isEmpty else {
            isRunning = false
            finished = true
            currentStage = nil
            runningStages = []
            return
        }

        let stage = queue.removeFirst()
        currentStage = stage
        launch(args: ["--exact", stage])
    }

    private func launch(args: [String]) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")

        var command = ["bash", scriptPath.path]
        command.append(contentsOf: args)
        proc.arguments = command
        proc.currentDirectoryURL = trainDir

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        do {
            try proc.run()
        } catch {
            appendLine("error: failed to start training.sh: \(error.localizedDescription)", level: .error)
            isRunning = false
            finished = true
            failed = true
            return
        }

        self.process = proc
        self.outputPipe = pipe
        self.isRunning = true

        // Real-time output
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }

            let newLines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                LogLine(
                    timestamp: Date(),
                    stage: self?.currentStage ?? "",
                    text: String(line),
                    level: self?.inferLevel(from: String(line)) ?? .info
                )
            }

            DispatchQueue.main.async {
                self?.logLines.append(contentsOf: newLines)
                // Keep last 1000 lines
                if let count = self?.logLines.count, count > 1000 {
                    self?.logLines.removeFirst(count - 1000)
                }
            }
        }

        proc.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.lastExitCode = status
                self.exitCode = status
                self.process = nil
                self.outputPipe = nil

                if status != 0 {
                    // A stage failed: stop the queue and surface it.
                    self.queue = []
                    self.isRunning = false
                    self.finished = true
                    self.failed = true
                    self.stopLogWatcher()
                    return
                }

                if !self.queue.isEmpty {
                    self.runNext()
                } else {
                    self.isRunning = false
                    self.finished = true
                    self.currentStage = nil
                    self.runningStages = []
                    self.stopLogWatcher()
                }
            }
        }

        startLogWatcher()
    }

    private func appendLine(_ text: String, level: LogLine.LogLevel) {
        logLines.append(LogLine(timestamp: Date(), stage: currentStage ?? "", text: text, level: level))
        if logLines.count > 1000 {
            logLines.removeFirst(logLines.count - 1000)
        }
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
