import Errand
import ErrandUI
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var showsInspector = false

    var body: some View {
        NavigationStack {
            List {
                Section("Enqueue") {
                    Button("Quick job") { enqueue(try! WorkRequest(Echo.self, input: 1)) }
                    Button("Slow job (10 s, checkpoints)") { enqueue(WorkRequest(Slow.self)) }
                    Button("Quick job due in 15 min") {
                        enqueue(try! WorkRequest(Echo.self, input: 15, initialDelay: .seconds(15 * 60)))
                    }
                }
                Section("Simulate the system") {
                    Button("Launch refresh task") { model.simulateLaunch(.refresh) }
                    Button("Launch processing task") { model.simulateLaunch(.processing) }
                    Button("Expire processing task") { model.simulateExpiration(.processing) }
                }
                Section("Work") {
                    ForEach(model.infos) { info in
                        VStack(alignment: .leading) {
                            Text("\(info.workerName) · \(info.state.rawValue)").font(.headline)
                            Text("attempts \(info.runAttemptCount) · \(info.id.description.prefix(8))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Log") {
                    Text(model.log).font(.caption.monospaced())
                }
            }
            .navigationTitle("Errand check")
            .refreshable { await model.refresh() }
            .toolbar {
                Button("Inspector") { showsInspector = true }
            }
            .sheet(isPresented: $showsInspector) {
                ErrandInspector(errand: model.errand)
            }
        }
    }

    private func enqueue(_ request: WorkRequest) {
        Task {
            _ = try? await model.errand.enqueue(request)
            await model.refresh()
        }
    }
}
