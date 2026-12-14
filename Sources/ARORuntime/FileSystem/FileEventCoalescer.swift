// ============================================================
// FileEventCoalescer.swift
// ARO Runtime — one write, one file event (GitLab #914)
// ============================================================
//
// One `Write` into a watched directory invoked a `File Event Handler` twice,
// in both execution modes, and the first invocation named a path that no
// longer existed:
//
//     created   …/drop/n.txt.sb-11b36522-Dh8fBV
//     modified  …/drop/n.txt
//
// ARO's `Write` is atomic: Foundation writes a temporary sibling and renames
// it over the destination. Every platform watcher reports that as several raw
// events on two paths — FSEvents as a creation on the temporary name and a
// rename on the real one; inotify as CREATE, MODIFY and MOVED_FROM on the
// temporary name and MOVED_TO on the real one — and each backend turned its
// raw events into domain events one for one. A handler ran once per raw event,
// and was handed the temporary name first.
//
// The coalescer sits between every backend and the event bus, in both modes,
// and replaces "what did the platform say?" with "what is true now?":
//
// 1. Raw events only *nominate* paths. Their flags are not trusted — FSEvents
//    accumulates them, FileMonitor has no rename case, inotify splits one
//    operation into three.
// 2. Nominations collect until the directory has been quiet for
//    `RuntimeDefaults.fileEventQuietWindow` (or, under constant churn, for
//    at most `fileEventMaxDelay`). The window comfortably outlasts the gap
//    between an atomic write's create and its rename, which is microseconds.
// 3. Each nominated path is then classified from state alone: whether the
//    watcher already knew it (a ledger seeded at watch start) and whether it
//    exists now. Known and present: modified. New and present: created. Known
//    and gone: deleted.
// 4. A path named like an atomic-write temporary is never reported, even
//    when a flush finds it still on disk because the window closed mid-write.
//    Any other path that is new *and* already gone lived entirely inside the
//    window. If a sibling in the same directory changed in the same window,
//    which is what a rename into place looks like, it is dropped: the
//    sibling's own event is the one that matters, and it names the real
//    file. Otherwise both halves are reported, so a short-lived file is not
//    lost.
//
// So one `Write` produces exactly one event, naming the destination: `created`
// for a new file, `modified` for one that was there. The interpreter's
// `AROFileSystemService` and the compiled binary's FSEvents / inotify / polling
// backends all report through this, which is what makes them agree.

import Foundation

/// The kinds of change a file watcher reports, named once so that every
/// backend and the interpreter agree (GitLab #693).
enum FileWatchChange: String, Sendable {
    case created = "Created"
    case modified = "Modified"
    case deleted = "Deleted"

    /// The domain event compiled handlers are registered against.
    var domainEventType: String { "file.\(rawValue.lowercased())" }

    /// The value a handler reads as `<event: kind>`.
    var kind: String { rawValue.lowercased() }
}

/// Collects raw watcher events for one watched root and reports each changed
/// path once, classified from the file system's state (see the file header).
final class FileEventCoalescer: @unchecked Sendable {
    typealias Deliver = @Sendable (FileWatchChange, String) -> Void

    private let lock = NSLock()
    private let quietWindow: TimeInterval
    private let maxDelay: TimeInterval
    private let deliver: Deliver
    private let queue = DispatchQueue(label: "aro.file-event-coalescer")

    /// Canonical keys of the paths the watcher knows to exist.
    private var known: Set<String> = []
    /// The watched directory itself. FSEvents reports events on it — a
    /// directory created just before the watch arrives as "created" — but a
    /// change *to the root* is not a change to a file in it, and inotify
    /// never reports one, so it is not announced.
    private var rootKey: String?
    /// Nominated paths in first-seen order: canonical key → reported path.
    private var pendingOrder: [String] = []
    private var pendingPaths: [String: String] = [:]
    private var burstStartedAt: Date?
    private var generation = 0

    init(
        quietWindow: TimeInterval = RuntimeDefaults.fileEventQuietWindow,
        maxDelay: TimeInterval = RuntimeDefaults.fileEventMaxDelay,
        deliver: @escaping Deliver
    ) {
        self.quietWindow = quietWindow
        self.maxDelay = maxDelay
        self.deliver = deliver
    }

