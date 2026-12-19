import Foundation

/// Sends values to any number of `AsyncStream`s. Each stream keeps only the newest value it hasn't read.
package final class Broadcaster<Value: Sendable>: @unchecked Sendable {
    // @unchecked: `continuations` is only accessed under `lock`.
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]
    private var isFinished = false

    package init() {}

    /// A new stream of the values sent after this call. It ends at once if ``finish()`` was called.
    package func stream() -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream.makeStream(of: Value.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) }
        }
        let finished = lock.withLock {
            if !isFinished { continuations[id] = continuation }
            return isFinished
        }
        if finished { continuation.finish() }
        return stream
    }

    /// Ends every stream, now and in future. Later values are dropped.
    package func finish() {
        let ending: [AsyncStream<Value>.Continuation] = lock.withLock {
            isFinished = true
            defer { continuations.removeAll() }
            return Array(continuations.values)
        }
        for continuation in ending {
            continuation.finish()
        }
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
