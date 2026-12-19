import Foundation
import Testing
@testable import Errand
import ErrandTesting

/// A worker whose behavior each test supplies.
private struct ScriptedWorker: Worker {
    static let name = "scripted"
    let body: @Sendable (WorkContext) async throws -> WorkResult

    func run(_ context: WorkContext) async throws -> WorkResult {
        try await body(context)
    }
}

private struct Boom: Error {}

/// An output value that can't be encoded.
private struct Unencodable: Encodable, Sendable {
    func encode(to encoder: any Encoder) throws {
        throw EncodingError.invalidValue(self, .init(codingPath: [], debugDescription: "nope"))
    }
}

private let noJitter = BackoffPolicy.exponential(initialDelay: .seconds(10), jitter: 0)

private struct Harness {
    let store: WorkStore
    let clock: ManualClock
    let conditions = SimulatedConditions()
    let executor: WorkExecutor

    init(
        classifier: ErrorClassifier = .default,
        _ body: @escaping @Sendable (WorkContext) async throws -> WorkResult
    ) throws {
        store = try WorkStore()
        clock = ManualClock()
        var registry = WorkerRegistry()
        try registry.register { ScriptedWorker(body: body) }
        executor = WorkExecutor(
            store: store, registry: registry, clock: clock, errorClassifier: classifier,
            conditions: { [conditions] in conditions.current }
        )
    }

    func enqueue(_ request: WorkRequest) async throws -> WorkID {
        try await store.insert(WorkRecord(request: request, enqueuedAt: clock.now))
        return request.id
    }

    func enqueue(input: WorkData = .empty, backoff: BackoffPolicy = noJitter, delay: Duration = .zero) async throws -> WorkID {
        try await enqueue(WorkRequest(workerName: ScriptedWorker.name, input: input, backoff: backoff, initialDelay: delay))
    }

    func record(_ id: WorkID) async throws -> WorkRecord {
        try #require(try await store.record(id))
    }
}

@Suite struct WorkExecutorTests {
    // MARK: Results

    @Test func successSavesOutput() async throws {
        let harness = try Harness { .success(try $0.input(Int.self) * 2) }
        let id = try await harness.enqueue(input: WorkData(21))
        harness.clock.advance(by: .seconds(5))

        #expect(try await harness.executor.execute(id) == .succeeded)

        let record = try await harness.record(id)
        #expect(record.state == .succeeded)
        #expect(try record.output?.decode(Int.self) == 42)
        #expect(record.runAttemptCount == 1)
        #expect(record.finishedAt == harness.clock.now)
        #expect(try await harness.store.history(for: id).map(\.event) == [.start, .succeed])
    }

    @Test func contextCarriesRunDetails() async throws {
        let seen = Box<WorkContext>()
        let harness = try Harness { await seen.set($0); return .success }
        let request = WorkRequest(workerName: ScriptedWorker.name, tags: ["photos"])
        let id = try await harness.enqueue(request)
        _ = try await harness.executor.execute(id)

        let context = try #require(await seen.value)
        #expect(context.id == id)
        #expect(context.runAttemptCount == 1)
        #expect(context.tags == ["photos"])
    }

    @Test func retryUsesBackoffAndCountsAttempts() async throws {
        let harness = try Harness { _ in .retry }
        let id = try await harness.enqueue()
        let start = harness.clock.now

        #expect(try await harness.executor.execute(id) == .retrying(nextRunAt: start.addingTimeInterval(10)))
        harness.clock.advance(by: .seconds(10))
        #expect(try await harness.executor.execute(id) == .retrying(nextRunAt: start.addingTimeInterval(30)))

        let record = try await harness.record(id)
        #expect(record.state == .enqueued)
        #expect(record.retryCount == 2)
        #expect(record.runAttemptCount == 2)
        #expect(record.nextRunAt == start.addingTimeInterval(30))
    }

    @Test func retriesStopAtMaxAttempts() async throws {
        let harness = try Harness { _ in .retry }
        let id = try await harness.enqueue(backoff: .exponential(initialDelay: .seconds(1), jitter: 0, maxAttempts: 3))
        #expect(try await harness.executor.execute(id) == .retrying(nextRunAt: harness.clock.now.addingTimeInterval(1)))
        #expect(try await harness.executor.execute(id) == .retrying(nextRunAt: harness.clock.now.addingTimeInterval(2)))
        #expect(try await harness.executor.execute(id) == .failed)
        #expect(try await harness.record(id).state == .failed)
    }

