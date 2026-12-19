import Foundation

/// A read-only snapshot of a piece of work, for observing its progress.
///
/// Times are wall-clock `Date`s because they're persisted and must stay meaningful after a relaunch.
public struct WorkInfo: Sendable, Hashable, Codable, Identifiable {
    /// The work's identifier.
    public var id: WorkID
    /// The registered name of the worker type.
    public var workerName: String
    /// The current lifecycle state.
    public var state: WorkState
    /// The work's tags.
    public var tags: Set<String>
    /// The unique name the work was enqueued under, if any.
    public var uniqueName: String?
    /// How many times a worker has started running this work.
    public var runAttemptCount: Int
    /// The latest checkpoint the worker saved, if any.
    public var progress: WorkData?
    /// The worker's output once it has succeeded (or failed with output).
    public var output: WorkData?
    /// When the work was first enqueued.
    public var enqueuedAt: Date
    /// The earliest time the next run may start, or `nil` when no run is pending.
    public var nextRunAt: Date?

    /// Creates a snapshot.
    public init(
        id: WorkID,
        workerName: String,
        state: WorkState,
        tags: Set<String> = [],
        uniqueName: String? = nil,
        runAttemptCount: Int = 0,
        progress: WorkData? = nil,
        output: WorkData? = nil,
        enqueuedAt: Date,
        nextRunAt: Date? = nil
    ) {
        self.id = id
        self.workerName = workerName
        self.state = state
        self.tags = tags
        self.uniqueName = uniqueName
        self.runAttemptCount = runAttemptCount
        self.progress = progress
        self.output = output
        self.enqueuedAt = enqueuedAt
        self.nextRunAt = nextRunAt
    }
}

extension WorkInfo {
    /// The latest checkpoint decoded as `type`, or `nil` if there's none or it isn't a `Value`.
    public func progress<Value: Decodable>(_ type: Value.Type = Value.self) -> Value? {
        try? progress?.decode(type)
    }

    /// The output decoded as `type`, or `nil` if there's none.
    ///
    /// - Throws: `DecodingError` if the output isn't a `Value`.
    public func output<Value: Decodable>(_ type: Value.Type = Value.self) throws -> Value? {
        try output?.decode(type)
    }
}
