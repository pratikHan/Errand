import Foundation
import os

/// Appends lines to `Documents/errand-check.log`, which the self-test leaves for the developer to read.
enum Log {
    static let url = URL.documentsDirectory.appending(path: "errand-check.log")
    private static let logger = Logger(subsystem: "dev.errand.DeviceCheck", category: "check")
    private static let lock = NSLock()

    static func write(_ message: String) {
        let line = "\(Date().formatted(.iso8601)) \(message)\n"
        logger.log("\(message, privacy: .public)")
        lock.withLock {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    static func read() -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    static func reset() {
        try? FileManager.default.removeItem(at: url)
    }
}
