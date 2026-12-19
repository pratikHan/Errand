import Foundation
import Testing
@testable import Errand
import ErrandTesting

/// Processes items 0..<10, checkpointing after each. Each item takes 10 seconds on the clock.
/// When `stall` says so, an item never finishes on its own, like real work cut off by the system.
private struct ItemsWorker: Worker {
    static let name = "items"
    let clock: ManualClock
    let processed: Box<[Int]>
    let stall: @Sendable (_ item: Int, _ attempt: Int) -> Bool

    func run(_ context: WorkContext) async throws -> WorkResult {
        let resumeFrom = context.lastCheckpoint(Int.self) ?? 0
        for item in resumeFrom..<10 {
            clock.advance(by: .seconds(10))
            if stall(item, context.runAttemptCount) { try await sleepUntilCancelled() }
            await processed.append(item)
            try await context.checkpoint(item + 1)
        }
        return .success(10)
    }
}

/// A worker whose behavior each test supplies.
private struct ScriptedWorker: Worker {
    static let name = "scripted"
    let body: @Sendable (WorkContext) async throws -> WorkResult

    func run(_ context: WorkContext) async throws -> WorkResult {
        try await body(context)
    }
}

/// One simulated device: a clock, a scheduler and a store that survive app relaunches.
private final class Device: Sendable {
    let clock = ManualClock()
    let scheduler: SimulatedScheduler
    let lifecycle = SimulatedLifecycle()
    let store = TemporaryStore()

    init() {
        scheduler = SimulatedScheduler(clock: clock)
    }

    deinit {
        store.remove()
    }

    /// Launches the app: a new `Errand` on the same store, with its tasks registered.
    func launch(
        maxConcurrentWork: Int = 4,
        transfers: (any TransferClient)? = nil,
        _ register: (inout WorkerRegistry) throws -> Void
    ) throws -> Errand {
        var workers = WorkerRegistry()
        try register(&workers)
        let errand = try Errand(
            storeURL: store.url, workers: workers, backend: scheduler, clock: clock,
            conditions: scheduler.conditions, lifecycle: lifecycle, transfers: transfers,
            maxConcurrentWork: maxConcurrentWork
        )
        errand.registerBackgroundTasks()
        return errand
    }

    func launch(
        maxConcurrentWork: Int = 4,
        _ body: @escaping @Sendable (WorkContext) async throws -> WorkResult
    ) throws -> Errand {
        try launch(maxConcurrentWork: maxConcurrentWork) { try $0.register { ScriptedWorker(body: body) } }
    }
}

private let noJitter = BackoffPolicy.exponential(initialDelay: .seconds(10), jitter: 0)

