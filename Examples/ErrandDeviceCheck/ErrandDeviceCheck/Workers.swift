import Errand
import Foundation

/// Returns its input.
struct Echo: Worker {
    static let name = "echo"

    func run(_ context: WorkContext) async throws -> WorkResult {
        .success(try context.input(Int.self))
    }
}

/// Doubles its input (the previous step's output in a chain).
struct Doubler: Worker {
    static let name = "doubler"

    func run(_ context: WorkContext) async throws -> WorkResult {
        .success(try context.input(Int.self) * 2)
    }
}

/// Twenty half-second items with a checkpoint after each. Its output is the item it resumed from.
struct Slow: Worker {
    static let name = "slow"
    static let items = 20

    func run(_ context: WorkContext) async throws -> WorkResult {
        let resumeFrom = context.lastCheckpoint(Int.self) ?? 0
        Log.write("slow \(context.id.description.prefix(8)) run \(context.runAttemptCount) resuming from \(resumeFrom)")
        for item in resumeFrom..<Self.items {
            try await Task.sleep(for: .milliseconds(500))
            try await context.checkpoint(item + 1)
        }
        return .success(resumeFrom)
    }
}
