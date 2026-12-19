import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif

/// Watches the real device: network through `NWPathMonitor`, power through `UIDevice`'s battery,
/// and free storage on the app's volume.
///
/// - Network: offline, metered (expensive or Low Data Mode), or unmetered. Until the first path
///   update arrives, a moment after creation, the network is reported as offline.
/// - Power: charging when plugged in. The battery is low at 15% or below while unplugged.
///   When the battery state is unknown (the Simulator), power is reported as charging and not low.
///   Platforms without `UIDevice` (the macOS test host) always report charging and not low.
/// - Storage: low when the space available for important use drops below a threshold. Read on demand.
public final class SystemConditionsMonitor: DeviceConditionsMonitor, @unchecked Sendable {
    /// Free space below which storage counts as low: 500 MB.
    public static let defaultLowStorageThreshold: Int64 = 500_000_000

    /// Battery level at or below which an unplugged battery counts as low.
    package static let lowBatteryLevel: Float = 0.15

    private struct State: Equatable {
        var network = NetworkStatus.offline
        var isCharging = true
        var isBatteryLow = false
    }

    // @unchecked: `state` and `observers` are only accessed under `lock`.
    private let lock = NSLock()
    private var state = State()
    private var observers: [any NSObjectProtocol] = []
    private let pathMonitor = NWPathMonitor()
    private let volumeURL: URL
    private let lowStorageThreshold: Int64
    private let broadcaster = Broadcaster<DeviceConditions>()

    /// Starts watching.
    ///
    /// - Parameters:
    ///   - volumeURL: A location on the volume whose free space counts. Defaults to the app's home directory.
    ///   - lowStorageThreshold: Free space, in bytes, below which storage counts as low.
    public init(
        volumeURL: URL = URL(fileURLWithPath: NSHomeDirectory()),
        lowStorageThreshold: Int64 = SystemConditionsMonitor.defaultLowStorageThreshold
    ) {
        self.volumeURL = volumeURL
        self.lowStorageThreshold = lowStorageThreshold
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let network = Self.networkStatus(
                isSatisfied: path.status == .satisfied,
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained
            )
            self?.update { $0.network = network }
        }
        pathMonitor.start(queue: DispatchQueue(label: "Errand.SystemConditionsMonitor"))
        #if canImport(UIKit) && !os(watchOS)
        Task { @MainActor [weak self] in self?.startPowerMonitoring() }
        #endif
    }

    deinit {
        pathMonitor.cancel()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public var current: DeviceConditions {
        let state = lock.withLock { self.state }
        return DeviceConditions(
            network: state.network,
            isCharging: state.isCharging,
            isBatteryLow: state.isBatteryLow,
            isStorageLow: isStorageLow
        )
    }

    public func updates() -> AsyncStream<DeviceConditions> {
        broadcaster.stream()
    }

    // MARK: Mapping

    /// The status for a network path.
    package static func networkStatus(isSatisfied: Bool, isExpensive: Bool, isConstrained: Bool) -> NetworkStatus {
        guard isSatisfied else { return .offline }
        return isExpensive || isConstrained ? .metered : .unmetered
    }

    /// Power for a battery that's plugged in (`true`), unplugged (`false`) or unknown (`nil`),
    /// at `level` from 0 to 1, or negative if unknown.
    package static func power(isPluggedIn: Bool?, level: Float) -> (isCharging: Bool, isBatteryLow: Bool) {
        guard let isPluggedIn else { return (true, false) }
        let isLow = !isPluggedIn && level >= 0 && level <= lowBatteryLevel
        return (isPluggedIn, isLow)
    }

    /// Whether `available` bytes is below `threshold`. Unknown space never counts as low.
    package static func isStorageLow(available: Int64?, threshold: Int64) -> Bool {
        guard let available else { return false }
        return available < threshold
    }

    // MARK: Private

    private var isStorageLow: Bool {
        let values = try? volumeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return Self.isStorageLow(available: values?.volumeAvailableCapacityForImportantUsage, threshold: lowStorageThreshold)
    }

    private func update(_ change: (inout State) -> Void) {
        let changed: Bool = lock.withLock {
            let old = state
            change(&state)
            return state != old
        }
        if changed { broadcaster.send(current) }
    }

    #if canImport(UIKit) && !os(watchOS)
    @MainActor
    private func startPowerMonitoring() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let names = [UIDevice.batteryStateDidChangeNotification, UIDevice.batteryLevelDidChangeNotification]
        let observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.readPower() }
            }
        }
        lock.withLock { self.observers = observers }
        readPower()
    }

    @MainActor
    private func readPower() {
        let device = UIDevice.current
        let isPluggedIn: Bool? = switch device.batteryState {
        case .charging, .full: true
        case .unplugged: false
        case .unknown: nil
        @unknown default: nil
        }
        let power = Self.power(isPluggedIn: isPluggedIn, level: device.batteryLevel)
        update {
            $0.isCharging = power.isCharging
            $0.isBatteryLow = power.isBatteryLow
        }
    }
    #endif
}