    @Test func retriesStopAtMaxAge() async throws {
        let harness = try Harness { _ in .retry }
        let id = try await harness.enqueue(backoff: .linear(initialDelay: .seconds(1), jitter: 0, maxAge: .seconds(100)))
        #expect(try await harness.executor.execute(id) != .failed)
        harness.clock.advance(by: .seconds(100))
        #expect(try await harness.executor.execute(id) == .failed)
    }

    @Test func thrownErrorsAreRetriedByDefault() async throws {
        let harness = try Harness { _ in throw Boom() }
        let id = try await harness.enqueue()
        #expect(try await harness.executor.execute(id) == .retrying(nextRunAt: harness.clock.now.addingTimeInterval(10)))
    }

    @Test func badInputFailsWithoutRetry() async throws {
        let harness = try Harness { .success(try $0.input(Int.self)) }
        let id = try await harness.enqueue(input: WorkData("not a number"))
        #expect(try await harness.executor.execute(id) == .failed)
    }

    @Test func customClassifierCanMakeErrorsPermanent() async throws {
        let harness = try Harness(classifier: ErrorClassifier { $0 is Boom ? .fail : .retry }) { _ in throw Boom() }
        let id = try await harness.enqueue()
        #expect(try await harness.executor.execute(id) == .failed)
    }

    @Test func failureSavesOutput() async throws {
        let harness = try Harness { _ in .failure("disk full") }
        let id = try await harness.enqueue()
        #expect(try await harness.executor.execute(id) == .failed)
        #expect(try await harness.record(id).output?.decode(String.self) == "disk full")
    }

    @Test func unencodableOutputFails() async throws {
        let harness = try Harness { _ in .success(Unencodable()) }
        let id = try await harness.enqueue()
        #expect(try await harness.executor.execute(id) == .failed)
    }

    @Test func unknownWorkerFails() async throws {
        let harness = try Harness { _ in .success }
        let id = try await harness.enqueue(WorkRequest(workerName: "unregistered"))
        #expect(try await harness.executor.execute(id) == .unknownWorker)
        #expect(try await harness.record(id).state == .failed)
    }

    @Test func onlyEnqueuedWorkRuns() async throws {
        let harness = try Harness { _ in .success }
        let id = try await harness.enqueue()
        _ = try await harness.executor.execute(id)
        #expect(try await harness.executor.execute(id) == .notRunnable(.succeeded))
        await #expect(throws: WorkStoreError.self) { try await harness.executor.execute(WorkID()) }
    }

    // MARK: Periodic

    @Test func periodicWorkReschedulesAfterSuccessAndFailure() async throws {
        let results = Box<[WorkResult]>([.success("first"), .failure])
        let harness = try Harness { _ in await results.popFirst() ?? .success }
        let request = WorkRequest.periodic(
            workerName: ScriptedWorker.name, interval: .seconds(3600), flex: .seconds(600), backoff: noJitter
        )
        let id = try await harness.enqueue(request)

        let first = try await harness.executor.execute(id)
        #expect(first == .rescheduled(nextRunAt: harness.clock.now.addingTimeInterval(3000)))
        #expect(try await harness.record(id).output?.decode(String.self) == "first")

        harness.clock.advance(by: .seconds(3000))
        #expect(try await harness.executor.execute(id) == .rescheduled(nextRunAt: harness.clock.now.addingTimeInterval(3000)))
        let record = try await harness.record(id)
        #expect(record.state == .enqueued)
        #expect(record.retryCount == 0)
    }

    // MARK: Expiry, checkpoints, cancellation

