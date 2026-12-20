import Errand
import Foundation

/// A photo the app holds an original of.
struct PhotoRef: Codable, Sendable, Hashable {
    let id: UUID
}

/// The result of compressing a photo.
struct CompressedPhoto: Codable, Sendable, Hashable {
    let id: UUID
    let bytes: Int
}

/// Step 1: make a 2048 px JPEG of the original. Running it twice just writes the same file again.
struct CompressPhoto: Worker {
    static let name = "compress-photo"

    func run(_ context: WorkContext) async throws -> WorkResult {
        let photo = try context.input(PhotoRef.self)
        let destination = Library.compressedURL(photo.id)
        do {
            try ImageCompressor.compress(Library.originalURL(photo.id), to: destination, maxPixelSize: 2048, quality: 0.8)
        } catch ImageError.unreadable {
            return .failure   // the original is gone or isn't an image; retrying won't help
        }
        let bytes = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return .success(CompressedPhoto(id: photo.id, bytes: bytes))
    }
}

/// Step 2, simulated: "uploads" the compressed photo in ten chunks, checkpointing after each,
/// so expiry and resuming are easy to see without a server.
struct SimulatedUpload: Worker {
    static let name = "simulated-upload"
    static let chunks = 10

    func run(_ context: WorkContext) async throws -> WorkResult {
        let photo = try context.input(CompressedPhoto.self)   // the compress step's output
        let start = context.lastCheckpoint(Int.self) ?? 0
        for chunk in start..<Self.chunks {
            try await Task.sleep(for: .milliseconds(400))
            try await context.checkpoint(chunk + 1)
        }
        return .success("simulated-\(photo.id)")
    }
}

/// Step 3: remember that the photo is backed up.
struct RecordBackup: Worker {
    static let name = "record-backup"

    func run(_ context: WorkContext) async throws -> WorkResult {
        let photo = try context.input(PhotoRef.self)
        let defaults = UserDefaults.standard
        var done = Set(defaults.stringArray(forKey: "backedUp") ?? [])
        done.insert(photo.id.uuidString)
        defaults.set(Array(done), forKey: "backedUp")
        return .success(Date())
    }
}
