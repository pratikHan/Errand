import Foundation
import Testing
@testable import Errand

private func request(_ name: String = "w", input: WorkData = .empty) -> WorkRequest {
    WorkRequest(workerName: name, input: input)
}

@Suite struct WorkChainTests {
    @Test func buildsStagesInOrder() {
        let a = request(), b = request(), c = request(), d = request()
        let chain = WorkChain(a).then(b).then([c, d])
        #expect(chain.stages == [[a], [b], [c, d]])
        #expect(chain.requests == [a, b, c, d])
        #expect(chain.failurePolicy == .failDependents)
    }

    @Test func emptyStagesAreIgnored() {
        let a = request()
        #expect(WorkChain([]).stages.isEmpty)
        #expect(WorkChain(a).then([]).stages == [[a]])
        #expect(WorkChain([]).then(a).stages == [[a]])
    }

    @Test func failurePolicyCanBeChanged() {
        #expect(WorkChain(request()).onFailure(.runDependents).failurePolicy == .runDependents)
        #expect(WorkChain(request(), failurePolicy: .runDependents).failurePolicy == .runDependents)
    }

    @Test func recordsBlockEveryStageAfterTheFirst() {
        let a = request(), b = request(), c = request(), d = request(), e = request()
        let now = Date(timeIntervalSinceReferenceDate: 100)
        let (records, dependencies) = WorkChain([a, b]).then([c, d]).then(e)
            .onFailure(.runDependents)
            .makeRecords(uniqueName: "u", at: now)

        #expect(records.map(\.id) == [a, b, c, d, e].map(\.id))
        #expect(records.map(\.state) == [.enqueued, .enqueued, .blocked, .blocked, .blocked])
        #expect(records.allSatisfy { $0.uniqueName == "u" && $0.failurePolicy == .runDependents })
        #expect(records[0].nextRunAt == now)
        #expect(records[2].nextRunAt == nil)
        #expect(Set(dependencies) == [
            WorkDependency(work: c.id, prerequisite: a.id, position: 0),
            WorkDependency(work: c.id, prerequisite: b.id, position: 1),
            WorkDependency(work: d.id, prerequisite: a.id, position: 0),
            WorkDependency(work: d.id, prerequisite: b.id, position: 1),
            WorkDependency(work: e.id, prerequisite: c.id, position: 0),
            WorkDependency(work: e.id, prerequisite: d.id, position: 1),
        ])
    }

    // MARK: Input merging

    @Test func ownInputWins() throws {
        let own = try WorkData("mine")
        #expect(WorkChain.mergedInput(own: own, prerequisiteOutputs: [try WorkData("theirs")]) == own)
    }

    @Test func singlePrerequisitePassesItsOutputAsIs() throws {
        let output = try WorkData(["url": "a.jpg"])
        #expect(WorkChain.mergedInput(own: .empty, prerequisiteOutputs: [output]) == output)
        #expect(WorkChain.mergedInput(own: .empty, prerequisiteOutputs: [nil]) == .empty)
    }

    @Test func fanInBuildsAnArrayInOrderSkippingMissingOutputs() throws {
        let merged = WorkChain.mergedInput(
            own: .empty,
            prerequisiteOutputs: [try WorkData(1), nil, try WorkData(3), .empty, try WorkData(2)]
        )
        #expect(try merged.decode([Int].self) == [1, 3, 2])
        #expect(try WorkChain.mergedInput(own: .empty, prerequisiteOutputs: [nil, nil]).decode([Int].self) == [])
    }

    @Test func fanInOfStructuredOutputsDecodes() throws {
        struct Photo: Codable, Equatable { let id: Int; let name: String }
        let photos = [Photo(id: 1, name: "a"), Photo(id: 2, name: "b")]
        let merged = WorkChain.mergedInput(own: .empty, prerequisiteOutputs: try photos.map { try WorkData($0) })
        #expect(try merged.decode([Photo].self) == photos)
    }
}