    @Test func expiryRequeuesWithoutUsingAnAttempt() async throws {
        let started = Signal()
        let harness = try Harness { _ in
            started.fire()
            try await sleepUntilCancelled()
            return .success
        }
        let id = try await harness.enqueue(backoff: .exponential(initialDelay: .seconds(1), jitter: 0, maxAttempts: 1))
        async let outcome = harness.executor.execute(id)
        await started.wait()
        harness.clock.advance(by: .seconds(20))

        #expect(try await harness.executor.expireRunningWork() == [id])
        #expect(try await outcome == .expired)

        let record = try await harness.record(id)
        #expect(record.state == .enqueued)
        #expect(record.nextRunAt == harness.clock.now)
        #expect(record.retryCount == 0)
        #expect(try await harness.store.history(for: id).map(\.event) == [.start, .expire])
        #expect(await harness.executor.runningIDs.isEmpty)
    }

    @Test func resumesFromCheckpointAfterExpiry() async throws {
        let reachedFive = Signal()
        let processed = Box<[Int]>([])
        let harness = try Harness { context in
            let start = context.lastCheckpoint(Int.self) ?? 0
            for item in start..<10 {
                await processed.append(item)
                try await context.checkpoint(item + 1)
                if item == 4, context.runAttemptCount == 1 {
                    reachedFive.fire()
                    try await sleepUntilCancelled()
                }
            }
            return .success(start)
        }
        let id = try await harness.enqueue()

        async let firstRun = harness.executor.execute(id)
        await reachedFive.wait()
        try await harness.executor.expireRunningWork()
        #expect(try await firstRun == .expired)
        #expect(try await harness.record(id).progress?.decode(Int.self) == 5)

        #expect(try await harness.executor.execute(id) == .succeeded)
        let record = try await harness.record(id)
        #expect(try record.output?.decode(Int.self) == 5)
        #expect(await processed.value == Array(0..<10))
        #expect(record.runAttemptCount == 2)
    }

    @Test func maxAgeAppliesEvenIfRunsKeepExpiring() async throws {
        let started = Signal()
        let harness = try Harness { _ in
            started.fire()
            try await sleepUntilCancelled()
            return .success
        }
        let id = try await harness.enqueue(backoff: .linear(initialDelay: .seconds(1), maxAge: .seconds(60)))
        async let outcome = harness.executor.execute(id)
        await started.wait()
        try await harness.executor.expireRunningWork()
        _ = try await outcome

        harness.clock.advance(by: .seconds(61))
        #expect(try await harness.executor.execute(id) == .failed)
    }

    @Test func cancellingRunningWorkStopsWorker() async throws {
        let started = Signal()
        let harness = try Harness { _ in
            started.fire()
            try await sleepUntilCancelled()
            return .success
        }
        let id = try await harness.enqueue()
        async let outcome = harness.executor.execute(id)
        await started.wait()

        #expect(try await harness.executor.cancel(id))
        #expect(try await outcome == .cancelled)
        #expect(try await harness.record(id).state == .cancelled)
    }

    @Test func lateResultAfterCancelIsIgnored() async throws {
        let started = Signal()
        let harness = try Harness { _ in
            started.fire()
            // Ignores cancellation and reports success anyway.
            try? await sleepUntilCancelled()
            return .success("too late")
        }
        let id = try await harness.enqueue()
        async let outcome = harness.executor.execute(id)
        await started.wait()
        try await harness.executor.cancel(id)

        #expect(try await outcome == .cancelled)
        let record = try await harness.record(id)
        #expect(record.state == .cancelled)
        #expect(record.output == nil)
    }

    @Test func cancelPendingAndFinishedWork() async throws {
        let harness = try Harness { _ in .success }
        let pending = try await harness.enqueue()
        #expect(try await harness.executor.cancel(pending))
        #expect(try await harness.record(pending).state == .cancelled)
        #expect(try await harness.executor.cancel(pending) == false)
    }

    @Test func sameWorkNeverRunsTwiceAtOnce() async throws {
        let started = Signal()
        let release = Signal()
        let harness = try Harness { _ in
            started.fire()
            await release.wait()
            return .success
        }
        let id = try await harness.enqueue()
        async let first = harness.executor.execute(id)
        await started.wait()

        #expect(try await harness.executor.execute(id) == .alreadyRunning)
        release.fire()
        #expect(try await first == .succeeded)
    }

    // MARK: Running due work

    @Test func runDueWorkRunsOnlyDueWork() async throws {
        let harness = try Harness { _ in .success }
        let due = try await harness.enqueue()
        let later = try await harness.enqueue(delay: .seconds(60))

        let outcomes = try await harness.executor.runDueWork()
        #expect(outcomes == [due: .succeeded])
        #expect(try await harness.record(later).state == .enqueued)
    }

