import Foundation

/// What the scheduler needs to know about the work waiting to run.
package struct PendingWorkSummary: Sendable, Hashable {
    /// The earliest time any waiting work may run.
    package var earliestNextRunAt: Date
    /// Whether every piece of waiting work needs a network connection.
    package var allRequireNetwork: Bool
    /// Whether every piece of waiting work needs the device to be charging.
    package var allRequireExternalPower: Bool

    package init(earliestNextRunAt: Date, allRequireNetwork: Bool, allRequireExternalPower: Bool) {
        self.earliestNextRunAt = earliestNextRunAt
        self.allRequireNetwork = allRequireNetwork
        self.allRequireExternalPower = allRequireExternalPower
    }
}

/// Decides which background windows to ask for.
package enum BackgroundSchedule {
    /// The requests to submit for the waiting work. Kinds with no request should be cancelled.
    ///
    /// Both kinds are requested from the earliest due time, to get whichever window comes first.
    /// A processing request only needs network or power if *every* waiting job does;
    /// otherwise the system could hold back a window that some job could have used.
    package static func requests(for pending: PendingWorkSummary?) -> [BackgroundTaskKind: BackgroundTaskRequest] {
        guard let pending else { return [:] }
        return [
            .refresh: BackgroundTaskRequest(kind: .refresh, earliestBeginDate: pending.earliestNextRunAt),
            .processing: BackgroundTaskRequest(
                kind: .processing,
                earliestBeginDate: pending.earliestNextRunAt,
                requiresNetworkConnectivity: pending.allRequireNetwork,
                requiresExternalPower: pending.allRequireExternalPower
            ),
        ]
    }
}
