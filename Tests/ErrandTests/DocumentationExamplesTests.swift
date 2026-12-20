import Foundation
import Testing
import Errand
import ErrandTesting

// The main examples from the README and the DocC articles, kept here so they keep compiling.

private struct PhotoRef: Codable, Sendable { let id: Int }
private struct Album: Codable, Sendable { var photos: [Int] }

private struct CompressPhoto: Worker {
    static let name = "doc-compress-photo"

    func run(_ context: WorkContext) async throws -> WorkResult {
        let photo = try context.input(PhotoRef.self)
        return .success(photo)
    }
}

private struct UploadAlbum: Worker {
    static let name = "doc-upload-album"

    func run(_ context: WorkContext) async throws -> WorkResult {
        let album = try context.input(Album.self)
        let start = context.lastCheckpoint(Int.self) ?? 0
        for index in start..<album.photos.count {
            try await context.checkpoint(index + 1)
        }
        return .success
    }
}

private struct SyncFeed: Worker {
    static let name = "doc-sync-feed"
    func run(_ context: WorkContext) async throws -> WorkResult { .success }
}

@Suite(.timeLimit(.minutes(1))) struct DocumentationExamplesTests {
    @Test func quickStartRuns() async throws {
        let directory = TemporaryStore()
        defer { directory.remove() }
        let clock = ManualClock()
        let scheduler = SimulatedScheduler(clock: clock)

        var workers = WorkerRegistry()
        try workers.register { CompressPhoto() }
        try workers.register { UploadAlbum() }
        try workers.register { SyncFeed() }
        let errand = try Errand(
            storeURL: directory.url, workers: workers, backend: scheduler, clock: clock,
            conditions: scheduler.conditions, lifecycle: SimulatedLifecycle(), transfers: nil
        )
        errand.registerBackgroundTasks()

        let photo = PhotoRef(id: 1)
        try await errand.enqueue(try WorkRequest(
            UploadAlbum.self, input: Album(photos: [1, 2]),
            constraints: [.network(.unmetered), .batteryNotLow],
            backoff: .exponential(initialDelay: .seconds(30), maxAttempts: 5)
        ))
        let chain = WorkChain(try WorkRequest(CompressPhoto.self, input: photo))
            .then(WorkRequest(CompressPhoto.self))
        try await errand.enqueueUnique("backup-\(photo.id)", policy: .keep, chain)
        try await errand.enqueueUnique("sync", policy: .keep, .periodic(SyncFeed.self, interval: .seconds(3600)))

        let report = try await scheduler.runBackgroundTask(.refresh)
        #expect(report.completion == .completed(success: true))

        var iterator = errand.updates(uniqueName: "backup-\(photo.id)").makeAsyncIterator()
        #expect(await iterator.next()?.map(\.state) == [.succeeded, .succeeded])
        await scheduler.forceQuit(errand)
    }

    @Test func transferRequestsBuild() throws {
        let api = URL(string: "https://example.com/upload")!
        let compressedURL = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "photo.jpg")
        _ = try WorkRequest.upload(UploadWork(url: api, file: compressedURL), constraints: [.network(.unmetered), .requiresCharging])
        _ = try WorkRequest.download(DownloadWork(url: api, destination: compressedURL))
    }
}
