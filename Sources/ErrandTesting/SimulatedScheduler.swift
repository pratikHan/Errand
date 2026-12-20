import Errand
import Foundation

/// A `SchedulerBackend` for tests that grants background windows when you ask it to.
///
/// It behaves like `BGTaskScheduler` where that matters for correctness:
/// - A window only starts for a pending request, not before its `earliestBeginDate`,
///   and only if the device meets the request's network and power needs.
/// - Starting a window consumes its request; the app must submit a new one.
/// - A window can expire, when its time runs out on the ``ManualClock`` or when you call
///   ``expireBackgroundTasks()``. Expiry calls the app's expiration handler.
/// - ``crash(_:)`` and ``forceQuit(_:)`` kill the app mid-run. A force-quit also drops pending requests.
///
/// ```swift
/// let clock = ManualClock()
/// let scheduler = SimulatedScheduler(clock: clock)
/// let errand = try Errand(storeURL: url, workers: workers, backend: scheduler, clock: clock)
/// errand.registerBackgroundTasks()
/// try await errand.enqueue(request)
///
/// let report = try await scheduler.runBackgroundTask(.refresh)    // a 30-second window
/// await scheduler.forceQuit(errand)                               // then relaunch with a new Errand
/// ```
public final class SimulatedScheduler: SchedulerBackend, @unchecked Sendable {
    /// What happened in a simulated window.
    public struct TaskReport: Sendable, Hashable {
        /// The kind of window.
        public let kind: BackgroundTaskKind
        /// Whether the window's time ran out, or it was expired early, before the app completed it.
        public let wasExpired: Bool
        /// How the window ended.
        public let completion: Completion

        /// Creates a report, for comparing with one a window returned.
        public init(kind: BackgroundTaskKind, wasExpired: Bool, completion: Completion) {
            self.kind = kind
            self.wasExpired = wasExpired
            self.completion = completion
        }
    }

    /// How a simulated window ended.
    public enum Completion: Sendable, Hashable {
        /// The app called `setTaskCompleted(success:)`.
        case completed(success: Bool)
        /// The app was killed before it completed the window.
        case terminated
    }

    // @unchecked: every mutable property is only accessed under `lock`.
    private let lock = NSLock()
    private let clock: ManualClock
    private var launchHandler: (@Sendable (any BackgroundTask) -> Void)?
    private var pending: [BackgroundTaskKind: BackgroundTaskRequest] = [:]
    private var active: [BackgroundTaskKind: SimulatedBackgroundTask] = [:]

    /// The simulated device's network and power. Pass it to `Errand` as its `conditions`,
    /// so job constraints and window requirements see the same device.
    public let conditions: SimulatedConditions

    /// Creates a scheduler whose windows are timed on `clock`.
    public init(clock: ManualClock, conditions: SimulatedConditions = SimulatedConditions()) {
        self.clock = clock
        self.conditions = conditions
    }

    /// How long a window of `kind` lasts by default: 30 seconds for refresh, unlimited for processing.
    public static func typicalDuration(of kind: BackgroundTaskKind) -> Duration? {
        switch kind {
        case .refresh: .seconds(30)
        case .processing: nil
        }
    }

    /// The device's network and power, checked against a request before its window starts.
    /// The same value as ``conditions``' `current`.
    public var deviceConditions: DeviceConditions {
        get { conditions.current }
        set { conditions.current = newValue }
    }

    /// Whether an app has registered its launch handler.
    public var isRegistered: Bool {
        lock.withLock { launchHandler != nil }
    }

    /// The requests waiting for a window, by kind.
    public var pendingRequests: [BackgroundTaskKind: BackgroundTaskRequest] {
        lock.withLock { pending }
    }

    // MARK: SchedulerBackend

    public func register(launchHandler: @escaping @Sendable (any BackgroundTask) -> Void) {
        lock.withLock { self.launchHandler = launchHandler }
    }

