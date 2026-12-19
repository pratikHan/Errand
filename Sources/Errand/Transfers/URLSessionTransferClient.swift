import Foundation

/// An error from ``URLSessionTransferClient``.
public enum TransferError: Error, Sendable, Hashable {
    /// The file to upload doesn't exist. Upload work fails on this rather than retrying.
    case missingFile(URL)
}

/// Runs uploads and downloads on a background `URLSession`, so they continue while the app is suspended
/// and even after the system terminates it.
///
/// Each transfer is tagged with its work's ID, so after a relaunch a new run reattaches to the transfer
/// already in flight instead of starting it again. Results that arrive while nothing is waiting, for example
/// while the app is suspended, are saved to disk and handed to the work's next run.
///
/// **App setup.** Forward the app delegate's background session events:
///
/// ```swift
/// func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
///                  completionHandler: @escaping () -> Void) {
///     _ = errand.handleEventsForBackgroundURLSession(identifier, completionHandler: completionHandler)
/// }
/// ```
///
/// Force-quitting the app cancels its background transfers; the work runs again from the start next time.
public final class URLSessionTransferClient: TransferClient {
    /// `<main bundle ID>.errand.transfers`.
    public static var defaultIdentifier: String {
        "\(Bundle.main.bundleIdentifier ?? "errand").errand.transfers"
    }

    /// `Application Support/Errand/Transfers`, where finished results wait for their work to collect them.
    public static var defaultResultsDirectory: URL {
        URL.applicationSupportDirectory.appending(components: "Errand", "Transfers")
    }

    private let session: URLSession
    private let state: TransferState

    /// Creates the client with a background session. Create only one per identifier per process.
    ///
    /// - Parameters:
    ///   - identifier: The background session's identifier.
    ///   - resultsDirectory: Where finished results are kept until collected.
    public convenience init(
        identifier: String = URLSessionTransferClient.defaultIdentifier,
        resultsDirectory: URL = URLSessionTransferClient.defaultResultsDirectory
    ) {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sessionSendsLaunchEvents = true
        self.init(configuration: configuration, resultsDirectory: resultsDirectory)
    }

    /// Creates the client with any session configuration. Tests use an ephemeral one with a stub protocol.
    package init(configuration: URLSessionConfiguration, resultsDirectory: URL) {
        state = TransferState(resultsDirectory: resultsDirectory)
        session = URLSession(configuration: configuration, delegate: state, delegateQueue: nil)
    }

    /// Takes the system's background session events for this client's session.
    ///
    /// - Returns: `false` if `identifier` belongs to another session, in which case `completionHandler` isn't kept.
    public func handleEvents(forBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) -> Bool {
        guard identifier == session.configuration.identifier else { return false }
        state.setBackgroundEventsCompletion(completionHandler)
        return true
    }

    public func transfer(_ transfer: Transfer, for id: WorkID) async throws -> TransferResult {
        if let result = state.takeResult(for: id) { return result }
        let inFlight = await session.allTasks.contains { task in
            TransferTag(task)?.id == id && (task.state == .running || task.state == .suspended)
        }
        if !inFlight {
            // It may have finished while the task list was being read.
            if let result = state.takeResult(for: id) { return result }
            try start(transfer, for: id)
        }
        return try await state.waitForResult(for: id)
    }

    public func cancelTransfer(for id: WorkID) async {
        for task in await session.allTasks where TransferTag(task)?.id == id {
            task.cancel()
        }
        state.forget(id)
    }

    /// Stops the session and every transfer in it. For tests; an app keeps its session for its whole life.
    package func invalidate() {
        session.invalidateAndCancel()
    }

    private func start(_ transfer: Transfer, for id: WorkID) throws {
        let task: URLSessionTask
        var tag = TransferTag(id: id, destination: nil)
        switch transfer {
        case .upload(let upload):
            guard FileManager.default.fileExists(atPath: upload.file.path(percentEncoded: false)) else {
                throw TransferError.missingFile(upload.file)
            }
            task = session.uploadTask(with: transfer.urlRequest, fromFile: upload.file)
        case .download(let download):
            task = session.downloadTask(with: transfer.urlRequest)
            tag.destination = PortablePath.string(for: download.destination)
        }
        task.taskDescription = tag.encoded
        task.resume()
    }
}

/// What a session task carries so it can be matched to its work after a relaunch.
struct TransferTag: Codable {
    var id: WorkID
    /// Where a download goes, as a ``PortablePath`` string.
    var destination: String?

    init(id: WorkID, destination: String?) {
        self.id = id
        self.destination = destination
    }

    init?(_ task: URLSessionTask) {
        guard let data = task.taskDescription?.data(using: .utf8),
              let tag = try? JSONDecoder().decode(TransferTag.self, from: data)
        else { return nil }
        self = tag
    }

    var encoded: String {
        String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self)
    }
}

