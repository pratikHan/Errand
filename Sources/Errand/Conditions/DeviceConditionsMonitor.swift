import Foundation

/// Reports the device conditions that work ``Constraints`` are checked against.
///
/// Errand reads ``current`` before starting each piece of work, and listens to ``updates()``
/// to stop running work whose constraints stop being met. Use ``SystemConditionsMonitor`` on a device,
/// or `SimulatedConditions` (in `ErrandTesting`) in tests.
public protocol DeviceConditionsMonitor: Sendable {
    /// The conditions right now.
    var current: DeviceConditions { get }

    /// A stream that yields the conditions each time they change. Each call returns a new stream.
    func updates() -> AsyncStream<DeviceConditions>
}

/// Sends condition changes to any number of streams.
package final class ConditionsBroadcaster: @unchecked Sendable {
    // @unchecked: `continuations` is only accessed under `lock`.
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<DeviceConditions>.Continuation] = [:]

    package init() {}

    /// A new stream of the conditions sent after this call.
    package func stream() -> AsyncStream<DeviceConditions> {
        let (stream, continuation) = AsyncStream.makeStream(of: DeviceConditions.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) }
        }
        lock.withLock { continuations[id] = continuation }
        return stream
    }

    /// Sends `conditions` to every open stream.
    package func send(_ conditions: DeviceConditions) {
        for continuation in lock.withLock({ Array(continuations.values) }) {
            continuation.yield(conditions)
        }
    }

    deinit {
        for continuation in continuations.values {
            continuation.finish()
        }
    }
}
