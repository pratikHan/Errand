#if os(iOS) || os(visionOS)
import BackgroundTasks
import Foundation

/// The ``SchedulerBackend`` for devices: Apple's `BGTaskScheduler`.
///
/// Errand needs two task identifiers, one per ``BackgroundTaskKind``, and runs all work through them.
/// By default they're `<bundle ID>.errand.refresh` and `<bundle ID>.errand.processing`.
///
/// **App setup.** In the app's Info.plist:
/// - list both identifiers under `BGTaskSchedulerPermittedIdentifiers`;
/// - add `fetch` and `processing` to `UIBackgroundModes`.
///
/// Then call `Errand.registerBackgroundTasks()` before the app finishes launching. Register only once
/// per launch: `BGTaskScheduler` doesn't allow an identifier to be registered twice.
///
/// `BGTaskScheduler` doesn't run tasks in the Simulator, so `submit(_:)` fails there. Test on a device,
/// or use `SimulatedScheduler` from `ErrandTesting`.
public final class BGTaskSchedulerBackend: SchedulerBackend {
    /// The identifier for refresh windows.
    public let refreshIdentifier: String
    /// The identifier for processing windows.
    public let processingIdentifier: String

    /// Creates a backend.
    ///
    /// - Parameters:
    ///   - refreshIdentifier: The identifier for refresh windows. Defaults to ``defaultIdentifier(for:)``.
    ///   - processingIdentifier: The identifier for processing windows. Defaults to ``defaultIdentifier(for:)``.
    public init(refreshIdentifier: String? = nil, processingIdentifier: String? = nil) {
        self.refreshIdentifier = refreshIdentifier ?? Self.defaultIdentifier(for: .refresh)
        self.processingIdentifier = processingIdentifier ?? Self.defaultIdentifier(for: .processing)
    }

    /// `<main bundle ID>.errand.<kind>`, such as `com.example.app.errand.refresh`.
    public static func defaultIdentifier(for kind: BackgroundTaskKind) -> String {
        "\(Bundle.main.bundleIdentifier ?? "errand").errand.\(kind.rawValue)"
    }

    /// The task identifier used for `kind`.
    public func identifier(for kind: BackgroundTaskKind) -> String {
        switch kind {
        case .refresh: refreshIdentifier
        case .processing: processingIdentifier
        }
    }

    public func register(launchHandler: @escaping @Sendable (any BackgroundTask) -> Void) {
        for kind in BackgroundTaskKind.allCases {
            let identifier = identifier(for: kind)
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
                launchHandler(SystemBackgroundTask(task, kind: kind))
            }
            if !registered {
                assertionFailure("""
                    Errand couldn't register the background task "\(identifier)". Add it to \
                    BGTaskSchedulerPermittedIdentifiers in Info.plist, and register before the app finishes launching.
                    """)
            }
        }
    }

    public func submit(_ request: BackgroundTaskRequest) throws {
        try BGTaskScheduler.shared.submit(taskRequest(for: request))
    }

    public func cancel(_ kind: BackgroundTaskKind) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier(for: kind))
    }

    /// The requests the system is holding for Errand's identifiers. Useful for debugging.
    public func pendingRequests() async -> [BackgroundTaskRequest] {
        await BGTaskScheduler.shared.pendingTaskRequests().compactMap(request(from:))
    }

    // MARK: Mapping

    /// The `BGTaskRequest` for `request`.
    package func taskRequest(for request: BackgroundTaskRequest) -> BGTaskRequest {
        let identifier = identifier(for: request.kind)
        switch request.kind {
        case .refresh:
            let taskRequest = BGAppRefreshTaskRequest(identifier: identifier)
            taskRequest.earliestBeginDate = request.earliestBeginDate
            return taskRequest
        case .processing:
            let taskRequest = BGProcessingTaskRequest(identifier: identifier)
            taskRequest.earliestBeginDate = request.earliestBeginDate
            taskRequest.requiresNetworkConnectivity = request.requiresNetworkConnectivity
            taskRequest.requiresExternalPower = request.requiresExternalPower
            return taskRequest
        }
    }

    /// The request for a system `BGTaskRequest`, or `nil` if it isn't one of Errand's.
    package func request(from taskRequest: BGTaskRequest) -> BackgroundTaskRequest? {
        switch taskRequest.identifier {
        case refreshIdentifier:
            return BackgroundTaskRequest(kind: .refresh, earliestBeginDate: taskRequest.earliestBeginDate)
        case processingIdentifier:
            let processing = taskRequest as? BGProcessingTaskRequest
            return BackgroundTaskRequest(
                kind: .processing,
                earliestBeginDate: taskRequest.earliestBeginDate,
                requiresNetworkConnectivity: processing?.requiresNetworkConnectivity ?? false,
                requiresExternalPower: processing?.requiresExternalPower ?? false
            )
        default:
            return nil
        }
    }
}

/// Adapts a system `BGTask` to ``BackgroundTask``.
final class SystemBackgroundTask: BackgroundTask, @unchecked Sendable {
    let kind: BackgroundTaskKind

    // @unchecked: `handler` and `expired` are only accessed under `lock`; `BGTask` is thread-safe.
    private let task: BGTask
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var expired = false

    init(_ task: BGTask, kind: BackgroundTaskKind) {
        self.task = task
        self.kind = kind
        // Installed straight away, so an expiry that comes before Errand sets its handler isn't lost.
        task.expirationHandler = { [self] in
            let handler = lock.withLock {
                expired = true
                return self.handler
            }
            handler?()
        }
    }

    var expirationHandler: (@Sendable () -> Void)? {
        get { lock.withLock { handler } }
        set {
            let callNow = lock.withLock {
                handler = newValue
                return expired
            }
            if callNow { newValue?() }
        }
    }

    func setTaskCompleted(success: Bool) {
        task.setTaskCompleted(success: success)
    }
}
#endif