@Suite(.timeLimit(.minutes(1))) struct ErrandLifecycleTests {
    // MARK: Requests

    @Test func enqueueAsksForBothWindows() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        let request = WorkRequest(ScriptedWorker.self, constraints: [.network(.connected)], initialDelay: .seconds(60))
        try await errand.enqueue(request)

        let due = device.clock.now.addingTimeInterval(60)
        #expect(device.scheduler.pendingRequests == [
            .refresh: BackgroundTaskRequest(kind: .refresh, earliestBeginDate: due),
            .processing: BackgroundTaskRequest(kind: .processing, earliestBeginDate: due, requiresNetworkConnectivity: true),
        ])
        #expect(try await errand.info(for: request.id)?.state == .enqueued)
    }

    @Test func cancellingEverythingWithdrawsRequests() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        try await errand.enqueue([
            WorkRequest(ScriptedWorker.self, tags: ["photos"]),
            WorkRequest(ScriptedWorker.self, tags: ["photos"]),
            WorkRequest(ScriptedWorker.self),
        ])

        #expect(try await errand.cancelAll(taggedWith: "photos") == 2)
        #expect(device.scheduler.pendingRequests.count == 2)
        #expect(try await errand.cancelAll() == 1)
        #expect(try await errand.cancelAll() == 0)
        #expect(device.scheduler.pendingRequests.isEmpty)
        #expect(try await errand.allInfos().allSatisfy { $0.state == .cancelled })
    }

    @Test func enqueueRejectsUnknownWorkers() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        await #expect(throws: ErrandError.unknownWorker("missing")) {
            try await errand.enqueue([WorkRequest(ScriptedWorker.self), WorkRequest(workerName: "missing")])
        }
        #expect(try await errand.allInfos().isEmpty)
        let missing = WorkID()
        await #expect(throws: ErrandError.notFound(missing)) { try await errand.cancel(missing) }
    }

    // MARK: Windows

    @Test func windowRunsDueWorkThenStopsAsking() async throws {
        let device = Device()
        let errand = try device.launch { .success(try $0.input(Int.self) * 2) }
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self, input: 21))

        let report = try await device.scheduler.runBackgroundTask(.refresh)

        #expect(report == .init(kind: .refresh, wasExpired: false, completion: .completed(success: true)))
        let info = try #require(try await errand.info(for: id))
        #expect(info.state == .succeeded)
        #expect(try info.output?.decode(Int.self) == 42)
        #expect(device.scheduler.pendingRequests.isEmpty)
    }

    @Test func windowsWaitForEarliestBeginDate() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self, initialDelay: .seconds(60)))
        let due = device.clock.now.addingTimeInterval(60)

        await #expect(throws: SimulatedSchedulerError.tooEarly(earliestBeginDate: due)) {
            try await device.scheduler.runBackgroundTask(.refresh)
        }
        // Like the LLDB launch command: the window starts, but the work isn't due so nothing runs.
        try await device.scheduler.runBackgroundTask(.refresh, ignoringEarliestBeginDate: true)
        #expect(try await errand.info(for: id)?.state == .enqueued)
        #expect(device.scheduler.pendingRequests[.refresh]?.earliestBeginDate == due)

        device.clock.advance(by: .seconds(60))
        try await device.scheduler.runBackgroundTask(.refresh)
        #expect(try await errand.info(for: id)?.state == .succeeded)
    }

    @Test func retryAsksForTheNextWindowAtTheBackoffTime() async throws {
        let device = Device()
        let errand = try device.launch { $0.runAttemptCount < 2 ? .retry : .success }
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self, backoff: noJitter))

        try await device.scheduler.runBackgroundTask(.refresh)
        let retryAt = device.clock.now.addingTimeInterval(10)
        #expect(try await errand.info(for: id)?.state == .enqueued)
        #expect(device.scheduler.pendingRequests[.refresh]?.earliestBeginDate == retryAt)

        device.clock.advance(by: .seconds(10))
        try await device.scheduler.runBackgroundTask(.refresh)
        #expect(try await errand.info(for: id)?.state == .succeeded)
    }

    @Test func processingWindowsWaitForTheDeviceToMeetTheirNeeds() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        let id = try await errand.enqueue(
            WorkRequest(ScriptedWorker.self, constraints: [.network(.connected), .requiresCharging])
        )

        device.scheduler.deviceConditions = DeviceConditions(network: .offline, isCharging: true)
        await #expect(throws: SimulatedSchedulerError.networkUnavailable) {
            try await device.scheduler.runBackgroundTask(.processing)
        }
        device.scheduler.deviceConditions = DeviceConditions(network: .metered, isCharging: false)
        await #expect(throws: SimulatedSchedulerError.notCharging) {
            try await device.scheduler.runBackgroundTask(.processing)
        }
        device.scheduler.deviceConditions = DeviceConditions(network: .metered, isCharging: true)
        try await device.scheduler.runBackgroundTask(.processing)
        #expect(try await errand.info(for: id)?.state == .succeeded)
    }

    // MARK: Expiry

    @Test func expiredWindowResumesFromCheckpointInTheNextWindow() async throws {
        let device = Device()
        let processed = Box<[Int]>([])
        // A refresh window lasts 30 s and each item takes 10 s, so item 2 is cut off.
        let errand = try device.launch {
            try $0.register { [clock = device.clock] in
                ItemsWorker(clock: clock, processed: processed) { item, attempt in
                    item == 2 && attempt == 1
                }
            }
        }
        let id = try await errand.enqueue(WorkRequest(ItemsWorker.self))

        let first = try await device.scheduler.runBackgroundTask(.refresh)

        #expect(first == .init(kind: .refresh, wasExpired: true, completion: .completed(success: false)))
        #expect(await processed.value == [0, 1])
        let afterExpiry = try #require(try await errand.info(for: id))
        #expect(afterExpiry.state == .enqueued)
        #expect(try afterExpiry.progress?.decode(Int.self) == 2)
        #expect(afterExpiry.nextRunAt == device.clock.now)   // due again now: expiry isn't a retry, so no backoff
        #expect(device.scheduler.pendingRequests[.refresh]?.earliestBeginDate == device.clock.now)

        let second = try await device.scheduler.runBackgroundTask(.processing)

        #expect(second.completion == .completed(success: true))
        #expect(await processed.value == Array(0..<10))
        #expect(try await errand.info(for: id)?.state == .succeeded)
    }

    @Test func earlyExpiryStopsWorkAndCompletesTheWindow() async throws {
        let device = Device()
        let started = Signal()
        let errand = try device.launch { _ in
            started.fire()
            try await sleepUntilCancelled()
            return .success
        }
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self))

        let window = Task { try await device.scheduler.runBackgroundTask(.processing) }
        await started.wait()
        device.scheduler.expireBackgroundTasks()

        #expect(try await window.value == .init(kind: .processing, wasExpired: true, completion: .completed(success: false)))
        #expect(try await errand.info(for: id)?.state == .enqueued)
        #expect(device.scheduler.pendingRequests.count == 2)
    }

    @Test func expiringOneWindowLeavesTheOtherRunning() async throws {
        let device = Device()
        let aStarted = Signal()
        let bStarted = Signal()
        let releaseB = Signal()
        // One worker per window, so each window runs one job.
        let errand = try device.launch(maxConcurrentWork: 1) { context in
            switch try context.input(String.self) {
            case "A" where context.runAttemptCount == 1:
                aStarted.fire()
                try await sleepUntilCancelled()
            case "B":
                bStarted.fire()
                await releaseB.wait()
            default:
                break
            }
            return .success
        }
        let a = try await errand.enqueue(WorkRequest(ScriptedWorker.self, input: "A"))
        let b = try await errand.enqueue(WorkRequest(ScriptedWorker.self, input: "B"))

        let refresh = Task { try await device.scheduler.runBackgroundTask(.refresh) }
        await aStarted.wait()
        let processing = Task { try await device.scheduler.runBackgroundTask(.processing) }
        await bStarted.wait()

        device.scheduler.expireBackgroundTask(.refresh)
        #expect(try await refresh.value.wasExpired)
        #expect(try await errand.info(for: b)?.state == .running)

        // The processing window carries on, and picks up the expired work too.
        releaseB.fire()
        #expect(try await processing.value == .init(kind: .processing, wasExpired: false, completion: .completed(success: true)))
        #expect(try await errand.info(for: a)?.state == .succeeded)
        #expect(try await errand.info(for: b)?.state == .succeeded)
    }

    // MARK: Crash, force-quit and relaunch

    @Test func forceQuitMidRunThenRelaunchRecoversAndResumes() async throws {
        let device = Device()
        let processed = Box<[Int]>([])
        let stalled = Signal()
        let worker: (inout WorkerRegistry) throws -> Void = {
            try $0.register { [clock = device.clock] in
                ItemsWorker(clock: clock, processed: processed) { item, attempt in
                    guard item == 4, attempt == 1 else { return false }
                    stalled.fire()
                    return true
                }
            }
        }
        let first = try device.launch(worker)
        let id = try await first.enqueue(WorkRequest(ItemsWorker.self))

        let window = Task { try await device.scheduler.runBackgroundTask(.processing) }
        await stalled.wait()   // items 0-3 are done and checkpointed
        await device.scheduler.forceQuit(first)

        #expect(try await window.value.completion == .terminated)
        #expect(device.scheduler.pendingRequests.isEmpty)   // the system dropped them
        #expect(!device.scheduler.isRegistered)
        await #expect(throws: (any Error).self) { try await first.info(for: id) }

        let second = try device.launch(worker)
        #expect(try await second.info(for: id)?.state == .running)   // as the killed app left it
        try await second.start()

        let recovered = try #require(try await second.info(for: id))
        #expect(recovered.state == .enqueued)
        #expect(device.scheduler.pendingRequests.count == 2)        // asked again after the force-quit

        try await device.scheduler.runBackgroundTask(.processing)
        #expect(await processed.value == Array(0..<10))
        let finished = try #require(try await second.info(for: id))
        #expect(finished.state == .succeeded)
        #expect(finished.runAttemptCount == 2)
    }

    @Test func crashKeepsPendingRequests() async throws {
        let device = Device()
        let first = try device.launch { _ in .success }
        let id = try await first.enqueue(WorkRequest(ScriptedWorker.self, initialDelay: .seconds(60)))
        let requests = device.scheduler.pendingRequests

        await device.scheduler.crash(first)
        #expect(device.scheduler.pendingRequests == requests)

        // The system launches the relaunched app straight into a window; it recovers first.
        let second = try device.launch { _ in .success }
        device.clock.advance(by: .seconds(60))
        try await device.scheduler.runBackgroundTask(.refresh)
        #expect(try await second.info(for: id)?.state == .succeeded)
    }

    @Test func windowAfterRelaunchRecoversBeforeRunning() async throws {
        let device = Device()
        let started = Signal()
        let first = try device.launch {
            if $0.runAttemptCount == 1 {
                started.fire()
                try await sleepUntilCancelled()
            }
            return .success
        }
        let id = try await first.enqueue(WorkRequest(ScriptedWorker.self))
        let window = Task { try await device.scheduler.runBackgroundTask(.processing) }
        await started.wait()
        await device.scheduler.crash(first)
        #expect(try await window.value.completion == .terminated)

        // The relaunched app never calls `start()`: the window must recover the work itself.
        let second = try device.launch { _ in .success }
        let report = try await device.scheduler.runBackgroundTask(.refresh)
        #expect(report.completion == .completed(success: true))
        #expect(try await second.info(for: id)?.state == .succeeded)
    }
}

