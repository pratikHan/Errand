import Foundation

/// Work that runs in stages: each stage starts once every request in the stage before it has finished.
///
/// ```swift
/// let chain = WorkChain(WorkRequest(CompressPhoto.self, input: photo))
///     .then(WorkRequest(UploadPhoto.self, constraints: [.network(.unmetered)]))
///     .then([WorkRequest(Notify.self), WorkRequest(Cleanup.self)])   // fan-out
///     .then(WorkRequest(Report.self))                                  // fan-in
/// try await errand.enqueue(chain)
/// ```
///
/// **Passing outputs on.** A request with no input of its own gets its prerequisites' outputs:
/// with one prerequisite, its output as is; with several (fan-in), a JSON array of their outputs,
/// in stage order, skipping any with no output. Decode it with `context.input([Output].self)`.
/// A request that has its own input keeps it.
///
/// **Failure.** If a prerequisite is cancelled, everything after it is cancelled. If one fails,
/// everything after it fails, unless the chain's ``failurePolicy`` says to run it anyway.
///
/// Periodic requests can't be chained.
public struct WorkChain: Sendable, Hashable {
    /// The stages, in order. Each is non-empty.
    public private(set) var stages: [[WorkRequest]]
    /// What happens to later stages when a request fails.
    public var failurePolicy: ChainFailurePolicy

    /// Starts a chain with one request.
    public init(_ request: WorkRequest, failurePolicy: ChainFailurePolicy = .failDependents) {
        self.init([request], failurePolicy: failurePolicy)
    }

    /// Starts a chain with requests that run in parallel. An empty list is ignored.
    public init(_ requests: [WorkRequest], failurePolicy: ChainFailurePolicy = .failDependents) {
        self.stages = requests.isEmpty ? [] : [requests]
        self.failurePolicy = failurePolicy
    }

    /// Adds a request that runs after every request in the current last stage.
    public func then(_ request: WorkRequest) -> WorkChain {
        then([request])
    }

    /// Adds requests that run in parallel after every request in the current last stage. An empty list is ignored.
    public func then(_ requests: [WorkRequest]) -> WorkChain {
        guard !requests.isEmpty else { return self }
        var chain = self
        chain.stages.append(requests)
        return chain
    }

    /// Returns a copy with a different ``failurePolicy``.
    public func onFailure(_ policy: ChainFailurePolicy) -> WorkChain {
        var chain = self
        chain.failurePolicy = policy
        return chain
    }

    /// Every request, stage by stage.
    public var requests: [WorkRequest] {
        stages.flatMap { $0 }
    }
}

/// What happens to the rest of a ``WorkChain`` when a request in it fails.
public enum ChainFailurePolicy: String, Sendable, Hashable, Codable, CaseIterable {
    /// Later work fails too, without running. Like WorkManager.
    case failDependents
    /// Later work still runs once all its prerequisites have finished, whatever their outcome.
    case runDependents
}

/// What ``Errand/enqueueUnique(_:policy:_:)-(_,_,WorkChain)`` does when unfinished work already has the name.
public enum ExistingWorkPolicy: String, Sendable, Hashable, Codable, CaseIterable {
    /// Keep the existing work and drop the new work.
    case keep
    /// Cancel the existing work (stopping it if it's running) and enqueue the new work.
    case replace
    /// Enqueue the new work to run after the existing unfinished work.
    case append
}

/// What ``Errand/enqueueUnique(_:policy:_:)-(_,_,WorkChain)`` did.
public enum UniqueWorkOutcome: Sendable, Hashable {
    /// No unfinished work had the name, so the new work was enqueued.
    case enqueued
    /// Unfinished work had the name and was kept; the new work was dropped.
    case kept
    /// The existing unfinished work was cancelled and the new work enqueued.
    case replaced
    /// The new work was enqueued to run after the existing unfinished work.
    case appended
}

/// A dependency between two pieces of work in the store.
package struct WorkDependency: Sendable, Hashable {
    /// The work that waits.
    package var work: WorkID
    /// The work it waits for.
    package var prerequisite: WorkID
    /// The prerequisite's position among the work's prerequisites; orders fan-in inputs.
    package var position: Int

    package init(work: WorkID, prerequisite: WorkID, position: Int) {
        self.work = work
        self.prerequisite = prerequisite
        self.position = position
    }
}

extension WorkChain {
    /// The records and dependencies to store for this chain. The first stage is enqueued; the rest are blocked.
    package func makeRecords(uniqueName: String?, at now: Date) -> (records: [WorkRecord], dependencies: [WorkDependency]) {
        var records: [WorkRecord] = []
        var dependencies: [WorkDependency] = []
        var previous: [WorkRequest] = []
        for stage in stages {
            for request in stage {
                records.append(WorkRecord(
                    request: request,
                    uniqueName: uniqueName,
                    isBlocked: !previous.isEmpty,
                    failurePolicy: failurePolicy,
                    enqueuedAt: now
                ))
                for (position, prerequisite) in previous.enumerated() {
                    dependencies.append(WorkDependency(work: request.id, prerequisite: prerequisite.id, position: position))
                }
            }
            previous = stage
        }
        return (records, dependencies)
    }

    /// The input for work whose prerequisites have finished.
    ///
    /// Its own input if it has one; otherwise the single prerequisite's output, or for several
    /// prerequisites a JSON array of their outputs in order, skipping missing ones.
    package static func mergedInput(own: WorkData, prerequisiteOutputs outputs: [WorkData?]) -> WorkData {
        guard own.isEmpty, !outputs.isEmpty else { return own }
        if outputs.count == 1 { return outputs[0] ?? .empty }
        let elements = outputs.compactMap { $0 }.filter { !$0.isEmpty }.map(\.bytes)
        var bytes = Data("[".utf8)
        for (index, element) in elements.enumerated() {
            if index > 0 { bytes.append(contentsOf: Data(",".utf8)) }
            bytes.append(element)
        }
        bytes.append(contentsOf: Data("]".utf8))
        return WorkData(bytes: bytes)
    }
}
