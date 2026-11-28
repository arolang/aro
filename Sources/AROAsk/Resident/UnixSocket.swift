// ============================================================
// UnixSocket.swift
// AROAsk - a stream socket on a path, and newline-delimited JSON over it
// ============================================================
//
// Just enough POSIX for the resident model server (GitLab #936): one listening
// socket, one client at a time, one JSON object per line. No dependency: the
// CLI already links Foundation, and NIO for a single local socket would be a
// heavier thing to start than the work it serves.

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

enum UnixSocketError: Error, CustomStringConvertible {
    case pathTooLong(String)
    case system(String, Int32)
    case closed

    var description: String {
        switch self {
        case .pathTooLong(let p): return "socket path too long: \(p)"
        case .system(let call, let code): return "\(call) failed: \(String(cString: strerror(code)))"
        case .closed: return "connection closed"
        }
    }
}

enum UnixSocket {

    #if canImport(Darwin)
    private static let streamType = SOCK_STREAM
    #else
    private static let streamType = Int32(SOCK_STREAM.rawValue)
    #endif

    private static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < capacity else { throw UnixSocketError.pathTooLong(path) }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return addr
    }

    /// Bind and listen on `path`, replacing a stale socket file. The socket
    /// is readable and writable by its owner only.
    static func listen(path: String) throws -> Int32 {
        var addr = try address(path)
        unlink(path)
        let fd = socket(AF_UNIX, streamType, 0)
        guard fd >= 0 else { throw UnixSocketError.system("socket", errno) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let e = errno; close(fd); throw UnixSocketError.system("bind", e)
        }
        chmod(path, 0o600)
        guard Glibc_or_Darwin_listen(fd, 4) == 0 else {
            let e = errno; close(fd); throw UnixSocketError.system("listen", e)
        }
        return fd
    }

    /// Connect to `path`, or nil when nothing is listening there.
    static func connect(path: String) -> Int32? {
        guard FileManager.default.fileExists(atPath: path),
              var addr = try? address(path) else { return nil }
        let fd = socket(AF_UNIX, streamType, 0)
        guard fd >= 0 else { return nil }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Glibc_or_Darwin_connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ok == 0 else { close(fd); return nil }
        return fd
    }

    /// Wait up to `timeout` seconds for a connection; nil on timeout.
    static func accept(_ listener: Int32, timeout: TimeInterval) throws -> Int32? {
        var pfd = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        let ms = Int32(max(0, min(timeout, Double(Int32.max) / 1000)) * 1000)
        let ready = poll(&pfd, 1, ms)
        if ready == 0 { return nil }
        guard ready > 0 else {
            if errno == EINTR { return nil }
            throw UnixSocketError.system("poll", errno)
        }
        let fd = Glibc_or_Darwin_accept(listener, nil, nil)
        guard fd >= 0 else { throw UnixSocketError.system("accept", errno) }
        return fd
    }

    static func writeLine(_ fd: Int32, _ data: Data) throws {
        var payload = data
        payload.append(0x0A)
        try payload.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw UnixSocketError.system("write", errno)
                }
                offset += n
            }
        }
    }

    static func writeJSON<T: Encodable>(_ fd: Int32, _ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try writeLine(fd, try encoder.encode(value))
    }
}

/// Reads one newline-terminated line at a time from a socket.
final class SocketLineReader {
    private let fd: Int32
    private var buffer = Data()

    init(fd: Int32) { self.fd = fd }

    /// The next line without its newline, or nil at end of stream.
    func readLine() throws -> Data? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return Data(line)
            }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = read(fd, &chunk, chunk.count)
            if n == 0 { return buffer.isEmpty ? nil : { defer { buffer = Data() }; return buffer }() }
            if n < 0 {
                if errno == EINTR { continue }
                throw UnixSocketError.system("read", errno)
            }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}

// The global POSIX calls, named so they do not collide with the static
// methods above inside `UnixSocket`.
@inline(__always) private func Glibc_or_Darwin_listen(_ fd: Int32, _ backlog: Int32) -> Int32 {
    listen(fd, backlog)
}
@inline(__always) private func Glibc_or_Darwin_connect(
    _ fd: Int32, _ addr: UnsafePointer<sockaddr>, _ len: socklen_t) -> Int32 {
    connect(fd, addr, len)
}
@inline(__always) private func Glibc_or_Darwin_accept(
    _ fd: Int32, _ addr: UnsafeMutablePointer<sockaddr>?, _ len: UnsafeMutablePointer<socklen_t>?) -> Int32 {
    accept(fd, addr, len)
}
