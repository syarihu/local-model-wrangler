import Foundation

/// Generic wrapper that protects a single value with an `NSLock`. Adopts
/// `@unchecked Sendable` so it can behave as `@Sendable`, routing every
/// mutation through the internal lock to guarantee effective thread safety.
///
/// If several similar thin wrappers (`ByteCounter`, `RawDataBuffer`,
/// `SandboxProbeCache`, etc.) exist, a lock-ordering mistake or deadlock
/// introduced in one of them won't be caught by the others. Consolidating
/// into one type narrows the `@unchecked Sendable` review surface to a single
/// place.
///
/// **`Value: Sendable` constraint**: the lock only excludes concurrent access
/// to the held `storedValue`; if the copy returned by the `value` getter is a
/// reference type, it could be freely mutated outside the lock. The `Sendable`
/// constraint admits only value types or `Sendable`-conforming reference
/// types, structurally preserving the soundness of unchecked Sendable.
///
/// `OSAllocatedUnfairLock<T>` is also available on Swift 5.10+, but for now we
/// roll our own on top of NSLock to keep macOS 13 as the base support target.
public final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: Value

    public init(_ initial: Value) {
        storedValue = initial
    }

    /// Returns the current value. Assumes `Value` is a value type / immutable reference.
    public var value: Value {
        lock.lock(); defer { lock.unlock() }
        return storedValue
    }

    /// Overwrites the value.
    public func set(_ newValue: Value) {
        lock.lock(); defer { lock.unlock() }
        storedValue = newValue
    }

    /// Atomic transition that reads the current value and conditionally updates
    /// it, expressing a read-modify-write (e.g. `bumpAndGet`) within a single
    /// lock acquisition. Returns the updated value. The lock is reliably
    /// released even if `transform` throws (via `defer`).
    @discardableResult
    public func mutate<Result>(_ transform: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock(); defer { lock.unlock() }
        return try transform(&storedValue)
    }
}
