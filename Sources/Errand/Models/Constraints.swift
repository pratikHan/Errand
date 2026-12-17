/// The kind of network a piece of work needs.
public enum NetworkRequirement: String, Sendable, Hashable, Codable, CaseIterable {
    /// No network needed.
    case notRequired
    /// Any working connection.
    case connected
    /// A connection that isn't expensive (cellular, Personal Hotspot) or constrained (Low Data Mode).
    /// Usually Wi-Fi or Ethernet.
    case unmetered
}

/// A single condition that must hold before work runs.
///
/// Combine them into ``Constraints`` with an array literal:
///
/// ```swift
/// let constraints: Constraints = [.network(.unmetered), .requiresCharging]
/// ```
public enum Constraint: Sendable, Hashable, Codable {
    /// The device must have this kind of network.
    case network(NetworkRequirement)
    /// The device must be plugged in.
    case requiresCharging
    /// The battery must not be low.
    case batteryNotLow
    /// Free storage must not be low.
    case storageNotLow
}

/// All the conditions that must hold before a piece of work runs.
///
/// Errand checks constraints before every run. Where possible they're also passed to
/// `BGProcessingTaskRequest`, so iOS only wakes the app when they can be met.
public struct Constraints: Sendable, Hashable, Codable, ExpressibleByArrayLiteral {
    /// The network the work needs.
    public var network: NetworkRequirement
    /// Whether the device must be plugged in.
    public var requiresCharging: Bool
    /// Whether the battery must not be low.
    public var requiresBatteryNotLow: Bool
    /// Whether free storage must not be low.
    public var requiresStorageNotLow: Bool

    /// Creates constraints that impose no conditions.
    public init() {
        self.init(network: .notRequired)
    }

    /// Creates constraints. The defaults impose no conditions.
    public init(
        network: NetworkRequirement = .notRequired,
        requiresCharging: Bool = false,
        requiresBatteryNotLow: Bool = false,
        requiresStorageNotLow: Bool = false
    ) {
        self.network = network
        self.requiresCharging = requiresCharging
        self.requiresBatteryNotLow = requiresBatteryNotLow
        self.requiresStorageNotLow = requiresStorageNotLow
    }

    /// Creates constraints from a list. If several network requirements are given, the strictest wins.
    public init(_ constraints: some Sequence<Constraint>) {
        self.init()
        for constraint in constraints {
            switch constraint {
            case .network(let requirement): network = max(network, requirement)
            case .requiresCharging: requiresCharging = true
            case .batteryNotLow: requiresBatteryNotLow = true
            case .storageNotLow: requiresStorageNotLow = true
            }
        }
    }

    public init(arrayLiteral elements: Constraint...) {
        self.init(elements)
    }

    /// The constraints as a list, in a stable order. Empty when there are no conditions.
    public var list: [Constraint] {
        var result: [Constraint] = []
        if network != .notRequired { result.append(.network(network)) }
        if requiresCharging { result.append(.requiresCharging) }
        if requiresBatteryNotLow { result.append(.batteryNotLow) }
        if requiresStorageNotLow { result.append(.storageNotLow) }
        return result
    }

    /// The constraints that `conditions` don't meet, in the same order as ``list``.
    public func unmet(in conditions: DeviceConditions) -> [Constraint] {
        list.filter { !conditions.satisfies($0) }
    }

    /// Whether `conditions` meet every constraint.
    public func isSatisfied(by conditions: DeviceConditions) -> Bool {
        unmet(in: conditions).isEmpty
    }

    /// The value for `BGProcessingTaskRequest.requiresNetworkConnectivity`.
    ///
    /// iOS can't express "unmetered", so that is checked again before the run.
    public var requiresNetworkConnectivity: Bool { network != .notRequired }

    /// The value for `BGProcessingTaskRequest.requiresExternalPower`.
    public var requiresExternalPower: Bool { requiresCharging }
}

extension NetworkRequirement: Comparable {
    /// Orders requirements from least to most strict.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.strictness < rhs.strictness
    }

    private var strictness: Int {
        switch self {
        case .notRequired: 0
        case .connected: 1
        case .unmetered: 2
        }
    }
}

/// The current network as Errand sees it.
public enum NetworkStatus: String, Sendable, Hashable, Codable, CaseIterable {
    /// No usable connection.
    case offline
    /// Connected, but expensive or constrained (cellular, hotspot, Low Data Mode).
    case metered
    /// Connected and neither expensive nor constrained.
    case unmetered
}

/// A snapshot of the device conditions that ``Constraints`` are checked against.
public struct DeviceConditions: Sendable, Hashable, Codable {
    /// The current network.
    public var network: NetworkStatus
    /// Whether the device is plugged in.
    public var isCharging: Bool
    /// Whether the battery is low.
    public var isBatteryLow: Bool
    /// Whether free storage is low.
    public var isStorageLow: Bool

    /// Creates a snapshot. The defaults describe an ideal device: unmetered network, charging, nothing low.
    public init(
        network: NetworkStatus = .unmetered,
        isCharging: Bool = true,
        isBatteryLow: Bool = false,
        isStorageLow: Bool = false
    ) {
        self.network = network
        self.isCharging = isCharging
        self.isBatteryLow = isBatteryLow
        self.isStorageLow = isStorageLow
    }

    /// Whether this snapshot meets a single constraint.
    public func satisfies(_ constraint: Constraint) -> Bool {
        switch constraint {
        case .network(.notRequired): true
        case .network(.connected): network != .offline
        case .network(.unmetered): network == .unmetered
        case .requiresCharging: isCharging
        case .batteryNotLow: !isBatteryLow
        case .storageNotLow: !isStorageLow
        }
    }
}
