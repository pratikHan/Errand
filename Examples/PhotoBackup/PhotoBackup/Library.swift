import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Where the app keeps photos: originals copied in from the picker, and compressed copies to upload.
enum Library {
    static let root = URL.applicationSupportDirectory.appending(path: "PhotoBackup")

    static func originalURL(_ id: UUID) -> URL {
        root.appending(components: "Originals", "\(id).img")
    }

    static func compressedURL(_ id: UUID) -> URL {
        root.appending(components: "Compressed", "\(id).jpg")
    }

    /// Saves picked image data as a new original and returns its ID.
    static func addOriginal(_ data: Data) throws -> UUID {
        let id = UUID()
        let url = originalURL(id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return id
    }

    /// The IDs of every original, newest first.
    static func originals() -> [UUID] {
        let folder = root.appending(path: "Originals")
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey]
        )) ?? []
        return files
            .sorted { creationDate($0) > creationDate($1) }
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }
    }

    private static func creationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }
}

enum ImageError: Error {
    case unreadable(URL)
    case unwritable(URL)
}

/// Downscales and re-encodes images with ImageIO, which never decodes the full-size image.
enum ImageCompressor {
    static func thumbnail(of url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Writes a JPEG of `source`, at most `maxPixelSize` on its longer side, to `destination`.
    static func compress(_ source: URL, to destination: URL, maxPixelSize: Int, quality: Double) throws {
        guard let image = thumbnail(of: source, maxPixelSize: maxPixelSize) else { throw ImageError.unreadable(source) }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ImageError.unwritable(destination)
        }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw ImageError.unwritable(destination) }
    }
}
