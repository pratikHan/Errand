import Foundation

/// The two kinds of background time Errand asks the system for.
///
/// Errand owns one task identifier per kind and runs all due work in whichever window it gets.
public enum BackgroundTaskKind: String, Sendable, Hashable, Codable, CaseIterable {
    /// A short window, about 30 seconds (`BGAppRefreshTask`).
    case refresh
    /// A longer window, often minutes, that can wait for network or power (`BGProcessingTask`).
    case processing
}

/// A request for background time, as Errand submits it to a ``SchedulerBackend``.
public struct BackgroundTaskRequest: Sendable, Hashable {
    /// Which kind of window to ask for.
    public var kind: BackgroundTaskKind
    /// The earliest time the window may start. The system may start it much later.
    public var earliestBeginDate: Date?
    /// Whether the window needs a network connection. Only applies to ``BackgroundTaskKind/processing``.
    public var requiresNetworkConnectivity: Bool
    /// Whether the window needs the device to be charging. Only applies to ``BackgroundTaskKind/processing``.
    public var requiresExternalPower: Bool

    /// Creates a request.
    public init(
        kind: BackgroundTaskKind,
        earliestBeginDate: Date? = nil,
        requiresNetworkConnectivity: Bool = false,
        requiresExternalPower: Bool = false
    ) {
        self.kind = kind
        self.earliestBeginDate = earliestBeginDate
        self.requiresNetworkConnectivity = requiresNetworkConnectivity
        self.requiresExternalPower = requiresExternalPower
    }
}

/// A window of background time the system has granted, like `BGTask`.
///
/// Set ``expirationHandler`` straight away, then call ``setTaskCompleted(success:)`` exactly once
/// when the work is done or has been stopped.
public protocol BackgroundTask: AnyObject, Sendable {
    /// The kind of window this is.
    var kind: BackgroundTaskKind { get }
    /// Called when the system wants the window back. Stop work quickly and complete the task.
    var expirationHandler: (@Sendable () -> Void)? { get set }
    /// Tells the system the window is finished.
    func setTaskCompleted(success: Bool)
}

/// The system service that grants background time: `BGTaskScheduler` on a device,
/// or `SimulatedScheduler` (in `ErrandTesting`) in tests.
public protocol SchedulerBackend: Sendable {
    /// Registers the handler that runs when the system grants a window of any kind.
    ///
    /// Called once, while the app finishes launching.
    func register(launchHandler: @escaping @Sendable (any BackgroundTask) -> Void)

    /// Asks for a window, replacing any pending request of the same kind.
    func submit(_ request: BackgroundTaskRequest) throws

    /// Withdraws the pending request of `kind`, if there is one.
    func cancel(_ kind: BackgroundTaskKind)
}
