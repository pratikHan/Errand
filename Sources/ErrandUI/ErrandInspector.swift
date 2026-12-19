import Errand
import SwiftUI

/// A debug screen for Errand: every piece of work grouped by state, its details and history,
/// and buttons to run it now, cancel it, or simulate a background launch.
///
/// Show it from a debug menu:
///
/// ```swift
/// .sheet(isPresented: $showInspector) { ErrandInspector(errand: errand) }
/// ```
///
/// Simulated launches run Errand's own window handling inside the app (see
/// `Errand.simulateBackgroundLaunch(_:duration:)`); they don't involve `BGTaskScheduler`.
public struct ErrandInspector: View {
    private let errand: Errand
    @StateObject private var monitor: WorkMonitorObject
    @State private var status: String?

    /// Creates an inspector for `errand`.
    public init(errand: Errand) {
        self.errand = errand
        _monitor = StateObject(wrappedValue: WorkMonitorObject(errand: errand))
    }

    public var body: some View {
        NavigationStack {
            List {
                if let status {
                    Section { Text(status).font(.footnote) }
                }
                if monitor.infos.isEmpty {
                    Text("No work").foregroundStyle(.secondary)
                }
                ForEach(Self.stateOrder, id: \.self) { state in
                    let infos = monitor.infos.filter { $0.state == state }
                    if !infos.isEmpty {
                        Section("\(state.rawValue.capitalized) (\(infos.count))") {
                            ForEach(infos) { info in
                                NavigationLink(value: info.id) { WorkRow(info: info) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Errand")
            .navigationDestination(for: WorkID.self) { id in
                WorkDetail(errand: errand, id: id)
            }
            .toolbar {
                ToolbarItem {
                    Menu {
                        Button("Simulate refresh launch") { simulate(.refresh) }
                        Button("Simulate processing launch") { simulate(.processing) }
                        Button("Cancel all work", role: .destructive) {
                            Task {
                                let count = (try? await errand.cancelAll()) ?? 0
                                status = "Cancelled \(count) piece\(count == 1 ? "" : "s") of work."
                            }
                        }
                    } label: {
                        Label("Actions", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
    }

    /// Unfinished states first, in the order work moves through them.
    static let stateOrder: [WorkState] = [.running, .enqueued, .blocked, .failed, .succeeded, .cancelled]

    private func simulate(_ kind: BackgroundTaskKind) {
        status = "Running a simulated \(kind.rawValue) launch…"
        Task {
            let success = await errand.simulateBackgroundLaunch(kind)
            status = "Simulated \(kind.rawValue) launch finished (success: \(success))."
        }
    }
}

/// One line in the inspector's list.
struct WorkRow: View {
    let info: WorkInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(info.workerName).font(.headline)
            HStack(spacing: 8) {
                Text(info.id.description.prefix(8)).monospaced()
                if info.runAttemptCount > 0 { Text("attempt \(info.runAttemptCount)") }
                if let nextRunAt = info.nextRunAt { Text(nextRunAt, style: .relative) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// Everything about one piece of work.
struct WorkDetail: View {
    let errand: Errand
    let id: WorkID
    @StateObject private var monitor: WorkMonitorObject
    @State private var history: [WorkTransition] = []

    init(errand: Errand, id: WorkID) {
        self.errand = errand
        self.id = id
        _monitor = StateObject(wrappedValue: WorkMonitorObject(errand: errand, filter: .work(id)))
    }

    var body: some View {
        List {
            if let info = monitor.info {
                Section("Work") {
                    LabeledContent("Worker", value: info.workerName)
                    LabeledContent("State", value: info.state.rawValue)
                    LabeledContent("ID") { Text(info.id.description).font(.caption.monospaced()).textSelection(.enabled) }
                    if !info.tags.isEmpty { LabeledContent("Tags", value: info.tags.sorted().joined(separator: ", ")) }
                    if let name = info.uniqueName { LabeledContent("Unique name", value: name) }
                    LabeledContent("Attempts", value: "\(info.runAttemptCount)")
                    LabeledContent("Enqueued") { Text(info.enqueuedAt, style: .date) + Text(" ") + Text(info.enqueuedAt, style: .time) }
                    if let nextRunAt = info.nextRunAt { LabeledContent("Next run") { Text(nextRunAt, style: .relative) } }
                }
                Section("Data") {
                    DataRow(title: "Progress", data: info.progress)
                    DataRow(title: "Output", data: info.output)
                }
                Section {
                    if info.state == .enqueued {
                        Button("Run now") { Task { _ = try? await errand.runNow(id) } }
                    }
                    if !info.state.isFinished {
                        Button("Cancel", role: .destructive) { Task { _ = try? await errand.cancel(id) } }
                    }
                }
            } else {
                Text("This work no longer exists.").foregroundStyle(.secondary)
            }
            Section("History") {
                ForEach(Array(history.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading) {
                        Text("\(entry.event.rawValue): \(entry.from.rawValue) → \(entry.to.rawValue)")
                        Text(entry.at, style: .time).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle(monitor.info?.workerName ?? "Work")
        .task(id: monitor.info) {
            history = (try? await errand.history(for: id)) ?? []
        }
    }
}

/// A payload shown as JSON.
struct DataRow: View {
    let title: String
    let data: WorkData?

    var body: some View {
        LabeledContent(title) {
            Text(Self.text(for: data)).font(.caption.monospaced()).textSelection(.enabled)
        }
    }

    static func text(for data: WorkData?) -> String {
        guard let data, !data.isEmpty else { return "—" }
        return String(decoding: data.bytes, as: UTF8.self)
    }
}
