import Foundation
#if os(iOS) || os(visionOS)
import UIKit
#endif

/// Whether the app is in front of the user.
public enum AppState: String, Sendable, Hashable, Codable {
    /// On screen. Errand runs due work straight away.
    case active
    /// In the background, or launched there. Work runs only in background task windows.
    case background
}

/// A grant of extra time to finish work after the app moves to the background.
public struct BackgroundTimeToken: Sendable, Hashable {
    /// An identifier chosen by the ``AppLifecycle`` that issued it.
    public let rawValue: Int

    /// Wraps an identifier.
    public init(rawValue: Int) {
        self.rawValue = rawValue
    }
}

/// Tells Errand when the app comes to the foreground or goes to the background, and lends it
/// extra time to finish running work when it goes.
///
/// Use ``SystemAppLifecycle`` in apps, or `SimulatedLifecycle` (in `ErrandTesting`) in tests.
public protocol AppLifecycle: Sendable {
    /// The app's state now.
    func currentState() async -> AppState

    /// A stream that yields the state each time it changes. Each call returns a new stream.
    func stateUpdates() -> AsyncStream<AppState>

    /// Asks for extra time to finish work in the background, like `UIApplication.beginBackgroundTask`.
    ///
    /// - Parameter expirationHandler: Called when the time is about to run out. Stop work, then call ``endBackgroundTime(_:)``.
    /// - Returns: A token for ``endBackgroundTime(_:)``, or `nil` if no time was granted.
    func beginBackgroundTime(expirationHandler: @escaping @Sendable () -> Void) async -> BackgroundTimeToken?

    /// Gives back time from ``beginBackgroundTime(expirationHandler:)``. Ending the same token twice has no effect.
    func endBackgroundTime(_ token: BackgroundTimeToken) async
}

#if os(iOS) || os(visionOS)
/// The real app lifecycle, from `UIApplication`.
///
/// `didBecomeActive` counts as active, and `didEnterBackground` as background. Brief interruptions,
/// such as pulling down Notification Center, leave the app active.
public final class SystemAppLifecycle: AppLifecycle, @unchecked Sendable {
    // @unchecked: `observers` and `ended` are only accessed under `lock`.
    private let lock = NSLock()
    private var observers: [any NSObjectProtocol] = []
    private var ended: Set<Int> = []
    private let broadcaster = Broadcaster<AppState>()

    /// Starts listening for app state changes.
    public init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [broadcaster] _ in
                broadcaster.send(.active)
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [broadcaster] _ in
                broadcaster.send(.background)
            },
        ]
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func currentState() async -> AppState {
        await MainActor.run {
            UIApplication.shared.applicationState == .background ? .background : .active
        }
    }

    public func stateUpdates() -> AsyncStream<AppState> {
        broadcaster.stream()
    }

    public func beginBackgroundTime(expirationHandler: @escaping @Sendable () -> Void) async -> BackgroundTimeToken? {
        let identifier = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: "Errand", expirationHandler: expirationHandler)
        }
        guard identifier != .invalid else { return nil }
        return BackgroundTimeToken(rawValue: identifier.rawValue)
    }

    public func endBackgroundTime(_ token: BackgroundTimeToken) async {
        // `endBackgroundTask` must be called exactly once per identifier.
        guard lock.withLock({ ended.insert(token.rawValue).inserted }) else { return }
        await MainActor.run {
            UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token.rawValue))
        }
    }
}
#endif

/// A lifecycle for processes that are always in the foreground, such as a Mac command-line tool or test host.
struct AlwaysActiveLifecycle: AppLifecycle {
    func currentState() async -> AppState { .active }

    func stateUpdates() -> AsyncStream<AppState> {
        AsyncStream { _ in }
    }

    func beginBackgroundTime(expirationHandler: @escaping @Sendable () -> Void) async -> BackgroundTimeToken? { nil }

    func endBackgroundTime(_ token: BackgroundTimeToken) async {}
}
