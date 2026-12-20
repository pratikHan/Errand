import Errand
import Foundation

/// How the upload step runs.
enum UploadMode: String, CaseIterable, Identifiable {
    /// A worker that pretends to upload in chunks; no server needed.
    case simulated
    /// A real HTTP POST on Errand's background `URLSession`.
    case http

    var id: Self { self }
}

/// Owns the app's `Errand` and turns picked photos into backup chains.
@MainActor
final class BackupModel: ObservableObject {
    static let shared = BackupModel()

    let errand: Errand
    @Published private(set) var photos: [UUID] = []

    // Settings, read when a backup is enqueued.
    @Published var wifiOnly = UserDefaults.standard.object(forKey: "wifiOnly") as? Bool ?? true {
        didSet { UserDefaults.standard.set(wifiOnly, forKey: "wifiOnly") }
    }
    @Published var whileChargingOnly = UserDefaults.standard.bool(forKey: "whileChargingOnly") {
        didSet { UserDefaults.standard.set(whileChargingOnly, forKey: "whileChargingOnly") }
    }
    @Published var uploadMode = UploadMode(rawValue: UserDefaults.standard.string(forKey: "uploadMode") ?? "") ?? .simulated {
        didSet { UserDefaults.standard.set(uploadMode.rawValue, forKey: "uploadMode") }
    }
    @Published var uploadURL = UserDefaults.standard.string(forKey: "uploadURL") ?? "https://example.com/upload" {
        didSet { UserDefaults.standard.set(uploadURL, forKey: "uploadURL") }
    }

    /// Created on first use, which is in `didFinishLaunching`: background tasks must be registered before launch ends.
    private init() {
        var workers = WorkerRegistry()
        try! workers.register { CompressPhoto() }
        try! workers.register { SimulatedUpload() }
        try! workers.register { RecordBackup() }
        errand = try! Errand(workers: workers)
        errand.registerBackgroundTasks()
        photos = Library.originals()
        Task { [errand] in
            try? await errand.start()
            await self.addSamplePhotosIfAsked()
        }
    }

    /// `-addSamplePhotos N` adds N generated photos, for trying the app in the Simulator without the picker.
    private func addSamplePhotosIfAsked() async {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-addSamplePhotos"), index + 1 < arguments.count,
              let count = Int(arguments[index + 1])
        else { return }
        for number in 0..<count {
            if let data = SamplePhoto.make(number: number) {
                try? await add(data)
            }
        }
    }

    /// Saves a picked photo and enqueues its backup.
    func add(_ data: Data) async throws {
        let id = try Library.addOriginal(data)
        photos.insert(id, at: 0)
        try await backUp(id)
    }

    /// Enqueues compress → upload → record as one chain, unique per photo so it's never enqueued twice.
    func backUp(_ id: UUID) async throws {
        let photo = PhotoRef(id: id)
        let tags: Set<String> = ["backup"]
        var uploadConstraints: Constraints = [.network(wifiOnly ? .unmetered : .connected)]
        uploadConstraints.requiresCharging = whileChargingOnly

        let upload: WorkRequest
        switch uploadMode {
        case .simulated:
            upload = WorkRequest(SimulatedUpload.self, constraints: uploadConstraints, tags: tags)
        case .http:
            guard let url = URL(string: uploadURL) else { throw URLError(.badURL) }
            let file = Library.compressedURL(id)   // where the compress step writes it
            upload = try .upload(
                UploadWork(url: url, headers: ["Content-Type": "image/jpeg"], file: file),
                constraints: uploadConstraints,
                tags: tags
            )
        }

        let chain = WorkChain(try WorkRequest(CompressPhoto.self, input: photo, constraints: [.storageNotLow], tags: tags))
            .then(upload)
            .then(try WorkRequest(RecordBackup.self, input: photo, tags: tags))
        try await errand.enqueueUnique(Self.uniqueName(for: id), policy: .keep, chain)
    }

    /// Cancels a photo's backup and starts it again with the current settings.
    func retry(_ id: UUID) async throws {
        _ = try await errand.cancelAll(uniqueName: Self.uniqueName(for: id))
        try await backUp(id)
    }

    static func uniqueName(for id: UUID) -> String {
        "backup-\(id)"
    }
}
