import Errand
import Foundation

/// A ``WorkClock`` that only moves when you tell it to.
///
/// ```swift
/// let clock = ManualClock()
/// clock.advance(by: .seconds(30))
/// ```
public final class ManualClock: WorkClock, @unchecked Sendable {
    private struct Waiter {
        let deadline: Date
        let continuation: CheckedContinuation<Void, Never>
    }

    // @unchecked: every access to `current` and `waiters` goes through `lock`.
    private let lock = NSLock()
    private var current: Date
    private var waiters: [UUID: Waiter] = [:]

    /// Creates a clock that starts at `now`.
    public init(now: Date = Date(timeIntervalSinceReferenceDate: 800_000_000)) {
        self.current = now
    }

    public var now: Date {
        lock.withLock { current }
    }

    /// Moves the clock forward by `duration`. Negative durations move it back.
    public func advance(by duration: Duration) {
        update { $0.addTimeInterval(duration.timeInterval) }
    }

    /// Sets the clock to `date`.
    public func set(to date: Date) {
        update { $0 = date }
    }

    /// Suspends until the clock reaches `deadline`, or the calling task is cancelled.
    ///
    /// Returns straight away if the clock is already at or past `deadline`.
    public func wait(until deadline: Date) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock {
                    guard current < deadline, !Task.isCancelled else { return true }
                    waiters[id] = Waiter(deadline: deadline, continuation: continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            lock.withLock { waiters.removeValue(forKey: id) }?.continuation.resume()
        }
    }

    /// Suspends until the clock reaches `deadline`.
    ///
    /// - Throws: `CancellationError` if the task is cancelled first.
    public func sleep(until deadline: Date) async throws {
        await wait(until: deadline)
        try Task.checkCancellation()
    }

    private func update(_ change: (inout Date) -> Void) {
        let due = lock.withLock {
            change(&current)
            let due = waiters.filter { $0.value.deadline <= current }
            for id in due.keys { waiters[id] = nil }
            return due.values
        }
        for waiter in due { waiter.continuation.resume() }
    }
}