/// Arithmetic steps chosen by tag, so one worker type can play every role in a chain.
private let arithmetic: @Sendable (WorkContext) async throws -> WorkResult = { context in
    switch context.tags.first {
    case "double": .success(try context.input(Int.self) * 2)
    case "add1": .success(try context.input(Int.self) + 1)
    case "add2": .success(try context.input(Int.self) + 2)
    case "sum": .success(try context.input([Int].self).reduce(0, +))
    case "fail": .failure
    default: .success(try context.input(Int.self))
    }
}

private func step(_ tag: String, input: Int? = nil) throws -> WorkRequest {
    if let input {
        try WorkRequest(ScriptedWorker.self, input: input, tags: [tag])
    } else {
        WorkRequest(ScriptedWorker.self, tags: [tag])
    }
}

@Suite(.timeLimit(.minutes(1))) struct ErrandChainTests {
    @Test func chainRunsInOrderPassingOutputsAlong() async throws {
        let device = Device()
        let order = Box<[String]>([])
        let errand = try device.launch { context in
            await order.append(context.tags.first ?? "")
            return try await arithmetic(context)
        }
        let start = try step("start", input: 3)
        let sum = try step("sum")
        try await errand.enqueue(
            WorkChain(start).then(try step("double")).then([try step("add1"), try step("add2")]).then(sum)
        )
        #expect(device.scheduler.pendingRequests.count == 2)

        let report = try await device.scheduler.runBackgroundTask(.processing)

        #expect(report.completion == .completed(success: true))
        // 3 → 6 → (7, 8) → 15
        #expect(try await errand.info(for: sum.id)?.output?.decode(Int.self) == 15)
        let ran = try #require(await order.value)
        #expect(ran.first == "start" && ran[1] == "double" && Set(ran[2...3]) == ["add1", "add2"] && ran.last == "sum")
        #expect(try await errand.allInfos().allSatisfy { $0.state == .succeeded })
        #expect(device.scheduler.pendingRequests.isEmpty)
    }

    @Test func failureStopsTheRestOfTheChain() async throws {
        let device = Device()
        let ran = Box<Int>(0)
        let errand = try device.launch { context in
            await ran.increment()
            return try await arithmetic(context)
        }
        let first = try step("fail")
        try await errand.enqueue(WorkChain(first).then(try step("double")).then(try step("double")))

        try await device.scheduler.runBackgroundTask(.processing)

        #expect(await ran.value == 1)
        #expect(try await errand.allInfos().map(\.state) == [.failed, .failed, .failed])
    }

    @Test func chainsSurviveACrashMidRun() async throws {
        let device = Device()
        let started = Signal()
        let first = try device.launch { context in
            started.fire()
            try await sleepUntilCancelled()
            return .success
        }
        let a = try step("start", input: 5)
        let b = try step("double")
        try await first.enqueue(WorkChain(a).then(b))
        let window = Task { try await device.scheduler.runBackgroundTask(.processing) }
        await started.wait()
        await device.scheduler.crash(first)
        _ = try await window.value

        let second = try device.launch(arithmetic)
        try await second.start()
        #expect(try await second.info(for: b.id)?.state == .blocked)
        try await device.scheduler.runBackgroundTask(.processing)
        #expect(try await second.info(for: b.id)?.output?.decode(Int.self) == 10)
    }

    @Test func invalidChainsAreRejectedWithoutSavingAnything() async throws {
        let device = Device()
        let errand = try device.launch(arithmetic)
        let a = try step("start", input: 1)

        await #expect(throws: ErrandError.emptyChain) { try await errand.enqueue(WorkChain([])) }
        await #expect(throws: ErrandError.duplicateWork(a.id)) { try await errand.enqueue(WorkChain(a).then(a)) }
        await #expect(throws: ErrandError.periodicWorkInChain) {
            try await errand.enqueue(WorkChain(a).then(.periodic(ScriptedWorker.self, interval: .seconds(3600))))
        }
        await #expect(throws: ErrandError.unknownWorker("missing")) {
            try await errand.enqueue(WorkChain(a).then(WorkRequest(workerName: "missing")))
        }
        #expect(try await errand.allInfos().isEmpty)
        #expect(device.scheduler.pendingRequests.isEmpty)
    }

    // MARK: Unique work

    @Test func keepDropsTheNewWork() async throws {
        let device = Device()
        let errand = try device.launch(arithmetic)
        let sync = WorkRequest.periodic(ScriptedWorker.self, interval: .seconds(3600))
        #expect(try await errand.enqueueUnique("sync", policy: .keep, sync) == .enqueued)
        #expect(try await errand.enqueueUnique("sync", policy: .keep, .periodic(ScriptedWorker.self, interval: .seconds(7200))) == .kept)
        #expect(try await errand.infos(uniqueName: "sync").map(\.id) == [sync.id])
    }

    @Test func replaceStopsRunningWorkAndRunsTheNewWork() async throws {
        let device = Device()
        let started = Signal()
        let errand = try device.launch { context in
            if context.tags.contains("slow") {
                started.fire()
                try await sleepUntilCancelled()
            }
            return .success
        }
        let old = WorkRequest(ScriptedWorker.self, tags: ["slow"])
        let new = WorkRequest(ScriptedWorker.self)
        try await errand.enqueueUnique("upload", policy: .replace, old)
        let window = Task { try await device.scheduler.runBackgroundTask(.processing) }
        await started.wait()

        #expect(try await errand.enqueueUnique("upload", policy: .replace, new) == .replaced)

        // The window carries on and picks up the replacement.
        #expect(try await window.value.completion == .completed(success: true))
        #expect(try await errand.info(for: old.id)?.state == .cancelled)
        #expect(try await errand.info(for: new.id)?.state == .succeeded)
    }

    @Test func appendRunsAfterTheExistingWorkWithItsOutput() async throws {
        let device = Device()
        let errand = try device.launch(arithmetic)
        let first = try step("start", input: 4)
        let appended = try step("double")
        #expect(try await errand.enqueueUnique("calc", policy: .append, first) == .enqueued)
        #expect(try await errand.enqueueUnique("calc", policy: .append, appended) == .appended)
        #expect(try await errand.info(for: appended.id)?.state == .blocked)

        try await device.scheduler.runBackgroundTask(.processing)
        #expect(try await errand.info(for: appended.id)?.output?.decode(Int.self) == 8)
    }

    @Test func cancelAllByUniqueNameCancelsTheChain() async throws {
        let device = Device()
        let errand = try device.launch(arithmetic)
        try await errand.enqueueUnique("calc", policy: .keep, WorkChain(try step("start", input: 1)).then(try step("double")))
        try await errand.enqueue(try step("start", input: 2))

        #expect(try await errand.cancelAll(uniqueName: "calc") == 1)   // the second was cancelled by the cascade
        #expect(try await errand.infos(uniqueName: "calc").allSatisfy { $0.state == .cancelled })
        #expect(try await errand.allInfos().filter { $0.state == .enqueued }.count == 1)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ErrandConstraintTests {
    @Test func windowSkipsWorkUntilItsConstraintsAreMet() async throws {
        let device = Device()
        device.scheduler.deviceConditions = DeviceConditions(network: .metered)
        let errand = try device.launch { _ in .success }
        let upload = WorkRequest(ScriptedWorker.self, constraints: [.network(.unmetered)])
        let other = WorkRequest(ScriptedWorker.self)
        try await errand.enqueue([upload, other])

        let report = try await device.scheduler.runBackgroundTask(.refresh)

        #expect(report.completion == .completed(success: true))
        #expect(try await errand.info(for: other.id)?.state == .succeeded)
        let waiting = try #require(try await errand.info(for: upload.id))
        #expect(waiting.state == .enqueued)
        #expect(waiting.runAttemptCount == 0)
        #expect(device.scheduler.pendingRequests.count == 2)   // still asking for time

        device.scheduler.deviceConditions.network = .unmetered
        try await device.scheduler.runBackgroundTask(.refresh)
        #expect(try await errand.info(for: upload.id)?.state == .succeeded)
    }

    @Test func batteryAndStorageConstraintsAreChecked() async throws {
        let device = Device()
        device.scheduler.deviceConditions = DeviceConditions(isBatteryLow: true, isStorageLow: true)
        let errand = try device.launch { _ in .success }
        let battery = WorkRequest(ScriptedWorker.self, constraints: [.batteryNotLow])
        let storage = WorkRequest(ScriptedWorker.self, constraints: [.storageNotLow])
        try await errand.enqueue([battery, storage])

        try await device.scheduler.runBackgroundTask(.refresh)
        #expect(try await errand.info(for: battery.id)?.state == .enqueued)
        #expect(try await errand.info(for: storage.id)?.state == .enqueued)

        device.scheduler.deviceConditions.isBatteryLow = false
        try await device.scheduler.runBackgroundTask(.refresh)
        #expect(try await errand.info(for: battery.id)?.state == .succeeded)
        #expect(try await errand.info(for: storage.id)?.state == .enqueued)
    }

    @Test func losingWiFiMidUploadStopsItAndItResumesLater() async throws {
        let device = Device()
        let processed = Box<[Int]>([])
        let stalled = Signal()
        let errand = try device.launch {
            try $0.register { [clock = device.clock] in
                ItemsWorker(clock: clock, processed: processed) { item, attempt in
                    guard item == 3, attempt == 1 else { return false }
                    stalled.fire()
                    return true
                }
            }
        }
        let id = try await errand.enqueue(WorkRequest(ItemsWorker.self, constraints: [.network(.unmetered)]))

        let window = Task { try await device.scheduler.runBackgroundTask(.processing) }
        await stalled.wait()
        device.scheduler.deviceConditions.network = .metered   // Wi-Fi → cellular

        let report = try await window.value
        #expect(report == .init(kind: .processing, wasExpired: false, completion: .completed(success: true)))
        let stopped = try #require(try await errand.info(for: id))
        #expect(stopped.state == .enqueued)
        #expect(try stopped.progress?.decode(Int.self) == 3)
        #expect(await processed.value == [0, 1, 2])

        device.scheduler.deviceConditions.network = .unmetered
        try await device.scheduler.runBackgroundTask(.processing)
        #expect(try await errand.info(for: id)?.state == .succeeded)
        #expect(await processed.value == Array(0..<10))
    }
}

