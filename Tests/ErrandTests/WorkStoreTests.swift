import Foundation
import Testing
@testable import Errand

/// A fixed point in time so tests don't depend on the wall clock.
private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func at(_ seconds: Double) -> Date {
    t0.addingTimeInterval(seconds)
}

private func makeRecord(
    _ workerName: String = "worker",
    tags: Set<String> = [],
    uniqueName: String? = nil,
    initialDelay: Duration = .zero,
    isBlocked: Bool = false,
    enqueuedAt: Date = t0
) -> WorkRecord {
    WorkRecord(
        request: WorkRequest(workerName: workerName, tags: tags, initialDelay: initialDelay),
        uniqueName: uniqueName,
        isBlocked: isBlocked,
        enqueuedAt: enqueuedAt
    )
}

/// A fresh directory that's deleted when the test ends.
private final class TemporaryDirectory {
    let url = FileManager.default.temporaryDirectory.appending(path: "ErrandTests-\(UUID().uuidString)")
    var storeURL: URL { url.appending(path: "work.sqlite") }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

@Suite struct WorkStoreTests {
    // MARK: Insert and read

    @Test func insertedRecordRoundTrips() async throws {
        let store = try WorkStore()
        var record = WorkRecord(
            request: .periodic(
                workerName: "sync",
                interval: .seconds(3600),
                input: try WorkData(["photo": 1]),
                constraints: [.network(.unmetered), .requiresCharging],
                backoff: .linear(initialDelay: .seconds(5), maxAttempts: 3),
                tags: ["a", "b"]
            ),
            uniqueName: "sync-all",
            enqueuedAt: t0
        )
        record.runAttemptCount = 2
        record.retryCount = 1
        record.progress = try WorkData(40)
        record.output = .empty
        try await store.insert(record)

        #expect(try await store.record(record.id) == record)
        #expect(try await store.record(WorkID()) == nil)
    }

    @Test func newRecordScheduling() {
        let delayed = makeRecord(initialDelay: .seconds(90))
        #expect(delayed.state == .enqueued)
        #expect(delayed.nextRunAt == at(90))
        let blocked = makeRecord(initialDelay: .seconds(90), isBlocked: true)
        #expect(blocked.state == .blocked)
        #expect(blocked.nextRunAt == nil)
    }

    @Test func duplicateIDIsRejected() async throws {
        let store = try WorkStore()
        let record = makeRecord()
        try await store.insert(record)
        await #expect { try await store.insert(record) } throws: { ($0 as? SQLiteError)?.isConstraintViolation == true }
        #expect(try await store.count() == 1)
    }

    @Test func batchInsertIsAllOrNothing() async throws {
        let store = try WorkStore()
        let existing = makeRecord()
        try await store.insert(existing)
        let batch = [makeRecord(tags: ["x"]), makeRecord(tags: ["x"]), existing]
        await #expect(throws: SQLiteError.self) { try await store.insert(batch) }
        #expect(try await store.count() == 1)
        #expect(try await store.records(taggedWith: "x").isEmpty)
    }

    @Test func queriesByStateTagAndUniqueName() async throws {
        let store = try WorkStore()
        let a = makeRecord("a", tags: ["photos", "backup"], uniqueName: "u1")
        let b = makeRecord("b", tags: ["photos"], isBlocked: true)
        let c = makeRecord("c", tags: ["logs"], uniqueName: "u1")
        try await store.insert([a, b, c])

        #expect(try await store.allRecords().map(\.id) == [a.id, b.id, c.id])
        #expect(try await store.records(in: .enqueued).map(\.id) == [a.id, c.id])
        #expect(try await store.records(in: .blocked).map(\.id) == [b.id])
        #expect(try await store.records(taggedWith: "photos").map(\.id) == [a.id, b.id])
        #expect(try await store.records(taggedWith: "none").isEmpty)
        #expect(try await store.records(uniqueName: "u1").map(\.id) == [a.id, c.id])
        #expect(try await store.count(in: .enqueued) == 2)
        #expect(try await store.count() == 3)
    }

