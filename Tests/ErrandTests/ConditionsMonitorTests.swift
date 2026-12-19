import Foundation
import Testing
@testable import Errand

@Suite struct SystemConditionsMonitorTests {
    @Test(arguments: [
        (false, false, false, NetworkStatus.offline),
        (false, true, true, .offline),
        (true, false, false, .unmetered),
        (true, true, false, .metered),
        (true, false, true, .metered),
    ])
    func networkStatusFollowsThePath(satisfied: Bool, expensive: Bool, constrained: Bool, expected: NetworkStatus) {
        #expect(SystemConditionsMonitor.networkStatus(isSatisfied: satisfied, isExpensive: expensive, isConstrained: constrained) == expected)
    }

    @Test func batteryIsLowOnlyWhenUnpluggedAt15PercentOrLess() {
        #expect(SystemConditionsMonitor.power(isPluggedIn: false, level: 0.15) == (false, true))
        #expect(SystemConditionsMonitor.power(isPluggedIn: false, level: 0.16) == (false, false))
        #expect(SystemConditionsMonitor.power(isPluggedIn: true, level: 0.05) == (true, false))
        #expect(SystemConditionsMonitor.power(isPluggedIn: false, level: -1) == (false, false))   // level unknown
    }

    @Test func unknownBatteryCountsAsChargingAndNotLow() {
        #expect(SystemConditionsMonitor.power(isPluggedIn: nil, level: -1) == (true, false))
    }

    @Test func storageIsLowBelowTheThreshold() {
        #expect(SystemConditionsMonitor.isStorageLow(available: 499, threshold: 500))
        #expect(!SystemConditionsMonitor.isStorageLow(available: 500, threshold: 500))
        #expect(!SystemConditionsMonitor.isStorageLow(available: nil, threshold: 500))
    }

    @Test func readsRealFreeSpace() {
        #expect(SystemConditionsMonitor(lowStorageThreshold: .max).current.isStorageLow)
        #expect(!SystemConditionsMonitor(lowStorageThreshold: 0).current.isStorageLow)
    }
}

@Suite(.timeLimit(.minutes(1))) struct BroadcasterTests {
    @Test func everyStreamGetsEachChange() async {
        let broadcaster = Broadcaster<DeviceConditions>()
        let first = broadcaster.stream()
        let second = broadcaster.stream()
        let offline = DeviceConditions(network: .offline)
        broadcaster.send(offline)

        var a = first.makeAsyncIterator()
        var b = second.makeAsyncIterator()
        #expect(await a.next() == offline)
        #expect(await b.next() == offline)
    }

    @Test func slowStreamsKeepOnlyTheLatest() async {
        let broadcaster = Broadcaster<DeviceConditions>()
        let stream = broadcaster.stream()
        broadcaster.send(DeviceConditions(network: .offline))
        broadcaster.send(DeviceConditions(network: .metered))

        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == DeviceConditions(network: .metered))
    }
}