/// The session delegate, and the results and waiters it shares with the client.
private final class TransferState: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private static let maxBodySize = 1 << 20

    // @unchecked: every mutable property is only accessed under `lock`.
    private let lock = NSLock()
    private let resultsDirectory: URL
    private var waiters: [WorkID: [UUID: CheckedContinuation<TransferResult, any Error>]] = [:]
    private var bodies: [Int: Data] = [:]
    private var moved: [Int: Result<URL, any Error>] = [:]
    private var backgroundEventsCompletion: (() -> Void)?

    init(resultsDirectory: URL) {
        self.resultsDirectory = resultsDirectory
        super.init()
        try? FileManager.default.createDirectory(at: resultsDirectory, withIntermediateDirectories: true)
        #if os(iOS) || os(visionOS)
        // Results may arrive while the device is locked.
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: resultsDirectory.path(percentEncoded: false)
        )
        #endif
    }

    // MARK: Results and waiters

    /// A result that finished with nobody waiting, removed so it's handed out once.
    func takeResult(for id: WorkID) -> TransferResult? {
        lock.withLock { takeStoredResult(for: id) }
    }

    func waitForResult(for id: WorkID) async throws -> TransferResult {
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let stored: TransferResult?? = lock.withLock {
                    if Task.isCancelled { return .some(nil) }
                    if let result = takeStoredResult(for: id) { return .some(result) }
                    waiters[id, default: [:]][waiter] = continuation
                    return .none
                }
                switch stored {
                case .some(.some(let result)): continuation.resume(returning: result)
                case .some(.none): continuation.resume(throwing: CancellationError())
                case .none: break
                }
            }
        } onCancel: {
            // Stop waiting, but leave the transfer running.
            lock.withLock { waiters[id]?.removeValue(forKey: waiter) }?.resume(throwing: CancellationError())
        }
    }

    func forget(_ id: WorkID) {
        let cancelled = lock.withLock {
            try? FileManager.default.removeItem(at: resultURL(for: id))
            return waiters.removeValue(forKey: id).map { Array($0.values) } ?? []
        }
        for waiter in cancelled {
            waiter.resume(throwing: CancellationError())
        }
    }

    func setBackgroundEventsCompletion(_ completion: @escaping () -> Void) {
        lock.withLock { backgroundEventsCompletion = completion }
    }

    // MARK: URLSession delegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            var body = bodies[dataTask.taskIdentifier] ?? Data()
            body.append(data.prefix(max(Self.maxBodySize - body.count, 0)))
            bodies[dataTask.taskIdentifier] = body
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file is deleted when this returns, so it's moved now.
        guard let destination = TransferTag(downloadTask)?.destination.map(PortablePath.url(from:)),
              let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status)
        else { return }
        let outcome = Result<URL, any Error> {
            let fileManager = FileManager.default
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: destination.path(percentEncoded: false)) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: location, to: destination)
            return destination
        }
        lock.withLock { moved[downloadTask.taskIdentifier] = outcome }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let tag = TransferTag(task) else { return }
        let (body, file) = lock.withLock {
            (bodies.removeValue(forKey: task.taskIdentifier), moved.removeValue(forKey: task.taskIdentifier))
        }
        let outcome: Result<TransferResult, any Error>
        if let error {
            outcome = .failure(error)
        } else if case .failure(let moveError)? = file {
            outcome = .failure(moveError)
        } else {
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            outcome = .success(TransferResult(statusCode: status, file: try? file?.get(), body: body))
        }
        finish(tag.id, with: outcome)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let completion = lock.withLock({ backgroundEventsCompletion.take() }) else { return }
        // UIKit's handler isn't `Sendable`, but it's documented to be called once, on the main queue.
        nonisolated(unsafe) let handler = completion
        DispatchQueue.main.async { handler() }
    }

    // MARK: Private

    private func finish(_ id: WorkID, with outcome: Result<TransferResult, any Error>) {
        let waiting: [CheckedContinuation<TransferResult, any Error>] = lock.withLock {
            let waiting = waiters.removeValue(forKey: id).map { Array($0.values) } ?? []
            // Nobody's waiting (the app was suspended or the run expired): keep a success for the next run.
            // A failure isn't kept; the next run starts the transfer again.
            if waiting.isEmpty, case .success(let result) = outcome, let data = try? JSONEncoder().encode(result) {
                try? data.write(to: resultURL(for: id), options: .atomic)
            }
            return waiting
        }
        for waiter in waiting {
            waiter.resume(with: outcome)
        }
    }

    /// Call under `lock`.
    private func takeStoredResult(for id: WorkID) -> TransferResult? {
        let url = resultURL(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.removeItem(at: url)
        return try? JSONDecoder().decode(TransferResult.self, from: data)
    }

    private func resultURL(for id: WorkID) -> URL {
        resultsDirectory.appending(path: "\(id).json")
    }
}

private extension Optional {
    /// Returns the value and leaves `nil` behind.
    mutating func take() -> Wrapped? {
        defer { self = nil }
        return self
    }
}
