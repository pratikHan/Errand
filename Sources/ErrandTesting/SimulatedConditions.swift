import Errand
import Foundation

/// A ``DeviceConditionsMonitor`` whose conditions you set in tests.
///
/// ```swift
/// let conditions = SimulatedConditions()
/// let errand = try Errand(storeURL: url, workers: workers, backend: scheduler, conditions: conditions)
/// conditions.current.network = .metered   // Wi-Fi lost: unmetered-only work stops
/// ```
public final class SimulatedConditions: DeviceConditionsMonitor, @unchecked Sendable {
    // @unchecked: `conditions` is only accessed under `lock`.
    private let lock = NSLock()
    private var conditions: DeviceConditions
    private let broadcaster = Broadcaster<DeviceConditions>()

    /// Creates simulated conditions. The default is an ideal device: unmetered network, charging, nothing low.
    public init(_ conditions: DeviceConditions = DeviceConditions()) {
        self.conditions = conditions
    }

    /// The conditions right now. Setting a different value notifies every ``updates()`` stream.
    public var current: DeviceConditions {
        get { lock.withLock { conditions } }
        set {
            let changed = lock.withLock {
                defer { conditions = newValue }
                return conditions != newValue
            }
            if changed { broadcaster.send(newValue) }
        }
    }

    public func updates() -> AsyncStream<DeviceConditions> {
        broadcaster.stream()
    }
}
