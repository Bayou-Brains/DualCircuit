// Dual-Device Mode (DualCircuit): the per-device status the Today screen shows when both the
// RingConn ring and the Helio Strap are in use, and which device(s) the manual Sync button pulls.
//
// Pure (Foundation only) and tested in `DualDeviceStatusTests`. The app feeds it live session state
// and the persisted last-known values; nothing here invents a number: an unknown battery is `.unknown`.

import Foundation

/// Which device(s) the manual Sync button pulls in Dual-Device Mode.
public enum DualSyncTarget: String, CaseIterable, Sendable, Equatable {
    case both, ring, strap

    /// The device families a sync of `self` visits, in `DualSyncPlan.manual` order (the strap first, so
    /// a night it staged natively is stored before the ring's), limited to the devices set up on this
    /// phone. A device that isn't set up is never visited.
    public func families(configured: Set<DeviceOwnershipLog.Family>) -> [DeviceOwnershipLog.Family] {
        let wanted: Set<DeviceOwnershipLog.Family>
        switch self {
        case .both: wanted = [.ringConn, .zeppOS]
        case .ring: wanted = [.ringConn]
        case .strap: wanted = [.zeppOS]
        }
        return DualSyncPlan.manual(configured: configured.intersection(wanted))
    }

    /// The target to actually run: a one-device pick whose device isn't set up falls back to both
    /// (which then visits whatever is set up), so the button never silently does nothing.
    public func effective(configured: Set<DeviceOwnershipLog.Family>) -> DualSyncTarget {
        switch self {
        case .both: return .both
        case .ring: return configured.contains(.ringConn) ? .ring : .both
        case .strap: return configured.contains(.zeppOS) ? .strap : .both
        }
    }

    /// Targets worth offering: "Both" always, a single device only when both are set up (with one
    /// device the choice would be a no-op).
    public static func offered(configured: Set<DeviceOwnershipLog.Family>) -> [DualSyncTarget] {
        configured.count >= 2 ? [.both, .ring, .strap] : [.both]
    }
}

/// What a device's link is doing, in the order the Today card checks it.
public enum DeviceLinkState: String, Sendable, Equatable {
    /// Never set up on this phone.
    case notPaired
    /// Set up, but its key is missing or was refused (strap only).
    case keyProblem
    /// Bluetooth is off or not allowed for the app.
    case bluetoothOff
    /// Set up, not connected (out of range, charging, or another app holds it).
    case disconnected
    /// Searching / connecting / authenticating.
    case connecting
    /// Connected and idle.
    case connected
    /// A history sync is running.
    case syncing
    /// Connected, but busy with something that blocks a sync (a live measurement, a workout, another
    /// app holding the strap).
    case busy

    /// The link state from primitive facts. Priority: not paired, key, Bluetooth, then what the live link
    /// is doing. `syncing` outranks `busy`.
    public static func resolve(paired: Bool, keyProblem: Bool = false, bluetoothOff: Bool = false,
                               connecting: Bool = false, linkReady: Bool, syncing: Bool = false,
                               busy: Bool = false) -> DeviceLinkState {
        guard paired else { return .notPaired }
        if keyProblem { return .keyProblem }
        if bluetoothOff { return .bluetoothOff }
        if linkReady {
            if syncing { return .syncing }
            return busy ? .busy : .connected
        }
        if busy { return .busy }   // a held link (e.g. the strap's other app) that never reached ready
        return connecting ? .connecting : .disconnected
    }

    /// A manual sync can start from this state (the sync itself still checks its own guards).
    public var canSync: Bool { self == .connected || self == .connecting || self == .disconnected }
}

/// A battery value for display. Never fabricated.
public enum DeviceBatteryDisplay: Equatable, Sendable {
    /// No reading, live or remembered.
    case unknown
    /// Read on the current link, recently.
    case current(percent: Int, charging: Bool?)
    /// Remembered from `readAt` (a stale live value, or a previous launch).
    case lastKnown(percent: Int, charging: Bool?, readAt: Date)

    public var percent: Int? {
        switch self {
        case .unknown: return nil
        case .current(let p, _), .lastKnown(let p, _, _): return p
        }
    }

    public var charging: Bool? {
        switch self {
        case .unknown: return nil
        case .current(_, let c), .lastKnown(_, let c, _): return c
        }
    }
}

/// A battery reading as remembered across launches.
public struct DeviceBatteryReading: Equatable, Sendable, Codable {
    public var percent: Int
    public var charging: Bool?
    public var readAt: Date
    public init(percent: Int, charging: Bool?, readAt: Date) {
        self.percent = percent; self.charging = charging; self.readAt = readAt
    }
}

/// One device's row on the Today screen.
public struct DualDeviceRow: Equatable, Sendable {
    public let family: DeviceOwnershipLog.Family
    public let link: DeviceLinkState
    public let battery: DeviceBatteryDisplay
    /// The newest completed history drain.
    public let lastSync: Date?
    /// The newest reading or sample received from the device (never earlier than `lastSync`).
    public let lastUpdated: Date?

    /// - Parameters:
    ///   - live: the session's battery reading now, with whether the link is up and the reading fresh.
    ///   - persisted: the last battery reading remembered from an earlier moment or launch.
    public static func make(family: DeviceOwnershipLog.Family, link: DeviceLinkState,
                            live: DeviceBatteryReading?, liveIsFresh: Bool,
                            persisted: DeviceBatteryReading?,
                            lastSync: Date?, lastData: Date?) -> DualDeviceRow {
        var display: DeviceBatteryDisplay = .unknown
        // The newest valid reading wins; a live one that is fresh and on an up link is "current".
        let valid: (DeviceBatteryReading?) -> DeviceBatteryReading? = { r in
            guard let r, (0...100).contains(r.percent) else { return nil }
            return r
        }
        let liveOK = valid(live)
        let savedOK = valid(persisted)
        let linkUp = link == .connected || link == .syncing || link == .busy
        if let liveOK, linkUp, liveIsFresh {
            display = .current(percent: liveOK.percent, charging: liveOK.charging)
        } else {
            let newest = [liveOK, savedOK].compactMap { $0 }.max { $0.readAt < $1.readAt }
            if let newest {
                display = .lastKnown(percent: newest.percent, charging: newest.charging, readAt: newest.readAt)
            }
        }
        let updated = [lastData, lastSync].compactMap { $0 }.max()
        return DualDeviceRow(family: family, link: link, battery: display, lastSync: lastSync, lastUpdated: updated)
    }
}
