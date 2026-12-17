import Errand
import ErrandTesting
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct SimulatedConditionsTests {
    @Test func changesAreBroadcast() async {
        let conditions = SimulatedConditions()
        let updates = conditions.updates()
        conditions.current = conditions.current   // no change, no update
        conditions.current.network = .metered

        var iterator = updates.makeAsyncIterator()
        #expect(await iterator.next() == DeviceConditions(network: .metered))
        #expect(conditions.current.network == .metered)
    }

    @Test func schedulerSharesTheSameConditions() {
        let conditions = SimulatedConditions(DeviceConditions(isCharging: false))
        let scheduler = SimulatedScheduler(clock: ManualClock(), conditions: conditions)
        #expect(!scheduler.deviceConditions.isCharging)
        scheduler.deviceConditions.isCharging = true
        #expect(conditions.current.isCharging)
    }
}
