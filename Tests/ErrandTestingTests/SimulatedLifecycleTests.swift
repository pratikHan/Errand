import Errand
import ErrandTesting
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct SimulatedLifecycleTests {
    @Test func stateChangesAreBroadcast() async {
        let lifecycle = SimulatedLifecycle()
        #expect(await lifecycle.currentState() == .background)
        let updates = lifecycle.stateUpdates()
        lifecycle.state = .background   // unchanged: no update
        lifecycle.state = .active
        var iterator = updates.makeAsyncIterator()
        #expect(await iterator.next() == .active)
    }

    @Test func backgroundTimeIsTrackedUntilEnded() async throws {
        let lifecycle = SimulatedLifecycle()
        let expired = AsyncStream<Void>.makeStream()
        let token = try #require(await lifecycle.beginBackgroundTime { expired.continuation.yield() })
        #expect(lifecycle.activeBackgroundTime == [token])

        lifecycle.expireBackgroundTime()
        var iterator = expired.stream.makeAsyncIterator()
        _ = await iterator.next()

        await lifecycle.endBackgroundTime(token)
        await lifecycle.endBackgroundTime(token)   // twice is harmless
        #expect(lifecycle.activeBackgroundTime.isEmpty)
        #expect(lifecycle.endedBackgroundTime == [token])
    }
}
