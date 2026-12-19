import BackgroundTasks
import Errand
import Foundation

/// Owns the app's single `Errand`.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let backend = BGTaskSchedulerBackend()
    private(set) var errand: Errand!
    @Published var log = ""
    @Published var infos: [WorkInfo] = []

    func launch() {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-resetStore") {
            try? FileManager.default.removeItem(at: Errand.defaultStoreURL.deletingLastPathComponent())
            Log.reset()
        }
        var workers = WorkerRegistry()
        try! workers.register { Echo() }
        try! workers.register { Doubler() }
        try! workers.register { Slow() }
        // The self-test checks background windows, so it keeps work out of the foreground.
        let isSelfTest = arguments.contains("-selfTest")
        errand = try! Errand(
            workers: workers,
            backend: backend,
            lifecycle: isSelfTest ? BackgroundOnlyLifecycle() : SystemAppLifecycle()
        )
        errand.registerBackgroundTasks()
        Log.write("launched \(arguments.dropFirst().joined(separator: " "))")

        Task {
            do {
                try await errand.start()
            } catch {
                Log.write("start failed: \(error)")
            }
            if let phase = arguments.firstIndex(of: "-selfTest").map({ arguments[$0 + 1] }) {
                await SelfTest(model: self).run(phase: phase)
            }
            await refresh()
        }
    }

    func refresh() async {
        infos = (try? await errand.allInfos()) ?? []
        log = Log.read()
    }

    // MARK: Simulating the system (debug only)

    /// Asks `BGTaskScheduler` to launch a pending task now, like the LLDB command does.
    func simulateLaunch(_ kind: BackgroundTaskKind) {
        callScheduler("_simulateLaunchForTaskWithIdentifier:", kind)
    }

    /// Asks `BGTaskScheduler` to expire a running task now, like the LLDB command does.
    func simulateExpiration(_ kind: BackgroundTaskKind) {
        callScheduler("_simulateExpirationForTaskWithIdentifier:", kind)
    }

    /// These are private `BGTaskScheduler` methods, meant for the debugger. Only for this test app.
    private func callScheduler(_ selectorName: String, _ kind: BackgroundTaskKind) {
        let scheduler = BGTaskScheduler.shared as NSObject
        let selector = NSSelectorFromString(selectorName)
        guard scheduler.responds(to: selector) else {
            Log.write("BGTaskScheduler doesn't respond to \(selectorName)")
            return
        }
        scheduler.perform(selector, with: backend.identifier(for: kind))
    }
}

/// Reports the app as always in the background, so work only runs in background task windows.
struct BackgroundOnlyLifecycle: AppLifecycle {
    func currentState() async -> AppState { .background }
    func stateUpdates() -> AsyncStream<AppState> { AsyncStream { _ in } }
    func beginBackgroundTime(expirationHandler: @escaping @Sendable () -> Void) async -> BackgroundTimeToken? { nil }
    func endBackgroundTime(_ token: BackgroundTimeToken) async {}
}
