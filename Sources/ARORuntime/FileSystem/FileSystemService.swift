// ============================================================
// FileSystemService.swift
// ARO Runtime - File System Service
// ============================================================

import Foundation

// MARK: - File Info (Platform-agnostic)

/// Information about a file or directory
public struct FileInfo: Sendable, Equatable {
    public let name: String
    public let path: String
    public let size: Int
    public let isFile: Bool
    public let isDirectory: Bool
    public let created: Date?
    public let modified: Date?
    public let accessed: Date?
    public let permissions: String?
    public let owner: String?
    public let group: String?

    public init(
        name: String,
        path: String,
        size: Int,
        isFile: Bool,
        isDirectory: Bool,
        created: Date?,
        modified: Date?,
        accessed: Date?,
        permissions: String?,
        owner: String? = nil,
        group: String? = nil
    ) {
        self.name = name
        self.path = path
        self.size = size
        self.isFile = isFile
        self.isDirectory = isDirectory
        self.created = created
        self.modified = modified
        self.accessed = accessed
        self.permissions = permissions
        self.owner = owner
        self.group = group
    }

    /// Convert to dictionary for ARO context binding
    public func toDictionary() -> [String: any Sendable] {
        var dict: [String: any Sendable] = [
            "name": name,
            "path": path,
            "size": size,
            "isFile": isFile,
            "isDirectory": isDirectory
        ]

        if let created = created {
            dict["created"] = AROISO8601.string(from: created)
        }
        if let modified = modified {
            dict["modified"] = AROISO8601.string(from: modified)
        }
        if let accessed = accessed {
            dict["accessed"] = AROISO8601.string(from: accessed)
        }
        if let permissions = permissions {
            dict["permissions"] = permissions
        }
        if let owner = owner {
            dict["owner"] = owner
        }
        if let group = group {
            dict["group"] = group
        }

        return dict
    }
}

// MARK: - URL Cursor (pull-based iterator, issue #198)

/// Thread-safe, pull-based cursor over a pre-sorted array of URLs. Used by the
/// non-recursive `listStream` path so the unfolding `AsyncThrowingStream`
/// closure can advance one entry per consumer pull without holding the whole
/// result set in an async buffer.
final class URLCursor: @unchecked Sendable {
    private let urls: [URL]
    private let lock = AROLock()
    private var index: Int = 0

    init(urls: [URL]) {
        self.urls = urls
    }

    func next() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard index < urls.count else { return nil }
        let url = urls[index]
        index += 1
        return url
    }
}

// MARK: - File System Errors (Platform-agnostic)

/// Errors that can occur during file system operations
public enum FileSystemError: Error, Sendable {
    case fileNotFound(String)
    case directoryNotFound(String)
    case pathNotFound(String)
    case readError(String, String)
    case writeError(String, String)
    case deleteError(String, String)
    case listError(String, String)
    case createDirectoryError(String, String)
    case permissionDenied(String)
    case copyError(String, String, String)
    case moveError(String, String, String)
    case statError(String, String)
}

extension FileSystemError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .directoryNotFound(let path):
            return "Directory not found: \(path)"
        case .pathNotFound(let path):
            return "Path not found: \(path)"
        case .readError(let path, let reason):
            return "Error reading \(path): \(reason)"
        case .writeError(let path, let reason):
            return "Error writing \(path): \(reason)"
        case .deleteError(let path, let reason):
            return "Error deleting \(path): \(reason)"
        case .listError(let path, let reason):
            return "Error listing \(path): \(reason)"
        case .createDirectoryError(let path, let reason):
            return "Error creating directory \(path): \(reason)"
        case .permissionDenied(let path):
            return "Permission denied: \(path)"
        case .copyError(let source, let destination, let reason):
            return "Error copying \(source) to \(destination): \(reason)"
        case .moveError(let source, let destination, let reason):
            return "Error moving \(source) to \(destination): \(reason)"
        case .statError(let path, let reason):
            return "Error getting stats for \(path): \(reason)"
        }
    }
}

// MARK: - File System Events (Platform-agnostic)

/// Event emitted when a file is written
public struct FileWrittenEvent: RuntimeEvent {
    public static var eventType: String { "file.written" }
    public let timestamp: Date
    public let path: String

    public init(path: String) {
        self.timestamp = Date()
        self.path = path
    }
}

/// Event emitted when a file is renamed
public struct FileRenamedEvent: RuntimeEvent {
    public static var eventType: String { "file.renamed" }
    public let timestamp: Date
    public let oldPath: String
    public let newPath: String

    public init(oldPath: String, newPath: String) {
        self.timestamp = Date()
        self.oldPath = oldPath
        self.newPath = newPath
    }
}

/// Event emitted when file attributes change
public struct FileAttributesChangedEvent: RuntimeEvent {
    public static var eventType: String { "file.attributes_changed" }
    public let timestamp: Date
    public let path: String

    public init(path: String) {
        self.timestamp = Date()
        self.path = path
    }
}

/// Event emitted when file watching stops
public struct FileWatchStoppedEvent: RuntimeEvent {
    public static var eventType: String { "file.watch.stopped" }
    public let timestamp: Date
    public let path: String

    public init(path: String) {
        self.timestamp = Date()
        self.path = path
    }
}

// ============================================================
// Platform-specific implementations
// ============================================================

#if !os(Windows)
// macOS and Linux implementation with FileMonitor support

