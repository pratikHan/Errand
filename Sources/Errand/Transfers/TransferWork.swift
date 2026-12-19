import Foundation

/// An HTTP upload of a file, run on a background `URLSession` so it continues while the app is suspended.
///
/// ```swift
/// let upload = UploadWork(url: api.appending(path: "photos"), file: compressedPhotoURL)
/// try await errand.enqueue(try .upload(upload, constraints: [.network(.unmetered)]))
/// ```
public struct UploadWork: Sendable, Hashable, Codable {
    /// Where to send the file.
    public var url: URL
    /// The HTTP method.
    public var method: String
    /// Extra request headers.
    public var headers: [String: String]
    /// The local file to send. It must still exist when the upload runs.
    public var file: URL

    /// Describes an upload.
    public init(url: URL, method: String = "POST", headers: [String: String] = [:], file: URL) {
        self.url = url
        self.method = method
        self.headers = headers
        self.file = file
    }

    private enum CodingKeys: String, CodingKey { case url, method, headers, file }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decode(URL.self, forKey: .url)
        method = try container.decode(String.self, forKey: .method)
        headers = try container.decode([String: String].self, forKey: .headers)
        file = PortablePath.url(from: try container.decode(String.self, forKey: .file))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(method, forKey: .method)
        try container.encode(headers, forKey: .headers)
        try container.encode(PortablePath.string(for: file), forKey: .file)
    }
}

/// An HTTP download to a file, run on a background `URLSession` so it continues while the app is suspended.
public struct DownloadWork: Sendable, Hashable, Codable {
    /// What to download.
    public var url: URL
    /// Extra request headers.
    public var headers: [String: String]
    /// Where to save the file. An existing file is replaced, but only by a successful (2xx) response.
    public var destination: URL

    /// Describes a download.
    public init(url: URL, headers: [String: String] = [:], destination: URL) {
        self.url = url
        self.headers = headers
        self.destination = destination
    }

    private enum CodingKeys: String, CodingKey { case url, headers, destination }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decode(URL.self, forKey: .url)
        headers = try container.decode([String: String].self, forKey: .headers)
        destination = PortablePath.url(from: try container.decode(String.self, forKey: .destination))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(headers, forKey: .headers)
        try container.encode(PortablePath.string(for: destination), forKey: .destination)
    }
}

/// An upload or a download.
public enum Transfer: Sendable, Hashable, Codable {
    /// Send a file.
    case upload(UploadWork)
    /// Fetch a file.
    case download(DownloadWork)

    /// The `URLRequest` to run.
    package var urlRequest: URLRequest {
        var request: URLRequest
        switch self {
        case .upload(let upload):
            request = URLRequest(url: upload.url)
            request.httpMethod = upload.method
            for (field, value) in upload.headers { request.setValue(value, forHTTPHeaderField: field) }
        case .download(let download):
            request = URLRequest(url: download.url)
            for (field, value) in download.headers { request.setValue(value, forHTTPHeaderField: field) }
        }
        return request
    }
}

/// The outcome of a finished transfer: the output of upload and download work.
public struct TransferResult: Sendable, Hashable, Codable {
    /// The HTTP status code.
    public var statusCode: Int
    /// For a successful download, where the file was saved.
    public var file: URL?
    /// For an upload, the response body (up to 1 MB).
    public var body: Data?

    /// Creates a result.
    public init(statusCode: Int, file: URL? = nil, body: Data? = nil) {
        self.statusCode = statusCode
        self.file = file
        self.body = body
    }

    /// Whether the status code is 2xx.
    public var isSuccessful: Bool { (200..<300).contains(statusCode) }

    /// Whether the server signalled a temporary problem worth retrying: 408, 429 or 5xx.
    public var isRetryable: Bool { statusCode == 408 || statusCode == 429 || statusCode >= 500 }