    @Test func runDueWorkRespectsConcurrencyLimit() async throws {
        let gauge = Gauge()
        let harness = try Harness { _ in
            await gauge.enter()
            try await Task.sleep(for: .milliseconds(20))
            await gauge.leave()
            return .success
        }
        var ids: [WorkID] = []
        for _ in 0..<10 { ids.append(try await harness.enqueue()) }

        let outcomes = try await harness.executor.runDueWork(maxConcurrent: 3)
        #expect(outcomes.count == 10)
        #expect(outcomes.values.allSatisfy { $0 == .succeeded })
        #expect(await gauge.peak == 3)
    }

    @Test func runDueWorkTriesEachWorkOncePerCall() async throws {
        // Retry with zero delay makes the work due again immediately.
        let runs = Box<Int>(0)
        let harness = try Harness { _ in await runs.increment(); return .retry }
        _ = try await harness.enqueue(backoff: .linear(initialDelay: .zero, jitter: 0))
        _ = try await harness.executor.runDueWork()
        #expect(await runs.value == 1)
    }

    @Test func expiryStopsRunDueWorkFromStartingMore() async throws {
        let started = Signal()
        let harness = try Harness { _ in
            started.fire()
            try await sleepUntilCancelled()
            return .success
        }
        for _ in 0..<5 { _ = try await harness.enqueue() }

        async let outcomes = harness.executor.runDueWork(maxConcurrent: 1)
        await started.wait()
        try await harness.executor.expireRunningWork()

        let results = try await outcomes
        #expect(results.count == 1)
        #expect(results.values.first == .expired)
        #expect(try await harness.store.count(in: .enqueued) == 5)
    }

    @Test func usesInjectedClockForTimestamps() async throws {
        let harness = try Harness { _ in .success }
        let id = try await harness.enqueue()
        let fixed = Date(timeIntervalSinceReferenceDate: 123_456)
        harness.clock.set(to: fixed)
        _ = try await harness.executor.execute(id)
        let record = try await harness.record(id)
        #expect(record.updatedAt == fixed)
        #expect(try await harness.store.history(for: id).allSatisfy { $0.at == fixed })
    }
}

/// Tracks how many workers run at once.
private actor Gauge {
    private(set) var current = 0
    private(set) var peak = 0

    func enter() {
        current += 1
        peak = max(peak, current)
    }

    func leave() { current -= 1 }
}

extension WorkExecutorTests {
    // MARK: Windows and termination

    @Test func expiringAWindowOnlyStopsItsOwnWork() async throws {
        let started = Signal()
        let harness = try Harness { _ in
            started.fire()
            try await sleepUntilCancelled()
            return .success
        }
        let first = try await harness.enqueue()
        let second = try await harness.enqueue()
        let windowA = WorkWindow()
        let windowB = WorkWindow()

        let runA = Task { try await harness.executor.runDueWork(maxConcurrent: 1, in: windowA) }
        await started.wait()
        let runB = Task { try await harness.executor.runDueWork(maxConcurrent: 1, in: windowB) }
        await started.wait()

        #expect(try await harness.executor.expire(windowA) == [first])
        #expect(try await runA.value == [first: .expired])
        #expect(windowA.isClosed)
        #expect(await harness.executor.runningIDs == [second])
        #expect(try await harness.record(second).state == .running)

        #expect(try await harness.executor.expire(windowB) == [second])
        #expect(try await runB.value == [second: .expired])
    }

    @Test func closedWindowStartsNothing() async throws {
        let harness = try Harness { _ in .success }
        let id = try await harness.enqueue()
        let window = WorkWindow()
        window.close()

        #expect(try await harness.executor.runDueWork(in: window).isEmpty)
        #expect(try await harness.record(id).state == .enqueued)
    }

