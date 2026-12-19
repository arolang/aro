import Foundation
import Observation

// MARK: - Shell

struct ProcessResult: Sendable {
    let status: Int32
    let stdout: String
    let stderr: String
}

/// Running child processes. A GUI app launched from Finder has a bare PATH,
/// so every launch gets Homebrew's prefixes appended.
enum Shell {
    static var augmentedEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "\(NSHomeDirectory())/.cargo/bin"]
        let path = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (extra.filter { !path.contains($0) } + [path]).joined(separator: ":")
        return env
    }

    /// First existing executable among candidates, else the name for PATH lookup.
    static func locate(_ name: String, candidates: [String]) -> String? {
        let fm = FileManager.default
        for c in candidates where !c.isEmpty {
            let expanded = (c as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) { return expanded }
        }
        for dir in (augmentedEnvironment["PATH"] ?? "").split(separator: ":") {
            let p = "\(dir)/\(name)"
            if fm.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// Run to completion. stdout/stderr go to temp files so neither pipe can
    /// fill up and stall the child.
    static func run(_ executable: String, _ args: [String], cwd: URL? = nil,
                    env: [String: String] = [:], timeout: TimeInterval = 600) async -> ProcessResult {
        await Task.detached(priority: .userInitiated) {
            let tmp = FileManager.default.temporaryDirectory.appending(path: "aro-trainer-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let outURL = tmp.appending(path: "out"), errURL = tmp.appending(path: "err")
            FileManager.default.createFile(atPath: outURL.path, contents: nil)
            FileManager.default.createFile(atPath: errURL.path, contents: nil)
            guard let out = try? FileHandle(forWritingTo: outURL),
                  let err = try? FileHandle(forWritingTo: errURL) else {
                return ProcessResult(status: -1, stdout: "", stderr: "could not create temp files")
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = args
            if let cwd { p.currentDirectoryURL = cwd }
            p.environment = augmentedEnvironment.merging(env) { $1 }
            p.standardOutput = out
            p.standardError = err
            p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch {
                return ProcessResult(status: -1, stdout: "", stderr: "failed to launch \(executable): \(error.localizedDescription)")
            }
            let deadline = Date().addingTimeInterval(timeout)
            while p.isRunning {
                if Date() > deadline { p.terminate(); break }
                try? await Task.sleep(for: .milliseconds(50))
                if Task.isCancelled { p.terminate() }
            }
            p.waitUntilExit()
            try? out.close(); try? err.close()
            let o = (try? String(contentsOf: outURL, encoding: .utf8)) ?? ""
            let e = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
            return ProcessResult(status: p.terminationStatus, stdout: o, stderr: e)
        }.value
    }
}

/// A child process whose merged output is streamed line by line.
final class StreamingProcess: @unchecked Sendable {
    private let process = Process()
    private let pipe = Pipe()
    private var buffer = Data()
    private let lock = NSLock()

    init(executable: String, args: [String], cwd: URL?, env: [String: String]) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        if let cwd { process.currentDirectoryURL = cwd }
        process.environment = Shell.augmentedEnvironment.merging(env) { $1 }
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
    }

    var isRunning: Bool { process.isRunning }

    /// `onChunk` gets text as it arrives (with `\r` progress updates intact);
    /// `onExit` the status once the pipe has drained.
    func start(onChunk: @escaping @Sendable (String) -> Void,
               onExit: @escaping @Sendable (Int32) -> Void) throws {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.lock.lock()
            self.buffer.append(data)
            // Hold back an incomplete UTF-8 tail.
            var text: String?
            for cut in stride(from: self.buffer.count, through: max(0, self.buffer.count - 4), by: -1) {
                if let s = String(data: self.buffer.prefix(cut), encoding: .utf8) {
                    text = s
                    self.buffer = Data(self.buffer.suffix(from: self.buffer.startIndex + cut))
                    break
                }
            }
            self.lock.unlock()
            if let text, !text.isEmpty { onChunk(text) }
        }
        process.terminationHandler = { [weak self] p in
            // Let the readability handler flush what is left.
            if let rest = try? self?.pipe.fileHandleForReading.readToEnd(),
               let s = String(data: rest, encoding: .utf8), !s.isEmpty {
                onChunk(s)
            }
            onExit(p.terminationStatus)
        }
        try process.run()
    }

    func terminate() {
        if process.isRunning { process.interrupt() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [process] in
            if process.isRunning { process.terminate() }
        }
    }
}

// MARK: - Pipeline runner

/// Runs `Train/training.sh` and streams its output. Single stages run with
/// `--exact`, one invocation each, so a run never executes a stage after the
/// ones the user asked for.
@MainActor
@Observable
final class PipelineRunner {
    struct Options: Equatable {
        var force = false
        var noCache = false
        var keepGoing = false
    }

    enum Outcome: Equatable { case succeeded, failed(Int32), stopped }

    private(set) var isRunning = false
    private(set) var currentStage: String?
    private(set) var queue: [String] = []
    private(set) var startedAt: Date?
    private(set) var lastOutcome: Outcome?
    private(set) var console: [LogLine] = []
    private(set) var runDescription = ""

    private var process: StreamingProcess?
    private var nextLineID = 0
    private var partial = ""
    private var tree: TrainTree?
    private var options = Options()
    private var stopRequested = false

    /// Run stages in order, each through `--exact`.
    func run(stages: [String], tree: TrainTree, options: Options = .init()) {
        guard !isRunning, !stages.isEmpty else { return }
        self.tree = tree
        self.options = options
        queue = stages
        runDescription = stages.count == 1 ? stages[0] : "\(stages.count) stages"
        begin()
        runNext()
    }

    /// The whole meta pipeline, or from a stage onward.
    func runPipeline(tree: TrainTree, from stage: String? = nil, options: Options = .init()) {
        guard !isRunning else { return }
        self.tree = tree
        self.options = options
        queue = []
        runDescription = stage.map { "from \($0)" } ?? "full pipeline"
        begin()
        var args: [String] = []
        if let stage { args += ["--from", stage] }
        launch(args: args, stage: stage)
    }

    func stop() {
        stopRequested = true
        queue = []
        process?.terminate()
        append("■ stop requested\n")
    }

    func clearConsole() { console = []; partial = "" }

    private func begin() {
        isRunning = true
        startedAt = Date()
        lastOutcome = nil
        stopRequested = false
        append("▶︎ \(runDescription) · \(tree?.mode.title ?? "")\n")
    }

    private func runNext() {
        guard !queue.isEmpty else { finish(.succeeded); return }
        let stage = queue.removeFirst()
        launch(args: ["--exact", stage], stage: stage)
    }

    private func launch(args: [String], stage: String?) {
        guard let tree else { return }
        currentStage = stage
        var argv = [tree.trainDir.appending(path: "training.sh").path] + args
        if options.keepGoing { argv.append("--no-stop") }
        if options.noCache { argv.append("--no-cache") }
        if options.force, let stage { argv += ["--force", stage] }
        var env: [String: String] = ["PYTHONUNBUFFERED": "1"]
        if tree.mode == .rehearsal {
            // What `--rehearse` sets, minus ARO_TRAIN_FRESH: running one stage
            // of a rehearsal must not wipe the rest of it.
            env["ARO_TRAIN_REHEARSAL"] = "1"
            env["ARO_GATE_SUITE"] = "core"
            env["HF_TOKEN"] = ""
        }
        append("$ training.sh \(args.joined(separator: " "))\n")
        let proc = StreamingProcess(executable: "/bin/bash", args: argv, cwd: tree.trainDir, env: env)
        do {
            try proc.start(
                onChunk: { [weak self] text in
                    Task { @MainActor in self?.append(text) }
                },
                onExit: { [weak self] status in
                    Task { @MainActor in self?.exited(status) }
                })
            process = proc
        } catch {
            append("error: could not start training.sh: \(error.localizedDescription)\n")
            finish(.failed(-1))
        }
    }

    private func exited(_ status: Int32) {
        process = nil
        if stopRequested { finish(.stopped); return }
        if status != 0 {
            append("✗ \(currentStage ?? "pipeline") exited with status \(status)\n")
            finish(.failed(status))
            return
        }
        if queue.isEmpty { finish(.succeeded) } else { runNext() }
    }

    private func finish(_ outcome: Outcome) {
        isRunning = false
        currentStage = nil
        queue = []
        lastOutcome = outcome
        if outcome == .succeeded { append("✓ finished\n") }
    }

    private func append(_ text: String) {
        let combined = partial + text
        var lines = combined.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        partial = lines.removeLast()
        for raw in lines {
            // tqdm redraws with \r: keep the final state of the line.
            let line = raw.split(separator: "\r", omittingEmptySubsequences: true).last.map(String.init) ?? ""
            guard !line.isEmpty else { continue }
            console.append(LogLine(id: nextLineID, text: line, level: .infer(line)))
            nextLineID += 1
        }
        if console.count > 5000 { console.removeFirst(console.count - 5000) }
    }
}
