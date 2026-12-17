import Errand
import Foundation

/// A ``WorkClock`` that only moves when you tell it to.
///
/// ```swift
/// let clock = ManualClock()
/// clock.advance(by: .seconds(30))
/// ```
public final class ManualClock: WorkClock, @unchecked Sendable {
    // @unchecked: every access to `current` goes through `lock`.
    private let lock = NSLock()
    private var current: Date

    /// Creates a clock that starts at `now`.
    public init(now: Date = Date(timeIntervalSinceReferenceDate: 800_000_000)) {
        self.current = now
    }

    public var now: Date {
        lock.withLock { current }
    }

    /// Moves the clock forward by `duration`. Negative durations move it back.
    public func advance(by duration: Duration) {
        let (seconds, attoseconds) = duration.components
        let interval = Double(seconds) + Double(attoseconds) * 1e-18
        lock.withLock { current.addTimeInterval(interval) }
    }

    /// Sets the clock to `date`.
    public func set(to date: Date) {
        lock.withLock { current = date }
    }
}
