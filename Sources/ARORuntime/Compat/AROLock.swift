//  AROLock.swift
//  ARORuntime — static-linking compatibility layer
//
//  Pure-Swift, Foundation-free synchronization primitives used to remove the
//  `NSLock` / `NSRecursiveLock` dependency from the runtime. `NSLock` lives in
//  full `Foundation` (not `FoundationEssentials`), which on Linux is dynamic-only
//  and pulls in ICU/libcurl/libxml — the blockers to statically linking
//  `libARORuntime.a`. These wrappers are backed directly by `pthread` from the
//  platform C library, so files that only needed Foundation for locking can move
//  to `FoundationEssentials`.
//
//  API surface intentionally mirrors `NSLock` (`lock()`, `unlock()`, `withLock`,
//  `name`) so the migration is a mechanical type-name swap.

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#elseif canImport(WinSDK)
import WinSDK
#endif

/// A non-recursive mutual-exclusion lock backed by `pthread_mutex`.
/// Drop-in replacement for `NSLock`.
public final class AROLock: @unchecked Sendable {
    private let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)

    /// Optional debugging name, mirroring `NSLock.name`.
    public var name: String?

    public init() {
        pthread_mutex_init(mutex, nil)
    }

    deinit {
        pthread_mutex_destroy(mutex)
        mutex.deallocate()
    }

    public func lock() {
        pthread_mutex_lock(mutex)
    }

    public func unlock() {
        pthread_mutex_unlock(mutex)
    }

    /// Attempt to acquire the lock without blocking. Returns `true` on success.
    public func `try`() -> Bool {
        pthread_mutex_trylock(mutex) == 0
    }

    /// Run `body` while holding the lock, releasing it on every exit path.
    @discardableResult
    public func withLock<R>(_ body: () throws -> R) rethrows -> R {
        lock()
        defer { unlock() }
        return try body()
    }
}

/// A recursive mutual-exclusion lock backed by `pthread_mutex` with the
/// `PTHREAD_MUTEX_RECURSIVE` attribute. Drop-in replacement for `NSRecursiveLock`.
public final class ARORecursiveLock: @unchecked Sendable {
    private let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)

    public var name: String?

    public init() {
        var attr = pthread_mutexattr_t()
        pthread_mutexattr_init(&attr)
        pthread_mutexattr_settype(&attr, Int32(PTHREAD_MUTEX_RECURSIVE))
        pthread_mutex_init(mutex, &attr)
        pthread_mutexattr_destroy(&attr)
    }

    deinit {
        pthread_mutex_destroy(mutex)
        mutex.deallocate()
    }

    public func lock() {
        pthread_mutex_lock(mutex)
    }

    public func unlock() {
        pthread_mutex_unlock(mutex)
    }

    @discardableResult
    public func withLock<R>(_ body: () throws -> R) rethrows -> R {
        lock()
        defer { unlock() }
        return try body()
    }
}