@Suite(.timeLimit(.minutes(1))) struct ErrandForegroundTests {
    private func state(_ id: WorkID, _ errand: Errand) async throws -> WorkState? {
        try await errand.info(for: id)?.state
    }

    @Test func activeAppRunsWorkStraightAway() async throws {
        let device = Device()
        device.lifecycle.state = .active
        let errand = try device.launch { _ in .success }
        try await errand.start()

        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self))
        #expect(try await eventually { try await state(id, errand) == .succeeded })
    }

    @Test func becomingActiveRunsWaitingWork() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        try await errand.start()
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self))
        try await Task.sleep(for: .milliseconds(20))
        #expect(try await state(id, errand) == .enqueued)

        device.lifecycle.state = .active
        #expect(try await eventually { try await state(id, errand) == .succeeded })
    }

    @Test func delayedWorkRunsInTheForegroundWhenDue() async throws {
        let device = Device()
        device.lifecycle.state = .active
        let errand = try device.launch { _ in .success }
        try await errand.start()
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self, initialDelay: .seconds(60)))
        try await Task.sleep(for: .milliseconds(20))
        #expect(try await state(id, errand) == .enqueued)

        device.clock.advance(by: .seconds(60))
        #expect(try await eventually { try await state(id, errand) == .succeeded })
    }

    @Test func goingToTheBackgroundFinishesRunningWorkOnBorrowedTime() async throws {
        let device = Device()
        device.lifecycle.state = .active
        let started = Signal()
        let release = Signal()
        let errand = try device.launch { context in
            if context.tags.contains("long") {
                started.fire()
                await release.wait()
            }
            return .success
        }
        try await errand.start()
        let long = try await errand.enqueue(WorkRequest(ScriptedWorker.self, tags: ["long"]))
        await started.wait()

        device.lifecycle.state = .background
        #expect(await eventually { device.lifecycle.activeBackgroundTime.count == 1 })
        let waiting = try await errand.enqueue(WorkRequest(ScriptedWorker.self))   // not started in the background

        release.fire()
        #expect(await eventually { device.lifecycle.endedBackgroundTime.count == 1 })
        #expect(try await state(long, errand) == .succeeded)
        #expect(try await state(waiting, errand) == .enqueued)
        #expect(device.scheduler.pendingRequests.count == 2)   // left for a background window
    }

    @Test func runningOutOfBorrowedTimeRequeuesRunningWork() async throws {
        let device = Device()
        device.lifecycle.state = .active
        let started = Signal()
        let errand = try device.launch { _ in
            started.fire()
            try await sleepUntilCancelled()
            return .success
        }
        try await errand.start()
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self))
        await started.wait()

        device.lifecycle.state = .background
        #expect(await eventually { device.lifecycle.activeBackgroundTime.count == 1 })
        device.lifecycle.expireBackgroundTime()

        #expect(await eventually { device.lifecycle.endedBackgroundTime.count == 1 })
        #expect(try await state(id, errand) == .enqueued)
        #expect(try await errand.info(for: id)?.runAttemptCount == 1)
    }

    @Test func comingBackToTheForegroundResumesWork() async throws {
        let device = Device()
        device.lifecycle.state = .active
        let errand = try device.launch { _ in .success }
        try await errand.start()
        let first = try await errand.enqueue(WorkRequest(ScriptedWorker.self))
        #expect(try await eventually { try await state(first, errand) == .succeeded })   // the foreground is running
        device.lifecycle.state = .background
        #expect(await eventually { device.lifecycle.endedBackgroundTime.count == 1 })

        let second = try await errand.enqueue(WorkRequest(ScriptedWorker.self))
        try await Task.sleep(for: .milliseconds(20))
        #expect(try await state(second, errand) == .enqueued)
        device.lifecycle.state = .active
        #expect(try await eventually { try await state(second, errand) == .succeeded })
    }
}

