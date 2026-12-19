#if os(iOS) || os(visionOS)
import BackgroundTasks
import Foundation
import Testing
@testable import Errand

@Suite struct BGTaskSchedulerBackendTests {
    private let backend = BGTaskSchedulerBackend(refreshIdentifier: "app.refresh", processingIdentifier: "app.processing")
    private let date = Date(timeIntervalSinceReferenceDate: 1_000)

    @Test func defaultIdentifiersComeFromTheBundle() {
        let backend = BGTaskSchedulerBackend()
        let prefix = Bundle.main.bundleIdentifier ?? "errand"
        #expect(backend.refreshIdentifier == "\(prefix).errand.refresh")
        #expect(backend.processingIdentifier == "\(prefix).errand.processing")
        #expect(backend.identifier(for: .processing) == BGTaskSchedulerBackend.defaultIdentifier(for: .processing))
    }

    @Test func refreshRequestsMapToAppRefresh() throws {
        let request = backend.taskRequest(for: BackgroundTaskRequest(kind: .refresh, earliestBeginDate: date))
        let refresh = try #require(request as? BGAppRefreshTaskRequest)
        #expect(refresh.identifier == "app.refresh")
        #expect(refresh.earliestBeginDate == date)
    }

    @Test(arguments: [false, true], [false, true])
    func processingRequestsCarryTheirRequirements(network: Bool, power: Bool) throws {
        let original = BackgroundTaskRequest(
            kind: .processing, earliestBeginDate: date, requiresNetworkConnectivity: network, requiresExternalPower: power
        )
        let processing = try #require(backend.taskRequest(for: original) as? BGProcessingTaskRequest)
        #expect(processing.identifier == "app.processing")
        #expect(processing.earliestBeginDate == date)
        #expect(processing.requiresNetworkConnectivity == network)
        #expect(processing.requiresExternalPower == power)
        #expect(backend.request(from: processing) == original)
    }

    @Test func refreshRequestsRoundTrip() {
        let original = BackgroundTaskRequest(kind: .refresh, earliestBeginDate: date)
        #expect(backend.request(from: backend.taskRequest(for: original)) == original)
    }

    @Test func otherAppsIdentifiersAreIgnored() {
        #expect(backend.request(from: BGAppRefreshTaskRequest(identifier: "someone.else")) == nil)
    }
}
#endif
