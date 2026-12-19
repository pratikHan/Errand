import Foundation

/// The source of the current time for Errand.
///
/// Inject a controllable clock in tests (see `ManualClock` in `ErrandTesting`) to make
/// timestamps, backoff dates and waits deterministic.
public protocol WorkClock: Sendable {
    /// The current time.
    var now: Date { get }

    /// Suspends until the clock reaches `deadline`.
    ///
    /// - Throws: `CancellationError` if the task is cancelled first.
    func sleep(until deadline: Date) async throws
}

extension WorkClock {
    /// Sleeps for the time left until `deadline`, measured on the wall clock.
    public func sleep(until deadline: Date) async throws {
        let interval = deadline.timeIntervalSince(now)
        if interval > 0 {
            try await Task.sleep(for: .seconds(interval))
        } else {
            try Task.checkCancellation()
        }
    }
}

/// The real wall clock.
public struct SystemWorkClock: WorkClock {
    /// Creates a system clock.
    public init() {}

    public var now: Date { Date() }
}
