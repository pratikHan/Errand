import Foundation
import Testing
import ErrandTesting

@Suite struct ManualClockTests {
    @Test func movesOnlyWhenTold() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        let clock = ManualClock(now: start)
        #expect(clock.now == start)
        clock.advance(by: .milliseconds(1_500))
        #expect(clock.now == start.addingTimeInterval(1.5))
        clock.advance(by: .seconds(-0.5))
        #expect(clock.now == start.addingTimeInterval(1))
        clock.set(to: start)
        #expect(clock.now == start)
    }

    @Test func concurrentAdvancesAreNotLost() async {
        let clock = ManualClock(now: Date(timeIntervalSinceReferenceDate: 0))
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<1_000 { group.addTask { clock.advance(by: .seconds(1)) } }
        }
        #expect(clock.now == Date(timeIntervalSinceReferenceDate: 1_000))
    }
}

extension ManualClockTests {
    @Test func waitResumesOnceTheClockReachesTheDeadline() async {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let clock = ManualClock(now: start)
        let deadline = start.addingTimeInterval(10)
        let waiter = Task {
            await clock.wait(until: deadline)
            return clock.now
        }
        // Keep advancing in small steps until the waiter has resumed.
        while clock.now < deadline {
            await Task.yield()
            clock.advance(by: .seconds(1))
        }
        #expect(await waiter.value >= deadline)
    }

    @Test func waitReturnsAtOnceWhenTheDeadlineHasPassed() async {
        let clock = ManualClock(now: Date(timeIntervalSinceReferenceDate: 100))
        await clock.wait(until: Date(timeIntervalSinceReferenceDate: 100))
        await clock.wait(until: Date(timeIntervalSinceReferenceDate: 50))
    }

    @Test func cancellingAWaitResumesIt() async {
        let clock = ManualClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let waiter = Task { await clock.wait(until: .distantFuture) }
        waiter.cancel()
        await waiter.value
        #expect(clock.now == Date(timeIntervalSinceReferenceDate: 0))
    }
}

extension ManualClockTests {
    @Test func sleepThrowsWhenCancelled() async {
        let clock = ManualClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let sleeper = Task { try await clock.sleep(until: .distantFuture) }
        sleeper.cancel()
        await #expect(throws: CancellationError.self) { try await sleeper.value }
    }

    @Test func sleepReturnsWhenTheClockGetsThere() async throws {
        let clock = ManualClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let sleeper = Task { try await clock.sleep(until: Date(timeIntervalSinceReferenceDate: 5)) }
        while true {
            clock.advance(by: .seconds(1))
            await Task.yield()
            if clock.now >= Date(timeIntervalSinceReferenceDate: 5) { break }
        }
        try await sleeper.value
    }
}