    // MARK: Due work

    @Test func dueRecordsAreEnqueuedAndDueSoonestFirst() async throws {
        let store = try WorkStore()
        let late = makeRecord("late", initialDelay: .seconds(60))
        let early = makeRecord("early", initialDelay: .seconds(10))
        let future = makeRecord("future", initialDelay: .seconds(600))
        let blocked = makeRecord("blocked", isBlocked: true)
        try await store.insert([late, early, future, blocked])

        #expect(try await store.dueRecords(at: at(5)).isEmpty)
        #expect(try await store.dueRecords(at: at(60)).map(\.id) == [early.id, late.id])
        #expect(try await store.dueRecords(at: at(60), limit: 1).map(\.id) == [early.id])
        #expect(try await store.earliestNextRunAt() == at(10))
    }

    @Test func earliestNextRunAtIsNilWhenNothingWaits() async throws {
        let store = try WorkStore()
        #expect(try await store.earliestNextRunAt() == nil)
        try await store.insert(makeRecord(isBlocked: true))
        #expect(try await store.earliestNextRunAt() == nil)
    }

    // MARK: Transitions

    @Test func transitionSavesStateChangesAndHistory() async throws {
        let store = try WorkStore()
        let record = makeRecord()
        try await store.insert(record)

        let running = try await store.transition(record.id, on: .start, at: at(1)) { $0.runAttemptCount += 1 }
        #expect(running.state == .running)
        #expect(running.runAttemptCount == 1)
        #expect(running.nextRunAt == nil)
        #expect(running.updatedAt == at(1))

        let done = try await store.transition(record.id, on: .succeed, at: at(2)) { $0.output = try? WorkData("ok") }
        #expect(done.state == .succeeded)
        #expect(done.finishedAt == at(2))
        #expect(try await store.record(record.id) == done)

        #expect(try await store.history(for: record.id) == [
            WorkTransition(event: .start, from: .enqueued, to: .running, at: at(1)),
            WorkTransition(event: .succeed, from: .running, to: .succeeded, at: at(2)),
        ])
    }

    @Test func invalidTransitionChangesNothing() async throws {
        let store = try WorkStore()
        let record = makeRecord(isBlocked: true)
        try await store.insert(record)
        await #expect(throws: WorkStateError.invalidTransition(from: .blocked, event: .start)) {
            try await store.transition(record.id, on: .start, at: at(1)) { $0.runAttemptCount = 99 }
        }
        #expect(try await store.record(record.id) == record)
        #expect(try await store.history(for: record.id).isEmpty)
    }

    @Test func transitionOnMissingRecordThrows() async throws {
        let store = try WorkStore()
        let id = WorkID()
        await #expect(throws: WorkStoreError.notFound(id)) { try await store.transition(id, on: .start, at: t0) }
    }

    @Test func updateClosureCannotChangeState() async throws {
        let store = try WorkStore()
        let record = makeRecord()
        try await store.insert(record)
        let result = try await store.transition(record.id, on: .start, at: at(1)) { $0.state = .succeeded }
        #expect(result.state == .running)
        #expect(try await store.record(record.id)?.state == .running)
    }

    @Test func enqueuedAlwaysHasNextRunAt() async throws {
        let store = try WorkStore()
        let record = makeRecord()
        try await store.insert(record)
        try await store.transition(record.id, on: .start, at: at(1))
        // Retry with a backoff date.
        let retried = try await store.transition(record.id, on: .retry, at: at(2)) { $0.nextRunAt = at(32) }
        #expect(retried.nextRunAt == at(32))
        try await store.transition(record.id, on: .start, at: at(40))
        // Expiry without a date: due immediately.
        let expired = try await store.transition(record.id, on: .expire, at: at(41))
        #expect(expired.nextRunAt == at(41))
    }

    @Test func saveProgressKeepsState() async throws {
        let store = try WorkStore()
        let record = makeRecord()
        try await store.insert(record)
        try await store.transition(record.id, on: .start, at: at(1))
        try await store.saveProgress(try WorkData(75), for: record.id, at: at(2))

        let saved = try #require(try await store.record(record.id))
        #expect(saved.state == .running)
        #expect(try saved.progress?.decode(Int.self) == 75)
        #expect(saved.updatedAt == at(2))

        let missing = WorkID()
        await #expect(throws: WorkStoreError.notFound(missing)) {
            try await store.saveProgress(.empty, for: missing, at: at(3))
        }
    }

    // MARK: Recovery and pruning

    @Test func recoveryRequeuesOnlyRunningWork() async throws {
        let store = try WorkStore()
        let running = makeRecord("running")
        let waiting = makeRecord("waiting", initialDelay: .seconds(500))
        let blocked = makeRecord("blocked", isBlocked: true)
        try await store.insert([running, waiting, blocked])
        try await store.transition(running.id, on: .start, at: at(1))

        let recovered = try await store.recoverInterruptedWork(at: at(100))
        #expect(recovered == [running.id])

        let record = try #require(try await store.record(running.id))
        #expect(record.state == .enqueued)
        #expect(record.nextRunAt == at(100))
        #expect(try await store.history(for: running.id).last
            == WorkTransition(event: .recover, from: .running, to: .enqueued, at: at(100)))
        #expect(try await store.record(waiting.id) == waiting)
        #expect(try await store.record(blocked.id) == blocked)
        #expect(try await store.recoverInterruptedWork(at: at(101)).isEmpty)
    }

    @Test func pruneDeletesOnlyOldFinishedWorkWithTagsAndHistory() async throws {
        let store = try WorkStore()
        let old = makeRecord("old", tags: ["t"])
        let recent = makeRecord("recent", tags: ["t"])
        let pending = makeRecord("pending", tags: ["t"])
        try await store.insert([old, recent, pending])
        try await store.transition(old.id, on: .cancel, at: at(10))
        try await store.transition(recent.id, on: .cancel, at: at(100))

        #expect(try await store.prune(finishedBefore: at(50)) == 1)
        #expect(try await store.record(old.id) == nil)
        #expect(try await store.history(for: old.id).isEmpty)
        #expect(try await store.records(taggedWith: "t").map(\.id) == [recent.id, pending.id])
        #expect(try await store.prune(finishedBefore: at(50)) == 0)
    }

    // MARK: Durability

    @Test func dataSurvivesReopening() async throws {
        let directory = TemporaryDirectory()
        let record = makeRecord(tags: ["persisted"])
        do {
            let store = try WorkStore(url: directory.storeURL)
            try await store.insert(record)
            try await store.transition(record.id, on: .start, at: at(1))
        }
        // The first store is gone, as if the app had been killed and relaunched.
        let reopened = try WorkStore(url: directory.storeURL)
        let saved = try #require(try await reopened.record(record.id))
        #expect(saved.state == .running)
        #expect(try await reopened.records(taggedWith: "persisted").map(\.id) == [record.id])
        #expect(try await reopened.recoverInterruptedWork(at: at(2)) == [record.id])
    }

    @Test func notADatabaseFileThrows() throws {
        let directory = TemporaryDirectory()
        try FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: true)
        try Data(repeating: 0xAB, count: 4096).write(to: directory.storeURL)
        #expect(throws: SQLiteError.self) { try WorkStore(url: directory.storeURL) }
    }

    @Test func newerSchemaVersionIsRejected() throws {
        let directory = TemporaryDirectory()
        _ = try WorkStore(url: directory.storeURL)
        let db = try SQLiteConnection(path: directory.storeURL.path(percentEncoded: false))
        try db.execute("PRAGMA user_version = 99")
        #expect(throws: WorkStoreError.unsupportedSchemaVersion(found: 99, supported: WorkStore.schemaVersion)) {
            try WorkStore(url: directory.storeURL)
        }
    }

    @Test func corruptRequestIsReported() async throws {
        let directory = TemporaryDirectory()
        let record = makeRecord()
        try await WorkStore(url: directory.storeURL).insert(record)
        let db = try SQLiteConnection(path: directory.storeURL.path(percentEncoded: false))
        try db.execute("UPDATE work SET request = x'00'")
        let store = try WorkStore(url: directory.storeURL)
        await #expect { try await store.record(record.id) } throws: { error in
            guard case .corruptRecord(let id, _) = error as? WorkStoreError else { return false }
            return id == record.id.description
        }
    }

    // MARK: Scale (NFR-4, NFR-5)

    @Test func manyConcurrentInsertsAreAllSaved() async throws {
        let store = try WorkStore()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<500 {
                group.addTask { try await store.insert(makeRecord("w\(index)", tags: ["bulk"])) }
            }
            try await group.waitForAll()
        }
        #expect(try await store.count() == 500)
        #expect(try await store.records(taggedWith: "bulk").count == 500)
    }

    @Test func handlesTenThousandRecords() async throws {
        let directory = TemporaryDirectory()
        let store = try WorkStore(url: directory.storeURL)
        let records = (0..<10_000).map { index in
            makeRecord(tags: index.isMultiple(of: 100) ? ["rare"] : ["common"], initialDelay: .seconds(Double(index)))
        }
        try await store.insert(records)

        #expect(try await store.count() == 10_000)
        #expect(try await store.records(taggedWith: "rare").count == 100)
        #expect(try await store.dueRecords(at: at(9), limit: 50).count == 10)
        #expect(try await store.earliestNextRunAt() == t0)
    }

    @Test func recoveringOneThousandJobsTakesUnder50ms() async throws {
        // Best of three, so other tests running in parallel don't decide the result.
        var elapsed = Duration.seconds(3600)
        for _ in 0..<3 {
            let directory = TemporaryDirectory()
            let store = try WorkStore(url: directory.storeURL)
            let records = (0..<1_000).map { _ in
                var record = makeRecord()
                record.state = .running
                record.nextRunAt = nil
                return record
            }
            try await store.insert(records)

            let clock = ContinuousClock()
            let start = clock.now
            let recovered = try await store.recoverInterruptedWork(at: at(1))
            elapsed = min(elapsed, clock.now - start)
            #expect(recovered.count == 1_000)
        }

        // Simulators on shared CI runners can be many times slower than a device, so the
        // NFR-5 time budget is only enforced on the host; it's measured on a device in Step 7.
        #if !targetEnvironment(simulator)
        #expect(elapsed < .milliseconds(50), "recovery took \(elapsed)")
        #endif
    }
}

