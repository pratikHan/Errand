/// A unit of background work your app defines.
///
/// Errand creates a fresh worker for every run, using the factory you registered in a
/// ``WorkerRegistry``. Work is matched to its worker by ``name``, so the name must stay the same
/// across app versions for already-enqueued work to keep running.
///
/// ```swift
/// struct CompressPhoto: Worker {
///     static let name = "compress-photo"
///
///     func run(_ context: WorkContext) async throws -> WorkResult {
///         let photo = try context.input(PhotoRef.self)
///         let start = context.lastCheckpoint(Int.self) ?? 0
///         for chunk in start..<photo.chunkCount {
///             compress(chunk)
///             try await context.checkpoint(chunk + 1)   // saves progress, then stops here if cancelled
///         }
///         return .success(CompressedPhoto(url: output))
///     }
/// }
/// ```
///
/// A run can be stopped at any moment, for example when iOS's background time runs out, and work
/// may run more than once. Make `run` safe to repeat, and call ``WorkContext/checkpoint(_:)`` often.
public protocol Worker: Sendable {
    /// A stable name that identifies this worker type in persisted work.
    static var name: String { get }

    /// Does the work.
    ///
    /// Return ``WorkResult/success`` or ``WorkResult/failure``, or ``WorkResult/retry`` to try again
    /// later under the request's ``BackoffPolicy``. A thrown error is retried or failed according to
    /// the ``ErrorClassifier``. When the task is cancelled, stop promptly.
    func run(_ context: WorkContext) async throws -> WorkResult
}

/// What a ``Worker`` run produced.
public struct WorkResult: Sendable {
    /// The kind of result.
    public enum Outcome: Sendable, Hashable {
        /// The work is done.
        case success
        /// The work should run again later.
        case retry
        /// The work failed and shouldn't be retried.
        case failure
    }

    /// The kind of result.
    public let outcome: Outcome
    /// The value to save as the work's output, if any. Errand encodes it as JSON.
    public let output: (any Encodable & Sendable)?

    private init(_ outcome: Outcome, output: (any Encodable & Sendable)?) {
        self.outcome = outcome
        self.output = output
    }

    /// The work succeeded with no output.
    public static let success = WorkResult(.success, output: nil)

    /// The work succeeded with `output`. In a chain, the output becomes the next worker's input.
    public static func success(_ output: some Encodable & Sendable) -> WorkResult {
        WorkResult(.success, output: output)
    }

    /// The work should run again after a backoff delay.
    public static let retry = WorkResult(.retry, output: nil)

    /// The work failed permanently with no output.
    public static let failure = WorkResult(.failure, output: nil)

    /// The work failed permanently, saving `output`, for example a description of what went wrong.
    public static func failure(_ output: some Encodable & Sendable) -> WorkResult {
        WorkResult(.failure, output: output)
    }
}
