extension WorkRequest {
    /// Creates a one-time request for `worker` with no input.
    public init<W: Worker>(
        _ worker: W.Type,
        constraints: Constraints = Constraints(),
        backoff: BackoffPolicy = .default,
        tags: Set<String> = [],
        initialDelay: Duration = .zero,
        id: WorkID = WorkID()
    ) {
        self.init(
            workerName: W.name, constraints: constraints, backoff: backoff,
            tags: tags, initialDelay: initialDelay, id: id
        )
    }

    /// Creates a one-time request for `worker`, encoding `input` as JSON.
    ///
    /// - Throws: `EncodingError` if `input` can't be encoded.
    public init<W: Worker>(
        _ worker: W.Type,
        input: some Encodable,
        constraints: Constraints = Constraints(),
        backoff: BackoffPolicy = .default,
        tags: Set<String> = [],
        initialDelay: Duration = .zero,
        id: WorkID = WorkID()
    ) throws {
        self.init(
            workerName: W.name, input: try WorkData(input), constraints: constraints, backoff: backoff,
            tags: tags, initialDelay: initialDelay, id: id
        )
    }

    /// Creates a periodic request for `worker` with no input.
    /// See ``periodic(workerName:interval:flex:input:constraints:backoff:tags:initialDelay:id:)`` for how timing works.
    public static func periodic<W: Worker>(
        _ worker: W.Type,
        interval: Duration,
        flex: Duration? = nil,
        constraints: Constraints = Constraints(),
        backoff: BackoffPolicy = .default,
        tags: Set<String> = [],
        initialDelay: Duration = .zero,
        id: WorkID = WorkID()
    ) -> WorkRequest {
        periodic(
            workerName: W.name, interval: interval, flex: flex, constraints: constraints,
            backoff: backoff, tags: tags, initialDelay: initialDelay, id: id
        )
    }

    /// Creates a periodic request for `worker`, encoding `input` as JSON.
    ///
    /// - Throws: `EncodingError` if `input` can't be encoded.
    public static func periodic<W: Worker>(
        _ worker: W.Type,
        interval: Duration,
        flex: Duration? = nil,
        input: some Encodable,
        constraints: Constraints = Constraints(),
        backoff: BackoffPolicy = .default,
        tags: Set<String> = [],
        initialDelay: Duration = .zero,
        id: WorkID = WorkID()
    ) throws -> WorkRequest {
        periodic(
            workerName: W.name, interval: interval, flex: flex, input: try WorkData(input),
            constraints: constraints, backoff: backoff, tags: tags, initialDelay: initialDelay, id: id
        )
    }
}