    @Test func terminateAbandonsRunningWorkWithoutSaving() async throws {
        let started = Signal()
        let harness = try Harness { _ in
            started.fire()
            try? await sleepUntilCancelled()
            return .success   // a late result from a killed app must not be saved
        }
        let id = try await harness.enqueue()
        let other = try await harness.enqueue()

        let run = Task { try await harness.executor.execute(id) }
        await started.wait()
        await harness.executor.terminate()

        #expect(try await run.value == .abandoned)
        #expect(try await harness.record(id).state == .running)
        #expect(try await harness.executor.execute(other) == .abandoned)
        #expect(try await harness.executor.runDueWork().isEmpty)
        #expect(try await harness.record(other).state == .enqueued)
        #expect(try await harness.store.recoverInterruptedWork(at: harness.clock.now) == [id])
    }
}

extension WorkExecutorTests {
    // MARK: Chains

    @Test func workerGetsItsPrerequisiteOutputAsInput() async throws {
        let harness = try Harness { .success(try $0.input(Int.self) + 1) }
        let (records, dependencies) = WorkChain(WorkRequest(workerName: ScriptedWorker.name, input: try WorkData(1)))
            .then(WorkRequest(workerName: ScriptedWorker.name))
            .makeRecords(uniqueName: nil, at: harness.clock.now)
        try await harness.store.insert(records, dependencies: dependencies)

        #expect(try await harness.executor.runDueWork() == [records[0].id: .succeeded, records[1].id: .succeeded])
        #expect(try await harness.record(records[1].id).output?.decode(Int.self) == 3)
    }

    @Test func workCancelledInTheStoreWhileRunningEndsCancelled() async throws {
        let started = Signal()
        let release = Signal()
        let harness = try Harness { _ in
            started.fire()
            await release.wait()
            return .success
        }
        let id = try await harness.enqueue()
        let run = Task { try await harness.executor.execute(id) }
        await started.wait()

        // As a unique-work `replace` does: cancelled on disk, not through the executor.
        try await harness.store.transition(id, on: .cancel, at: harness.clock.now)
        release.fire()

        #expect(try await run.value == .cancelled)
        #expect(try await harness.record(id).state == .cancelled)
    }
}

extension WorkExecutorTests {
    // MARK: Constraints

    @Test func unmetConstraintsDontStartWorkOrCountAnAttempt() async throws {
        let harness = try Harness { _ in .success }
        harness.conditions.current = DeviceConditions(network: .metered, isCharging: false)
        let id = try await harness.enqueue(
            WorkRequest(workerName: ScriptedWorker.name, constraints: [.network(.unmetered), .requiresCharging, .batteryNotLow])
        )

        #expect(try await harness.executor.execute(id) == .constraintsNotMet([.network(.unmetered), .requiresCharging]))
        let record = try await harness.record(id)
        #expect(record.state == .enqueued)
        #expect(record.runAttemptCount == 0)
        #expect(try await harness.store.history(for: id).isEmpty)

        harness.conditions.current = DeviceConditions()
        #expect(try await harness.executor.execute(id) == .succeeded)
    }

    @Test func runDueWorkSkipsUnmetWorkWithoutUsingASlot() async throws {
        let harness = try Harness { _ in .success }
        harness.conditions.current = DeviceConditions(network: .offline)
        var blocked: [WorkID] = []
        for _ in 0..<10 {
            blocked.append(try await harness.enqueue(WorkRequest(workerName: ScriptedWorker.name, constraints: [.network(.connected)])))
        }
        harness.clock.advance(by: .seconds(1))   // the runnable one is due last
        let runnable = try await harness.enqueue()

        let outcomes = try await harness.executor.runDueWork(maxConcurrent: 1)

        #expect(outcomes[runnable] == .succeeded)
        #expect(blocked.allSatisfy { outcomes[$0] == .constraintsNotMet([.network(.connected)]) })
        #expect(try await harness.store.count(in: .enqueued) == 10)
    }

    @Test func losingAConstraintStopsOnlyTheWorkThatNeedsIt() async throws {
        let started = Signal()
        let harness = try Harness { _ in
            started.fire()
            try await sleepUntilCancelled()
            return .success
        }
        let needsWiFi = try await harness.enqueue(WorkRequest(workerName: ScriptedWorker.name, constraints: [.network(.unmetered)]))
        let anyNetwork = try await harness.enqueue(WorkRequest(workerName: ScriptedWorker.name, constraints: [.network(.connected)]))
        let run = Task { try await harness.executor.runDueWork() }
        await started.wait()
        await started.wait()

        let lost = DeviceConditions(network: .metered)
        #expect(try await harness.executor.stopWork(unmetIn: lost) == [needsWiFi])
        let record = try await harness.record(needsWiFi)
        #expect(record.state == .enqueued)
        #expect(record.retryCount == 0)
        #expect(try await harness.store.history(for: needsWiFi).last?.event == .expire)
        #expect(try await harness.record(anyNetwork).state == .running)

        try await harness.executor.expireRunningWork()
        #expect(try await run.value == [needsWiFi: .expired, anyNetwork: .expired])
    }
}