    public func submit(_ request: BackgroundTaskRequest) throws {
        lock.withLock { pending[request.kind] = request }
    }

    public func cancel(_ kind: BackgroundTaskKind) {
        lock.withLock { pending[kind] = nil }
    }

    // MARK: Simulation

    /// Grants a window of `kind` for its ``typicalDuration(of:)`` and waits until the app completes it.
    ///
    /// - Parameters:
    ///   - kind: The kind of window to grant. The app must have submitted a request for it.
    ///   - ignoringEarliestBeginDate: Start the window even if the request isn't due yet,
    ///     like the LLDB command that simulates a launch.
    /// - Throws: ``SimulatedSchedulerError`` if the system wouldn't start this window now.
    @discardableResult
    public func runBackgroundTask(
        _ kind: BackgroundTaskKind,
        ignoringEarliestBeginDate: Bool = false
    ) async throws(SimulatedSchedulerError) -> TaskReport {
        try await runBackgroundTask(kind, duration: Self.typicalDuration(of: kind), ignoringEarliestBeginDate: ignoringEarliestBeginDate)
    }

    /// Grants a window of `kind` and waits until the app completes it.
    ///
    /// - Parameters:
    ///   - kind: The kind of window to grant. The app must have submitted a request for it.
    ///   - duration: How long the window lasts on the ``ManualClock``, or `nil` for no limit.
    ///     When the clock reaches the end, the window expires.
    ///   - ignoringEarliestBeginDate: Start the window even if the request isn't due yet,
    ///     like the LLDB command that simulates a launch.
    /// - Throws: ``SimulatedSchedulerError`` if the system wouldn't start this window now.
    @discardableResult
    public func runBackgroundTask(
        _ kind: BackgroundTaskKind,
        duration: Duration?,
        ignoringEarliestBeginDate: Bool = false
    ) async throws(SimulatedSchedulerError) -> TaskReport {
        let (handler, task) = try startWindow(kind, ignoringEarliestBeginDate: ignoringEarliestBeginDate).get()
        // The window's time starts now, including whatever the launch handler itself takes.
        let deadline = duration.map { clock.now.addingTimeInterval($0.timeInterval) }
        handler(task)

        var watchdog: Task<Void, Never>?
        if let deadline {
            watchdog = Task { [clock] in
                await clock.wait(until: deadline)
                if !Task.isCancelled { task.expire() }
            }
        }
        let completion = await task.completion()
        watchdog?.cancel()
        lock.withLock {
            if active[kind] === task { active[kind] = nil }
        }
        return TaskReport(kind: kind, wasExpired: task.wasExpired, completion: completion)
    }

    /// Expires every running window now, as the system does when it needs the time back.
    public func expireBackgroundTasks() {
        for task in lock.withLock({ Array(active.values) }) {
            task.expire()
        }
    }

    /// Expires the running window of `kind` now, if there is one.
    public func expireBackgroundTask(_ kind: BackgroundTaskKind) {
        lock.withLock { active[kind] }?.expire()
    }

    /// Kills the app as a crash would. Running work stops without saving anything;
    /// pending requests survive. Relaunch by creating a new `Errand` with the same store.
    public func crash(_ errand: Errand) async {
        await kill(errand, droppingRequests: false)
    }

    /// Kills the app as a force-quit from the app switcher would. Like ``crash(_:)``,
    /// but the system also drops every pending request.
    public func forceQuit(_ errand: Errand) async {
        await kill(errand, droppingRequests: true)
    }

    // MARK: Private

