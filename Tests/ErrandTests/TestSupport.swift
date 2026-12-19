import Foundation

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
func eventually(timeout: Duration = .seconds(5), _ condition: () async throws -> Bool) async rethrows -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return try await condition()
}
