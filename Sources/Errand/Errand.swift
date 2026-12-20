import Foundation

/// Errand: durable, constraint-aware background work for Apple platforms.
///
/// Apps enqueue work with constraints, retries and chains. Errand runs that work
/// whenever the system allows and never loses it, but it does not promise exact timing.
public enum ErrandInfo {
    /// The library's semantic version.
    public static let version = "0.1.0"
}

/// The entry point: enqueue durable work and let Errand run it whenever the system grants time.
///
/// Create one `Errand` at launch, register its background tasks before launch finishes, then start it:
///
/// ```swift
/// var workers = WorkerRegistry()
/// try workers.register { CompressPhoto() }
/// let errand = try Errand(workers: workers)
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

    let store: WorkStore
    private let registry: WorkerRegistry
    let executor: WorkExecutor
    private let backend: any SchedulerBackend
    let clock: any WorkClock
    private let conditions: any DeviceConditionsMonitor
    private let lifecycle: any AppLifecycle
    private let transfers: (any TransferClient)?
    private let maxConcurrentWork: Int

    private var startTask: Task<Void, any Error>?
    /// Stops running work whose constraints stop being met. Runs from ``start()`` until ``terminate()``.
    private var conditionsTask: Task<Void, Never>?
    /// Follows the app between foreground and background. Runs from ``start()`` until ``terminate()``.
    private var lifecycleTask: Task<Void, Never>?
    /// The foreground loop, while the app is active.
    private var foreground: ForegroundSession?
    private var isTerminated = false
    /// Bumped by each ``scheduleBackgroundWork()`` call, so a stale plan never replaces a newer one.
    private var scheduleVersion = 0
    private var submittedVersion = 0

    /// Opens Errand's store and prepares to run work.
    ///
    /// - Parameters:
    ///   - storeURL: Where to keep the database. Use the same URL on every launch.
    ///   - workers: Every worker any saved work may need. Register them all, every launch.
    ///   - backend: The service that grants background time. Defaults to `BGTaskSchedulerBackend` on iOS
    ///     and visionOS. macOS has no background backend yet, so there work only runs while the app does.
    ///   - clock: The source of the current time.
    ///   - conditions: Reports network, power and storage, which work constraints are checked against.
    ///   - lifecycle: Reports when the app is in the foreground, where due work runs straight away.
    ///     Defaults to `SystemAppLifecycle` on iOS and visionOS; elsewhere the app counts as always active.
    ///   - transfers: Runs upload and download work. Defaults to a background ``URLSessionTransferClient``
    ///     on iOS and visionOS; pass `nil` to turn transfers off.
    ///   - maxConcurrentWork: How many workers may run at once.
    ///   - errorClassifier: Decides which thrown errors are retried.
    /// - Throws: An error if the store can't be opened.
    public init(
        storeURL: URL = Errand.defaultStoreURL,
        workers: WorkerRegistry,
        backend: any SchedulerBackend = Errand.defaultBackend(),
        clock: any WorkClock = SystemWorkClock(),
        conditions: any DeviceConditionsMonitor = SystemConditionsMonitor(),
        lifecycle: any AppLifecycle = Errand.defaultLifecycle(),
        transfers: (any TransferClient)? = Errand.defaultTransferClient(),
        maxConcurrentWork: Int = 4,
        errorClassifier: ErrorClassifier = .default
    ) throws {
        let store = try WorkStore(url: storeURL)
        var workers = workers
        if let transfers {
            // An app worker with the same name wins; transfer work then runs on it.
            try? workers.register { TransferWorker(client: transfers) }
        }
        self.store = store
        self.registry = workers
        self.transfers = transfers
        self.executor = WorkExecutor(
            store: store, registry: workers, clock: clock, errorClassifier: errorClassifier,
            conditions: { conditions.current }
        )
        self.backend = backend
        self.clock = clock
        self.conditions = conditions
        self.lifecycle = lifecycle
        self.maxConcurrentWork = max(maxConcurrentWork, 1)
    }

    /// The platform's background scheduler: `BGTaskSchedulerBackend` where `BGTaskScheduler` exists.
    @usableFromInline
    static func defaultBackend() -> any SchedulerBackend {
        #if os(iOS) || os(visionOS)
        BGTaskSchedulerBackend()
        #else
        NoBackgroundScheduler()
        #endif
    }

    /// The platform's app lifecycle: `SystemAppLifecycle` where `UIApplication` exists, otherwise always active.
    @usableFromInline
    static func defaultLifecycle() -> any AppLifecycle {
        #if os(iOS) || os(visionOS)
        SystemAppLifecycle()
        #else
        AlwaysActiveLifecycle()
        #endif
    }

    /// The platform's transfer client: a background ``URLSessionTransferClient`` on iOS and visionOS, otherwise none.
    @usableFromInline
    static func defaultTransferClient() -> (any TransferClient)? {
        #if os(iOS) || os(visionOS)
        URLSessionTransferClient()
        #else
        nil
        #endif
    }

    // MARK: Lifecycle

    /// Registers Errand's background task handler with the backend.
    ///
    /// Call this once, before the app finishes launching. The system can launch the app in the
    /// background just to run a task, and only delivers it if the handler is already registered.
    public nonisolated func registerBackgroundTasks() {
        backend.register { [self] task in
            let window = prepare(task)
            Task { await self.run(task, in: window) }
        }
    }

    /// Sets up a granted window's expiry. Call it before anything else: the system may take the time back at any moment.
    nonisolated func prepare(_ task: any BackgroundTask) -> WorkWindow {
        let window = WorkWindow()
        task.expirationHandler = { [executor] in
            window.close()
            Task { try? await executor.expire(window) }
        }
        return window
    }

    /// Hands the system's background `URLSession` events to Errand's transfer session.
    ///
    /// Call it from `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    ///
    /// - Returns: `false` if the session isn't Errand's; then call `completionHandler` yourself.
    public nonisolated func handleEventsForBackgroundURLSession(
        _ identifier: String,
        completionHandler: @escaping () -> Void
    ) -> Bool {
        guard let client = transfers as? URLSessionTransferClient else { return false }
        return client.handleEvents(forBackgroundURLSession: identifier, completionHandler: completionHandler)
    }

    /// Recovers work interrupted by a crash or kill, asks for background time again,
    /// and starts watching device conditions and the app's state. While the app is active,
    /// due work runs straight away.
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
        watchConditions()
        watchLifecycle()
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

    /// Saves several independent requests at once: either all are saved or none are.
    ///
    /// - Throws: ``ErrandError/unknownWorker(_:)`` if any request has no registered worker,
    ///   or an error if they can't be saved.
    public func enqueue(_ requests: [WorkRequest]) async throws {
        try validate(requests)
        let now = clock.now
        try await store.insert(requests.map { WorkRecord(request: $0, enqueuedAt: now) })
        await scheduleBackgroundWork()
    }

    /// Saves a chain: its first stage is due straight away (after any initial delay), and each later
    /// stage waits for the one before it. Either the whole chain is saved or none of it is.
    ///
    /// - Throws: ``ErrandError/emptyChain``, ``ErrandError/periodicWorkInChain``,
    ///   ``ErrandError/duplicateWork(_:)``, ``ErrandError/unknownWorker(_:)``, or an error if it can't be saved.
    public func enqueue(_ chain: WorkChain) async throws {
        try validate(chain)
        let (records, dependencies) = chain.makeRecords(uniqueName: nil, at: clock.now)
        try await store.insert(records, dependencies: dependencies)
        await scheduleBackgroundWork()
    }

    /// Saves a request under a unique name, as a one-request chain. See the `WorkChain` overload for the policies.
    @discardableResult
    public func enqueueUnique(_ name: String, policy: ExistingWorkPolicy, _ request: WorkRequest) async throws -> UniqueWorkOutcome {
        try await enqueueUnique(name, policy: policy, WorkChain(request))
    }

    /// Saves a chain under a unique name, so only one piece of work with that name is unfinished at a time.
    ///
    /// If unfinished work already has the name, `policy` decides: keep it and drop the new chain,
    /// replace it (cancelling it, and stopping it if it's running), or append the new chain to run after it.
    /// A periodic request may be enqueued uniquely on its own, with `keep` or `replace`.
    ///
    /// - Throws: The errors enqueueing a chain throws, or ``ErrandError/cannotAppendToPeriodicWork(_:)``.
    @discardableResult
    public func enqueueUnique(_ name: String, policy: ExistingWorkPolicy, _ chain: WorkChain) async throws -> UniqueWorkOutcome {
        try validate(chain)
        let (records, dependencies) = chain.makeRecords(uniqueName: name, at: clock.now)
        let (outcome, cancelled) = try await store.insertUnique(
            records, dependencies: dependencies, name: name, policy: policy, at: clock.now
        )
        // The store has marked them cancelled; this also stops any that are running.
        for id in cancelled {
            _ = try? await executor.cancel(id)
        }
        await stopTransfers(for: cancelled)
        await scheduleBackgroundWork()
        return outcome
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
        if cancelled { await stopTransfers(for: [id]) }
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

    /// Cancels all unfinished work enqueued under a unique name.
    ///
    /// - Returns: How many pieces of work were cancelled, not counting work that depends on them.
    @discardableResult
    public func cancelAll(uniqueName: String) async throws -> Int {
        try await cancel(store.records(uniqueName: uniqueName))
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

    /// The status of all work enqueued under a unique name, oldest first.
    public func infos(uniqueName: String) async throws -> [WorkInfo] {
        try await store.records(uniqueName: uniqueName).map(\.info)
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
        conditionsTask?.cancel()
        lifecycleTask?.cancel()
        foreground?.window.close()
        foreground?.wake.fire()
        foreground = nil
        await executor.terminate()
        await store.close()
    }

    // MARK: Private

    /// Runs due work in a granted background window, then asks for the next window.
    func run(_ task: any BackgroundTask, in window: WorkWindow) async {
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

    private func validate(_ requests: [WorkRequest]) throws {
        for request in requests where !registry.names.contains(request.workerName) {
            throw ErrandError.unknownWorker(request.workerName)
        }
        var seen: Set<WorkID> = []
        for request in requests where !seen.insert(request.id).inserted {
            throw ErrandError.duplicateWork(request.id)
        }
    }

    private func validate(_ chain: WorkChain) throws {
        let requests = chain.requests
        guard !requests.isEmpty else { throw ErrandError.emptyChain }
        if requests.count > 1, requests.contains(where: \.isPeriodic) { throw ErrandError.periodicWorkInChain }
        try validate(requests)
    }

    /// Stops running work as soon as its constraints stop being met, such as an upload that needs
    /// Wi-Fi when the device switches to cellular. The work is put back in the queue, not failed.
    private func watchConditions() {
        guard conditionsTask == nil else { return }
        // Subscribe now, so no change between here and the task starting is missed.
        let updates = conditions.updates()
        conditionsTask = Task { [weak self, executor] in
            for await conditions in updates {
                _ = try? await executor.stopWork(unmetIn: conditions)
                // Work that was waiting for these conditions may be able to start now.
                await self?.wakeForeground()
            }
        }
    }

    /// Runs work in the foreground while the app is active.
    private func watchLifecycle() {
        guard lifecycleTask == nil else { return }
        // Subscribe before reading the current state, so no change in between is missed.
        let updates = lifecycle.stateUpdates()
        lifecycleTask = Task { [weak self, lifecycle] in
            await self?.apply(await lifecycle.currentState())
            for await state in updates {
                await self?.apply(state)
            }
        }
    }

    private func apply(_ state: AppState) async {
        guard !isTerminated else { return }
        switch state {
        case .active:
            guard foreground == nil else { return }
            let window = WorkWindow()
            let wake = WakeSignal()
            let task = Task { [maxConcurrentWork, executor] in
                _ = try? await executor.runContinuously(maxConcurrent: maxConcurrentWork, in: window, wake: wake)
            }
            foreground = ForegroundSession(window: window, wake: wake, task: task)
        case .background:
            guard let session = foreground else { return }
            foreground = nil
            await finishInBackground(session)
        }
    }

    /// Lets work started in the foreground finish on borrowed background time, then asks for background windows.
    private func finishInBackground(_ session: ForegroundSession) async {
        let window = session.window
        let token = await lifecycle.beginBackgroundTime { [executor] in
            window.close()
            Task { _ = try? await executor.expire(window) }
        }
        window.close()
        session.wake.fire()
        Task { [weak self, lifecycle] in
            await session.task.value
            await self?.scheduleBackgroundWork()
            if let token { await lifecycle.endBackgroundTime(token) }
        }
    }

    private func wakeForeground() {
        foreground?.wake.fire()
    }

    private func cancel(_ records: [WorkRecord]) async throws -> Int {
        var count = 0
        var cancelled: [WorkID] = []
        for record in records where !record.state.isFinished {
            if try await executor.cancel(record.id) {
                count += 1
                cancelled.append(record.id)
            }
        }
        await stopTransfers(for: cancelled)
        await scheduleBackgroundWork()
        return count
    }

    /// Cancels the network transfers of cancelled transfer work, which would otherwise carry on in the background.
    private func stopTransfers(for ids: [WorkID]) async {
        guard let transfers else { return }
        for id in ids {
            guard let record = try? await store.record(id), record.request.workerName == TransferWorker.name else { continue }
            await transfers.cancelTransfer(for: id)
        }
    }

    /// Submits a request for each kind of window the waiting work needs, and cancels the rest.
    ///
    /// Failures are ignored: the work is saved either way and runs at the next chance,
    /// and the next enqueue, cancel or window tries again.
    func scheduleBackgroundWork() async {
        // The queue may have changed: let the foreground loop look again.
        wakeForeground()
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
    /// The same request appears more than once in what was enqueued.
    case duplicateWork(WorkID)
    /// A chain has no requests.
    case emptyChain
    /// A chain with more than one request contains periodic work, which never finishes.
    case periodicWorkInChain
    /// Appending after unfinished periodic work under this unique name would wait forever.
    case cannotAppendToPeriodicWork(String)
}

/// A backend for platforms with no background scheduler: requests are refused, so work only runs
/// while the app is running.
struct NoBackgroundScheduler: SchedulerBackend {
    struct Unavailable: Error {}

    func register(launchHandler: @escaping @Sendable (any BackgroundTask) -> Void) {}

    func submit(_ request: BackgroundTaskRequest) throws {
        throw Unavailable()
    }

    func cancel(_ kind: BackgroundTaskKind) {}
}

/// One stretch of foreground execution, from becoming active until going to the background.
private struct ForegroundSession: Sendable {
    let window: WorkWindow
    let wake: WakeSignal
    let task: Task<Void, Never>
}
