import Foundation
import Testing
@testable import Errand

private struct PhotoRef: Codable, Equatable {
    var id: String
    var size: Int
}

@Suite struct WorkDataTests {
    @Test func roundTripsCodableValues() throws {
        let photo = PhotoRef(id: "42", size: 1_024)
        #expect(try WorkData(photo).decode(PhotoRef.self) == photo)
        #expect(try WorkData(7).decode(Int.self) == 7)
        #expect(try WorkData("hi").decode() as String == "hi")
    }

    @Test func equalValuesProduceEqualBytes() throws {
        let a = try WorkData(["b": 1, "a": 2])
        let b = try WorkData(["a": 2, "b": 1])
        #expect(a == b)
    }

    @Test func emptyCannotDecode() {
        #expect(WorkData.empty.isEmpty)
        #expect(throws: DecodingError.self) { try WorkData.empty.decode(Int.self) }
    }

    @Test func wrongTypeThrows() throws {
        #expect(throws: DecodingError.self) { try WorkData("text").decode(Int.self) }
    }
}

@Suite struct WorkRequestTests {
    @Test func oneTimeDefaults() {
        let request = WorkRequest(workerName: "compress")
        #expect(request.kind == .oneTime)
        #expect(!request.isPeriodic)
        #expect(request.input.isEmpty)
        #expect(request.constraints == [])
        #expect(request.backoff == .default)
        #expect(request.tags.isEmpty)
        #expect(request.initialDelay == .zero)
    }

    @Test func eachRequestGetsUniqueID() {
        #expect(WorkRequest(workerName: "a").id != WorkRequest(workerName: "a").id)
    }

    @Test func negativeInitialDelayIsClamped() {
        #expect(WorkRequest(workerName: "a", initialDelay: .seconds(-10)).initialDelay == .zero)
    }

    @Test func periodicIntervalRaisedToMinimum() {
        let request = WorkRequest.periodic(workerName: "sync", interval: .seconds(60))
        #expect(request.kind == .periodic(interval: .seconds(900), flex: .seconds(900)))
        #expect(request.isPeriodic)
    }

    @Test func periodicFlexClamped() {
        let hour = Duration.seconds(3600)
        #expect(WorkRequest.periodic(workerName: "s", interval: hour, flex: .seconds(600)).kind
            == .periodic(interval: hour, flex: .seconds(600)))
        #expect(WorkRequest.periodic(workerName: "s", interval: hour, flex: hour * 2).kind
            == .periodic(interval: hour, flex: hour))
        #expect(WorkRequest.periodic(workerName: "s", interval: hour, flex: .seconds(-1)).kind
            == .periodic(interval: hour, flex: .zero))
    }

    @Test func codableRoundTrip() throws {
        let request = WorkRequest.periodic(
            workerName: "upload",
            interval: .seconds(3600),
            flex: .seconds(300),
            input: try WorkData(PhotoRef(id: "1", size: 2)),
            constraints: [.network(.unmetered), .requiresCharging],
            backoff: .linear(initialDelay: .milliseconds(1_500), maxAttempts: 4, maxAge: .seconds(86_400)),
            tags: ["backup", "photos"],
            initialDelay: .seconds(5)
        )
        let decoded = try JSONDecoder().decode(WorkRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded == request)
    }

    @Test func workIDEncodesAsPlainUUID() throws {
        let id = WorkID()
        let json = try String(decoding: JSONEncoder().encode(id), as: UTF8.self)
        #expect(json == "\"\(id.rawValue.uuidString)\"")
        #expect(try JSONDecoder().decode(WorkID.self, from: Data(json.utf8)) == id)
    }
}

@Suite struct WorkInfoTests {
    @Test func codableRoundTrip() throws {
        let info = WorkInfo(
            id: WorkID(), workerName: "upload", state: .running, tags: ["a"], uniqueName: "backup-1",
            runAttemptCount: 2, progress: try WorkData(50), output: nil,
            enqueuedAt: Date(timeIntervalSince1970: 1_000), nextRunAt: Date(timeIntervalSince1970: 2_000)
        )
        let decoded = try JSONDecoder().decode(WorkInfo.self, from: JSONEncoder().encode(info))
        #expect(decoded == info)
    }
}
