import Foundation
import Testing
@testable import Errand

@Suite struct TransferWorkTests {
    @Test func filesInTheHomeDirectoryAreStoredRelativeToIt() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let inside = home.appending(path: "Library/Caches/photo.jpg")
        #expect(PortablePath.string(for: inside) == "~/Library/Caches/photo.jpg")
        #expect(PortablePath.url(from: "~/Library/Caches/photo.jpg").standardizedFileURL == inside.standardizedFileURL)

        let outside = URL(fileURLWithPath: "/tmp/elsewhere/file")
        #expect(PortablePath.string(for: outside) == "/tmp/elsewhere/file")
        #expect(PortablePath.url(from: "/tmp/elsewhere/file") == outside)
    }

    @Test func uploadRequestsCarryTheirTransfer() throws {
        let upload = UploadWork(
            url: URL(string: "https://example.com/photos")!, method: "PUT", headers: ["X-Key": "1"],
            file: URL(fileURLWithPath: NSHomeDirectory()).appending(path: "a.jpg")
        )
        let request = try WorkRequest.upload(upload, constraints: [.network(.unmetered)], tags: ["photos"])
        #expect(request.workerName == TransferWorker.name)
        #expect(request.constraints == [.network(.unmetered)])
        #expect(request.tags == ["photos"])
        #expect(try request.input.decode(Transfer.self) == .upload(upload))

        let urlRequest = Transfer.upload(upload).urlRequest
        #expect(urlRequest.httpMethod == "PUT")
        #expect(urlRequest.value(forHTTPHeaderField: "X-Key") == "1")
    }

    @Test func downloadRequestsCarryTheirTransfer() throws {
        let download = DownloadWork(url: URL(string: "https://example.com/a.zip")!, destination: URL(fileURLWithPath: "/tmp/a.zip"))
        let request = try WorkRequest.download(download)
        #expect(try request.input.decode(Transfer.self) == .download(download))
    }

    @Test(arguments: [(200, true, false), (204, true, false), (404, false, false), (408, false, true), (429, false, true), (503, false, true)])
    func statusCodesClassify(status: Int, successful: Bool, retryable: Bool) {
        let result = TransferResult(statusCode: status)
        #expect(result.isSuccessful == successful)
        #expect(result.isRetryable == retryable)
    }

    @Test func resultsRoundTrip() throws {
        let result = TransferResult(statusCode: 201, file: URL(fileURLWithPath: NSHomeDirectory()).appending(path: "f"), body: Data("ok".utf8))
        let decoded = try WorkData(result).decode(TransferResult.self)
        #expect(decoded.statusCode == 201)
        #expect(decoded.body == Data("ok".utf8))
        #expect(decoded.file?.standardizedFileURL == result.file?.standardizedFileURL)
    }
}
