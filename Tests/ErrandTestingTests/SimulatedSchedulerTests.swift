import Errand
import ErrandTesting
import Foundation
import Testing

/// Collects the tasks a scheduler launches.
private final class LaunchLog: @unchecked Sendable {
    // @unchecked: `tasks` is only accessed under `lock`.
    private let lock = NSLock()
    private var tasks: [any BackgroundTask] = []
    private let (stream, continuation) = AsyncStream<any BackgroundTask>.makeStream()

    func record(_ task: any BackgroundTask) {
        lock.withLock { tasks.append(task) }
        continuation.yield(task)
    }

    var count: Int { lock.withLock { tasks.count } }

    /// Waits for the next launched task.
    func next() async -> any BackgroundTask {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()!
    }
}

@Suite(.timeLimit(.minutes(1))) struct SimulatedSchedulerTests {
    private let clock = ManualClock()

    /// A scheduler whose app completes every window straight away with `success`.
    private func scheduler(completingWith success: Bool = true, log: LaunchLog = LaunchLog()) -> SimulatedScheduler {
        let scheduler = SimulatedScheduler(clock: clock)
        scheduler.register { task in
            log.record(task)
            task.setTaskCompleted(success: success)
        }
        return scheduler
    }

    @Test func refusesWindowsItWouldNotGrant() async throws {
        let unregistered = SimulatedScheduler(clock: clock)
        try unregistered.submit(BackgroundTaskRequest(kind: .refresh))
        await #expect(throws: SimulatedSchedulerError.notRegistered) {
            try await unregistered.runBackgroundTask(.refresh)
        }
        await #expect(throws: SimulatedSchedulerError.noPendingRequest(.processing)) {
            try await scheduler().runBackgroundTask(.processing)
        }
    }

    @Test func startingAWindowConsumesItsRequest() async throws {
        let log = LaunchLog()
        let scheduler = scheduler(completingWith: false, log: log)
        try scheduler.submit(BackgroundTaskRequest(kind: .refresh))
        try scheduler.submit(BackgroundTaskRequest(kind: .processing))

        let report = try await scheduler.runBackgroundTask(.refresh)

        #expect(report == .init(kind: .refresh, wasExpired: false, completion: .completed(success: false)))
        #expect(log.count == 1)
        #expect(scheduler.pendingRequests.keys.sorted { $0.rawValue < $1.rawValue } == [.processing])
        await #expect(throws: SimulatedSchedulerError.noPendingRequest(.refresh)) {
            try await scheduler.runBackgroundTask(.refresh)
        }
    }

    @Test func submitReplacesAndCancelWithdraws() throws {
        let scheduler = scheduler()
        let later = clock.now.addingTimeInterval(60)
        try scheduler.submit(BackgroundTaskRequest(kind: .refresh))
        try scheduler.submit(BackgroundTaskRequest(kind: .refresh, earliestBeginDate: later))
        #expect(scheduler.pendingRequests == [.refresh: BackgroundTaskRequest(kind: .refresh, earliestBeginDate: later)])
        scheduler.cancel(.refresh)
        #expect(scheduler.pendingRequests.isEmpty)
    }

    @Test func refreshRequestsIgnoreDeviceConditions() async throws {
        let scheduler = scheduler()
        scheduler.deviceConditions = DeviceConditions(network: .offline, isCharging: false)
        try scheduler.submit(BackgroundTaskRequest(kind: .refresh, requiresNetworkConnectivity: true, requiresExternalPower: true))
        #expect(try await scheduler.runBackgroundTask(.refresh).completion == .completed(success: true))
    }

    @Test func windowExpiresWhenItsTimeRunsOut() async throws {
        let scheduler = SimulatedScheduler(clock: clock)
        let expired = AsyncStream<Void>.makeStream()
        scheduler.register { [clock] task in
            task.expirationHandler = {
                expired.continuation.yield()
                task.setTaskCompleted(success: false)
            }
            clock.advance(by: .seconds(29))   // counts towards the window's 30 s
        }
        try scheduler.submit(BackgroundTaskRequest(kind: .refresh))

        let start = clock.now
        let window = Task { try await scheduler.runBackgroundTask(.refresh) }
        while clock.now < start.addingTimeInterval(29) { await Task.yield() }   // the handler has run
        clock.advance(by: .seconds(1))
        var iterator = expired.stream.makeAsyncIterator()
        _ = await iterator.next()
        #expect(clock.now == start.addingTimeInterval(30))

        #expect(try await window.value == .init(kind: .refresh, wasExpired: true, completion: .completed(success: false)))
    }

    @Test func earlyExpiryReachesAHandlerSetLate() async throws {
        let log = LaunchLog()
        let scheduler = SimulatedScheduler(clock: clock)
        scheduler.register { log.record($0) }   // sets no handler yet
        try scheduler.submit(BackgroundTaskRequest(kind: .processing))

        let window = Task { try await scheduler.runBackgroundTask(.processing) }
        let task = await log.next()
        scheduler.expireBackgroundTask(.processing)
        await #expect(throws: SimulatedSchedulerError.alreadyRunning(.processing)) {
            try scheduler.submit(BackgroundTaskRequest(kind: .processing))
            try await scheduler.runBackgroundTask(.processing)
        }
        task.expirationHandler = { task.setTaskCompleted(success: false) }

        #expect(try await window.value == .init(kind: .processing, wasExpired: true, completion: .completed(success: false)))
        // Only the first completion counts.
        task.setTaskCompleted(success: true)
        #expect(try await window.value.completion == .completed(success: false))
    }
}