extension WorkStoreTests {
    // MARK: Scheduling summary and closing

    @Test func pendingSummaryIsNilWhenNothingWaits() async throws {
        let store = try WorkStore()
        #expect(try await store.pendingWorkSummary() == nil)
        try await store.insert(makeRecord(isBlocked: true))
        #expect(try await store.pendingWorkSummary() == nil)
    }

    @Test func pendingSummaryCombinesWaitingWork() async throws {
        let store = try WorkStore()
        let both: Constraints = [.network(.connected), .requiresCharging]
        try await store.insert([
            WorkRecord(request: WorkRequest(workerName: "a", constraints: both, initialDelay: .seconds(60)), enqueuedAt: t0),
            WorkRecord(request: WorkRequest(workerName: "b", constraints: [.network(.unmetered)], initialDelay: .seconds(30)), enqueuedAt: t0),
        ])
        #expect(try await store.pendingWorkSummary() == PendingWorkSummary(
            earliestNextRunAt: at(30), allRequireNetwork: true, allRequireExternalPower: false
        ))

        try await store.insert(makeRecord(initialDelay: .seconds(90)))
        #expect(try await store.pendingWorkSummary() == PendingWorkSummary(
            earliestNextRunAt: at(30), allRequireNetwork: false, allRequireExternalPower: false
        ))
    }

    @Test func pendingSummaryIgnoresWorkThatIsNotEnqueued() async throws {
        let store = try WorkStore()
        let running = makeRecord()
        try await store.insert([running, WorkRecord(request: WorkRequest(workerName: "w", constraints: [.requiresCharging]), enqueuedAt: at(5))])
        try await store.transition(running.id, on: .start, at: t0)
        #expect(try await store.pendingWorkSummary() == PendingWorkSummary(
            earliestNextRunAt: at(5), allRequireNetwork: false, allRequireExternalPower: true
        ))
    }

    @Test func closedStoreRejectsEveryCall() async throws {
        let directory = TemporaryDirectory()
        let store = try WorkStore(url: directory.storeURL)
        let record = makeRecord()
        try await store.insert(record)
        await store.close()
        await store.close()

        await #expect(throws: SQLiteError.self) { try await store.record(record.id) }
        await #expect(throws: SQLiteError.self) { try await store.transition(record.id, on: .start, at: t0) }

        // Nothing was lost: a new connection sees the saved record.
        let reopened = try WorkStore(url: directory.storeURL)
        #expect(try await reopened.record(record.id)?.state == .enqueued)
    }
}

