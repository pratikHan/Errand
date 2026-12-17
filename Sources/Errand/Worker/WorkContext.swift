/// What a ``Worker`` gets for one run: its input, its last checkpoint, and a way to save progress.
public struct WorkContext: Sendable {
    /// The work's identifier.
    public let id: WorkID
    /// Which run this is, starting at 1. Includes runs cut short by expiry or a crash.
    public let runAttemptCount: Int
    /// The work's tags.
    public let tags: Set<String>
    /// The raw input. Usually you'll call ``input(_:)`` instead.
    public let inputData: WorkData
    /// The raw checkpoint saved by an earlier run, if any. Usually you'll call ``lastCheckpoint(_:)`` instead.
    public let checkpointData: WorkData?

    private let saveCheckpoint: @Sendable (WorkData) async throws -> Void

    package init(
        id: WorkID,
        runAttemptCount: Int,
        tags: Set<String>,
        inputData: WorkData,
        checkpointData: WorkData?,
        saveCheckpoint: @escaping @Sendable (WorkData) async throws -> Void
    ) {
        self.id = id
        self.runAttemptCount = runAttemptCount
        self.tags = tags
        self.inputData = inputData
        self.checkpointData = checkpointData
        self.saveCheckpoint = saveCheckpoint
    }

    /// Decodes the input as `type`.
    ///
    /// - Throws: `DecodingError` if the input is missing or isn't a `Value`. By default that fails
    ///   the work instead of retrying it, because bad input won't fix itself.
    public func input<Value: Decodable>(_ type: Value.Type = Value.self) throws -> Value {
        try inputData.decode(type)
    }

    /// The checkpoint saved by an earlier run, or `nil` if there's none or it isn't a `Value`.
    ///
    /// This is the checkpoint as it was when this run started. Checkpoints saved during this run
    /// aren't reflected.
    public func lastCheckpoint<Value: Decodable>(_ type: Value.Type = Value.self) -> Value? {
        try? checkpointData?.decode(type)
    }

    /// Saves `progress` to disk so a later run can continue from it, then checks for cancellation.
    ///
    /// Call this regularly in long work. If the run has been cancelled (for example because
    /// background time ran out), the progress is still saved and then `CancellationError` is thrown.
    public func checkpoint(_ progress: some Encodable) async throws {
        try await saveCheckpoint(WorkData(progress))
        try Task.checkCancellation()
    }
}