extension WorkExecutorTests {
    // MARK: Foreground loop

    private func state(_ id: WorkID, _ harness: Harness) async throws -> WorkState {
        try await harness.record(id).state
    }

    @Test func foregroundLoopRunsWorkAsItArrivesAndFallsDue() async throws {
        let harness = try Harness { _ in .success }
        let window = WorkWindow()
        let wake = WakeSignal()
        let loop = Task { try await harness.executor.runContinuously(in: window, wake: wake) }

        let now = try await harness.enqueue()
        wake.fire()
        #expect(try await eventually { try await state(now, harness) == .succeeded })

        let later = try await harness.enqueue(delay: .seconds(60))
        wake.fire()
        try await Task.sleep(for: .milliseconds(20))
        #expect(try await state(later, harness) == .enqueued)
        harness.clock.advance(by: .seconds(60))   // no wake needed: the loop sleeps until it's due
        #expect(try await eventually { try await state(later, harness) == .succeeded })

        window.close()
        wake.fire()
        try await loop.value
    }

    @Test func foregroundLoopStartsNewWorkWhileLongWorkRuns() async throws {
        let release = Signal()
        let harness = try Harness { context in
            if context.tags.contains("long") { await release.wait() }
            return .success
        }
        let window = WorkWindow()
        let wake = WakeSignal()
        let loop = Task { try await harness.executor.runContinuously(maxConcurrent: 2, in: window, wake: wake) }
        let long = try await harness.enqueue(WorkRequest(workerName: ScriptedWorker.name, tags: ["long"]))
        wake.fire()
        #expect(try await eventually { try await state(long, harness) == .running })

        let quick = try await harness.enqueue()
        wake.fire()
        #expect(try await eventually { try await state(quick, harness) == .succeeded })
        #expect(try await state(long, harness) == .running)

        // Closing the window lets running work finish but starts nothing new.
        window.close()
        wake.fire()
        let afterClose = try await harness.enqueue()
        release.fire()
        try await loop.value
        #expect(try await state(long, harness) == .succeeded)
        #expect(try await state(afterClose, harness) == .enqueued)
    }

    @Test func foregroundLoopKeepsToTheConcurrencyLimit() async throws {
        let gauge = Gauge()
        let harness = try Harness { _ in
            await gauge.enter()
            try await Task.sleep(for: .milliseconds(5))
            await gauge.leave()
            return .success
        }
        var ids: [WorkID] = []
        for _ in 0..<12 { ids.append(try await harness.enqueue()) }
        let window = WorkWindow()
        let wake = WakeSignal()
        let loop = Task { try await harness.executor.runContinuously(maxConcurrent: 3, in: window, wake: wake) }

        #expect(try await eventually { try await harness.store.count(in: .succeeded) == 12 })
        #expect(await gauge.peak == 3)
        window.close()
        wake.fire()
        try await loop.value
    }

    @Test func foregroundLoopWaitsForConstraintsUntilWoken() async throws {
        let harness = try Harness { _ in .success }
        harness.conditions.current = DeviceConditions(network: .metered)
        let id = try await harness.enqueue(WorkRequest(workerName: ScriptedWorker.name, constraints: [.network(.unmetered)]))
        let window = WorkWindow()
        let wake = WakeSignal()
        let loop = Task { try await harness.executor.runContinuously(in: window, wake: wake) }

        try await Task.sleep(for: .milliseconds(20))
        #expect(try await state(id, harness) == .enqueued)
        harness.conditions.current = DeviceConditions()
        wake.fire()
        #expect(try await eventually { try await state(id, harness) == .succeeded })

        window.close()
        wake.fire()
        try await loop.value
    }
}
