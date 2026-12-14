// ============================================================
// FileWatchChangeTests.swift
// ARO Runtime — one write, one file event, in every watcher
// GitLab #693, #914
// ============================================================
//
// Every watcher — the interpreter's FileMonitor and the compiled binary's
// FSEvents, inotify and polling backends — reports through
// `FileEventCoalescer`. Raw platform events only nominate paths; what
// happened is decided from state once the burst settles. These tests drive the
// coalescer directly (calling `flush()` rather than waiting on its timer) with
// the raw event shapes the platforms really produce, and then run a real
// watcher end to end and count.
//
// #693: FSEvents accumulates flags, so "created and then written" arrived as
// both and was announced as a modification. #914: ARO's atomic `Write` is a
// temporary file renamed into place, and every backend announced each raw
// event — two handler runs per write, the first naming a file that had
// already been renamed away.

import Foundation
import Testing
@testable import ARORuntime
@testable import AROParser

#if !os(Windows)

/// Collects what a coalescer delivers.
private final class Deliveries: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(FileWatchChange, String)] = []
    func add(_ change: FileWatchChange, _ path: String) { lock.lock(); items.append((change, path)); lock.unlock() }
    var all: [(FileWatchChange, String)] { lock.lock(); defer { lock.unlock() }; return items }
    var kinds: [FileWatchChange] { all.map(\.0) }
    var paths: [String] { all.map(\.1) }
}

@Suite("File watch coalescing (#693, #914)", .serialized)
struct FileWatchChangeTests {

    private func tempDirectory() throws -> String {
        let path = NSTemporaryDirectory() + "aro-914-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// A coalescer whose timer will not fire during the test; `flush()` is
    /// called by hand.
    private func coalescer(_ sink: Deliveries) -> FileEventCoalescer {
        FileEventCoalescer(quietWindow: 60, maxDelay: 120) { sink.add($0, $1) }
    }

    // MARK: - An atomic write

    @Test("An atomic write is one creation, naming the destination, not the temporary")
    func atomicWriteOnMacOS() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let sink = Deliveries()
        let c = coalescer(sink)
        c.seed(directory: dir)

        // FSEvents / FileMonitor: the temporary is created, then renamed
        // over the destination. By the time anyone looks it is gone.
        let final = dir + "/n.txt"
        c.note(final + ".sb-11b36522-Dh8fBV")
        try "x".write(toFile: final, atomically: true, encoding: .utf8)
        c.note(final)
        c.flush()

        #expect(sink.kinds == [.created])
        #expect(sink.paths == [final])
    }

    @Test("inotify's shape — CREATE, MODIFY, MOVED_FROM on a temporary, MOVED_TO on the file — is one creation")
    func atomicWriteOnLinux() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let sink = Deliveries()
        let c = coalescer(sink)
        c.seed(directory: dir)

        // A temporary name the coalescer has no pattern for (Foundation's is
        // `.dat.nosync…`): the sibling rule, not the name, is what drops it.
        let temp = dir + "/.n.txt.Xq81Zp"
        let final = dir + "/n.txt"
        c.note(temp)    // IN_CREATE
        c.note(temp)    // IN_MODIFY
        c.note(temp)    // IN_MOVED_FROM
        try "x".write(toFile: final, atomically: true, encoding: .utf8)
        c.note(final)   // IN_MOVED_TO
        c.flush()