    private enum CodingKeys: String, CodingKey { case statusCode, file, body }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        statusCode = try container.decode(Int.self, forKey: .statusCode)
        file = try container.decodeIfPresent(String.self, forKey: .file).map(PortablePath.url(from:))
        body = try container.decodeIfPresent(Data.self, forKey: .body)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(statusCode, forKey: .statusCode)
        try container.encodeIfPresent(file.map(PortablePath.string(for:)), forKey: .file)
        try container.encodeIfPresent(body, forKey: .body)
    }
}

/// Runs transfers that outlive the app's process. ``URLSessionTransferClient`` is the real one.
public protocol TransferClient: Sendable {
    /// Runs the transfer for `id` and returns its result.
    ///
    /// Reattaches to a transfer for `id` that's already in flight, or returns one that finished while nothing
    /// was waiting, before starting a new one. If the calling task is cancelled, for example because background
    /// time ran out, this throws `CancellationError` but the transfer itself carries on.
    ///
    /// - Throws: A transport error, such as `URLError`, or `CancellationError`.
    func transfer(_ transfer: Transfer, for id: WorkID) async throws -> TransferResult

    /// Stops the transfer for `id`, if there is one, and forgets any result it left.
    func cancelTransfer(for id: WorkID) async
}

extension WorkRequest {
    /// A request that uploads a file on the background transfer session.
    ///
    /// The work succeeds on a 2xx response, retries on 408, 429, 5xx or a network error,
    /// and fails on any other status. Its output is a ``TransferResult``.
    public static func upload(
        _ upload: UploadWork,
        constraints: Constraints = Constraints(),
        backoff: BackoffPolicy = .default,
        tags: Set<String> = [],
        initialDelay: Duration = .zero,
        id: WorkID = WorkID()
    ) throws -> WorkRequest {
        WorkRequest(
            workerName: TransferWorker.name, input: try WorkData(Transfer.upload(upload)),
            constraints: constraints, backoff: backoff, tags: tags, initialDelay: initialDelay, id: id
        )
    }

    /// A request that downloads a file on the background transfer session.
    ///
    /// The work succeeds on a 2xx response, once the file is at its destination; it retries on 408, 429,
    /// 5xx or a network error, and fails on any other status. Its output is a ``TransferResult``.
    public static func download(
        _ download: DownloadWork,
        constraints: Constraints = Constraints(),
        backoff: BackoffPolicy = .default,
        tags: Set<String> = [],
        initialDelay: Duration = .zero,
        id: WorkID = WorkID()
    ) throws -> WorkRequest {
        WorkRequest(
            workerName: TransferWorker.name, input: try WorkData(Transfer.download(download)),
            constraints: constraints, backoff: backoff, tags: tags, initialDelay: initialDelay, id: id
        )
    }
}

/// The built-in worker for upload and download work. ``Errand`` registers it when it has a ``TransferClient``.
struct TransferWorker: Worker {
    static let name = "errand.transfer"
    let client: any TransferClient

    func run(_ context: WorkContext) async throws -> WorkResult {
        let result: TransferResult
        do {
            result = try await client.transfer(try context.input(Transfer.self), for: context.id)
        } catch TransferError.missingFile {
            return .failure   // the file won't come back by retrying
        }
        if result.isSuccessful { return .success(result) }
        return result.isRetryable ? .retry : .failure(result)
    }
}

/// Stores file URLs inside the app's home directory relative to it, because the container's
/// absolute path can change when the app is updated or restored.
enum PortablePath {
    private static let homePrefix = "~/"

    static func string(for url: URL) -> String {
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(home + "/") else { return path }
        return homePrefix + path.dropFirst(home.count + 1)
    }

    static func url(from string: String) -> URL {
        guard string.hasPrefix(homePrefix) else { return URL(fileURLWithPath: string) }
        return URL(fileURLWithPath: NSHomeDirectory()).appending(path: String(string.dropFirst(homePrefix.count)))
    }
}
