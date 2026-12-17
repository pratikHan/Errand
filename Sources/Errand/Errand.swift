import Foundation

/// Errand: durable, constraint-aware background work for Apple platforms.
///
/// Apps enqueue work with constraints, retries and chains. Errand runs that work
/// whenever the system allows and never loses it, but it does not promise exact timing.
public enum ErrandInfo {
    /// The library's semantic version.
    public static let version = "0.0.1"
}

/// The entry point: enqueue durable work and let Errand run it whenever the system grants time.
///
/// Create one `Errand` at launch, register its background tasks before launch finishes, then start it:
///
/// ```swift
/// var workers = WorkerRegistry()
/// try workers.register { CompressPhoto() }
/// let errand = try Errand(workers: workers, backend: backend)
/// errand.registerBackgroundTasks()        // in didFinishLaunching
/// Task { try await errand.start() }
///
/// try await errand.enqueue(WorkRequest(CompressPhoto.self, input: photo))
/// ```
///
/// Errand saves every request before `enqueue` returns, then asks the backend for a background window
/// at the earliest time any work is due. Each window runs all due work until it's done or the system
/// takes the time back; stopped work goes back in the queue and resumes from its last checkpoint.
public actor Errand {
    /// Where Errand keeps its database unless told otherwise: `Application Support/Errand/Errand.sqlite`.
    public static var defaultStoreURL: URL {
        URL.applicationSupportDirectory.appending(components: "Errand", "Errand.sqlite")
    }

    private let store: WorkStore
    private let registry: WorkerRegistry
    private let executor: WorkExecutor
    private let backend: any SchedulerBackend
    private let clock: any WorkClock
    private let maxConcurrentWork: Int

    private var startTask: Task<Void, any Error>?
    private var isTerminated = false
    /// Bumped by each ``scheduleBackgroundWork()`` call, so a stale plan never replaces a newer one.
    private var scheduleVersion = 0
    private var submittedVersion = 0

    /// Opens Errand's store and prepares to run work.
    ///
    /// - Parameters:
    ///   - storeURL: Where to keep the database. Use the same URL on every launch.
    ///   - workers: Every worker any saved work may need. Register them all, every launch.
    ///   - backend: The service that grants background time.
    ///   - clock: The source of the current time.
    ///   - maxConcurrentWork: How many workers may run at once.
    ///   - errorClassifier: Decides which thrown errors are retried.
    /// - Throws: An error if the store can't be opened.
    public init(
        storeURL: URL = Errand.defaultStoreURL,
        workers: WorkerRegistry,
        backend: any SchedulerBackend,
        clock: any WorkClock = SystemWorkClock(),
        maxConcurrentWork: Int = 4,
        errorClassifier: ErrorClassifier = .default
    ) throws {
        let store = try WorkStore(url: storeURL)
        self.store = store
        self.registry = workers
        self.executor = WorkExecutor(store: store, registry: workers, clock: clock, errorClassifier: errorClassifier)
        self.backend = backend
        self.clock = clock
        self.maxConcurrentWork = max(maxConcurrentWork, 1)
    }

    // MARK: Lifecycle

    /// Registers Errand's background task handler with the backend.
    ///
    /// Call this once, before the app finishes launching. The system can launch the app in the
    /// background just to run a task, and only delivers it if the handler is already registered.
    public nonisolated func registerBackgroundTasks() {
        backend.register { [self] task in
            // Set up expiry before anything else: the system may take the time back at any moment.
            let window = WorkWindow()
            task.expirationHandler = { [executor] in
                window.close()
                Task { try? await executor.expire(window) }
            }
            Task { await self.run(task, in: window) }
        }
    }

    /// Recovers work interrupted by a crash or kill, and asks for background time again.
    ///
    /// Call this on every launch. Force-quitting an app makes the system drop its pending requests,
    /// so they're submitted again here. Safe to call more than once; recovery only happens the first time.
    /// Background windows call it themselves before running anything.
    public func start() async throws {
        if let startTask { return try await startTask.value }
        let task = Task { [store, clock] in
            _ = try await store.recoverInterruptedWork(at: clock.now)
        }
        startTask = task
        do {
            try await task.value
        } catch {
            startTask = nil
            throw error
        }
        await scheduleBackgroundWork()
    }

    // MARK: Enqueueing

    /// Saves a request and asks for background time to run it.
    ///
    /// - Returns: The request's ID.
    /// - Throws: ``ErrandError/unknownWorker(_:)`` if no worker is registered for the request,
    ///   or an error if it can't be saved.
    @discardableResult
    public func enqueue(_ request: WorkRequest) async throws -> WorkID {
        try await enqueue([request])
        return request.id
    }

    /// Saves several requests at once: either all are saved or none are.
    ///
    /// - Throws: ``ErrandError/unknownWorker(_:)`` if any request has no registered worker,
    ///   or an error if they can't be saved.
    public func enqueue(_ requests: [WorkRequest]) async throws {
        for request in requests where !registry.names.contains(request.workerName) {
            throw ErrandError.unknownWorker(request.workerName)
        }
        let now = clock.now
        try await store.insert(requests.map { WorkRecord(request: $0, enqueuedAt: now) })
        await scheduleBackgroundWork()
    }

    // MARK: Cancelling

    /// Cancels work. If it's running, its worker is cancelled too.
    ///
    /// - Returns: `false` if the work had already finished.
    /// - Throws: ``ErrandError/notFound(_:)`` if there's no work with this ID.
    @discardableResult
    public func cancel(_ id: WorkID) async throws -> Bool {
        let cancelled: Bool
        do {
            cancelled = try await executor.cancel(id)
        } catch WorkStoreError.notFound(let id) {
            throw ErrandError.notFound(id)
        }
        await scheduleBackgroundWork()
        return cancelled
    }

    /// Cancels all unfinished work tagged with `tag`.
    ///
    /// - Returns: How many pieces of work were cancelled.
    @discardableResult
    public func cancelAll(taggedWith tag: String) async throws -> Int {
        try await cancel(store.records(taggedWith: tag))
    }

    /// Cancels all unfinished work.
    ///
    /// - Returns: How many pieces of work were cancelled.
    @discardableResult
    public func cancelAll() async throws -> Int {
        try await cancel(store.allRecords())
    }

    // MARK: Reading

    /// The current status of a piece of work, or `nil` if there's none with this ID.
    public func info(for id: WorkID) async throws -> WorkInfo? {
        try await store.record(id)?.info
    }

    /// The status of all work tagged with `tag`, oldest first.
    public func infos(taggedWith tag: String) async throws -> [WorkInfo] {
        try await store.records(taggedWith: tag).map(\.info)
    }

    /// The status of all work, oldest first.
    public func allInfos() async throws -> [WorkInfo] {
        try await store.allRecords().map(\.info)
    }

    // MARK: Package

    /// Stops this instance as if the app had been killed: running workers are cancelled,
    /// nothing more is saved or submitted, and every later call fails.
    package func terminate() async {
        isTerminated = true
        await executor.terminate()
        await store.close()
    }

    // MARK: Private

    /// Runs due work in a granted background window, then asks for the next window.
    private func run(_ task: any BackgroundTask, in window: WorkWindow) async {
        var succeeded = true
        do {
            try await start()
            try await executor.runDueWork(maxConcurrent: maxConcurrentWork, in: window)
        } catch {
            succeeded = false
        }
        // A killed app completes nothing.
        guard !isTerminated else { return }
        await scheduleBackgroundWork()
        task.setTaskCompleted(success: succeeded && !window.isClosed)
    }

    private func cancel(_ records: [WorkRecord]) async throws -> Int {
        var count = 0
        for record in records where !record.state.isFinished {
            if try await executor.cancel(record.id) { count += 1 }
        }
        await scheduleBackgroundWork()
        return count
    }

    /// Submits a request for each kind of window the waiting work needs, and cancels the rest.
    ///
    /// Failures are ignored: the work is saved either way and runs at the next chance,
    /// and the next enqueue, cancel or window tries again.
    private func scheduleBackgroundWork() async {
        scheduleVersion += 1
        let version = scheduleVersion
        guard !isTerminated else { return }
        let pending: PendingWorkSummary?
        do {
            pending = try await store.pendingWorkSummary()
        } catch {
            return
        }
        // Calls can interleave at the `await`. A later call read the store after this one's change
        // was saved, so if it has already submitted, its plan is at least as new as this one.
        guard !isTerminated, version > submittedVersion else { return }
        submittedVersion = version
        let requests = BackgroundSchedule.requests(for: pending)
        for kind in BackgroundTaskKind.allCases {
            if let request = requests[kind] {
                try? backend.submit(request)
            } else {
                backend.cancel(kind)
            }
        }
    }
}

/// An error from ``Errand``.
public enum ErrandError: Error, Sendable, Hashable {
    /// No worker is registered under this name.
    case unknownWorker(String)
    /// There's no work with this ID.
    case notFound(WorkID)
}
