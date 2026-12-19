import Foundation

/// Sends values to any number of `AsyncStream`s. Each stream keeps only the newest value it hasn't read.
package final class Broadcaster<Value: Sendable>: @unchecked Sendable {
    // @unchecked: `continuations` is only accessed under `lock`.
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]

    package init() {}

    /// A new stream of the values sent after this call.
    package func stream() -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream.makeStream(of: Value.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) }
        }
        lock.withLock { continuations[id] = continuation }
        return stream
    }

    /// Sends `value` to every open stream.
    package func send(_ value: Value) {
        for continuation in lock.withLock({ Array(continuations.values) }) {
            continuation.yield(value)
        }
    }

    deinit {
        for continuation in continuations.values {
            continuation.finish()
        }
    }
}
