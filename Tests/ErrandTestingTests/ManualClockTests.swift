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
