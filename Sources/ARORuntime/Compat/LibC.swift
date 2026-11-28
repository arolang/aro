// ============================================================
// LibC.swift
// ARORuntime — the few libc calls that differ between glibc and musl
// ============================================================
//
// The runtime calls a handful of libc functions module-qualified
// (`Glibc.close`, `Glibc.send`, …) because an unqualified `close` or
// `send` inside a type resolves to the type's own method. Under the Swift
// Static Linux SDK the C library is musl and the module is `Musl`, so
// every one of those failed to compile, as did `SOCK_STREAM.rawValue`:
// glibc declares `SOCK_STREAM` as a `__socket_type` enum, musl as a plain
// `Int32` macro (GitLab #606).
//
// These wrappers name the call once per C library.

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(Glibc) || canImport(Musl)

@inline(__always)
func libcClose(_ fd: Int32) -> Int32 {
    #if canImport(Glibc)
    Glibc.close(fd)
    #else
    Musl.close(fd)
    #endif
}

@inline(__always)
func libcSend(_ fd: Int32, _ buf: UnsafeRawPointer!, _ len: Int, _ flags: Int32) -> Int {
    #if canImport(Glibc)
    Glibc.send(fd, buf, len, flags)
    #else
    Musl.send(fd, buf, len, flags)
    #endif
}

@inline(__always)
func libcConnect(_ fd: Int32, _ addr: UnsafePointer<sockaddr>!, _ len: socklen_t) -> Int32 {
    #if canImport(Glibc)
    Glibc.connect(fd, addr, len)
    #else
    Musl.connect(fd, addr, len)
    #endif
}

@inline(__always)
func libcWrite(_ fd: Int32, _ buf: UnsafeRawPointer!, _ count: Int) -> Int {
    #if canImport(Glibc)
    Glibc.write(fd, buf, count)
    #else
    Musl.write(fd, buf, count)
    #endif
}

@inline(__always)
func libcFlushAll() {
    #if canImport(Glibc)
    Glibc.fflush(nil)
    #else
    Musl.fflush(nil)
    #endif
}

/// `SOCK_STREAM` as the `Int32` `socket(2)` takes, on either C library.
let libcSockStream: Int32 = {
    #if canImport(Glibc)
    Int32(SOCK_STREAM.rawValue)
    #else
    SOCK_STREAM
    #endif
}()

#endif
