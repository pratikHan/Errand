import Foundation
@testable import Errand

/// Lets a test wait until a worker reaches a point, then release it.
final class Signal: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    func fire() { continuation.yield() }

    func wait() async {
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
    }
}

/// Waits until cancelled. Throws `CancellationError`.
func sleepUntilCancelled() async throws {
    try await Task.sleep(for: .seconds(3600))
}

/// A value shared between a test and its worker.
actor Box<Value: Sendable> {
    var value: Value?

    init(_ value: Value? = nil) {
        self.value = value
    }

    func set(_ newValue: Value) { value = newValue }
}

extension Box where Value == Int {
    func increment() { value = (value ?? 0) + 1 }
}

extension Box {
    func popFirst<Element>() -> Element? where Value == [Element] {
        guard var array = value, !array.isEmpty else { return nil }
        let first = array.removeFirst()
        value = array
        return first
    }

    func append<Element>(_ element: Element) where Value == [Element] {
        value = (value ?? []) + [element]
    }
}

/// A fresh store location in a temporary directory. Delete `directory` when done.
struct TemporaryStore {
    let directory = FileManager.default.temporaryDirectory.appending(path: "ErrandTests-\(UUID())")
    var url: URL { directory.appending(path: "Errand.sqlite") }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Polls `condition` until it's true or `timeout` passes, for work that happens in the background.
/// Runs on the caller's actor, so main-actor tests can read main-actor state in `condition`.
func eventually(
    isolation: isolated (any Actor)? = #isolation,
    timeout: Duration = .seconds(5),
    _ condition: () async throws -> Bool
) async rethrows -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return try await condition()
}

/// A `TransferClient` whose responses each test scripts, recording what Errand asked of it.
final class FakeTransferClient: TransferClient, @unchecked Sendable {
    // @unchecked: `calls` and `cancelled` are only accessed under `lock`.
    private let lock = NSLock()
    private var calls: [WorkID] = []
    private var cancelledIDs: [WorkID] = []
    private let respond: @Sendable (Transfer) async throws -> TransferResult
    /// Fires each time a transfer starts.
    let started = Signal()

    init(_ respond: @escaping @Sendable (Transfer) async throws -> TransferResult) {
        self.respond = respond
    }

    var transferCalls: [WorkID] { lock.withLock { calls } }
    var cancelled: [WorkID] { lock.withLock { cancelledIDs } }

    func transfer(_ transfer: Transfer, for id: WorkID) async throws -> TransferResult {
        lock.withLock { calls.append(id) }
        started.fire()
        return try await respond(transfer)
    }

    func cancelTransfer(for id: WorkID) async {
        lock.withLock { cancelledIDs.append(id) }
    }
}
