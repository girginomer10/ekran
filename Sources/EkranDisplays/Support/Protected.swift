import Foundation

/// A value guarded by a lock, readable and writable from any thread.
/// Never call out to other services (or anything that may take this lock) inside `read`/`write`.
final class Protected<Value> {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) {
        self.value = value
    }

    func read<T>(_ body: (Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(value)
    }

    @discardableResult
    func write<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }

    /// A copy of the current value.
    var snapshot: Value { read { $0 } }
}
