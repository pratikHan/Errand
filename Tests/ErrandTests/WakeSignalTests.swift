import Foundation
import Testing
@testable import Errand

@Suite(.timeLimit(.minutes(1))) struct WakeSignalTests {
    @Test func aWakeWithNobodyWaitingIsKept() async {
        let wake = WakeSignal()
        wake.fire()
        await wake.wait()   // returns at once
    }

    @Test func severalWakesCountAsOne() async throws {
        let wake = WakeSignal()
        wake.fire()
        wake.fire()
        await wake.wait()
        let second = Task { await wake.wait() }
        try await Task.sleep(for: .milliseconds(20))
        wake.fire()   // the second wait needs a new wake
        await second.value
    }

    @Test func cancellingAWaitResumesIt() async {
        let wake = WakeSignal()
        let waiter = Task { await wake.wait() }
        waiter.cancel()
        await waiter.value
    }

    @Test func aWakeReachesEveryWaiter() async throws {
        let wake = WakeSignal()
        let first = Task { await wake.wait() }
        let second = Task { await wake.wait() }
        try await Task.sleep(for: .milliseconds(20))
        wake.fire()
        await first.value
        await second.value
    }
}