@Suite(.timeLimit(.minutes(1))) struct ErrandTransferTests {
    private let upload = UploadWork(url: URL(string: "https://example.com/photos")!, file: URL(fileURLWithPath: "/tmp/photo.jpg"))

    @Test func uploadWorkRunsThroughTheTransferClient() async throws {
        let device = Device()
        let client = FakeTransferClient { _ in TransferResult(statusCode: 201, body: Data("id-42".utf8)) }
        let errand = try device.launch(transfers: client) { _ in }
        let id = try await errand.enqueue(try .upload(upload))

        try await device.scheduler.runBackgroundTask(.processing)

        let info = try #require(try await errand.info(for: id))
        #expect(info.state == .succeeded)
        #expect(try info.output?.decode(TransferResult.self).body == Data("id-42".utf8))
        #expect(client.transferCalls == [id])
    }

    @Test(arguments: [(503, WorkState.enqueued), (404, .failed)])
    func statusDecidesBetweenRetryAndFailure(status: Int, expected: WorkState) async throws {
        let device = Device()
        let client = FakeTransferClient { _ in TransferResult(statusCode: status) }
        let errand = try device.launch(transfers: client) { _ in }
        let id = try await errand.enqueue(try .upload(upload))

        try await device.scheduler.runBackgroundTask(.processing)
        #expect(try await errand.info(for: id)?.state == expected)
    }

    @Test func missingFileFailsTheWork() async throws {
        let device = Device()
        let client = FakeTransferClient { _ in throw TransferError.missingFile(URL(fileURLWithPath: "/tmp/photo.jpg")) }
        let errand = try device.launch(transfers: client) { _ in }
        let id = try await errand.enqueue(try .upload(upload))

        try await device.scheduler.runBackgroundTask(.processing)
        #expect(try await errand.info(for: id)?.state == .failed)
    }

    @Test func expiryLeavesTheTransferRunning() async throws {
        let device = Device()
        let client = FakeTransferClient { _ in
            try await sleepUntilCancelled()
            return TransferResult(statusCode: 200)
        }
        let errand = try device.launch(transfers: client) { _ in }
        let id = try await errand.enqueue(try .upload(upload))

        let window = Task { try await device.scheduler.runBackgroundTask(.processing) }
        await client.started.wait()
        device.scheduler.expireBackgroundTasks()

        #expect(try await window.value.wasExpired)
        #expect(try await errand.info(for: id)?.state == .enqueued)
        #expect(client.cancelled.isEmpty)   // the network transfer carries on
    }

    @Test func cancellingTransferWorkCancelsTheTransfer() async throws {
        let device = Device()
        let client = FakeTransferClient { _ in
            try await sleepUntilCancelled()
            return TransferResult(statusCode: 200)
        }
        let errand = try device.launch(transfers: client) { _ in }
        let id = try await errand.enqueue(try .upload(upload))
        let other = try await errand.enqueue(try .upload(upload))
        _ = try await errand.cancel(other)   // not started yet: still stopped, in case it was in flight

        let window = Task { try await device.scheduler.runBackgroundTask(.processing) }
        await client.started.wait()
        #expect(try await errand.cancel(id))

        _ = try await window.value
        #expect(Set(client.cancelled) == [id, other])
        #expect(try await errand.info(for: id)?.state == .cancelled)
    }

    @Test func withoutATransferClientTransferWorkIsRejected() async throws {
        let device = Device()
        let errand = try device.launch { _ in }
        await #expect(throws: ErrandError.unknownWorker(TransferWorker.name)) {
            try await errand.enqueue(try .upload(upload))
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ErrandObservationTests {
    @Test func updatesFollowOneJobUntilItFinishes() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success(7) }
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self))
        let updates = Task {
            var seen: [WorkInfo] = []
            for await info in errand.updates(for: id) { seen.append(info) }
            return seen
        }
        #expect(await eventually { device.scheduler.isRegistered })

        try await device.scheduler.runBackgroundTask(.refresh)

        let seen = await updates.value   // the stream ended by itself
        #expect(seen.first?.state == .enqueued)
        #expect(seen.last?.state == .succeeded)
        #expect(try seen.last?.output(Int.self) == 7)
        #expect(Set(seen).count == seen.count)   // no repeats
    }

    @Test func updatesForUnknownWorkEndAtOnce() async {
        let device = Device()
        let errand = try! device.launch { _ in .success }
        var count = 0
        for await _ in errand.updates(for: WorkID()) { count += 1 }
        #expect(count == 0)
    }

    @Test func tagUpdatesTrackTheTaggedWork() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        let updates = errand.updates(taggedWith: "photos")
        var iterator = updates.makeAsyncIterator()
        #expect(await iterator.next() == [])

        let a = WorkRequest(ScriptedWorker.self, tags: ["photos"])
        let b = WorkRequest(ScriptedWorker.self, tags: ["photos"])
        try await errand.enqueue([a, b, WorkRequest(ScriptedWorker.self)])
        #expect(await iterator.next()?.map(\.id) == [a.id, b.id])

        try await errand.cancel(a.id)
        #expect(await iterator.next()?.map(\.state) == [.cancelled, .enqueued])
    }

    @Test func uniqueNameUpdatesTrackTheChain() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        let first = WorkRequest(ScriptedWorker.self)
        let second = WorkRequest(ScriptedWorker.self)
        try await errand.enqueueUnique("sync", policy: .keep, WorkChain(first).then(second))

        var iterator = errand.updates(uniqueName: "sync").makeAsyncIterator()
        #expect(await iterator.next()?.map(\.state) == [.enqueued, .blocked])
        try await device.scheduler.runBackgroundTask(.refresh)
        var latest: [WorkInfo]?
        while let infos = await iterator.next() {
            latest = infos
            if infos.allSatisfy({ $0.state == .succeeded }) { break }
        }
        #expect(latest?.map(\.id) == [first.id, second.id])
    }

    @Test func streamsEndWhenTheAppIsKilled() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        try await errand.enqueue(WorkRequest(ScriptedWorker.self))
        let all = Task {
            var count = 0
            for await _ in errand.updates(matching: .all) { count += 1 }
            return count
        }
        try await Task.sleep(for: .milliseconds(20))
        await device.scheduler.crash(errand)
        #expect(await all.value >= 1)
    }

    @Test func historyIsPublic() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self))
        try await device.scheduler.runBackgroundTask(.refresh)
        #expect(try await errand.history(for: id).map(\.event) == [.start, .succeed])
        #expect(try await errand.history(for: WorkID()).isEmpty)
    }

    @Test func runNowSkipsTheRemainingDelay() async throws {
        let device = Device()
        device.lifecycle.state = .active
        let errand = try device.launch { _ in .success }
        try await errand.start()
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self, initialDelay: .seconds(3600)))

        #expect(try await errand.runNow(id))
        #expect(try await eventually { try await errand.info(for: id)?.state == .succeeded })
        #expect(try await errand.runNow(id) == false)
    }

    @Test func simulatedLaunchRunsDueWork() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self))

        #expect(await errand.simulateBackgroundLaunch(.processing))
        #expect(try await errand.info(for: id)?.state == .succeeded)
    }

    @Test func simulatedLaunchCanExpire() async throws {
        let device = Device()
        let errand = try device.launch { [clock = device.clock] _ in
            clock.advance(by: .seconds(31))   // the run outlasts the window
            try await sleepUntilCancelled()
            return .success
        }
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self))

        #expect(await errand.simulateBackgroundLaunch(.refresh, duration: .seconds(30)) == false)
        #expect(try await errand.info(for: id)?.state == .enqueued)
    }

    @MainActor @Test func monitorObjectFollowsItsFilter() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        let monitor = WorkMonitorObject(errand: errand, filter: .tagged("photos"))
        let tagged = WorkRequest(ScriptedWorker.self, tags: ["photos"])
        try await errand.enqueue([tagged, WorkRequest(ScriptedWorker.self)])

        #expect(await eventually { monitor.infos.map(\.id) == [tagged.id] })
        #expect(monitor.info?.state == .enqueued)
    }

    @available(macOS 14, iOS 17, *)
    @MainActor @Test func observableMonitorFollowsOneJob() async throws {
        let device = Device()
        let errand = try device.launch { _ in .success }
        let id = try await errand.enqueue(WorkRequest(ScriptedWorker.self))
        let monitor = WorkMonitor(errand: errand, filter: .work(id))
        #expect(await eventually { monitor.info?.state == .enqueued })

        try await device.scheduler.runBackgroundTask(.refresh)
        #expect(await eventually { monitor.info?.state == .succeeded })
    }
}
