import Foundation
import Testing
@testable import Errand

@Suite struct BackgroundScheduleTests {
    private let due = Date(timeIntervalSinceReferenceDate: 1_000)

    @Test func nothingWaitingRequestsNothing() {
        #expect(BackgroundSchedule.requests(for: nil).isEmpty)
    }

    @Test func requestsBothKindsFromTheEarliestDueTime() {
        let requests = BackgroundSchedule.requests(
            for: PendingWorkSummary(earliestNextRunAt: due, allRequireNetwork: false, allRequireExternalPower: false)
        )
        #expect(requests == [
            .refresh: BackgroundTaskRequest(kind: .refresh, earliestBeginDate: due),
            .processing: BackgroundTaskRequest(kind: .processing, earliestBeginDate: due),
        ])
    }

    @Test(arguments: [false, true], [false, true])
    func processingNeedsOnlyWhatEveryJobNeeds(network: Bool, power: Bool) {
        let requests = BackgroundSchedule.requests(
            for: PendingWorkSummary(earliestNextRunAt: due, allRequireNetwork: network, allRequireExternalPower: power)
        )
        #expect(requests[.processing]?.requiresNetworkConnectivity == network)
        #expect(requests[.processing]?.requiresExternalPower == power)
        // Refresh windows can't wait for conditions.
        #expect(requests[.refresh]?.requiresNetworkConnectivity == false)
        #expect(requests[.refresh]?.requiresExternalPower == false)
    }
}