    /// Record what is already under `directory`, so the first edit of a file
    /// that predates the watch is a modification rather than a creation.
    ///
    /// The contents of hidden directories (`.git`, `.build`) are not listed:
    /// a watch on a project root would otherwise walk every build artefact
    /// before it could start. A pre-existing file in one of them reads as
    /// created the first time it changes; hidden *files* are still recorded.
    func seed(directory: String) {
        var keys: Set<String> = []
        // Resolved first: an enumerator does not descend into a root that is
        // itself a symlink (`/tmp` on macOS).
        let root = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
        if let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let url as URL in walker {
                let name = url.lastPathComponent
                // try?: the entry may vanish mid-walk; it is then simply not known.
                let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                if isDirectory && name.hasPrefix(".") {
                    walker.skipDescendants()
                }
                keys.insert(Self.canonicalKey(url.path))
            }
        }
        let rootKey = Self.canonicalKey(root.path)
        lock.lock(); defer { lock.unlock() }
        known.formUnion(keys)
        self.rootKey = rootKey
    }

    /// A raw event touched `path`. What happened is decided at flush time.
    func note(_ path: String) {
        let key = Self.canonicalKey(path)
        lock.lock()
        if key == rootKey {
            lock.unlock()
            return
        }
        if pendingPaths[key] == nil {
            pendingOrder.append(key)
            pendingPaths[key] = path
        }
        let now = Date()
        if burstStartedAt == nil { burstStartedAt = now }
        generation += 1
        let mine = generation
        let overdue = now.timeIntervalSince(burstStartedAt!) >= maxDelay
        lock.unlock()

        if overdue {
            queue.async { self.flush() }
            return
        }
        queue.asyncAfter(deadline: .now() + quietWindow) {
            // Only the last nomination of a quiet period flushes.
            self.lock.lock()
            let stillQuiet = self.generation == mine
            self.lock.unlock()
            if stillQuiet { self.flush() }
        }
    }

    /// Classify and report everything nominated so far. Called by the timer;
    /// tests call it directly instead of waiting for one.
    func flush() {
        lock.lock()
        let order = pendingOrder
        let paths = pendingPaths
        pendingOrder.removeAll()
        pendingPaths.removeAll()
        burstStartedAt = nil

        var reports: [(FileWatchChange, String)] = []
        var transients: [(key: String, path: String)] = []
        var touchedDirectories: Set<String> = []

        for key in order {
            guard let path = paths[key] else { continue }
            // An atomic write's temporary is never reported, whatever state a
            // flush finds it in. The quiet window usually covers the whole
            // write, so the temporary is created and gone inside one window.
            // Under load the window can close while the temporary still
            // exists, between Foundation creating it and renaming it into
            // place. A flush then reported it created, the next one reported
            // it deleted, and the handler ran three times for one `Write`
            // (Linux CI). The rename's event names the real file either way.
            if Self.isAtomicWriteTemporary((path as NSString).lastPathComponent) {
                known.remove(key)
                continue
            }
            let exists = FileManager.default.fileExists(atPath: path)
            let wasKnown = known.contains(key)
            switch (wasKnown, exists) {
            case (true, true):
                reports.append((.modified, path))
                touchedDirectories.insert(Self.directory(of: key))
            case (false, true):
                known.insert(key)
                reports.append((.created, path))
                touchedDirectories.insert(Self.directory(of: key))
            case (true, false):
                known.remove(key)
                reports.append((.deleted, path))
            case (false, false):
                transients.append((key, path))
            }
        }

        // A path that came and went inside the window. A temporary with a name
        // we don't know is renamed into a sibling that is reported above, so
        // it is dropped. Anything else is a real, short-lived file.
        var trailing: [(FileWatchChange, String)] = []
        for transient in transients {
            if touchedDirectories.contains(Self.directory(of: transient.key)) {
                continue
            }
            trailing.append((.created, transient.path))
            trailing.append((.deleted, transient.path))
        }
        lock.unlock()

        for (change, path) in reports + trailing {
            deliver(change, path)
        }
    }

    // MARK: - Names

    /// Whether `name` is a temporary an atomic write renames into place.
    ///
    /// Darwin Foundation names it `<file>.sb-<hex>-<random>` beside the
    /// destination (the `.sb-` suffix from the issue); Foundation on Linux
    /// names it `.dat.nosync<pid>.<random>` in the same directory (observed
    /// under swift:6.3-jammy: CREATE, MODIFY, MOVED_FROM on that name, then
    /// MOVED_TO on the file). Other writers are covered by the sibling rule in
    /// `flush`, which needs no name at all.
    static func isAtomicWriteTemporary(_ name: String) -> Bool {
        if name.hasPrefix(".dat.nosync") { return true }
        guard let range = name.range(of: ".sb-", options: .backwards),
              range.lowerBound > name.startIndex else { return false }
        let suffix = name[range.upperBound...]
        guard !suffix.isEmpty else { return false }
        let parts = suffix.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count <= 2, let hex = parts.first, !hex.isEmpty,
              hex.allSatisfy({ $0.isHexDigit }) else { return false }
        if parts.count == 2 {
            return !parts[1].isEmpty && parts[1].allSatisfy { $0.isLetter || $0.isNumber }
        }
        return true
    }

    /// One spelling per file, whatever the backend reported: the directory's
    /// symlinks resolved (FSEvents says `/private/tmp` where the watch said
    /// `/tmp`), the file name kept as is — a deleted file cannot be resolved.
    static func canonicalKey(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        let joined = parent.hasSuffix("/") ? parent + url.lastPathComponent : parent + "/" + url.lastPathComponent
        return joined
    }

    private static func directory(of key: String) -> String {
        (key as NSString).deletingLastPathComponent
    }
}
