import Combine
import Foundation
import Observation

/// Keeps SwiftUI up to date with the work matching a filter. For iOS 17 and later.
///
/// ```swift
/// struct UploadsView: View {
///     @State private var uploads: WorkMonitor
///
///     init(errand: Errand) {
///         _uploads = State(initialValue: WorkMonitor(errand: errand, filter: .tagged("upload")))
///     }
///
///     var body: some View {
///         List(uploads.infos) { info in Text("\(info.workerName): \(info.state.rawValue)") }
///     }
/// }
/// ```
///
/// On iOS 16, use ``WorkMonitorObject`` with `@StateObject` instead.
@available(iOS 17, macOS 14, visionOS 1, *)
@MainActor
@Observable
public final class WorkMonitor {
    /// The matching work, oldest first. Empty until the first update arrives, a moment after creation.
    public private(set) var infos: [WorkInfo] = []
    /// The work being followed.
    public let filter: WorkFilter

    @ObservationIgnored private let subscription = Subscription()

    /// Starts following the work matching `filter`. Following stops when the monitor is released.
    public init(errand: Errand, filter: WorkFilter = .all) {
        self.filter = filter
        let updates = errand.updates(matching: filter)
        subscription.task = Task { [weak self] in
            for await infos in updates {
                self?.infos = infos
            }
        }
    }

    /// The first matching work: the one piece of work for a ``WorkFilter/work(_:)`` filter.
    public var info: WorkInfo? { infos.first }
}

/// Keeps SwiftUI up to date with the work matching a filter, as an `ObservableObject`. Works on iOS 16.
///
/// ```swift
/// @StateObject private var uploads = WorkMonitorObject(errand: errand, filter: .tagged("upload"))
/// ```
@MainActor
public final class WorkMonitorObject: ObservableObject {
    /// The matching work, oldest first. Empty until the first update arrives, a moment after creation.
    @Published public private(set) var infos: [WorkInfo] = []
    /// The work being followed.
    public let filter: WorkFilter

    private let subscription = Subscription()

    /// Starts following the work matching `filter`. Following stops when the object is released.
    public init(errand: Errand, filter: WorkFilter = .all) {
        self.filter = filter
        let updates = errand.updates(matching: filter)
        subscription.task = Task { [weak self] in
            for await infos in updates {
                self?.infos = infos
            }
        }
    }

    /// The first matching work: the one piece of work for a ``WorkFilter/work(_:)`` filter.
    public var info: WorkInfo? { infos.first }
}

/// Cancels a monitor's update task when the monitor goes away.
final class Subscription: @unchecked Sendable {
    // @unchecked: `stored` is only accessed under `lock`.
    private let lock = NSLock()
    private var stored: Task<Void, Never>?

    var task: Task<Void, Never>? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    deinit {
        stored?.cancel()
    }
}
