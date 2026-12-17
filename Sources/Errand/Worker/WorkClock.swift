import Foundation

/// The source of the current time for Errand.
///
/// Inject a controllable clock in tests (see `ManualClock` in `ErrandTesting`) to make
/// timestamps and backoff dates deterministic.
public protocol WorkClock: Sendable {
    /// The current time.
    var now: Date { get }
}

/// The real wall clock.
public struct SystemWorkClock: WorkClock {
    /// Creates a system clock.
    public init() {}

    public var now: Date { Date() }
}