    private func startWindow(
        _ kind: BackgroundTaskKind,
        ignoringEarliestBeginDate: Bool
    ) -> Result<(@Sendable (any BackgroundTask) -> Void, SimulatedBackgroundTask), SimulatedSchedulerError> {
        let now = clock.now
        let conditions = conditions.current
        return lock.withLock {
            guard let launchHandler else { return .failure(.notRegistered) }
            guard let request = pending[kind] else { return .failure(.noPendingRequest(kind)) }
            guard active[kind] == nil else { return .failure(.alreadyRunning(kind)) }
            if !ignoringEarliestBeginDate, let earliest = request.earliestBeginDate, earliest > now {
                return .failure(.tooEarly(earliestBeginDate: earliest))
            }
            if kind == .processing {
                if request.requiresNetworkConnectivity, conditions.network == .offline {
                    return .failure(.networkUnavailable)
                }
                if request.requiresExternalPower, !conditions.isCharging {
                    return .failure(.notCharging)
                }
            }
            let task = SimulatedBackgroundTask(kind: kind)
            pending[kind] = nil
            active[kind] = task
            return .success((launchHandler, task))
        }
    }

    private func kill(_ errand: Errand, droppingRequests: Bool) async {
        await errand.terminate()
        let tasks = lock.withLock {
            launchHandler = nil
            if droppingRequests { pending.removeAll() }
            let tasks = Array(active.values)
            active.removeAll()
            return tasks
        }
        for task in tasks {
            task.terminate()
        }
    }
}

/// Why ``SimulatedScheduler`` wouldn't start a window.
public enum SimulatedSchedulerError: Error, Sendable, Hashable {
    /// No app has registered a launch handler.
    case notRegistered
    /// The app hasn't submitted a request of this kind.
    case noPendingRequest(BackgroundTaskKind)
    /// A window of this kind is already running.
    case alreadyRunning(BackgroundTaskKind)
    /// The request isn't due until `earliestBeginDate`.
    case tooEarly(earliestBeginDate: Date)
    /// The request needs a network connection and the device is offline.
    case networkUnavailable
    /// The request needs external power and the device isn't charging.
    case notCharging
}

/// A granted window in ``SimulatedScheduler``.
final class SimulatedBackgroundTask: BackgroundTask, @unchecked Sendable {
    private enum State {
        case running
        case finished(SimulatedScheduler.Completion)
    }

    let kind: BackgroundTaskKind

    // @unchecked: every mutable property is only accessed under `lock`.
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var state = State.running
    private var expired = false
    private var waiters: [CheckedContinuation<SimulatedScheduler.Completion, Never>] = []

    init(kind: BackgroundTaskKind) {
        self.kind = kind
    }

    var expirationHandler: (@Sendable () -> Void)? {
        get { lock.withLock { handler } }
        set {
            // An expiry that came before the handler was set is delivered as soon as it is.
            let callNow = lock.withLock {
                handler = newValue
                return expired && isRunning
            }
            if callNow { newValue?() }
        }
    }

    var wasExpired: Bool {
        lock.withLock { expired }
    }

    func setTaskCompleted(success: Bool) {
        finish(.completed(success: success))
    }

    func expire() {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            guard isRunning, !expired else { return nil }
            expired = true
            return self.handler
        }
        handler?()
    }

    func terminate() {
        finish(.terminated)
    }

    func completion() async -> SimulatedScheduler.Completion {
        await withCheckedContinuation { continuation in
            let finished: SimulatedScheduler.Completion? = lock.withLock {
                if case .finished(let completion) = state { return completion }
                waiters.append(continuation)
                return nil
            }
            if let finished { continuation.resume(returning: finished) }
        }
    }

    private var isRunning: Bool {
        if case .running = state { true } else { false }
    }

    private func finish(_ completion: SimulatedScheduler.Completion) {
        let waiters: [CheckedContinuation<SimulatedScheduler.Completion, Never>] = lock.withLock {
            guard isRunning else { return [] }
            state = .finished(completion)
            defer { self.waiters.removeAll() }
            return self.waiters
        }
        for waiter in waiters {
            waiter.resume(returning: completion)
        }
    }
}

extension Duration {
    /// The duration in seconds, as a `TimeInterval`.
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) * 1e-18
    }
}