extension WorkStoreTests {
    // MARK: Chains

    /// Inserts `chain` and returns its records' IDs, stage by stage.
    private func insert(_ chain: WorkChain, into store: WorkStore, uniqueName: String? = nil) async throws -> [WorkID] {
        let (records, dependencies) = chain.makeRecords(uniqueName: uniqueName, at: t0)
        try await store.insert(records, dependencies: dependencies)
        return records.map(\.id)
    }

    private func state(_ id: WorkID, in store: WorkStore) async throws -> WorkState? {
        try await store.record(id)?.state
    }

    /// Runs `id` to success with `output`.
    private func succeed(_ id: WorkID, output: WorkData? = nil, in store: WorkStore, at time: Date = at(10)) async throws {
        try await store.transition(id, on: .start, at: time)
        try await store.transition(id, on: .succeed, at: time) { $0.output = output }
    }

    @Test func successUnblocksTheNextStageWithItsOutput() async throws {
        let store = try WorkStore()
        let b = WorkRequest(workerName: "b", initialDelay: .seconds(5))
        let ids = try await insert(WorkChain(makeRecord().request).then(b), into: store)
        #expect(try await store.prerequisites(of: ids[1]) == [ids[0]])
        #expect(try await store.dependents(of: ids[0]) == [ids[1]])

        try await succeed(ids[0], output: try WorkData("compressed"), in: store)

        let next = try #require(try await store.record(ids[1]))
        #expect(next.state == .enqueued)
        #expect(try next.input.decode(String.self) == "compressed")
        #expect(next.nextRunAt == at(15))   // its own initial delay, from when it was unblocked
        #expect(try await store.history(for: ids[1]).map(\.event) == [.unblock])
    }

