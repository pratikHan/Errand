import BackgroundTasks
import Errand
import Foundation

/// A scripted check of Errand on a real device, started with launch arguments:
///
/// 1. `-resetStore -selfTest launch` — enqueue, background launches, chains, expiry; ends by "crashing"
///    mid-run after dropping pending requests, like a force-quit.
/// 2. `-selfTest relaunch` — recovery, resubmission and resume after the kill.
///
/// Each check writes `PASS` or `FAIL` to the log.
@MainActor
struct SelfTest {
    let model: AppModel
    private var errand: Errand { model.errand }

    func run(phase: String) async {
        Log.write("self-test \(phase) started")
        switch phase {
        case "launch": await launchPhase()
        case "relaunch": await relaunchPhase()
        default: Log.write("unknown phase \(phase)")
        }
    }

    // MARK: Phases

    private func launchPhase() async {
        // Submitting to BGTaskScheduler.
        let echo = try! WorkRequest(Echo.self, input: 21)
        try! await errand.enqueue(echo)
        let pending = await model.backend.pendingRequests()
        check("both requests submitted after enqueue", Set(pending.map(\.kind)) == [.refresh, .processing], "\(pending)")

        // A refresh launch runs it.
        model.simulateLaunch(.refresh)
        check("refresh launch ran the work", await wait { await state(echo.id) == .succeeded })
        check("output saved", (try? await errand.info(for: echo.id)?.output?.decode(Int.self)) == 21)
        check("requests withdrawn once nothing waits", await wait { await model.backend.pendingRequests().isEmpty })

        // A chain runs within one processing launch.
        let first = try! WorkRequest(Echo.self, input: 2)
        let second = WorkRequest(Doubler.self)
        try! await errand.enqueue(WorkChain(first).then(second))
        model.simulateLaunch(.processing)
        check("chain finished in one window", await wait { await state(second.id) == .succeeded })
        check("chain passed output on", (try? await errand.info(for: second.id)?.output?.decode(Int.self)) == 4)

        // Expiry stops the work and keeps its checkpoint; the next launch resumes it.
        let slow = WorkRequest(Slow.self)
        try! await errand.enqueue(slow)
        model.simulateLaunch(.processing)
        _ = await wait { await progress(slow.id) >= 3 }
        model.simulateExpiration(.processing)
        check("expiry put the work back in the queue", await wait { await state(slow.id) == .enqueued })
        let saved = await progress(slow.id)
        check("expiry kept the checkpoint", saved >= 3, "progress \(saved)")
        check("requests resubmitted after expiry", await wait { !(await model.backend.pendingRequests().isEmpty) })
        model.simulateLaunch(.processing)
        check("next launch finished the work", await wait(seconds: 30) { await state(slow.id) == .succeeded })
        let resumedFrom = (try? await errand.info(for: slow.id)?.output?.decode(Int.self)) ?? -1
        check("next launch resumed from the checkpoint", resumedFrom >= saved, "resumed from \(resumedFrom)")

        // Kill the app mid-run, after dropping pending requests as a force-quit does.
        let killed = WorkRequest(Slow.self, tags: ["killed"])
        try! await errand.enqueue(killed)
        model.simulateLaunch(.processing)
        _ = await wait { await progress(killed.id) >= 3 }
        BGTaskScheduler.shared.cancelAllTaskRequests()
        Log.write("killing the app mid-run at progress \(await progress(killed.id)); relaunch with -selfTest relaunch")
        exit(0)
    }

    private func relaunchPhase() async {
        guard let killed = try? await errand.infos(taggedWith: "killed").first else {
            return check("killed work found", false)
        }
        check("relaunch recovered the killed work", killed.state == .enqueued, "\(killed.state)")
        let saved = await progress(killed.id)
        check("killed work kept its checkpoint", saved >= 3, "progress \(saved)")
        let pending = await model.backend.pendingRequests()
        check("relaunch resubmitted the dropped requests", Set(pending.map(\.kind)) == [.refresh, .processing], "\(pending)")

        model.simulateLaunch(.processing)
        check("killed work finished after relaunch", await wait(seconds: 30) { await state(killed.id) == .succeeded })
        let resumedFrom = (try? await errand.info(for: killed.id)?.output?.decode(Int.self)) ?? -1
        check("killed work resumed from its checkpoint", resumedFrom >= saved, "resumed from \(resumedFrom)")
        Log.write("self-test relaunch finished")
    }

    // MARK: Helpers

    private func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        Log.write("\(passed ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " (\(detail))")")
    }

    private func state(_ id: WorkID) async -> WorkState? {
        try? await errand.info(for: id)?.state
    }

    private func progress(_ id: WorkID) async -> Int {
        (try? await errand.info(for: id)?.progress?.decode(Int.self)) ?? 0
    }

    /// Polls `condition` until it's true or `seconds` pass.
    private func wait(seconds: Double = 10, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return await condition()
    }
}
