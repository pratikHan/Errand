import Foundation
import Testing
@testable import Errand

@Suite struct ConstraintsTests {
    @Test func defaultImposesNothing() {
        let constraints = Constraints()
        #expect(constraints.list.isEmpty)
        #expect(constraints == [])
        let worst = DeviceConditions(network: .offline, isCharging: false, isBatteryLow: true, isStorageLow: true)
        #expect(constraints.isSatisfied(by: worst))
    }

    @Test func arrayLiteralSetsFields() {
        let constraints: Constraints = [.network(.connected), .requiresCharging, .batteryNotLow, .storageNotLow]
        #expect(constraints == Constraints(
            network: .connected, requiresCharging: true, requiresBatteryNotLow: true, requiresStorageNotLow: true
        ))
    }

    @Test func strictestNetworkWins() {
        #expect(Constraints([.network(.unmetered), .network(.connected)]).network == .unmetered)
        #expect(Constraints([.network(.notRequired), .network(.connected)]).network == .connected)
    }

    @Test(arguments: [
        (NetworkRequirement.notRequired, NetworkStatus.offline, true),
        (.connected, .offline, false),
        (.connected, .metered, true),
        (.connected, .unmetered, true),
        (.unmetered, .metered, false),
        (.unmetered, .unmetered, true),
    ])
    func networkMatrix(requirement: NetworkRequirement, status: NetworkStatus, satisfied: Bool) {
        let constraints = Constraints(network: requirement)
        #expect(constraints.isSatisfied(by: DeviceConditions(network: status)) == satisfied)
    }

    @Test func unmetListsEachFailingConstraintInOrder() {
        let constraints: Constraints = [.storageNotLow, .requiresCharging, .network(.unmetered), .batteryNotLow]
        let conditions = DeviceConditions(network: .metered, isCharging: false, isBatteryLow: false, isStorageLow: true)
        #expect(constraints.unmet(in: conditions) == [.network(.unmetered), .requiresCharging, .storageNotLow])
        #expect(!constraints.isSatisfied(by: conditions))
        #expect(constraints.isSatisfied(by: DeviceConditions()))
    }

    @Test func mapsToProcessingTaskOptions() {
        #expect(!Constraints().requiresNetworkConnectivity)
        #expect(!Constraints().requiresExternalPower)
        let constraints: Constraints = [.network(.unmetered), .requiresCharging]
        #expect(constraints.requiresNetworkConnectivity)
        #expect(constraints.requiresExternalPower)
        // Battery and storage have no BGProcessingTaskRequest option.
        let other: Constraints = [.batteryNotLow, .storageNotLow]
        #expect(!other.requiresNetworkConnectivity)
        #expect(!other.requiresExternalPower)
    }

    @Test func codableRoundTrip() throws {
        let constraints: Constraints = [.network(.connected), .batteryNotLow]
        let decoded = try JSONDecoder().decode(Constraints.self, from: JSONEncoder().encode(constraints))
        #expect(decoded == constraints)
    }
}
