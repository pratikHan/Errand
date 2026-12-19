import Foundation

/// Everything the store keeps about one piece of work: the original request plus its changing status.
package struct WorkRecord: Sendable, Hashable, Identifiable {
    /// The request as the app enqueued it. Never changes.
    package let request: WorkRequest
    /// The current lifecycle state. Change it only through ``WorkStore/transition(_:on:at:update:)``.
    package var state: WorkState
    /// The unique name the work was enqueued under, if any.
    package var uniqueName: String?
    /// The input the worker gets: the request's own input, or its prerequisites' outputs once they finish.
    package var input: WorkData
    /// What happens to this work if a prerequisite fails.
    package var failurePolicy: ChainFailurePolicy
    /// How many times a worker has started this work.
    package var runAttemptCount: Int
    /// How many runs ended asking to retry. Unlike ``runAttemptCount``, runs cut short by
    /// expiry or a crash don't count; this is what ``BackoffPolicy`` limits apply to.
    package var retryCount: Int
    /// The latest checkpoint, if any.
    package var progress: WorkData?
    /// The worker's output, if any.
    package var output: WorkData?
    /// When the work was first enqueued.
    package var enqueuedAt: Date
    /// The earliest time the next run may start. `nil` while blocked, running or finished.
    package var nextRunAt: Date?
    /// When the record last changed.
    package var updatedAt: Date
    /// When the work reached a finished state, or `nil` if it hasn't.
    package var finishedAt: Date?

    package var id: WorkID { request.id }

    /// Creates the record for newly enqueued work.
    ///
    /// Unblocked work may first run `request.initialDelay` after `enqueuedAt`.
    /// Blocked work has no run time until it's unblocked.
    package init(
        request: WorkRequest,
        uniqueName: String? = nil,
        isBlocked: Bool = false,
        failurePolicy: ChainFailurePolicy = .failDependents,
        enqueuedAt: Date
    ) {
        self.init(
            request: request,
            state: isBlocked ? .blocked : .enqueued,
            uniqueName: uniqueName,
            input: request.input,
            failurePolicy: failurePolicy,
            runAttemptCount: 0,
            retryCount: 0,
            progress: nil,
            output: nil,
            enqueuedAt: enqueuedAt,
            nextRunAt: isBlocked ? nil : enqueuedAt.addingTimeInterval(request.initialDelay.seconds),
            updatedAt: enqueuedAt,
            finishedAt: nil
        )
    }

    init(
        request: WorkRequest,
        state: WorkState,
        uniqueName: String?,
        input: WorkData,
        failurePolicy: ChainFailurePolicy,
        runAttemptCount: Int,
        retryCount: Int,
        progress: WorkData?,
        output: WorkData?,
        enqueuedAt: Date,
        nextRunAt: Date?,
        updatedAt: Date,
        finishedAt: Date?
    ) {
        self.request = request
        self.state = state
        self.uniqueName = uniqueName
        self.input = input
        self.failurePolicy = failurePolicy
        self.runAttemptCount = runAttemptCount
        self.retryCount = retryCount
        self.progress = progress
        self.output = output
        self.enqueuedAt = enqueuedAt
        self.nextRunAt = nextRunAt
        self.updatedAt = updatedAt
        self.finishedAt = finishedAt
    }

    /// The public snapshot of this record.
    package var info: WorkInfo {
        WorkInfo(
            id: id,
            workerName: request.workerName,
            state: state,
            tags: request.tags,
            uniqueName: uniqueName,
            runAttemptCount: runAttemptCount,
            progress: progress,
            output: output,
            enqueuedAt: enqueuedAt,
            nextRunAt: nextRunAt
        )
    }
}

/// One entry in a record's state history.
public struct WorkTransition: Sendable, Hashable, Codable {
    /// The event that caused the change.
    public var event: WorkEvent
    /// The state before the event.
    public var from: WorkState
    /// The state after the event.
    public var to: WorkState
    /// When it happened.
    public var at: Date

    /// Creates a history entry.
    public init(event: WorkEvent, from: WorkState, to: WorkState, at: Date) {
        self.event = event
        self.from = from
        self.to = to
        self.at = at
    }
}
