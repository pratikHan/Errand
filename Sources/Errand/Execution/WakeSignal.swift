import Foundation

/// Wakes a waiting loop. A wake sent while nobody waits is kept for the next ``wait()``,
/// and several wakes before the next wait count as one.
package final class WakeSignal: @unchecked Sendable {
    // @unchecked: `pending` and `waiters` are only accessed under `lock`.
    private let lock = NSLock()
    private var pending = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    package init() {}

    /// Wakes every waiter, or the next one if none is waiting.
    package func fire() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !self.waiters.isEmpty else {
                pending = true
                return []
            }
            defer { self.waiters.removeAll() }
            return Array(self.waiters.values)
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Suspends until ``fire()`` is called (or was called since the last wait), or the task is cancelled.
    package func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock {
                    if Task.isCancelled { return true }
                    if pending {
                        pending = false
                        return true
                    }
                    waiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            lock.withLock { waiters.removeValue(forKey: id) }?.resume()
        }
    }
}