import FileMonitor
import FileMonitorShared

/// Format raw bytes as a hex dump: `offset  hex pairs  |ascii|`
/// Limited to the first 4 KB to keep the preview fast for large binaries.
private func hexDump(_ data: Data) -> String {
    let previewLimit = 4096
    let preview = data.prefix(previewLimit)
    let truncated = data.count > previewLimit

    var lines: [String] = [
        "Binary file  (\(data.count) bytes)\n"
    ]
    let bytesPerRow = 16
    var offset = 0
    while offset < preview.count {
        let rowEnd = min(offset + bytesPerRow, preview.count)

        // Offset column
        let offsetStr = String(format: "%08x", offset)

        // Hex columns (two groups of 8, space-separated)
        var hexParts: [String] = []
        for i in 0..<bytesPerRow {
            if offset + i < preview.count {
                hexParts.append(String(format: "%02x", preview[preview.startIndex + offset + i]))
            } else {
                hexParts.append("  ")
            }
            if i == 7 { hexParts.append("") }  // extra gap between groups
        }
        let hexStr = hexParts.joined(separator: " ")

        // ASCII column (printable chars or dot)
        let rowBytes = Array(preview[preview.startIndex + offset ..< preview.startIndex + rowEnd])
        let asciiStr = rowBytes.map { byte -> String in
            return (byte >= 0x20 && byte < 0x7f) ? String(UnicodeScalar(byte)) : "."
        }.joined()

        lines.append("\(offsetStr)  \(hexStr)  |\(asciiStr)|")
        offset += bytesPerRow
    }
    if truncated {
        lines.append(String(format: "... (%d bytes not shown)", data.count - previewLimit))
    }
    return lines.joined(separator: "\n")
}

/// File System Service implementation with file monitoring
///
/// Provides file I/O operations and file monitoring capabilities
/// using the FileMonitor library.
public final class AROFileSystemService: FileSystemService, FileMonitorService, @unchecked Sendable {
    // MARK: - Properties

    private let eventBus: EventBus
    private var monitors: [String: FileMonitor] = [:]
    private let lock = AROLock()
    private let fileManager = FileManager.default

    // MARK: - Initialization

    public init(eventBus: EventBus = .shared) {
        self.eventBus = eventBus
    }

    deinit {
        // Stop all monitors
        for monitor in monitors.values {
            monitor.stop()
        }
    }

    // MARK: - FileSystemService

