import Errand
import Foundation

/// An ``AppLifecycle`` you drive in tests: move the app between foreground and background,
/// and run out the extra background time it borrowed.
///
/// ```swift
/// let lifecycle = SimulatedLifecycle()
/// let errand = try Errand(storeURL: url, workers: workers, backend: scheduler, lifecycle: lifecycle)
/// try await errand.start()
/// lifecycle.state = .active        // due work starts running
/// lifecycle.state = .background    // running work may finish on borrowed time
/// lifecycle.expireBackgroundTime() // the borrowed time runs out
/// ```
public final class SimulatedLifecycle: AppLifecycle, @unchecked Sendable {
    // @unchecked: every mutable property is only accessed under `lock`.
    private let lock = NSLock()
    private var current: AppState
    private var nextToken = 1
    private var grants: [Int: @Sendable () -> Void] = [:]
    private var grantsEnded: [BackgroundTimeToken] = []
    private let broadcaster = Broadcaster<AppState>()

    /// Creates a lifecycle in `state`. Defaults to the background, as when the system launches the app for a task.
    public init(state: AppState = .background) {
        self.current = state
    }

    /// The app's state. Setting a different value notifies every ``stateUpdates()`` stream.
    public var state: AppState {
        get { lock.withLock { current } }
        set {
            let changed = lock.withLock {
                defer { current = newValue }
                return current != newValue
            }
            if changed { broadcaster.send(newValue) }
        }
    }

    /// The tokens for background time that was granted and hasn't been ended yet.
    public var activeBackgroundTime: [BackgroundTimeToken] {
        lock.withLock { grants.keys.sorted().map(BackgroundTimeToken.init(rawValue:)) }
    }

    /// The tokens that have been ended, in order.
    public var endedBackgroundTime: [BackgroundTimeToken] {
        lock.withLock { grantsEnded }
    }

    /// Runs out every active grant of background time, calling its expiration handler.
    public func expireBackgroundTime() {
        let handlers = lock.withLock { Array(grants.values) }
        for handler in handlers {
            handler()
        }
    }

    public func currentState() async -> AppState {
        state
    }

    public func stateUpdates() -> AsyncStream<AppState> {
        broadcaster.stream()
    }

    public func beginBackgroundTime(expirationHandler: @escaping @Sendable () -> Void) async -> BackgroundTimeToken? {
        lock.withLock {
            let token = nextToken
            nextToken += 1
            grants[token] = expirationHandler
            return BackgroundTimeToken(rawValue: token)
        }
    }

    public func endBackgroundTime(_ token: BackgroundTimeToken) async {
        lock.withLock {
            if grants.removeValue(forKey: token.rawValue) != nil {
                grantsEnded.append(token)
            }
        }
    }
}
