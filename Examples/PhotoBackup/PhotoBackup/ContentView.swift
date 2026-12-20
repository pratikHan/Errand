import Errand
import ErrandUI
import PhotosUI
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: BackupModel
    @StateObject private var backups: WorkMonitorObject
    @State private var picked: [PhotosPickerItem] = []
    @State private var showsInspector = false
    @State private var error: String?

    init(model: BackupModel) {
        self.model = model
        _backups = StateObject(wrappedValue: WorkMonitorObject(errand: model.errand, filter: .tagged("backup")))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    PhotosPicker(selection: $picked, maxSelectionCount: 20, matching: .images) {
                        Label("Back up photos", systemImage: "photo.badge.plus")
                    }
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
                Section("Photos") {
                    if model.photos.isEmpty {
                        Text("Pick some photos to back them up.").foregroundStyle(.secondary)
                    }
                    ForEach(model.photos, id: \.self) { id in
                        PhotoRow(id: id, steps: steps(for: id)) {
                            Task { try? await model.retry(id) }
                        }
                    }
                }
                Section {
                    Toggle("Upload on Wi-Fi only", isOn: $model.wifiOnly)
                    Toggle("Upload only while charging", isOn: $model.whileChargingOnly)
                    Picker("Upload", selection: $model.uploadMode) {
                        Text("Simulated").tag(UploadMode.simulated)
                        Text("HTTP POST").tag(UploadMode.http)
                    }
                    if model.uploadMode == .http {
                        TextField("Upload URL", text: $model.uploadURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("Settings")
                } footer: {
                    Text("Settings apply to photos added from now on. Backups continue in the background; iOS decides when.")
                }
            }
            .navigationTitle("Photo Backup")
            .toolbar {
                Button("Inspector") { showsInspector = true }
            }
            .sheet(isPresented: $showsInspector) {
                ErrandInspector(errand: model.errand)
            }
            .onChange(of: picked) { items in
                Task { await add(items) }
            }
        }
    }

    /// The chain's three steps for a photo, in order.
    private func steps(for id: UUID) -> [WorkInfo] {
        backups.infos.filter { $0.uniqueName == BackupModel.uniqueName(for: id) }
    }

    private func add(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        picked = []
        error = nil
        for item in items {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                try await model.add(data)
            } catch {
                self.error = "Couldn't add a photo: \(error.localizedDescription)"
            }
        }
    }
}

/// A photo and where its backup is.
struct PhotoRow: View {
    let id: UUID
    let steps: [WorkInfo]
    let retry: () -> Void
    @State private var thumbnail: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                } else {
                    Color.secondary.opacity(0.2)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 4) {
                Text(status).font(.subheadline)
                if let progress = uploadProgress {
                    ProgressView(value: progress)
                }
            }
            Spacer()
            if steps.contains(where: { $0.state == .failed || $0.state == .cancelled }) {
                Button("Retry", action: retry).buttonStyle(.borderless)
            }
        }
        .task {
            thumbnail = await Task.detached {
                ImageCompressor.thumbnail(of: Library.originalURL(id), maxPixelSize: 168).map(UIImage.init(cgImage:))
            }.value
        }
    }

    private var status: String {
        guard steps.count == 3 else { return steps.isEmpty ? "Not queued" : "Queued" }
        let (compress, upload, record) = (steps[0], steps[1], steps[2])
        switch (compress.state, upload.state, record.state) {
        case (_, _, .succeeded): return "Backed up"
        case (.failed, _, _), (_, .failed, _), (_, _, .failed): return "Failed"
        case (.cancelled, _, _), (_, .cancelled, _): return "Cancelled"
        case (.running, _, _): return "Compressing…"
        case (.enqueued, _, _): return "Waiting to compress"
        case (_, .running, _): return "Uploading…"
        case (_, .enqueued, _):
            return upload.runAttemptCount > 0 ? "Waiting to resume upload" : "Waiting to upload (network or charging)"
        default: return "Finishing…"
        }
    }

    /// Progress of the simulated upload, from its checkpoint.
    private var uploadProgress: Double? {
        guard steps.count == 3, steps[1].workerName == SimulatedUpload.name, !steps[1].state.isFinished,
              let chunks = steps[1].progress(Int.self)
        else { return nil }
        return Double(chunks) / Double(SimulatedUpload.chunks)
    }
}