    @Test func fanInWaitsForEveryPrerequisite() async throws {
        let store = try WorkStore()
        let ids = try await insert(WorkChain([makeRecord().request, makeRecord().request]).then(makeRecord().request), into: store)

        try await succeed(ids[1], output: try WorkData(2), in: store)
        #expect(try await state(ids[2], in: store) == .blocked)
        try await succeed(ids[0], output: try WorkData(1), in: store)

        let joined = try #require(try await store.record(ids[2]))
        #expect(joined.state == .enqueued)
        #expect(try joined.input.decode([Int].self) == [1, 2])   // stage order, not finish order
    }

    @Test func failureFailsEverythingAfterIt() async throws {
        let store = try WorkStore()
        let ids = try await insert(WorkChain(makeRecord().request).then(makeRecord().request).then(makeRecord().request), into: store)
        try await store.transition(ids[0], on: .start, at: t0)
        try await store.transition(ids[0], on: .fail, at: at(3))

        #expect(try await state(ids[1], in: store) == .failed)
        #expect(try await state(ids[2], in: store) == .failed)
        #expect(try await store.record(ids[2])?.finishedAt == at(3))
    }

    @Test func failureInOneBranchFailsTheJoinStraightAway() async throws {
        let store = try WorkStore()
        let ids = try await insert(WorkChain([makeRecord().request, makeRecord().request]).then(makeRecord().request), into: store)
        try await store.transition(ids[1], on: .start, at: t0)   // still running
        try await store.transition(ids[0], on: .fail, at: t0)
        #expect(try await state(ids[2], in: store) == .failed)
        #expect(try await state(ids[1], in: store) == .running)
    }

