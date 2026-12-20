import Foundation

/// Which work an observer follows.
public enum WorkFilter: Sendable, Hashable {
    /// All work.
    case all
    /// One piece of work.
    case work(WorkID)
    /// Work with a tag.
    case tagged(String)
    /// Work enqueued under a unique name.
    case uniqueName(String)
}

extension Errand {
    // MARK: Streams

    /// The status of one piece of work, now and every time it changes: state, attempts, progress and output.
    ///
    /// The stream yields the current status first. It ends after yielding a finished state, or at once if
    /// there's no such work. Changes that happen close together may arrive as one update, so a short-lived
    /// state such as `running` can be skipped; the latest status always arrives.
    ///
    /// ```swift
    /// for await info in errand.updates(for: id) {
    ///     progressView.value = info.progress(Int.self) ?? 0
    /// }
    /// ```
    public nonisolated func updates(for id: WorkID) -> AsyncStream<WorkInfo> {
        observe({ try await $0.record(id)?.info }, endsAfter: { $0.state.isFinished })
    }

    /// The work matching `filter`, oldest first, now and every time any of it changes. The stream doesn't end
    /// while Errand is running.
    public nonisolated func updates(matching filter: WorkFilter) -> AsyncStream<[WorkInfo]> {
        observe({ try await Self.infos(matching: filter, in: $0) }, endsAfter: { _ in false })
    }

    /// The work tagged with `tag`, oldest first, now and every time any of it changes.
    public nonisolated func updates(taggedWith tag: String) -> AsyncStream<[WorkInfo]> {
        updates(matching: .tagged(tag))
    }

    /// The work enqueued under `uniqueName`, oldest first, now and every time any of it changes.
    public nonisolated func updates(uniqueName: String) -> AsyncStream<[WorkInfo]> {
        updates(matching: .uniqueName(uniqueName))
    }

    // MARK: Debugging

    /// A piece of work's state changes, oldest first. Empty if there's no such work.
    public func history(for id: WorkID) async throws -> [WorkTransition] {
        try await store.history(for: id)
    }

    /// Makes enqueued work due now, ignoring any remaining delay or backoff. While the app is active it starts
    /// straight away, if its constraints are met; otherwise it waits for the next background window.
    ///
    /// - Returns: `false` if the work isn't enqueued, or was already due.
    @discardableResult
    public func runNow(_ id: WorkID) async throws -> Bool {
        let changed = try await store.makeDue(id, at: clock.now)
        await scheduleBackgroundWork()
        return changed
    }

    /// Runs one background window of `kind` inside the app, as if the system had launched it, and returns how it ended.
    ///
    /// This drives Errand's own window handling: recovery, running due work, expiry and resubmitting requests.
    /// It doesn't involve `BGTaskScheduler`; for that, use the debugger commands in the README.
    ///
    /// - Parameters:
    ///   - kind: The kind of window to simulate.
    ///   - duration: Expire the window after this long on Errand's clock, or `nil` for no limit.
    /// - Returns: The `success` value Errand reported for the window: `false` if it expired or failed.
    @discardableResult
    public func simulateBackgroundLaunch(_ kind: BackgroundTaskKind, duration: Duration? = nil) async -> Bool {
        let task = InProcessBackgroundTask(kind: kind)
        let window = prepare(task)
        let timer = duration.map { duration in
            Task { [clock] in
                let (seconds, attoseconds) = duration.components
                let deadline = clock.now.addingTimeInterval(Double(seconds) + Double(attoseconds) * 1e-18)
                try await clock.sleep(until: deadline)
                task.expire()
            }
        }
        await run(task, in: window)
        timer?.cancel()
        return task.result ?? false
    }

    // MARK: Private

    private static func infos(matching filter: WorkFilter, in store: WorkStore) async throws -> [WorkInfo] {
        switch filter {
        case .all: try await store.allRecords().map(\.info)
        case .work(let id): try await store.record(id).map { [$0.info] } ?? []
        case .tagged(let tag): try await store.records(taggedWith: tag).map(\.info)
        case .uniqueName(let name): try await store.records(uniqueName: name).map(\.info)
        }
    }

    /// Reads `read` now and after every store change, yielding each new value, until `endsAfter` says so,
    /// the value is `nil`, or the store closes.
    private nonisolated func observe<Value: Equatable & Sendable>(
        _ read: @escaping @Sendable (WorkStore) async throws -> Value?,
        endsAfter isLast: @escaping @Sendable (Value) -> Bool
    ) -> AsyncStream<Value> {
        // Subscribe before the first read, so no change in between is missed.
        let changes = store.changes.stream()
        let store = store
        return AsyncStream { continuation in
            let task = Task {
                var iterator = changes.makeAsyncIterator()
                var last: Value?
                while !Task.isCancelled, let value = (try? await read(store)) ?? nil {
                    if value != last {
                        continuation.yield(value)
                        last = value
                    }
                    if isLast(value) { break }
                    guard await iterator.next() != nil else { break }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// A background window run inside the app by ``Errand/simulateBackgroundLaunch(_:duration:)``.
final class InProcessBackgroundTask: BackgroundTask, @unchecked Sendable {
    let kind: BackgroundTaskKind

    // @unchecked: every mutable property is only accessed under `lock`.
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var completed: Bool?

    init(kind: BackgroundTaskKind) {
        self.kind = kind
    }

    var expirationHandler: (@Sendable () -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

    /// The value passed to ``setTaskCompleted(success:)``, or `nil` if it hasn't been called.
    var result: Bool? {
        lock.withLock { completed }
    }

    func setTaskCompleted(success: Bool) {
        lock.withLock {
            if completed == nil { completed = success }
        }
    }

    func expire() {
        let handler = lock.withLock { completed == nil ? self.handler : nil }
        handler?()
    }
}
