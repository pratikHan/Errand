import Foundation
import Testing
@testable import Errand

private struct Greeter: Worker {
    static let name = "greeter"
    var greeting = "hello"

    func run(_ context: WorkContext) async throws -> WorkResult {
        .success("\(greeting) \(try context.input(String.self))")
    }
}

private struct Other: Worker {
    static let name = "other"
    func run(_ context: WorkContext) async throws -> WorkResult { .success }
}

@Suite struct WorkerRegistryTests {
    @Test func registersAndCreatesWorkers() throws {
        var registry = WorkerRegistry()
        try registry.register { Greeter(greeting: "hi") }
        try registry.register { Other() }
        #expect(registry.names == ["greeter", "other"])
        #expect((registry.makeWorker(named: "greeter") as? Greeter)?.greeting == "hi")
        #expect(registry.makeWorker(named: "missing") == nil)
    }

    @Test func duplicateNameThrows() throws {
        var registry = WorkerRegistry()
        try registry.register { Greeter() }
        #expect(throws: WorkerRegistryError.duplicateName("greeter")) {
            try registry.register { Greeter(greeting: "again") }
        }
    }
}

@Suite struct WorkContextTests {
    private func context(input: WorkData = .empty, checkpoint: WorkData? = nil) -> WorkContext {
        WorkContext(id: WorkID(), runAttemptCount: 1, tags: [], inputData: input, checkpointData: checkpoint) { _ in }
    }

    @Test func decodesInput() throws {
        #expect(try context(input: WorkData(42)).input(Int.self) == 42)
        #expect(throws: DecodingError.self) { try context().input(Int.self) }
    }

    @Test func lastCheckpointIsNilWhenMissingOrMismatched() throws {
        #expect(context().lastCheckpoint(Int.self) == nil)
        #expect(context(checkpoint: try WorkData("text")).lastCheckpoint(Int.self) == nil)
        #expect(context(checkpoint: try WorkData(7)).lastCheckpoint(Int.self) == 7)
    }

    @Test func checkpointSavesThenThrowsIfCancelled() async throws {
        let saved = Saved()
        let context = WorkContext(id: WorkID(), runAttemptCount: 1, tags: [], inputData: .empty, checkpointData: nil) {
            await saved.append($0)
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await context.checkpoint(3)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await saved.values.map { try $0.decode(Int.self) } == [3])
    }

    private actor Saved {
        var values: [WorkData] = []
        func append(_ value: WorkData) { values.append(value) }
    }
}

@Suite struct WorkResultTests {
    @Test func factories() {
        #expect(WorkResult.success.outcome == .success)
        #expect(WorkResult.success.output == nil)
        #expect(WorkResult.success(5).output as? Int == 5)
        #expect(WorkResult.retry.outcome == .retry)
        #expect(WorkResult.failure.outcome == .failure)
        #expect(WorkResult.failure("why").output as? String == "why")
    }
}

@Suite struct TypedWorkRequestTests {
    @Test func usesWorkerNameAndEncodesInput() throws {
        let request = try WorkRequest(Greeter.self, input: "Ada", tags: ["t"])
        #expect(request.workerName == "greeter")
        #expect(try request.input.decode(String.self) == "Ada")
        #expect(request.tags == ["t"])
        #expect(WorkRequest(Other.self).input.isEmpty)
    }

    @Test func periodicVariants() throws {
        let plain = WorkRequest.periodic(Other.self, interval: .seconds(3600))
        #expect(plain.workerName == "other")
        #expect(plain.isPeriodic)
        let withInput = try WorkRequest.periodic(Greeter.self, interval: .seconds(3600), input: "x")
        #expect(try withInput.input.decode(String.self) == "x")
    }
}

@Suite struct ErrorClassifierTests {
    struct Transient: Error {}

    @Test func defaultFailsOnCodingErrorsOnly() {
        let decoding = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: ""))
        let encoding = EncodingError.invalidValue(0, .init(codingPath: [], debugDescription: ""))
        #expect(ErrorClassifier.default.disposition(for: decoding) == .fail)
        #expect(ErrorClassifier.default.disposition(for: encoding) == .fail)
        #expect(ErrorClassifier.default.disposition(for: Transient()) == .retry)
        #expect(ErrorClassifier.default.disposition(for: CancellationError()) == .retry)
    }

    @Test func custom() {
        let classifier = ErrorClassifier { $0 is Transient ? .retry : .fail }
        #expect(classifier.disposition(for: Transient()) == .retry)
        #expect(classifier.disposition(for: CancellationError()) == .fail)
    }
}