    @Test func runDependentsPolicyRunsAfterFailure() async throws {
        let store = try WorkStore()
        let ids = try await insert(
            WorkChain([makeRecord().request, makeRecord().request]).then(makeRecord().request).onFailure(.runDependents),
            into: store
        )
        try await store.transition(ids[0], on: .fail, at: t0)
        #expect(try await state(ids[2], in: store) == .blocked)
        try await succeed(ids[1], output: try WorkData(7), in: store)

        let next = try #require(try await store.record(ids[2]))
        #expect(next.state == .enqueued)
        #expect(try next.input.decode([Int].self) == [7])
    }

    @Test func cancellationCascadesEvenWithRunDependents() async throws {
        let store = try WorkStore()
        let ids = try await insert(
            WorkChain(makeRecord().request).then([makeRecord().request, makeRecord().request]).then(makeRecord().request)
                .onFailure(.runDependents),
            into: store
        )
        try await store.transition(ids[0], on: .cancel, at: t0)
        for id in ids {
            #expect(try await state(id, in: store) == .cancelled)
        }
    }

    // MARK: Unique work

    @Test func uniqueKeepLeavesExistingWorkAlone() async throws {
        let store = try WorkStore()
        let first = WorkChain(makeRecord().request).makeRecords(uniqueName: "sync", at: t0)
        #expect(try await store.insertUnique(first.records, dependencies: [], name: "sync", policy: .keep, at: t0).outcome == .enqueued)

        let second = WorkChain(makeRecord().request).makeRecords(uniqueName: "sync", at: t0)
        let result = try await store.insertUnique(second.records, dependencies: [], name: "sync", policy: .keep, at: t0)
        #expect(result.outcome == .kept)
        #expect(try await store.records(uniqueName: "sync").map(\.id) == [first.records[0].id])

        // Once the existing work has finished, the name is free again.
        try await succeed(first.records[0].id, in: store)
        #expect(try await store.insertUnique(second.records, dependencies: [], name: "sync", policy: .keep, at: t0).outcome == .enqueued)
    }

    @Test func uniqueReplaceCancelsTheWholeExistingChain() async throws {
        let store = try WorkStore()
        let old = try await insert(WorkChain(makeRecord().request).then(makeRecord().request), into: store, uniqueName: "sync")
        try await store.transition(old[0], on: .start, at: t0)

        let new = WorkChain(makeRecord().request).makeRecords(uniqueName: "sync", at: at(1))
        let result = try await store.insertUnique(new.records, dependencies: [], name: "sync", policy: .replace, at: at(1))

        #expect(result.outcome == .replaced)
        #expect(result.cancelled == [old[0]])   // the blocked one was cancelled by the cascade
        #expect(try await state(old[0], in: store) == .cancelled)
        #expect(try await state(old[1], in: store) == .cancelled)
        #expect(try await state(new.records[0].id, in: store) == .enqueued)
    }

