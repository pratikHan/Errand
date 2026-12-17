import Foundation

/// An opaque, persistable payload: a worker's input, output or checkpoint.
///
/// Values are stored as JSON, so any `Codable` type can travel through Errand and survive a relaunch.
///
/// ```swift
/// let data = try WorkData(PhotoRef(id: "42"))
/// let photo = try data.decode(PhotoRef.self)
/// ```
public struct WorkData: Sendable, Hashable, Codable {
    /// The encoded bytes. Empty for ``empty``.
    public let bytes: Data

    /// A payload with no content.
    public static let empty = WorkData(bytes: Data())

    /// Whether the payload has no content.
    public var isEmpty: Bool { bytes.isEmpty }

    /// Wraps already-encoded bytes.
    public init(bytes: Data) {
        self.bytes = bytes
    }

    /// Encodes `value` as JSON.
    ///
    /// - Throws: `EncodingError` if the value can't be encoded.
    public init<Value: Encodable>(_ value: Value) throws {
        let encoder = JSONEncoder()
        // Sorted keys make equal values produce equal bytes.
        encoder.outputFormatting = [.sortedKeys]
        self.bytes = try encoder.encode(value)
    }

    /// Decodes the payload as `type`.
    ///
    /// - Throws: `DecodingError` if the payload is empty or isn't a valid `Value`.
    public func decode<Value: Decodable>(_ type: Value.Type = Value.self) throws -> Value {
        try JSONDecoder().decode(type, from: bytes)
    }
}