        #expect(sink.kinds == [.created])
        #expect(sink.paths == [final])
    }

    @Test("A flush that lands mid-write reports nothing for the temporary, then one creation")
    func flushBetweenTemporaryAndRename() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let sink = Deliveries()
        let c = coalescer(sink)
        c.seed(directory: dir)

        // The quiet window closed while Foundation was still writing: the
        // temporary exists at the first flush and is gone at the second.
        // Linux CI saw `created .dat.nosync…`, `deleted .dat.nosync…`,
        // `created n.txt`: three runs for one Write.
        let temp = dir + "/.dat.nosync3F3F.I01brN"
        let final = dir + "/n.txt"
        try "x".write(toFile: temp, atomically: false, encoding: .utf8)
        c.note(temp)    // IN_CREATE, IN_MODIFY
        c.flush()
        #expect(sink.all.isEmpty)

        try FileManager.default.moveItem(atPath: temp, toPath: final)
        c.note(temp)    // IN_MOVED_FROM
        c.note(final)   // IN_MOVED_TO
        c.flush()

        #expect(sink.kinds == [.created])
        #expect(sink.paths == [final])
    }

    @Test("Overwriting a file that was there is one modification")
    func overwriteIsOneModification() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let final = dir + "/n.txt"
        try "old".write(toFile: final, atomically: true, encoding: .utf8)

        let sink = Deliveries()
        let c = coalescer(sink)
        c.seed(directory: dir)

        c.note(final + ".sb-0badc0de-AbCdEf")
        try "new".write(toFile: final, atomically: true, encoding: .utf8)
        c.note(final)
        c.note(final)
        c.flush()

        #expect(sink.kinds == [.modified])
    }

    @Test("Many raw events for one path in one burst are one report")
    func burstIsOneReport() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let sink = Deliveries()
        let c = coalescer(sink)
        c.seed(directory: dir)
        let file = dir + "/grown.log"
        try "a".write(toFile: file, atomically: false, encoding: .utf8)
        for _ in 0..<10 { c.note(file) }
        c.flush()
        #expect(sink.kinds == [.created])
    }

    // MARK: - Classification from state (#693)

    @Test("A new file is created, the next change is modified, removal is deleted")
    func lifecycle() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let sink = Deliveries()
        let c = coalescer(sink)
        c.seed(directory: dir)
        let file = dir + "/a.txt"

        try "1".write(toFile: file, atomically: false, encoding: .utf8)
        c.note(file); c.flush()
        try "2".write(toFile: file, atomically: false, encoding: .utf8)
        c.note(file); c.flush()
        try FileManager.default.removeItem(atPath: file)
        c.note(file); c.flush()
        // Deleting re-arms the path: re-creating it is a creation again.
        try "3".write(toFile: file, atomically: false, encoding: .utf8)
        c.note(file); c.flush()

        #expect(sink.kinds == [.created, .modified, .deleted, .created])
    }

    @Test("Seeding means the first edit of a pre-existing file — even a nested one — is a modification")
    func seedingIsRecursive() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir + "/nested", withIntermediateDirectories: true)
        let file = dir + "/nested/deep.txt"
        try "content".write(toFile: file, atomically: true, encoding: .utf8)

        let sink = Deliveries()
        let c = coalescer(sink)
        c.seed(directory: dir)
        c.note(file)
        c.flush()
        #expect(sink.kinds == [.modified])
    }

    @Test("A path spelled through a symlinked directory is the same file")
    func symlinkedSpellingsAgree() throws {
        // FSEvents reports `/private/tmp/…` for a watch on `/tmp/…`; the
        // ledger has to see one file, not two.
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let real = dir + "/real"
        let alias = dir + "/alias"
        try FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: real)
        try "x".write(toFile: real + "/f.txt", atomically: true, encoding: .utf8)

        let sink = Deliveries()
        let c = coalescer(sink)
        c.seed(directory: alias)
        c.note(real + "/f.txt")
        c.flush()
        #expect(sink.kinds == [.modified])
    }

    @Test("A short-lived ordinary file reports both halves; a lone temporary reports nothing")
    func transients() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let sink = Deliveries()
        let c = coalescer(sink)
        c.seed(directory: dir)

        c.note(dir + "/blip.txt")
        c.flush()
        #expect(sink.kinds == [.created, .deleted])

        c.note(dir + "/out.csv.sb-d1f4e2a1")
        c.flush()
        #expect(sink.all.count == 2, "a temporary alone must not be announced")
    }

    @Test("Atomic-write temporary names are recognised, and ordinary names are not")
    func temporaryNames() {
        #expect(FileEventCoalescer.isAtomicWriteTemporary("n.txt.sb-11b36522-Dh8fBV"))
        #expect(FileEventCoalescer.isAtomicWriteTemporary("harbor.csv.sb-d1f4e2a1"))
        // Foundation on Linux, as inotify reported it under swift:6.3-jammy.
        #expect(FileEventCoalescer.isAtomicWriteTemporary(".dat.nosync1.U9dW1o"))
        #expect(!FileEventCoalescer.isAtomicWriteTemporary("notes.sb-final"))
        #expect(!FileEventCoalescer.isAtomicWriteTemporary(".sb-1234"))
        #expect(!FileEventCoalescer.isAtomicWriteTemporary("harbor.csv"))
    }

    @Test("The timer delivers a settled burst once, without a manual flush")
    func timerFlushes() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let sink = Deliveries()
        let c = FileEventCoalescer(quietWindow: 0.1, maxDelay: 2) { sink.add($0, $1) }
        c.seed(directory: dir)
        let file = dir + "/t.txt"
        try "x".write(toFile: file, atomically: false, encoding: .utf8)
        c.note(file); c.note(file); c.note(file)
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(sink.kinds == [.created])
    }

    @Test("The three changes name the domain events and kinds handlers read")
    func domainEventTypesMatchTheRegistrations() {
        // `LLVMCodeGenerator` registers a File Event Handler against exactly
        // these strings, and both modes publish exactly these.
        #expect(FileWatchChange.created.domainEventType == "file.created")
        #expect(FileWatchChange.modified.domainEventType == "file.modified")
        #expect(FileWatchChange.deleted.domainEventType == "file.deleted")
        #expect(FileWatchChange.created.kind == "created")
        #expect(FileWatchChange.modified.kind == "modified")
        #expect(FileWatchChange.deleted.kind == "deleted")
    }

    // MARK: - End to end, counted

    /// GitLab #914's own program. The handler stores every run into one
    /// repository, and runs that name the written file as a creation into a
    /// second; the program returns `all × 10 + good`. Counting through
    /// repositories rather than output means a run cannot hide, and `11` says
    /// both "exactly one run" and "it named n.txt, as created".
    private func countRuns(watcherRegistered: Bool) async throws -> Int? {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let tag = UUID().uuidString.prefix(8).lowercased().filter { $0.isLetter }
        let all = "runs\(tag)-repository"
        let good = "named\(tag)-repository"

        let result = Compiler().compile("""
        (Application-Start: Watcher) {
            Start the <file-monitor> with "\(dir)".
            Sleep the <warm> for 1.
            Create the <t> with "x".
            Write the <t> to the <file: "\(dir)/n.txt">.
            Sleep the <s> for 2.
            Retrieve the <runs> from the <\(all)>.
            Retrieve the <named> from the <\(good)>.
            Compute the <all-count: length> from <runs>.
            Compute the <good-count: length> from <named>.
            Compute the <value> from <all-count> * 10 + <good-count>.
            Return an <OK: status> with <value>.
        }

        (W: File Event Handler) {
            Extract the <p> from the <event: path>.
            Extract the <k> from the <event: kind>.
            Compute the <file-name: basename> from <p>.
            Create the <hit> with { file: <p>, kind: <k> }.
            Store the <hit> into the <\(all)>.
            Store the <hit> into the <\(good)> when <file-name> = "n.txt" and <k> = "created".
            Return an <OK: status> for the <h>.
        }
        """)
        #expect(result.diagnostics.allSatisfy { $0.severity != .error },
                "\(result.diagnostics.map(\.message))")

        let engine = ExecutionEngine()
        let fileSystem = AROFileSystemService(eventBus: .shared)
        await engine.register(service: fileSystem as FileSystemService)
        if watcherRegistered {
            await engine.register(service: fileSystem as FileMonitorService)
        }
        defer {
            fileSystem.unwatchAll()
            NativeFileWatcher.shared.stopWatching()
        }
        let response = try await engine.execute(result.analyzedProgram)
        // `Start the <file-monitor>` registers an event source, which would
        // make a later test's `Keepalive` wait for a signal instead of idling out.
        await EventBus.shared.unregisterEventSource()

        if let i: Int = response.data["value"]?.get() { return i }
        if let s: String = response.data["value"]?.get() { return Int(s) }
        return nil
    }

    @Test("One Write runs a File Event Handler once, naming the written file — interpreter watcher")
    func oneWriteOneRunInterpreter() async throws {
        let runs = try await countRuns(watcherRegistered: true)
        #expect(runs == 11, "all × 10 + good = \(String(describing: runs))")
    }

    /// With no `FileMonitorService`, `Start the <file-monitor>` falls back to
    /// `NativeFileWatcher` — the FSEvents / inotify backend a compiled binary
    /// runs — so the compiled watcher's count is checked in-process too.
    @Test("One Write runs a File Event Handler once, naming the written file — compiled binary's watcher")
    func oneWriteOneRunNativeWatcher() async throws {
        let runs = try await countRuns(watcherRegistered: false)
        #expect(runs == 11, "all × 10 + good = \(String(describing: runs))")
    }
}

#endif
