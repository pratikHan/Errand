import Foundation
import Testing
@testable import Errand

/// Answers requests to a test's own host with scripted responses, optionally held until released.
private final class StubRegistry: @unchecked Sendable {
    struct Stub {
        var status: Int
        var body: Data
        var gate: DispatchSemaphore?
    }

    // @unchecked: `stubs` and `seen` are only accessed under `lock`.
    private let lock = NSLock()
    private var stubs: [String: Stub] = [:]
    private var seen: [String: [URLRequest]] = [:]

    func set(_ stub: Stub, for url: URL) { lock.withLock { stubs[url.absoluteString] = stub } }
    func stub(for url: URL) -> Stub? { lock.withLock { stubs[url.absoluteString] } }
    func record(_ request: URLRequest) { lock.withLock { seen[request.url!.absoluteString, default: []].append(request) } }
    func requests(to url: URL) -> [URLRequest] { lock.withLock { seen[url.absoluteString] ?? [] } }
}

private let registry = StubRegistry()

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        registry.record(request)
        guard let url = request.url, let stub = registry.stub(for: url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        DispatchQueue.global().async { [self] in
            stub.gate?.wait()
            let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: stub.body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

@Suite(.timeLimit(.minutes(1))) struct URLSessionTransferClientTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "ErrandTransfers-\(UUID())")
    private let host = URL(string: "https://test-\(UUID().uuidString.lowercased()).example")!

    private func makeClient() -> URLSessionTransferClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSessionTransferClient(configuration: configuration, resultsDirectory: directory.appending(path: "results"))
    }

    private func file(_ name: String, contents: String) throws -> URL {
        let url = directory.appending(path: name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    @Test func uploadReturnsStatusAndBody() async throws {
        let client = makeClient()
        defer { client.invalidate() }
        let url = host.appending(path: "upload")
        registry.set(.init(status: 201, body: Data("created".utf8)), for: url)
        let upload = UploadWork(url: url, method: "PUT", headers: ["X-Key": "abc"], file: try file("photo.jpg", contents: "pixels"))

        let result = try await client.transfer(.upload(upload), for: WorkID())

        #expect(result.statusCode == 201)
        #expect(result.body == Data("created".utf8))
        let request = try #require(registry.requests(to: url).first)
        #expect(request.httpMethod == "PUT")
        #expect(request.value(forHTTPHeaderField: "X-Key") == "abc")
    }

    @Test func missingUploadFileIsReported() async throws {
        let client = makeClient()
        defer { client.invalidate() }
        let missing = directory.appending(path: "nope.jpg")
        await #expect(throws: TransferError.missingFile(missing)) {
            try await client.transfer(.upload(UploadWork(url: host, file: missing)), for: WorkID())
        }
    }

    @Test func downloadMovesTheFileToItsDestination() async throws {
        let client = makeClient()
        defer { client.invalidate() }
        let url = host.appending(path: "file.txt")
        registry.set(.init(status: 200, body: Data("hello".utf8)), for: url)
        let destination = directory.appending(path: "nested/dir/file.txt")

        let result = try await client.transfer(.download(DownloadWork(url: url, destination: destination)), for: WorkID())

        #expect(result.statusCode == 200)
        #expect(result.file?.standardizedFileURL == destination.standardizedFileURL)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "hello")
    }

    @Test func failedDownloadLeavesTheDestinationAlone() async throws {
        let client = makeClient()
        defer { client.invalidate() }
        let url = host.appending(path: "missing.txt")
        registry.set(.init(status: 404, body: Data("not found".utf8)), for: url)
        let destination = try file("existing.txt", contents: "keep me")

        let result = try await client.transfer(.download(DownloadWork(url: url, destination: destination)), for: WorkID())

        #expect(result.statusCode == 404)
        #expect(result.file == nil)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "keep me")
    }

    @Test func aResultThatArrivesWithNobodyWaitingIsKeptForTheNextRun() async throws {
        let client = makeClient()
        defer { client.invalidate() }
        let url = host.appending(path: "slow")
        let gate = DispatchSemaphore(value: 0)
        registry.set(.init(status: 200, body: Data("done".utf8), gate: gate), for: url)
        let upload = Transfer.upload(UploadWork(url: url, file: try file("a", contents: "a")))
        let id = WorkID()

        // The run stops waiting, as when its window expires; the transfer carries on.
        let run = Task { try await client.transfer(upload, for: id) }
        #expect(await eventually { !registry.requests(to: url).isEmpty })
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }

        gate.signal()
        #expect(await eventually { FileManager.default.fileExists(atPath: directory.appending(path: "results/\(id).json").path) })

        let result = try await client.transfer(upload, for: id)
        #expect(result.statusCode == 200)
        #expect(registry.requests(to: url).count == 1)   // not sent again
    }

    @Test func aNewRunReattachesToTheTransferInFlight() async throws {
        let client = makeClient()
        defer { client.invalidate() }
        let url = host.appending(path: "inflight")
        let gate = DispatchSemaphore(value: 0)
        registry.set(.init(status: 200, body: Data(), gate: gate), for: url)
        let upload = Transfer.upload(UploadWork(url: url, file: try file("b", contents: "b")))
        let id = WorkID()

        let first = Task { try await client.transfer(upload, for: id) }
        #expect(await eventually { !registry.requests(to: url).isEmpty })
        first.cancel()
        _ = try? await first.value

        let second = Task { try await client.transfer(upload, for: id) }
        try await Task.sleep(for: .milliseconds(50))
        gate.signal()
        #expect(try await second.value.statusCode == 200)
        #expect(registry.requests(to: url).count == 1)
    }

    @Test func cancellingStopsTheTransfer() async throws {
        let client = makeClient()
        defer { client.invalidate() }
        let url = host.appending(path: "cancel")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        registry.set(.init(status: 200, body: Data(), gate: gate), for: url)
        let upload = Transfer.upload(UploadWork(url: url, file: try file("c", contents: "c")))
        let id = WorkID()

        let run = Task { try await client.transfer(upload, for: id) }
        #expect(await eventually { !registry.requests(to: url).isEmpty })
        await client.cancelTransfer(for: id)
        await #expect(throws: (any Error).self) { try await run.value }
    }
}
