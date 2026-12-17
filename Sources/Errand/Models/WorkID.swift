import Foundation

/// A stable, unique identifier for a piece of work.
///
/// The identifier is persisted with the work, so it stays the same across app relaunches.
public struct WorkID: Sendable, Hashable, Codable, CustomStringConvertible {
    /// The underlying UUID.
    public let rawValue: UUID

    /// Creates a new random identifier.
    public init() {
        self.rawValue = UUID()
    }

    /// Wraps an existing UUID, for example one read back from storage.
    public init(_ rawValue: UUID) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue.uuidString }

    public init(from decoder: any Decoder) throws {
        self.rawValue = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
