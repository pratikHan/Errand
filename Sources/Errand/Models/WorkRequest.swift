/// A description of work to run: which worker, with what input, under which conditions.
///
/// Create one-time work with ``init(workerName:input:constraints:backoff:tags:initialDelay:id:)``
/// and repeating work with ``periodic(workerName:interval:flex:input:constraints:backoff:tags:initialDelay:id:)``.
/// Requests are values; enqueueing one saves it to disk before it's acknowledged.
public struct WorkRequest: Sendable, Hashable, Codable, Identifiable {
    /// Whether work runs once or repeats.
    public enum Kind: Sendable, Hashable, Codable {
        /// Runs until it succeeds, fails or is cancelled.
        case oneTime
        /// Repeats about every `interval`, preferably within the last `flex` of each interval.
        ///
        /// iOS decides the real timing. The work may run much later than requested, never earlier.
        case periodic(interval: Duration, flex: Duration)
    }

    /// The shortest allowed periodic interval: 15 minutes.
    ///
    /// iOS rarely grants background time more often than this, so shorter intervals would only mislead.
    public static let minimumPeriodicInterval: Duration = .seconds(15 * 60)

    /// The request's unique identifier.
    public let id: WorkID
    /// The registered name of the worker type that runs this work.
    public let workerName: String
    /// Whether the work runs once or repeats.
    public let kind: Kind
    /// The input passed to the worker.
    public let input: WorkData
    /// Conditions that must hold before each run.
    public let constraints: Constraints
    /// How retries are spaced, and when to give up.
    public let backoff: BackoffPolicy
    /// Labels for finding, observing or cancelling groups of work.
    public let tags: Set<String>
    /// How long after enqueue the first run may start. At least zero.
    public let initialDelay: Duration

    /// Creates a one-time work request.
    public init(
        workerName: String,
        input: WorkData = .empty,
        constraints: Constraints = Constraints(),
        backoff: BackoffPolicy = .default,
        tags: Set<String> = [],
        initialDelay: Duration = .zero,
        id: WorkID = WorkID()
    ) {
        self.init(
            id: id, workerName: workerName, kind: .oneTime, input: input,
            constraints: constraints, backoff: backoff, tags: tags, initialDelay: initialDelay
        )
    }

    /// Creates a periodic work request.
    ///
    /// `interval` is raised to ``minimumPeriodicInterval`` if shorter. `flex` is clamped to `0...interval`;
    /// a `nil` flex means the whole interval.
    public static func periodic(
        workerName: String,
        interval: Duration,
        flex: Duration? = nil,
        input: WorkData = .empty,
        constraints: Constraints = Constraints(),
        backoff: BackoffPolicy = .default,
        tags: Set<String> = [],
        initialDelay: Duration = .zero,
        id: WorkID = WorkID()
    ) -> WorkRequest {
        let interval = max(interval, minimumPeriodicInterval)
        let flex = min(max(flex ?? interval, .zero), interval)
        return WorkRequest(
            id: id, workerName: workerName, kind: .periodic(interval: interval, flex: flex), input: input,
            constraints: constraints, backoff: backoff, tags: tags, initialDelay: initialDelay
        )
    }

    private init(
        id: WorkID,
        workerName: String,
        kind: Kind,
        input: WorkData,
        constraints: Constraints,
        backoff: BackoffPolicy,
        tags: Set<String>,
        initialDelay: Duration
    ) {
        self.id = id
        self.workerName = workerName
        self.kind = kind
        self.input = input
        self.constraints = constraints
        self.backoff = backoff
        self.tags = tags
        self.initialDelay = max(initialDelay, .zero)
    }

    /// Whether the work repeats.
    public var isPeriodic: Bool {
        if case .periodic = kind { true } else { false }
    }
}
