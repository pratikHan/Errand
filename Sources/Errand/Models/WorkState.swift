/// The lifecycle state of a piece of work.
///
/// ```
/// enqueued ⇄ blocked
///    │ ▲
///    ▼ │ retry / expire / recover / reschedule
/// running ──► succeeded | failed | cancelled
/// ```
///
/// Any non-finished state can also move to `failed` or `cancelled`.
/// Use ``next(on:)`` to apply a ``WorkEvent``; it rejects transitions that aren't allowed.
public enum WorkState: String, Sendable, Hashable, Codable, CaseIterable {
    /// Waiting to run. Eligible as soon as its time and constraints allow.
    case enqueued
    /// Waiting on a prerequisite in a chain, or on constraints.
    case blocked
    /// A worker is running it right now.
    case running
    /// Finished successfully. Final.
    case succeeded
    /// Finished unsuccessfully and won't be retried. Final.
    case failed
    /// Cancelled by the app. Final.
    case cancelled

    /// Whether this is a final state that no event can leave.
    public var isFinished: Bool {
        switch self {
        case .succeeded, .failed, .cancelled: true
        case .enqueued, .blocked, .running: false
        }
    }

    /// Returns the state that follows `event`, or throws if the transition isn't allowed.
    ///
    /// This is a pure function: it has no side effects, so the whole state machine can be unit tested.
    ///
    /// - Throws: ``WorkStateError/invalidTransition(from:event:)``.
    public func next(on event: WorkEvent) throws(WorkStateError) -> WorkState {
        switch (self, event) {
        case (.enqueued, .block): .blocked
        case (.enqueued, .start): .running
        case (.blocked, .unblock): .enqueued
        case (.running, .succeed): .succeeded
        case (.running, .retry), (.running, .expire), (.running, .recover), (.running, .reschedule): .enqueued
        case (.enqueued, .fail), (.blocked, .fail), (.running, .fail): .failed
        case (.enqueued, .cancel), (.blocked, .cancel), (.running, .cancel): .cancelled
        default: throw .invalidTransition(from: self, event: event)
        }
    }
}

/// Something that happens to a piece of work and may change its ``WorkState``.
public enum WorkEvent: String, Sendable, Hashable, Codable, CaseIterable {
    /// A prerequisite hasn't finished, or constraints aren't met. `enqueued → blocked`.
    case block
    /// Whatever blocked the work is resolved. `blocked → enqueued`.
    case unblock
    /// A worker starts running. `enqueued → running`.
    case start
    /// The worker returned success. `running → succeeded`.
    case succeed
    /// A periodic worker finished one period and waits for the next. `running → enqueued`.
    case reschedule
    /// The worker asked to retry, or threw a retryable error. `running → enqueued`.
    case retry
    /// The system's background time ran out mid-run. `running → enqueued`. Never a failure.
    case expire
    /// On launch, work left `running` by a crash or kill is reset. `running → enqueued`.
    case recover
    /// The work failed permanently, or a prerequisite failed. Any unfinished state `→ failed`.
    case fail
    /// The app cancelled the work. Any unfinished state `→ cancelled`.
    case cancel
}

/// An error from the ``WorkState`` state machine.
public enum WorkStateError: Error, Sendable, Hashable {
    /// `event` isn't allowed in state `from`.
    case invalidTransition(from: WorkState, event: WorkEvent)
}