    @Test func uniqueAppendWaitsForTheExistingLeaves() async throws {
        let store = try WorkStore()
        let old = try await insert(WorkChain(makeRecord().request).then([makeRecord().request, makeRecord().request]), into: store, uniqueName: "sync")
        try await succeed(old[0], in: store)
        try await succeed(old[1], output: try WorkData("b"), in: store)   // finished: not a leaf any more

        let new = WorkChain(makeRecord().request).then(makeRecord().request).makeRecords(uniqueName: "sync", at: at(20))
        let result = try await store.insertUnique(new.records, dependencies: new.dependencies, name: "sync", policy: .append, at: at(20))
        let ids = new.records.map(\.id)

        #expect(result.outcome == .appended)
        #expect(try await state(ids[0], in: store) == .blocked)
        #expect(try await store.prerequisites(of: ids[0]) == [old[2]])
        #expect(try await store.prerequisites(of: ids[1]) == [ids[0]])

        try await succeed(old[2], output: try WorkData("c"), in: store, at: at(30))
        let next = try #require(try await store.record(ids[0]))
        #expect(next.state == .enqueued)
        #expect(try next.input.decode(String.self) == "c")
    }

    @Test func uniqueAppendWithNothingUnfinishedJustEnqueues() async throws {
        let store = try WorkStore()
        let new = WorkChain(makeRecord().request).makeRecords(uniqueName: "sync", at: t0)
        #expect(try await store.insertUnique(new.records, dependencies: [], name: "sync", policy: .append, at: t0).outcome == .enqueued)
        #expect(try await state(new.records[0].id, in: store) == .enqueued)
    }

    @Test func uniqueAppendAfterPeriodicWorkIsRejected() async throws {
        let store = try WorkStore()
        let periodic = WorkRecord(request: .periodic(workerName: "sync", interval: .seconds(3600)), uniqueName: "sync", enqueuedAt: t0)
        try await store.insert(periodic)

        let new = WorkChain(makeRecord().request).makeRecords(uniqueName: "sync", at: t0)
        await #expect(throws: ErrandError.cannotAppendToPeriodicWork("sync")) {
            try await store.insertUnique(new.records, dependencies: [], name: "sync", policy: .append, at: t0)
        }
        #expect(try await store.record(new.records[0].id) == nil)
    }

    @Test func pruneKeepsFinishedPrerequisitesOfUnfinishedWork() async throws {
        let store = try WorkStore()
        let ids = try await insert(WorkChain([makeRecord().request, makeRecord().request]).then(makeRecord().request), into: store)
        try await succeed(ids[0], output: try WorkData(1), in: store, at: at(1))

        #expect(try await store.prune(finishedBefore: at(100)) == 0)   // the join still needs its output

        try await succeed(ids[1], output: try WorkData(2), in: store, at: at(2))
        #expect(try await store.record(ids[2])?.input.decode([Int].self) == [1, 2])
        try await succeed(ids[2], in: store, at: at(3))
        #expect(try await store.prune(finishedBefore: at(100)) == 3)
    }
}

extension WorkStoreTests {
    // MARK: Change ticks

    @Test(.timeLimit(.minutes(1))) func everyWriteTicks() async throws {
        let store = try WorkStore()
        var ticks = store.changes.stream().makeAsyncIterator()
        let record = makeRecord()

        try await store.insert(record)
        #expect(await ticks.next() != nil)
        try await store.transition(record.id, on: .start, at: t0)
        #expect(await ticks.next() != nil)
        try await store.saveProgress(try WorkData(1), for: record.id, at: t0)
        #expect(await ticks.next() != nil)
        try await store.recoverInterruptedWork(at: t0)
        #expect(await ticks.next() != nil)
        #expect(try await store.makeDue(record.id, at: t0) == false)   // already due
        #expect(await ticks.next() != nil)

        await store.close()
        #expect(await ticks.next() == nil)   // closing ends the stream
    }

    @Test func makeDueOnlyMovesEnqueuedWorkForward() async throws {
        let store = try WorkStore()
        let later = makeRecord(initialDelay: .seconds(60))
        try await store.insert(later)
        #expect(try await store.makeDue(later.id, at: at(10)))
        #expect(try await store.record(later.id)?.nextRunAt == at(10))
        #expect(try await store.makeDue(later.id, at: at(20)) == false)   // already due: unchanged
        #expect(try await store.record(later.id)?.nextRunAt == at(10))

        try await store.transition(later.id, on: .cancel, at: at(21))
        #expect(try await store.makeDue(later.id, at: at(22)) == false)
    }
}
