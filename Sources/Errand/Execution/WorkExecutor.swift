import Foundation

/// Runs persisted work: creates the worker, applies its result, and handles retry, expiry and cancellation.
///
/// Every state change goes through ``WorkStore``, so the outcome of a run is on disk before
/// ``execute(_:)`` returns. A given piece of work never runs twice at the same time in one executor.
///
/// Delivery is *at least once*: if a run is cut short (expiry, crash) its result is discarded and
/// the work runs again, resuming from its last checkpoint.
package actor WorkExecutor {
    /// What happened when the executor tried to run a piece of work.
    package enum Outcome: Sendable, Hashable {
        /// The worker succeeded; the work is finished.
        case succeeded
        /// Periodic work finished a period and is due again at `nextRunAt`.
        case rescheduled(nextRunAt: Date)
        /// The worker asked to retry, or threw a retryable error; it's due again at `nextRunAt`.
        case retrying(nextRunAt: Date)
        /// The work failed permanently.
        case failed
        /// The run was stopped because background time ran out or its constraints stopped being met;
        /// the work is due again now.
        case expired
        /// The work's constraints aren't met by the current device conditions, so it didn't start.
        /// It stays enqueued and no attempt is counted.
        case constraintsNotMet([Constraint])
        /// The work was cancelled.
        case cancelled
        /// No worker is registered for the work's name, so it failed.
        case unknownWorker
        /// The work wasn't `enqueued`, so it didn't run.
        case notRunnable(WorkState)
        /// The work is already running in this executor.
        case alreadyRunning
        /// The executor was terminated mid-run, as if the app had been killed. Nothing more was saved,
        /// so the work is still `running` on disk until the next launch recovers it.
        case abandoned
    }

    private enum StopReason {
        case expired
        case cancelled
        case terminated
    }

    private struct ActiveRun {
        let token: UUID
        let task: Task<WorkResult, any Error>
        let window: WorkWindow?
        let constraints: Constraints
        var stopReason: StopReason?
        /// Saves the `.expire` transition; the run waits for it so the store is current when it returns.
        var expiryWrite: Task<Void, any Error>?
    }

    private let store: WorkStore
    private let registry: WorkerRegistry
    private let clock: any WorkClock
    private let errorClassifier: ErrorClassifier
    private let conditions: @Sendable () -> DeviceConditions

    /// Work claimed by an ``execute(_:)`` call, from its first line until its result is saved.
    private var claimed: Set<WorkID> = []
    /// Work whose worker task is currently running.
    private var runs: [WorkID: ActiveRun] = [:]
    /// Claimed work that was cancelled before its worker task started.
    private var cancelledWhileStarting: Set<WorkID> = []
    /// Incremented by ``expireRunningWork()`` so in-flight calls notice the window has closed.
    private var generation = 0
    /// Set by ``terminate()``; nothing more is started or saved.
    private var isTerminated = false

    /// Creates an executor.
    package init(
        store: WorkStore,
        registry: WorkerRegistry,
        clock: any WorkClock = SystemWorkClock(),
        errorClassifier: ErrorClassifier = .default,
        conditions: @escaping @Sendable () -> DeviceConditions = { DeviceConditions() }
    ) {
        self.store = store
        self.registry = registry
        self.clock = clock
        self.errorClassifier = errorClassifier
        self.conditions = conditions
    }

    /// The IDs of work whose worker is running right now.
    package var runningIDs: Set<WorkID> { Set(runs.keys) }

    /// Runs one piece of work now, whether or not it's due, and saves the result.
    ///
    /// - Throws: ``WorkStoreError/notFound(_:)``, or a store error if saving fails.
    package func execute(_ id: WorkID) async throws -> Outcome {
        try await execute(id, generation: generation, window: nil)
    }

    /// Runs work in `window`, as part of the run identified by `startGeneration`.
    private func execute(_ id: WorkID, generation startGeneration: Int, window: WorkWindow?) async throws -> Outcome {
        guard !isTerminated else { return .abandoned }
        // Claim before the first `await`: actor methods can interleave at suspension points.
        guard claimed.insert(id).inserted else { return .alreadyRunning }
        defer {
            claimed.remove(id)
            cancelledWhileStarting.remove(id)
        }

        guard let record = try await store.record(id) else { throw WorkStoreError.notFound(id) }
        guard record.state == .enqueued else { return .notRunnable(record.state) }
        let unmet = record.request.constraints.unmet(in: conditions())
        guard unmet.isEmpty else { return .constraintsNotMet(unmet) }

        guard let worker = registry.makeWorker(named: record.request.workerName) else {
            try await store.transition(id, on: .fail, at: clock.now)
            return .unknownWorker
        }

        let started: WorkRecord
        do {
            started = try await store.transition(id, on: .start, at: clock.now) { $0.runAttemptCount += 1 }
        } catch let error as WorkStateError {
            // Cancelled between the read above and now.
            guard case .invalidTransition(let from, _) = error else { throw error }
            return .notRunnable(from)
        }

        // `maxAge` is checked here too: expired runs never reach the retry check below.
        if started.retryCount > 0 || started.runAttemptCount > 1, isTooOld(started) {
            try await store.transition(id, on: .fail, at: clock.now)
            return .failed
        }

        // Terminated while the start was being saved: leave the work `running` for recovery.
        guard !isTerminated else { return .abandoned }

        // `cancel(_:)` ran while the start was being saved; it has already marked the work cancelled.
        guard !cancelledWhileStarting.contains(id) else { return .cancelled }

        // The background window closed while this run was starting.
        guard generation == startGeneration, window?.isClosed != true else {
            try await store.transition(id, on: .expire, at: clock.now)
            return .expired
        }

        let token = UUID()
        let context = WorkContext(
            id: id,
            runAttemptCount: started.runAttemptCount,
            tags: started.request.tags,
            inputData: started.input,
            checkpointData: started.progress
        ) { [self] progress in
            try await saveCheckpoint(progress, for: id, token: token)
        }
        let task = Task { try await worker.run(context) }
        runs[id] = ActiveRun(
            token: token, task: task, window: window, constraints: started.request.constraints,
            stopReason: nil, expiryWrite: nil
        )

        let result = await task.result
        let run = runs.removeValue(forKey: id)

        switch run?.stopReason {
        // The store was updated when the run was stopped; this run's result is discarded.
        case .expired:
            try await run?.expiryWrite?.value
            return .expired
        case .cancelled: return .cancelled
        case .terminated: return .abandoned
        case nil:
            do {
                return try await apply(result, to: started)
            } catch WorkStateError.invalidTransition(let from, _) {
                // Finished elsewhere while running, such as cancelled by a unique-work `replace`.
                return from == .cancelled ? .cancelled : .notRunnable(from)
            }
        }
    }

    /// Runs all due work, at most `maxConcurrent` at a time, until nothing more is due.
    ///
    /// Each piece of work runs at most once per call. Work whose constraints aren't met is skipped
    /// (reported as ``Outcome/constraintsNotMet(_:)``) and doesn't take a slot. Stops starting new work
    /// once `window` closes or ``expireRunningWork()`` is called.
    ///
    /// - Returns: The outcome for each piece of work that was tried.
    @discardableResult
    package func runDueWork(maxConcurrent: Int = 4, in window: WorkWindow? = nil) async throws -> [WorkID: Outcome] {
        let maxConcurrent = max(maxConcurrent, 1)
        let startGeneration = generation
        var attempted: Set<WorkID> = []
        var outcomes: [WorkID: Outcome] = [:]

        try await withThrowingTaskGroup(of: (WorkID, Outcome).self) { group in
            var inFlight = 0
            while true {
                // Refill free slots. Skipped work joins `attempted`, so each fetch reaches further down the queue.
                while !isTerminated, generation == startGeneration, window?.isClosed != true, inFlight < maxConcurrent {
                    let due = try await store.dueRecords(at: clock.now, limit: maxConcurrent + attempted.count + claimed.count)
                    let skip = attempted.union(claimed)
                    let fresh = due.filter { !skip.contains($0.id) }
                    guard !fresh.isEmpty else { break }
                    let conditions = conditions()
                    for record in fresh where inFlight < maxConcurrent {
                        let id = record.id
                        attempted.insert(id)
                        let unmet = record.request.constraints.unmet(in: conditions)
                        guard unmet.isEmpty else {
                            outcomes[id] = .constraintsNotMet(unmet)
                            continue
                        }
                        inFlight += 1
                        group.addTask { (id, try await self.execute(id, generation: startGeneration, window: window)) }
                    }
                }
                guard inFlight > 0, let (id, outcome) = try await group.next() else { break }
                inFlight -= 1
                outcomes[id] = outcome
            }
        }
        return outcomes
    }

    /// Runs work for as long as `window` stays open, as it becomes due: the foreground loop.
    ///
    /// Free slots (up to `maxConcurrent`) are filled whenever work finishes, `wake` fires (call it after
    /// enqueueing, cancelling or a change in conditions), or the next delayed work falls due on the clock.
    /// Work whose constraints aren't met is left waiting until the next wake.
    ///
    /// Once `window` closes no new work starts; this returns when the work already running has finished
    /// (or been stopped with ``expire(_:)``). Fire `wake` after closing it so an idle loop notices.
    package func runContinuously(maxConcurrent: Int = 4, in window: WorkWindow, wake: WakeSignal) async throws {
        let maxConcurrent = max(maxConcurrent, 1)
        try await withThrowingTaskGroup(of: LoopEvent.self) { group in
            // Started by this loop and not finished yet. `claimed` lags until each child task begins.
            var launched: Set<WorkID> = []
            var isWaiting = false
            while true {
                let isOpen = !isTerminated && !window.isClosed
                if isOpen {
                    var skipped: Set<WorkID> = []
                    while launched.count < maxConcurrent, !isTerminated, !window.isClosed {
                        let limit = maxConcurrent + launched.count + skipped.count + claimed.count
                        let due = try await store.dueRecords(at: clock.now, limit: limit)
                        let skip = launched.union(skipped).union(claimed)
                        let fresh = due.filter { !skip.contains($0.id) }
                        guard !fresh.isEmpty else { break }
                        let conditions = conditions()
                        for record in fresh where launched.count < maxConcurrent {
                            let id = record.id
                            guard record.request.constraints.isSatisfied(by: conditions) else {
                                skipped.insert(id)
                                continue
                            }
                            launched.insert(id)
                            let generation = generation
                            group.addTask {
                                // A store error for one run must not stop the loop; the run is retried later.
                                _ = try? await self.execute(id, generation: generation, window: window)
                                return .finished(id)
                            }
                        }
                    }
                    if !isWaiting {
                        let next = try await store.earliestNextRunAt(after: clock.now)
                        group.addTask { [clock] in
                            await Self.waitForWake(wake, clock: clock, until: next)
                            return .wake
                        }
                        isWaiting = true
                    }
                } else if launched.isEmpty {
                    break
                }
                guard let event = try await group.next() else { break }
                switch event {
                case .finished(let id): launched.remove(id)
                case .wake: isWaiting = false
                }
            }
            group.cancelAll()
        }
    }

    /// Stops every running worker because background time is up, and puts its work back in the queue.
    ///
    /// Call this from the system's expiration handler. The store is updated before this returns,
    /// even if a worker ignores cancellation. Expired work doesn't count as a failed attempt.
    ///
    /// - Returns: The IDs of the work that was stopped.
    @discardableResult
    package func expireRunningWork() async throws -> [WorkID] {
        generation += 1
        return try await expireRuns { _ in true }
    }

    /// Closes `window` and stops the work running in it, like ``expireRunningWork()``.
    /// Work running in other windows carries on.
    ///
    /// - Returns: The IDs of the work that was stopped.
    @discardableResult
    package func expire(_ window: WorkWindow) async throws -> [WorkID] {
        window.close()
        return try await expireRuns { $0.window === window }
    }

    /// Stops running work whose constraints `conditions` no longer meet, and puts it back in the queue,
    /// like ``expireRunningWork()``. It's due again straight away, and starts once its constraints are met.
    ///
    /// - Returns: The IDs of the work that was stopped.
    @discardableResult
    package func stopWork(unmetIn conditions: DeviceConditions) async throws -> [WorkID] {
        try await expireRuns { !$0.constraints.isSatisfied(by: conditions) }
    }

    /// Stops everything as if the app had been killed: workers are cancelled and nothing more is saved.
    ///
    /// Running work stays `running` on disk, and the next launch's recovery puts it back in the queue.
    package func terminate() {
        isTerminated = true
        generation += 1
        for (id, run) in runs where run.stopReason == nil {
            runs[id]?.stopReason = .terminated
            run.task.cancel()
        }
    }

    /// Cancels work. If it's running, its worker is cancelled too.
    ///
    /// - Returns: `false` if the work had already finished.
    /// - Throws: ``WorkStoreError/notFound(_:)``.
    @discardableResult
    package func cancel(_ id: WorkID) async throws -> Bool {
        if let run = runs[id], run.stopReason == nil {
            runs[id]?.stopReason = .cancelled
            run.task.cancel()
        } else if claimed.contains(id), runs[id] == nil {
            cancelledWhileStarting.insert(id)
        }
        do {
            try await store.transition(id, on: .cancel, at: clock.now)
            return true
        } catch WorkStateError.invalidTransition {
            return false
        }
    }

    // MARK: Private

    private enum LoopEvent: Sendable {
        case finished(WorkID)
        case wake
    }

    /// Returns when `wake` fires or the clock reaches `deadline`, whichever is first.
    private static func waitForWake(_ wake: WakeSignal, clock: any WorkClock, until deadline: Date?) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await wake.wait() }
            if let deadline {
                group.addTask { try? await clock.sleep(until: deadline) }
            }
            await group.next()
            group.cancelAll()
        }
    }

    private func expireRuns(where matches: (ActiveRun) -> Bool) async throws -> [WorkID] {
        guard !isTerminated else { return [] }
        let stopping = runs.filter { $0.value.stopReason == nil && matches($0.value) }
        let ids = Array(stopping.keys)
        let write = Task { [store, now = clock.now] in
            for id in ids {
                try await store.transition(id, on: .expire, at: now)
            }
        }
        for (id, run) in stopping {
            runs[id]?.stopReason = .expired
            runs[id]?.expiryWrite = write
            run.task.cancel()
        }
        try await write.value
        return ids
    }

    private func saveCheckpoint(_ progress: WorkData, for id: WorkID, token: UUID) async throws {
        // Ignore checkpoints from a run that has already been replaced.
        guard runs[id]?.token == token else { return }
        try await store.saveProgress(progress, for: id, at: clock.now)
    }

    private func apply(_ result: Result<WorkResult, any Error>, to record: WorkRecord) async throws -> Outcome {
        switch result {
        case .success(let workResult):
            switch workResult.outcome {
            case .success:
                let output: WorkData?
                do {
                    output = try encode(workResult.output)
                } catch {
                    return try await fail(record)
                }
                return try await finish(record, output: output)
            case .retry:
                return try await retryOrFail(record)
            case .failure:
                return try await fail(record, output: try? encode(workResult.output))
            }
        case .failure(let error):
            switch errorClassifier.disposition(for: error) {
            case .retry: return try await retryOrFail(record)
            case .fail: return try await fail(record)
            }
        }
    }

    /// Encodes a worker's output, or returns `nil` if there's none.
    private func encode(_ output: (any Encodable & Sendable)?) throws -> WorkData? {
        try output.map { try WorkData($0) }
    }

    private func finish(_ record: WorkRecord, output: WorkData?) async throws -> Outcome {
        if case .periodic = record.request.kind {
            return try await reschedule(record, output: output)
        }
        try await store.transition(record.id, on: .succeed, at: clock.now) { $0.output = output }
        return .succeeded
    }

    private func retryOrFail(_ record: WorkRecord) async throws -> Outcome {
        let now = clock.now
        let attempt = record.retryCount + 1
        let policy = record.request.backoff
        guard policy.allowsRetry(afterAttempt: attempt, age: age(of: record, at: now)) else {
            return try await fail(record)
        }
        let nextRunAt = now.addingTimeInterval(policy.delay(forAttempt: attempt).seconds)
        try await store.transition(record.id, on: .retry, at: now) {
            $0.retryCount = attempt
            $0.nextRunAt = nextRunAt
        }
        return .retrying(nextRunAt: nextRunAt)
    }

    private func fail(_ record: WorkRecord, output: WorkData? = nil) async throws -> Outcome {
        // Periodic work never fails for good; a failed period just waits for the next one.
        if case .periodic = record.request.kind {
            return try await reschedule(record, output: output)
        }
        try await store.transition(record.id, on: .fail, at: clock.now) { $0.output = output }
        return .failed
    }

    private func reschedule(_ record: WorkRecord, output: WorkData?) async throws -> Outcome {
        guard case .periodic(let interval, let flex) = record.request.kind else {
            preconditionFailure("reschedule called for one-time work")
        }
        let now = clock.now
        // The next period's flex window opens `interval - flex` from now.
        let nextRunAt = now.addingTimeInterval((interval - flex).seconds)
        try await store.transition(record.id, on: .reschedule, at: now) {
            $0.output = output
            $0.progress = nil
            $0.retryCount = 0
            $0.nextRunAt = nextRunAt
        }
        return .rescheduled(nextRunAt: nextRunAt)
    }

    private func isTooOld(_ record: WorkRecord) -> Bool {
        guard let maxAge = record.request.backoff.maxAge else { return false }
        return age(of: record, at: clock.now) >= maxAge
    }

    private func age(of record: WorkRecord, at now: Date) -> Duration {
        .seconds(max(now.timeIntervalSince(record.enqueuedAt), 0))
    }
}
