import Foundation
import OpenCircuitKit

/// Fork (DualCircuit): the last-known battery and "last updated" time per device, remembered across
/// launches so Today's per-device rows show something (labeled with when it was read) before the
/// device reconnects. UserDefaults only (no SwiftData schema change). Last sync is NOT stored here:
/// `DualDeviceMode.lastSync` already records each device's last completed history drain.
enum DeviceStatusStore {
    static func batteryKey(_ family: DeviceOwnershipLog.Family) -> String { "device.status.battery.\(family.rawValue)" }
    static func updatedKey(_ family: DeviceOwnershipLog.Family) -> String { "device.status.updated.\(family.rawValue)" }

    /// Writes of "last updated" are spaced at least this far apart (frames arrive many times a minute).
    static let updateSpacing: TimeInterval = 30

    // MARK: Battery

    /// Remember a battery reading. Percent outside 0…100 is ignored (never stored). `charging` nil =
    /// the device did not say.
    static func recordBattery(_ family: DeviceOwnershipLog.Family, percent: Int, charging: Bool?,
                              at date: Date = Date(), defaults: UserDefaults = .standard) {
        guard (0...100).contains(percent) else { return }
        let reading = DeviceBatteryReading(percent: percent, charging: charging, readAt: date)
        if let data = try? JSONEncoder().encode(reading) { defaults.set(data, forKey: batteryKey(family)) }
        recordUpdate(family, at: date, defaults: defaults)
    }

    static func battery(_ family: DeviceOwnershipLog.Family,
                        defaults: UserDefaults = .standard) -> DeviceBatteryReading? {
        guard let data = defaults.data(forKey: batteryKey(family)),
              let reading = try? JSONDecoder().decode(DeviceBatteryReading.self, from: data),
              (0...100).contains(reading.percent) else { return nil }
        return reading
    }

    // MARK: Last updated (newest reading or sample received from the device)

    static func recordUpdate(_ family: DeviceOwnershipLog.Family, at date: Date = Date(),
                             defaults: UserDefaults = .standard) {
        if let last = lastUpdated(family, defaults: defaults),
           date.timeIntervalSince(last) >= 0, date.timeIntervalSince(last) < updateSpacing { return }
        if let last = lastUpdated(family, defaults: defaults), date < last { return }   // never move backwards
        defaults.set(date, forKey: updatedKey(family))
    }

    static func lastUpdated(_ family: DeviceOwnershipLog.Family, defaults: UserDefaults = .standard) -> Date? {
        defaults.object(forKey: updatedKey(family)) as? Date
    }
}