    public func read(path: String) async throws -> String {
        let url = AROWorkingDirectory.url(path)

        guard fileManager.fileExists(atPath: path) else {
            throw FileSystemError.fileNotFound(path)
        }

        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            // Binary file: read as raw bytes and format as hex dump
            do {
                let data = try Data(contentsOf: url)
                return hexDump(data)
            } catch {
                throw FileSystemError.readError(path, error.localizedDescription)
            }
        }
    }

    public func write(path: String, content: String) async throws {
        let url = AROWorkingDirectory.url(path)

        // Create directory if needed
        let directory = url.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            eventBus.publish(FileWrittenEvent(path: path))
        } catch {
            throw FileSystemError.writeError(path, error.localizedDescription)
        }
    }

    public func exists(path: String) -> Bool {
        fileManager.fileExists(atPath: path)
    }

    // MARK: - Extended File Operations

    /// Read file as Data
    public func readData(path: String) async throws -> Data {
        let url = AROWorkingDirectory.url(path)

        guard fileManager.fileExists(atPath: path) else {
            throw FileSystemError.fileNotFound(path)
        }

        do {
            return try Data(contentsOf: url)
        } catch {
            throw FileSystemError.readError(path, error.localizedDescription)
        }
    }

    // MARK: - Streaming File Reads (ARO-0051)

    /// Read file as a stream of chunks
    ///
    /// Memory-efficient for large files - processes data in chunks without loading entire file.
    /// - Parameters:
    ///   - path: Path to the file
    ///   - chunkSize: Size of each chunk in bytes (default: 64KB)
    /// - Returns: Stream of Data chunks
    public func readChunks(path: String, chunkSize: Int = 65536) -> AROStream<Data> {
        AROStream {
            AsyncThrowingStream { continuation in
                Task {
                    do {
                        let url = AROWorkingDirectory.url(path)
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }

                        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
                            continuation.yield(chunk)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: FileSystemError.readError(path, error.localizedDescription))
                    }
                }
            }
        }
    }

    /// Read file as a stream of lines
    ///
    /// Memory-efficient for large text files - yields one line at a time.
    /// - Parameter path: Path to the file
    /// - Returns: Stream of String lines
    public func readLines(path: String) -> AROStream<String> {
        AROStream {
            AsyncThrowingStream { continuation in
                Task {
                    do {
                        let url = AROWorkingDirectory.url(path)
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }

                        var buffer = Data()
                        let chunkSize = 65536
                        let newline = UInt8(ascii: "\n")

                        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
                            buffer.append(chunk)

                            // Extract complete lines from buffer
                            while let newlineIndex = buffer.firstIndex(of: newline) {
                                let lineData = buffer[..<newlineIndex]
                                buffer = Data(buffer[(newlineIndex + 1)...])

                                if let line = String(data: Data(lineData), encoding: .utf8) {
                                    // Remove trailing \r for Windows line endings
                                    let trimmed = line.hasSuffix("\r") ? String(line.dropLast()) : line
                                    continuation.yield(trimmed)
                                }
                            }
                        }

                        // Yield any remaining content without trailing newline
                        if !buffer.isEmpty, let line = String(data: buffer, encoding: .utf8) {
                            continuation.yield(line)
                        }

                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: FileSystemError.readError(path, error.localizedDescription))
                    }
                }
            }
        }
    }

    /// Read CSV file as a stream of rows
    ///
    /// Memory-efficient for large CSV files - yields one row at a time.
    /// - Parameters:
    ///   - path: Path to the CSV file
    ///   - config: CSV parser configuration
    ///   - chunkSize: Read chunk size (default: 64KB)
    /// - Returns: Stream of dictionary rows
    public func readCSVStream(
        path: String,
        config: CSVStreamParser.Config = .init(),
        chunkSize: Int = 65536
    ) -> AROStream<[String: any Sendable]> {
        AROStream.fromCSV(path: path, config: config, chunkSize: chunkSize)
    }

    /// Determine if file should be streamed based on size
    ///
    /// Uses heuristics to decide if streaming is appropriate.
    /// - Parameter path: Path to the file
    /// - Returns: True if file should be streamed
    public func shouldStream(path: String) -> Bool {
        do {
            let attributes = try fileManager.attributesOfItem(atPath: path)
            if let size = attributes[.size] as? Int {
                return StreamingHeuristics.shouldStream(fileSize: size)
            }
        } catch {
            // Default to eager loading if we can't determine size
            return false
        }
        return false
    }

    /// Read file, automatically choosing streaming or eager based on size
    ///
    /// - Parameter path: Path to the file
    /// - Returns: AROValue that is lazy (stream) for large files, eager for small files
    public func readAuto(path: String) async throws -> AROValue<String> {
        if shouldStream(path: path) {
            // Large file - return lazy stream of lines joined
            // Note: For very large files, callers should use readLines() directly
            return .lazy(readLines(path: path))
        } else {
            // Small file - eager load
            let content = try await read(path: path)
            return .eager([content])
        }
    }

    // MARK: - File Write Operations

    /// Write Data to file
    public func writeData(path: String, data: Data) async throws {
        let url = AROWorkingDirectory.url(path)

        // Create directory if needed
        let directory = url.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        do {
            try data.write(to: url)
            eventBus.publish(FileWrittenEvent(path: path))
        } catch {
            throw FileSystemError.writeError(path, error.localizedDescription)
        }
    }

    /// Append to file
    public func append(path: String, content: String) async throws {
        let url = AROWorkingDirectory.url(path)

        if fileManager.fileExists(atPath: path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }

            handle.seekToEndOfFile()
            if let data = content.data(using: .utf8) {
                handle.write(data)
            }
        } else {
            try await write(path: path, content: content)
        }
    }

    /// Set POSIX permissions, returning what they were (ARO-0036 §10,
    /// GitLab #861).
    ///
    /// The previous mode comes back because a chmod is not reversible from the
    /// outside once it has happened, and a program that changes a mode is
    /// usually one that wants to say what it changed.
    public func setPermissions(path: String, mode: FileMode) async throws -> FileMode? {
        let url = AROWorkingDirectory.url(path)
        guard fileManager.fileExists(atPath: url.path) else {
            throw FileSystemError.fileNotFound(path)
        }
        let previous = (try? fileManager.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
        do {
            try fileManager.setAttributes([.posixPermissions: mode.bits], ofItemAtPath: url.path)
        } catch {
            throw FileSystemError.writeError(path, error.localizedDescription)
        }
        return previous.flatMap { FileMode(bits: $0 & 0o7777) }
    }

    /// Delete file
    public func delete(path: String) async throws {
        guard fileManager.fileExists(atPath: path) else {
            throw FileSystemError.fileNotFound(path)
        }

        do {
            try fileManager.removeItem(atPath: path)
            eventBus.publish(FileDeletedEvent(path: path))
        } catch {
            throw FileSystemError.deleteError(path, error.localizedDescription)
        }
    }

    /// List directory contents
    public func list(directory: String) async throws -> [String] {
        guard fileManager.fileExists(atPath: directory) else {
            throw FileSystemError.directoryNotFound(directory)
        }

        do {
            return try fileManager.contentsOfDirectory(atPath: directory)
        } catch {
            throw FileSystemError.listError(directory, error.localizedDescription)
        }
    }

    /// Create directory
    public func createDirectory(path: String) async throws {
        do {
            try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: nil)
        } catch {
            throw FileSystemError.createDirectoryError(path, error.localizedDescription)
        }
    }

    /// Touch a file (create or update modification time)
    public func touch(path: String) async throws {
        let url = AROWorkingDirectory.url(path)

        // Create parent directory if needed
        let parentDir = url.deletingLastPathComponent().path
        if !fileManager.fileExists(atPath: parentDir) {
            try fileManager.createDirectory(atPath: parentDir, withIntermediateDirectories: true, attributes: nil)
        }

        // `url`, not `path`: the parent directory above was created relative
        // to the working directory and these two were not, so a relative path
        // under a non-default working directory made the parent in one place
        // and the file in another (GitLab #861).
        if fileManager.fileExists(atPath: url.path) {
            // Update modification time
            try fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        } else {
            // Create empty file
            fileManager.createFile(atPath: url.path, contents: nil, attributes: nil)
        }
    }

    // MARK: - ARO-0036: Extended File Operations

    /// Get file or directory stats
    public func stat(path: String) async throws -> FileInfo {
        guard fileManager.fileExists(atPath: path) else {
            throw FileSystemError.fileNotFound(path)
        }

        let url = AROWorkingDirectory.url(path)
        let attributes = try fileManager.attributesOfItem(atPath: path)

        let fileType = attributes[.type] as? FileAttributeType
        let isDirectory = fileType == .typeDirectory
        let size = (attributes[.size] as? Int) ?? 0
        let created = attributes[.creationDate] as? Date
        let modified = attributes[.modificationDate] as? Date
        let posixPermissions = attributes[.posixPermissions] as? Int
        let owner = attributes[.ownerAccountName] as? String
        let group = attributes[.groupOwnerAccountName] as? String

        return FileInfo(
            name: url.lastPathComponent,
            path: url.path,
            size: size,
            isFile: !isDirectory,
            isDirectory: isDirectory,
            created: created,
            modified: modified,
            accessed: nil,  // Not available via FileManager
            permissions: posixPermissions.map { formatPermissions($0) },
            owner: owner,
            group: group
        )
    }

    /// Format Unix permissions as string (e.g., "rwxr-xr-x")
    private func formatPermissions(_ mode: Int) -> String {
        let chars = ["---", "--x", "-w-", "-wx", "r--", "r-x", "rw-", "rwx"]
        let owner = (mode >> 6) & 0o7
        let group = (mode >> 3) & 0o7
        let other = mode & 0o7
        return chars[owner] + chars[group] + chars[other]
    }

    /// List directory with optional pattern matching
    public func list(directory: String, pattern: String? = nil, recursive: Bool = false) async throws -> [FileInfo] {
        guard fileManager.fileExists(atPath: directory) else {
            throw FileSystemError.directoryNotFound(directory)
        }

        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else {
            throw FileSystemError.directoryNotFound(directory)
        }

        var results: [FileInfo] = []
        let directoryURL = AROWorkingDirectory.url(directory)

        if recursive {
            let enumerator = fileManager.enumerator(
                at: directoryURL,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey],
                options: []
            )

            while let url = enumerator?.nextObject() as? URL {
                if let info = try? await statURL(url), matchesPattern(info.name, pattern: pattern) {
                    results.append(info)
                }
            }
        } else {
            let contents = try fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey])

            for url in contents {
                if let info = try? await statURL(url), matchesPattern(info.name, pattern: pattern) {
                    results.append(info)
                }
            }
        }

        // Sort by path for deterministic order across platforms
        return results.sorted { $0.path < $1.path }
    }


    /// ARO-0051: Streaming variant of list() — yields entries one at a time without
    /// loading the full tree into memory. O(1) peak memory regardless of tree size.
    ///
    /// Uses a **pull-based** `AsyncThrowingStream(unfolding:)` so the closure is
    /// invoked exactly once per consumer `next()` call. No producer Task, no
    /// unbounded buffer, no NSObject accumulation (autorelease-pooled per pull
    /// on Darwin via `LazyDirectoryList`). Fixes issue #198.
    public func listStream(directory: String, pattern: String? = nil, recursive: Bool = false) throws -> AROStream<[String: any Sendable]> {
        guard fileManager.fileExists(atPath: directory) else {
            throw FileSystemError.directoryNotFound(directory)
        }
        let directoryURL = AROWorkingDirectory.url(directory)

        if recursive {
            // Recursive streaming: reuse LazyDirectoryList (same iterator used by
            // the compiled-mode path), which wraps each pull in an autoreleasepool
            // on Darwin and produces the same entry dict shape as
            // FileInfo.toDictionary().
            return AROStream {
                guard let enumerator = FileManager.default.enumerator(
                    at: directoryURL,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey,
                                                  .creationDateKey, .contentModificationDateKey],
                    options: []
                ) else {
                    return AsyncThrowingStream { continuation in continuation.finish() }
                }
                let lazyList = LazyDirectoryList(enumerator: enumerator, pattern: pattern)
                return AsyncThrowingStream { () async throws -> [String: any Sendable]? in
                    // Pull one entry on demand. O(1) memory per step.
                    lazyList.next()
                }
            }
        }

        // Non-recursive: single directory level. Still pull-based so the async
        // for-each loop doesn't buffer the full level-1 stat results.
        return AROStream { [self] in
            let sortedURLs: [URL]
            do {
                sortedURLs = try self.fileManager.contentsOfDirectory(
                    at: directoryURL,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey,
                                                  .creationDateKey, .contentModificationDateKey]
                ).sorted(by: { $0.path < $1.path })
            } catch {
                return AsyncThrowingStream { continuation in
                    continuation.finish(throwing: error)
                }
            }
            let cursor = URLCursor(urls: sortedURLs)
            return AsyncThrowingStream { [self] () async throws -> [String: any Sendable]? in
                while let url = cursor.next() {
                    if let info = try? await self.statURL(url),
                       self.matchesPattern(info.name, pattern: pattern) {
                        return info.toDictionary()
                    }
                }
                return nil
            }
        }
    }

    /// Get stats from URL
    private func statURL(_ url: URL) async throws -> FileInfo {
        let resourceValues = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey])

        let isDirectory = resourceValues.isDirectory ?? false
        let size = resourceValues.fileSize ?? 0
        let created = resourceValues.creationDate
        let modified = resourceValues.contentModificationDate

        return FileInfo(
            name: url.lastPathComponent,
            path: url.path,
            size: size,
            isFile: !isDirectory,
            isDirectory: isDirectory,
            created: created,
            modified: modified,
            accessed: nil,
            permissions: nil
        )
    }

    /// Check if a directory entry's name matches the glob (ARO-0036 §6.2).
    /// fnmatch(3) semantics, case-sensitive — see `GlobMatcher`.
    private func matchesPattern(_ name: String, pattern: String?) -> Bool {
        GlobMatcher.matches(name, pattern: pattern)
    }

    /// Check if path exists and return type
    public func existsWithType(path: String) -> (exists: Bool, isDirectory: Bool) {
        var isDir: ObjCBool = false
        let exists = fileManager.fileExists(atPath: path, isDirectory: &isDir)
        return (exists, isDir.boolValue)
    }

    /// Copy file or directory
    public func copy(source: String, destination: String) async throws {
        guard fileManager.fileExists(atPath: source) else {
            throw FileSystemError.fileNotFound(source)
        }

        // Create destination parent directory if needed
        let destURL = AROWorkingDirectory.url(destination)
        let destDir = destURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: destDir.path) {
            try fileManager.createDirectory(at: destDir, withIntermediateDirectories: true)
        }

        // Remove destination if exists
        if fileManager.fileExists(atPath: destination) {
            try fileManager.removeItem(atPath: destination)
        }

        do {
            try fileManager.copyItem(atPath: source, toPath: destination)
        } catch {
            throw FileSystemError.copyError(source, destination, error.localizedDescription)
        }
    }

    /// Move file or directory
    public func move(source: String, destination: String) async throws {
        guard fileManager.fileExists(atPath: source) else {
            throw FileSystemError.fileNotFound(source)
        }

        // Create destination parent directory if needed
        let destURL = AROWorkingDirectory.url(destination)
        let destDir = destURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: destDir.path) {
            try fileManager.createDirectory(at: destDir, withIntermediateDirectories: true)
        }

        // Remove destination if exists
        if fileManager.fileExists(atPath: destination) {
            try fileManager.removeItem(atPath: destination)
        }

        do {
            try fileManager.moveItem(atPath: source, toPath: destination)
            eventBus.publish(FileRenamedEvent(oldPath: source, newPath: destination))
        } catch {
            throw FileSystemError.moveError(source, destination, error.localizedDescription)
        }
    }

    // MARK: - FileMonitorService

    // MARK: - Thread-safe helpers

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func getMonitor(_ path: String) -> FileMonitor? {
        withLock { monitors[path] }
    }

    private func setMonitor(_ path: String, monitor: FileMonitor?) {
        withLock { monitors[path] = monitor }
    }

    private func removeMonitor(_ path: String) -> FileMonitor? {
        withLock { monitors.removeValue(forKey: path) }
    }

    private func getAllMonitors() -> [String: FileMonitor] {
        withLock { monitors }
    }

    private func clearMonitors() {
        withLock { monitors.removeAll() }
    }

    public func watch(path: String) async throws {
        let url = AROWorkingDirectory.url(path)

        guard fileManager.fileExists(atPath: path) else {
            throw FileSystemError.pathNotFound(path)
        }

        // Check if already watching
        if getMonitor(path) != nil {
            return
        }

        // Create file monitor
        let monitor = try FileMonitor(directory: url)
        setMonitor(path, monitor: monitor)

        // FileMonitor's events only nominate paths; the coalescer reports
        // each changed path once, from the file system's state, so one Write
        // is one event naming the real file — the same rule the compiled
        // binary's watchers follow (GitLab #914). Seeded before the monitor
        // starts, so a pre-existing file's first edit is a modification.
        let coalescer = FileEventCoalescer { [eventBus] change, changedPath in
            Self.publish(change, at: changedPath, on: eventBus)
        }
        coalescer.seed(directory: url.path)

        // Start watching and process events in a task
        try monitor.start()

        // Start async task to handle file events
        Task {
            for await event in monitor.stream {
                Self.nominate(event, into: coalescer)
            }
        }

        eventBus.publish(FileWatchStartedEvent(path: path))
    }

    public func unwatch(path: String) async throws {
        if let monitor = removeMonitor(path) {
            monitor.stop()
            eventBus.publish(FileWatchStoppedEvent(path: path))
        }
    }

    /// Stop all file monitors
    public func unwatchAll() {
        let currentMonitors = getAllMonitors()

        for (path, monitor) in currentMonitors {
            monitor.stop()
            eventBus.publish(FileWatchStoppedEvent(path: path))
        }
        clearMonitors()
    }

    // MARK: - Private

    /// A raw FileMonitor event names a path; which of the three it was is
    /// decided by the coalescer, not by the library's guess (GitLab #914).
    private static func nominate(_ event: FileChangeEvent, into coalescer: FileEventCoalescer) {
        switch event {
        case .added(let url), .changed(let url), .deleted(let url):
            coalescer.note(url.path)
        }
    }

    /// Publish one settled change: the typed event the interpreter's handlers
    /// subscribe to, then the domain event `{ path, kind }`.
    private static func publish(_ change: FileWatchChange, at path: String, on eventBus: EventBus) {
        switch change {
        case .created:  eventBus.publish(FileCreatedEvent(path: path))
        case .modified: eventBus.publish(FileModifiedEvent(path: path))
        case .deleted:  eventBus.publish(FileDeletedEvent(path: path))
        }
        eventBus.publish(DomainEvent(
            eventType: change.domainEventType,
            payload: ["path": path, "kind": change.kind]
        ))
    }
}

