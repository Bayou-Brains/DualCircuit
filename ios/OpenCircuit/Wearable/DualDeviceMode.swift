import Foundation
import OpenCircuitKit

/// Dual-Device Mode (DualCircuit): drive the RingConn ring AND the Amazfit Helio Strap,
/// sync both, and combine them by the pure rules in `OpenCircuitKit/DualDevice.swift`.
///
/// The primary device (`ActiveDeviceChoice`) still decides which device's screens the app shows; Dual
/// mode adds the other device's syncing and storage. Off (the default): every upstream rule is unchanged.
/// All state lives in UserDefaults under `device.dualMode.*` (no SwiftData schema change).
enum DualDeviceMode {
    static let enabledKey = "device.dualMode.v1"
    static let sinceKey = "device.dualMode.since.v1"
    static let strapNightsKey = "device.dualMode.strapNights.v1"
    static let stepLedgerKey = "device.dualMode.stepLedger.v1"
    static func lastSyncKey(_ family: DeviceOwnershipLog.Family) -> String {
        "device.dualMode.lastSync.\(family.rawValue)"
    }

    // MARK: Setting

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    /// Turn Dual-Device Mode on or off. On: Dual rules apply from `now`. Off: the taken-night and step
    /// ledgers are dropped and the upstream one-device rules apply again from now on.
    static func setEnabled(_ on: Bool, now: Date = Date(), defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: enabledKey)
        if on {
            if defaults.object(forKey: sinceKey) == nil { defaults.set(now, forKey: sinceKey) }
        } else {
            defaults.removeObject(forKey: sinceKey)
            defaults.removeObject(forKey: strapNightsKey)
            defaults.removeObject(forKey: stepLedgerKey)
            defaults.removeObject(forKey: stepRawKey)
        }
    }

    /// Whether the strap's connection, wakes and drains run: it is the primary device, or Dual mode is on.
    static func drivesStrap(_ defaults: UserDefaults = .standard) -> Bool {
        ActiveDeviceChoiceStore.persisted(defaults) == .helioStrap || isEnabled(defaults)
    }

    /// Whether the ring's connection, wakes and drains run: it is the primary device, or Dual mode is on.
    static func drivesRing(_ defaults: UserDefaults = .standard) -> Bool {
        ActiveDeviceChoiceStore.persisted(defaults) == .ringConn || isEnabled(defaults)
    }

    /// The devices set up on this phone. A saved strap implies its key was accepted.
    static func configured() -> Set<DeviceOwnershipLog.Family> {
        var out: Set<DeviceOwnershipLog.Family> = []
        if RingScanner.hasSavedRingToRestore { out.insert(.ringConn) }
        if HelioConnection.hasSavedStrap { out.insert(.zeppOS) }
        return out
    }

    // MARK: Sync bookkeeping

    static func recordSync(_ family: DeviceOwnershipLog.Family, at date: Date = Date(),
                                       defaults: UserDefaults = .standard) {
        defaults.set(date, forKey: lastSyncKey(family))
    }

    static func lastSync(_ defaults: UserDefaults = .standard) -> [DeviceOwnershipLog.Family: Date] {
        var out: [DeviceOwnershipLog.Family: Date] = [:]
        for family in DeviceOwnershipLog.Family.allCases {
            if let d = defaults.object(forKey: lastSyncKey(family)) as? Date { out[family] = d }
        }
        return out
    }

    /// The config composed into the ownership log; nil while Dual mode is off.
    static func config(now: Date = Date(), defaults: UserDefaults = .standard,
                                   configured: Set<DeviceOwnershipLog.Family>? = nil) -> DualDeviceConfig? {
        guard isEnabled(defaults), let since = defaults.object(forKey: sinceKey) as? Date else { return nil }
        return DualDeviceConfig(since: since, strapNights: strapNights(defaults), lastSync: lastSync(defaults),
                                configured: configured ?? Self.configured(), now: now, blend: blend(defaults))
    }

    // MARK: Nights the strap took (DualSleepRule)

    private struct Window: Codable { let start: Date; let end: Date }

    static func strapNights(_ defaults: UserDefaults = .standard) -> [DateInterval] {
        guard let data = defaults.data(forKey: strapNightsKey),
              let windows = try? JSONDecoder().decode([Window].self, from: data) else { return [] }
        return windows.filter { $0.end > $0.start }.map { DateInterval(start: $0.start, end: $0.end) }
    }

    /// Record a night the strap took (kept 90 days).
    static func addStrapNight(_ window: DateInterval, now: Date = Date(), defaults: UserDefaults = .standard) {
        var nights = strapNights(defaults).filter { $0.end > now.addingTimeInterval(-90 * 86_400) }
        if let i = nights.firstIndex(where: { $0.intersects(window) }) {
            nights[i] = DateInterval(start: min(nights[i].start, window.start), end: max(nights[i].end, window.end))
        } else {
            nights.append(window)
        }
        let data = try? JSONEncoder().encode(nights.map { Window(start: $0.start, end: $0.end) })
        defaults.set(data, forKey: strapNightsKey)
    }

    // MARK: Step-bucket ledger (DualStepRule)

    /// Which device credited each 15-min step bucket (bucket index → family), kept 45 days.
    static func stepLedger(_ defaults: UserDefaults = .standard) -> [Int64: DeviceOwnershipLog.Family] {
        let raw = defaults.dictionary(forKey: stepLedgerKey) as? [String: String] ?? [:]
        var out: [Int64: DeviceOwnershipLog.Family] = [:]
        for (k, v) in raw { if let b = Int64(k), let f = DeviceOwnershipLog.Family(rawValue: v) { out[b] = f } }
        return out
    }

    /// Buckets more than 45 days older than the newest one are dropped (relative to the ledger itself, not
    /// the clock, so a clock change can't empty it).
    static func setStepLedger(_ ledger: [Int64: DeviceOwnershipLog.Family], defaults: UserDefaults = .standard) {
        let perDay = Int64(86_400 / DualMetric.steps.bucket)
        let floor = (ledger.keys.max() ?? 0) - 45 * perDay
        var raw: [String: String] = [:]
        for (b, f) in ledger where b >= floor { raw[String(b)] = f.rawValue }
        defaults.set(raw, forKey: stepLedgerKey)
    }

    // MARK: Combine mode (Priority / Weighted Average)

    static let combineModeKey = "device.dualMode.combine.v1"
    static func strapShareKey(_ metric: DualMetric) -> String { "device.dualMode.strapShare.\(metric.rawValue)" }

    static func combineMode(_ defaults: UserDefaults = .standard) -> DualCombineMode {
        defaults.string(forKey: combineModeKey).flatMap(DualCombineMode.init(rawValue:)) ?? .priority
    }

    static func setCombineMode(_ mode: DualCombineMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: combineModeKey)
    }

    /// The strap's share of `metric` in whole percent (0…100), the default when never set.
    static func strapPercent(_ metric: DualMetric, defaults: UserDefaults = .standard) -> Int {
        if let stored = defaults.object(forKey: strapShareKey(metric)) as? Int { return min(100, max(0, stored)) }
        return Int(((DualBlend.defaultStrapShares[metric] ?? 0.5) * 100).rounded())
    }

    static func setStrapPercent(_ percent: Int, for metric: DualMetric, defaults: UserDefaults = .standard) {
        defaults.set(min(100, max(0, percent)), forKey: strapShareKey(metric))
    }

    /// Every weight back to its default (`DualBlend.defaultStrapShares`), or all to 50/50.
    static func resetWeights(even: Bool, defaults: UserDefaults = .standard) {
        for metric in DualBlend.metrics {
            if even { defaults.set(50, forKey: strapShareKey(metric)) } else { defaults.removeObject(forKey: strapShareKey(metric)) }
        }
    }

    /// The Weighted Average settings, nil in Priority mode.
    static func blend(_ defaults: UserDefaults = .standard) -> DualBlend? {
        guard combineMode(defaults) == .weighted else { return nil }
        var shares: [DualMetric: Double] = [:]
        for metric in DualBlend.metrics { shares[metric] = Double(strapPercent(metric, defaults: defaults)) / 100 }
        return DualBlend(strapShares: shares)
    }

    // MARK: Raw step totals per window (both devices, before combining)

    static let stepRawKey = "device.dualMode.stepRaw.v1"

    /// Per 15-min step bucket, what each device reported (ring, strap), kept 45 days. Feeds Weighted
    /// Average's step mix and the Compare view.
    static func stepRaw(_ defaults: UserDefaults = .standard) -> [Int64: (ring: Int, strap: Int)] {
        let raw = defaults.dictionary(forKey: stepRawKey) as? [String: [Int]] ?? [:]
        var out: [Int64: (ring: Int, strap: Int)] = [:]
        for (k, v) in raw where v.count == 2 { if let b = Int64(k) { out[b] = (v[0], v[1]) } }
        return out
    }

    static func addStepRaw(_ additions: [Int64: (ring: Int, strap: Int)], defaults: UserDefaults = .standard) {
        guard !additions.isEmpty else { return }
        var current = stepRaw(defaults)
        for (b, add) in additions {
            let old = current[b] ?? (0, 0)
            current[b] = (old.ring + add.ring, old.strap + add.strap)
        }
        let perDay = Int64(86_400 / DualMetric.steps.bucket)
        let floor = (current.keys.max() ?? 0) - 45 * perDay
        var raw: [String: [Int]] = [:]
        for (b, v) in current where b >= floor { raw[String(b)] = [v.ring, v.strap] }
        defaults.set(raw, forKey: stepRawKey)
    }

    // MARK: Both devices' nights, for the Compare view

    static let nightCandidatesKey = "device.dualMode.nightCandidates.v1"

    struct NightCandidate: Codable, Equatable {
        let family: String
        let start: Date
        let end: Date
        let segments: Data   // SleepHypnogramCodec
        var device: DeviceOwnershipLog.Family? { DeviceOwnershipLog.Family(rawValue: family) }
        var hypnogram: [SleepSegment] { SleepHypnogramCodec.decode(segments) }
    }

    /// Every night either device staged in Dual time (the one kept and the one not), 21 days.
    static func nightCandidates(_ defaults: UserDefaults = .standard) -> [NightCandidate] {
        guard let data = defaults.data(forKey: nightCandidatesKey) else { return [] }
        return (try? JSONDecoder().decode([NightCandidate].self, from: data)) ?? []
    }

    /// Record (or replace: same device, overlapping) a night `family` staged.
    static func recordNightCandidate(_ family: DeviceOwnershipLog.Family, segments: [SleepSegment],
                                     defaults: UserDefaults = .standard) {
        guard let start = segments.map(\.start).min(), let end = segments.map(\.end).max(), end > start else { return }
        var all = nightCandidates(defaults).filter {
            !($0.family == family.rawValue && $0.start < end && $0.end > start)
        }
        all.append(NightCandidate(family: family.rawValue, start: start, end: end,
                                  segments: SleepHypnogramCodec.encode(segments)))
        let newest = all.map(\.end).max() ?? end
        all = all.filter { $0.end > newest.addingTimeInterval(-21 * 86_400) }.sorted { $0.start < $1.start }
        defaults.set(try? JSONEncoder().encode(all), forKey: nightCandidatesKey)
    }
}
