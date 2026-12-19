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