#else
// Windows implementation without FileMonitor

/// File System Service implementation for Windows
///
/// Provides file I/O operations without file monitoring capabilities.
/// File watching is not available on Windows.
public final class AROFileSystemService: FileSystemService, @unchecked Sendable {
    // MARK: - Properties

    private let eventBus: EventBus
    private let fileManager = FileManager.default

    // MARK: - Initialization

    public init(eventBus: EventBus = .shared) {
        self.eventBus = eventBus
    }

    // MARK: - FileSystemService

    public func read(path: String) async throws -> String {
        let url = AROWorkingDirectory.url(path)

        guard fileManager.fileExists(atPath: path) else {
            throw FileSystemError.fileNotFound(path)
        }

        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            // Binary file: read as raw bytes and format as hex dump
            do {
                let data = try Data(contentsOf: url)
                return hexDump(data)
            } catch {
                throw FileSystemError.readError(path, error.localizedDescription)
            }
        }
    }

    public func write(path: String, content: String) async throws {
        let url = AROWorkingDirectory.url(path)

        // Create directory if needed
        let directory = url.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            eventBus.publish(FileWrittenEvent(path: path))
        } catch {
            throw FileSystemError.writeError(path, error.localizedDescription)
        }
    }

    public func exists(path: String) -> Bool {
        fileManager.fileExists(atPath: path)
    }

    // MARK: - Extended File Operations

    /// Read file as Data
    public func readData(path: String) async throws -> Data {
        let url = AROWorkingDirectory.url(path)

        guard fileManager.fileExists(atPath: path) else {
            throw FileSystemError.fileNotFound(path)
        }

        do {
            return try Data(contentsOf: url)
        } catch {
            throw FileSystemError.readError(path, error.localizedDescription)
        }
    }

    // MARK: - Streaming File Reads (ARO-0051)

    /// Read file as a stream of chunks
    ///
    /// Memory-efficient for large files - processes data in chunks without loading entire file.
    /// - Parameters:
    ///   - path: Path to the file
    ///   - chunkSize: Size of each chunk in bytes (default: 64KB)
    /// - Returns: Stream of Data chunks
    public func readChunks(path: String, chunkSize: Int = 65536) -> AROStream<Data> {
        AROStream {
            AsyncThrowingStream { continuation in
                Task {
                    do {
                        let url = AROWorkingDirectory.url(path)
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }

                        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
                            continuation.yield(chunk)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: FileSystemError.readError(path, error.localizedDescription))
                    }
                }
            }
        }
    }

    /// Read file as a stream of lines
    ///
    /// Memory-efficient for large text files - yields one line at a time.
    /// - Parameter path: Path to the file
    /// - Returns: Stream of String lines
    public func readLines(path: String) -> AROStream<String> {
        AROStream {
            AsyncThrowingStream { continuation in
                Task {
                    do {
                        let url = AROWorkingDirectory.url(path)
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }

                        var buffer = Data()
                        let chunkSize = 65536
                        let newline = UInt8(ascii: "\n")

                        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
                            buffer.append(chunk)

                            // Extract complete lines from buffer
                            while let newlineIndex = buffer.firstIndex(of: newline) {
                                let lineData = buffer[..<newlineIndex]
                                buffer = Data(buffer[(newlineIndex + 1)...])

                                if let line = String(data: Data(lineData), encoding: .utf8) {
                                    // Remove trailing \r for Windows line endings
                                    let trimmed = line.hasSuffix("\r") ? String(line.dropLast()) : line
                                    continuation.yield(trimmed)
                                }
                            }
                        }

                        // Yield any remaining content without trailing newline
                        if !buffer.isEmpty, let line = String(data: buffer, encoding: .utf8) {
                            continuation.yield(line)
                        }

                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: FileSystemError.readError(path, error.localizedDescription))
                    }
                }
            }
        }
    }

    /// Read CSV file as a stream of rows
    ///
    /// Memory-efficient for large CSV files - yields one row at a time.
    /// - Parameters:
    ///   - path: Path to the CSV file
    ///   - config: CSV parser configuration
    ///   - chunkSize: Read chunk size (default: 64KB)
    /// - Returns: Stream of dictionary rows
    public func readCSVStream(
        path: String,
        config: CSVStreamParser.Config = .init(),
        chunkSize: Int = 65536
    ) -> AROStream<[String: any Sendable]> {
        AROStream.fromCSV(path: path, config: config, chunkSize: chunkSize)
    }

    /// Determine if file should be streamed based on size
    ///
    /// Uses heuristics to decide if streaming is appropriate.
    /// - Parameter path: Path to the file
    /// - Returns: True if file should be streamed
    public func shouldStream(path: String) -> Bool {
        do {
            let attributes = try fileManager.attributesOfItem(atPath: path)
            if let size = attributes[.size] as? Int {
                return StreamingHeuristics.shouldStream(fileSize: size)
            }
        } catch {
            // Default to eager loading if we can't determine size
            return false
        }
        return false
    }

    /// Read file, automatically choosing streaming or eager based on size
    ///
    /// - Parameter path: Path to the file
    /// - Returns: AROValue that is lazy (stream) for large files, eager for small files
    public func readAuto(path: String) async throws -> AROValue<String> {
        if shouldStream(path: path) {
            // Large file - return lazy stream of lines joined
            // Note: For very large files, callers should use readLines() directly
            return .lazy(readLines(path: path))
        } else {
            // Small file - eager load
            let content = try await read(path: path)
            return .eager([content])
        }
    }

    // MARK: - File Write Operations

    /// Write Data to file
    public func writeData(path: String, data: Data) async throws {
        let url = AROWorkingDirectory.url(path)

        // Create directory if needed
        let directory = url.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        do {
            try data.write(to: url)
            eventBus.publish(FileWrittenEvent(path: path))
        } catch {
            throw FileSystemError.writeError(path, error.localizedDescription)
        }
    }

    /// Append to file
    public func append(path: String, content: String) async throws {
        let url = AROWorkingDirectory.url(path)

        if fileManager.fileExists(atPath: path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }

            handle.seekToEndOfFile()
            if let data = content.data(using: .utf8) {
                handle.write(data)
            }
        } else {
            try await write(path: path, content: content)
        }
    }

    /// Set POSIX permissions (ARO-0036 §10, GitLab #861).
    ///
    /// Windows has no POSIX mode. Rather than pretend, this reports that the
    /// platform cannot honour the request — a chmod that silently did nothing
    /// would leave a program believing it had made a file executable.
    public func setPermissions(path: String, mode: FileMode) async throws -> FileMode? {
        throw FileSystemError.writeError(
            path, "setting POSIX permissions is not supported on Windows")
    }

    /// Delete file
    public func delete(path: String) async throws {
        guard fileManager.fileExists(atPath: path) else {
            throw FileSystemError.fileNotFound(path)
        }

        do {
            try fileManager.removeItem(atPath: path)
            eventBus.publish(FileDeletedEvent(path: path))
        } catch {
            throw FileSystemError.deleteError(path, error.localizedDescription)
        }
    }

    /// List directory contents
    public func list(directory: String) async throws -> [String] {
        guard fileManager.fileExists(atPath: directory) else {
            throw FileSystemError.directoryNotFound(directory)
        }

        do {
            return try fileManager.contentsOfDirectory(atPath: directory)
        } catch {
            throw FileSystemError.listError(directory, error.localizedDescription)
        }
    }

    /// Create directory
    public func createDirectory(path: String) async throws {
        do {
            try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: nil)
        } catch {
            throw FileSystemError.createDirectoryError(path, error.localizedDescription)
        }
    }

    /// Touch a file (create or update modification time)
    public func touch(path: String) async throws {
        let url = AROWorkingDirectory.url(path)

        // Create parent directory if needed
        let parentDir = url.deletingLastPathComponent().path
        if !fileManager.fileExists(atPath: parentDir) {
            try fileManager.createDirectory(atPath: parentDir, withIntermediateDirectories: true, attributes: nil)
        }

        // `url`, not `path`: the parent directory above was created relative
        // to the working directory and these two were not, so a relative path
        // under a non-default working directory made the parent in one place
        // and the file in another (GitLab #861).
        if fileManager.fileExists(atPath: url.path) {
            // Update modification time
            try fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        } else {
            // Create empty file
            fileManager.createFile(atPath: url.path, contents: nil, attributes: nil)
        }
    }

    // MARK: - ARO-0036: Extended File Operations

    /// Get file or directory stats
    public func stat(path: String) async throws -> FileInfo {
        guard fileManager.fileExists(atPath: path) else {
            throw FileSystemError.fileNotFound(path)
        }

        let url = AROWorkingDirectory.url(path)
        let attributes = try fileManager.attributesOfItem(atPath: path)

        let fileType = attributes[.type] as? FileAttributeType
        let isDirectory = fileType == .typeDirectory
        let size = (attributes[.size] as? Int) ?? 0
        let created = attributes[.creationDate] as? Date
        let modified = attributes[.modificationDate] as? Date

        return FileInfo(
            name: url.lastPathComponent,
            path: url.path,
            size: size,
            isFile: !isDirectory,
            isDirectory: isDirectory,
            created: created,
            modified: modified,
            accessed: nil,
            permissions: nil,  // POSIX permissions not applicable on Windows
            owner: nil,        // Owner info not applicable on Windows
            group: nil
        )
    }

    /// List directory with optional pattern matching
    public func list(directory: String, pattern: String? = nil, recursive: Bool = false) async throws -> [FileInfo] {
        guard fileManager.fileExists(atPath: directory) else {
            throw FileSystemError.directoryNotFound(directory)
        }

        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else {
            throw FileSystemError.directoryNotFound(directory)
        }

        var results: [FileInfo] = []
        let directoryURL = AROWorkingDirectory.url(directory)

        if recursive {
            let enumerator = fileManager.enumerator(
                at: directoryURL,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey],
                options: []
            )

            while let url = enumerator?.nextObject() as? URL {
                if let info = try? await statURL(url), matchesPattern(info.name, pattern: pattern) {
                    results.append(info)
                }
            }
        } else {
            let contents = try fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey])

            for url in contents {
                if let info = try? await statURL(url), matchesPattern(info.name, pattern: pattern) {
                    results.append(info)
                }
            }
        }

        // Sort by path for deterministic order across platforms
        return results.sorted { $0.path < $1.path }
    }


    /// ARO-0051: Streaming variant of list() — yields entries one at a time without
    /// loading the full tree into memory. O(1) peak memory regardless of tree size.
    ///
    /// Uses a **pull-based** `AsyncThrowingStream(unfolding:)` so the closure is
    /// invoked exactly once per consumer `next()` call. No producer Task, no
    /// unbounded buffer, no NSObject accumulation (autorelease-pooled per pull
    /// on Darwin via `LazyDirectoryList`). Fixes issue #198.
    public func listStream(directory: String, pattern: String? = nil, recursive: Bool = false) throws -> AROStream<[String: any Sendable]> {
        guard fileManager.fileExists(atPath: directory) else {
            throw FileSystemError.directoryNotFound(directory)
        }
        let directoryURL = AROWorkingDirectory.url(directory)

        if recursive {
            // Recursive streaming: reuse LazyDirectoryList (same iterator used by
            // the compiled-mode path), which wraps each pull in an autoreleasepool
            // on Darwin and produces the same entry dict shape as
            // FileInfo.toDictionary().
            return AROStream {
                guard let enumerator = FileManager.default.enumerator(
                    at: directoryURL,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey,
                                                  .creationDateKey, .contentModificationDateKey],
                    options: []
                ) else {
                    return AsyncThrowingStream { continuation in continuation.finish() }
                }
                let lazyList = LazyDirectoryList(enumerator: enumerator, pattern: pattern)
                return AsyncThrowingStream { () async throws -> [String: any Sendable]? in
                    // Pull one entry on demand. O(1) memory per step.
                    lazyList.next()
                }
            }
        }

        // Non-recursive: single directory level. Still pull-based so the async
        // for-each loop doesn't buffer the full level-1 stat results.
        return AROStream { [self] in
            let sortedURLs: [URL]
            do {
                sortedURLs = try self.fileManager.contentsOfDirectory(
                    at: directoryURL,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey,
                                                  .creationDateKey, .contentModificationDateKey]
                ).sorted(by: { $0.path < $1.path })
            } catch {
                return AsyncThrowingStream { continuation in
                    continuation.finish(throwing: error)
                }
            }
            let cursor = URLCursor(urls: sortedURLs)
            return AsyncThrowingStream { [self] () async throws -> [String: any Sendable]? in
                while let url = cursor.next() {
                    if let info = try? await self.statURL(url),
                       self.matchesPattern(info.name, pattern: pattern) {
                        return info.toDictionary()
                    }
                }
                return nil
            }
        }
    }

    /// Get stats from URL
    private func statURL(_ url: URL) async throws -> FileInfo {
        let resourceValues = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey])

        let isDirectory = resourceValues.isDirectory ?? false
        let size = resourceValues.fileSize ?? 0
        let created = resourceValues.creationDate
        let modified = resourceValues.contentModificationDate

        return FileInfo(
            name: url.lastPathComponent,
            path: url.path,
            size: size,
            isFile: !isDirectory,
            isDirectory: isDirectory,
            created: created,
            modified: modified,
            accessed: nil,
            permissions: nil
        )
    }

    /// Check if a directory entry's name matches the glob (ARO-0036 §6.2).
    /// fnmatch(3) semantics, case-sensitive — see `GlobMatcher`.
    private func matchesPattern(_ name: String, pattern: String?) -> Bool {
        GlobMatcher.matches(name, pattern: pattern)
    }

    /// Check if path exists and return type
    public func existsWithType(path: String) -> (exists: Bool, isDirectory: Bool) {
        var isDir: ObjCBool = false
        let exists = fileManager.fileExists(atPath: path, isDirectory: &isDir)
        return (exists, isDir.boolValue)
    }

    /// Copy file or directory
    public func copy(source: String, destination: String) async throws {
        guard fileManager.fileExists(atPath: source) else {
            throw FileSystemError.fileNotFound(source)
        }

        // Create destination parent directory if needed
        let destURL = AROWorkingDirectory.url(destination)
        let destDir = destURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: destDir.path) {
            try fileManager.createDirectory(at: destDir, withIntermediateDirectories: true)
        }

        // Remove destination if exists
        if fileManager.fileExists(atPath: destination) {
            try fileManager.removeItem(atPath: destination)
        }

        do {
            try fileManager.copyItem(atPath: source, toPath: destination)
        } catch {
            throw FileSystemError.copyError(source, destination, error.localizedDescription)
        }
    }

    /// Move file or directory
    public func move(source: String, destination: String) async throws {
        guard fileManager.fileExists(atPath: source) else {
            throw FileSystemError.fileNotFound(source)
        }

        // Create destination parent directory if needed
        let destURL = AROWorkingDirectory.url(destination)
        let destDir = destURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: destDir.path) {
            try fileManager.createDirectory(at: destDir, withIntermediateDirectories: true)
        }

        // Remove destination if exists
        if fileManager.fileExists(atPath: destination) {
            try fileManager.removeItem(atPath: destination)
        }

        do {
            try fileManager.moveItem(atPath: source, toPath: destination)
            eventBus.publish(FileRenamedEvent(oldPath: source, newPath: destination))
        } catch {
            throw FileSystemError.moveError(source, destination, error.localizedDescription)
        }
    }
}

#endif  // os(Windows)
