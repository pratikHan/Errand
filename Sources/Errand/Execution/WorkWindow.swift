import Foundation

/// One window of execution time, such as a single background task.
///
/// ``close()`` is synchronous so an expiration handler can call it straight away; from then on
/// ``WorkExecutor`` starts no new work in the window. Work already running is stopped by
/// ``WorkExecutor/expire(_:)``.
package final class WorkWindow: @unchecked Sendable {
    // @unchecked: `closed` is only accessed under `lock`.
    private let lock = NSLock()
    private var closed = false

    package init() {}

    /// Whether the window has closed.
    package var isClosed: Bool {
        lock.withLock { closed }
    }

    /// Closes the window. Safe to call more than once.
    package func close() {
        lock.withLock { closed = true }
    }
}
