// Dual-Device Mode (DualCircuit). Wear a RingConn ring AND an Amazfit Helio Strap, sync
// both, and combine them so the app and Apple Health see ONE clean stream:
//   • gap-filling — where only one device has data for a window, that device's data is used;
//   • per-metric priority — where both have data for the same window, ONE device is chosen per
//     metric (never both), so nothing is double-counted.
//
// Everything here is pure (Foundation only) and tested in `DualDeviceTests`. The app composes a
// `DualDeviceConfig` into the decision-28 `DeviceOwnershipLog` (`DeviceOwnershipLog.dual`); with
// Dual-Device Mode off the config is nil and every upstream rule is unchanged.

import Foundation

public extension DeviceOwnershipLog.Family {
    /// The other family (there are two).
    var other: DeviceOwnershipLog.Family { self == .ringConn ? .zeppOS : .ringConn }
}

/// The metric groups the dual rules speak about. One per `MetricKind`, plus sleep.
public enum DualMetric: String, CaseIterable, Sendable {
    case heartRate
    case activeEnergy
    case exerciseMinutes
    case steps
    case spo2
    case hrv
    case skinTemperature
    case respiratoryRate
    case sleep
    /// Strap-only or derived kinds (stress, PAI, the strap's resting-HR records, distance).
    case other

    public init(_ kind: MetricKind) {
        switch kind {
        case .heartRate: self = .heartRate
        case .activeEnergy: self = .activeEnergy
        case .exerciseMinutes: self = .exerciseMinutes
        case .steps: self = .steps
        case .spo2: self = .spo2
        case .hrvSDNN: self = .hrv
        case .temperature: self = .skinTemperature
        case .respiratoryRate: self = .respiratoryRate
        case .sleep: self = .sleep
        case .restingHeartRate, .distance, .stress, .pai: self = .other
        }
    }

    /// The device used when BOTH report in the same window.
    /// - Heart rate, active energy, exercise minutes, steps: the strap (better motion lock).
    /// - Sleep: the strap, when it has a staged night (see `DualSleepRule`).
    /// - SpO2, HRV, skin temperature, respiratory rate: the ring (overnight finger readings).
    public var preferred: DeviceOwnershipLog.Family {
        switch self {
        case .heartRate, .activeEnergy, .exerciseMinutes, .steps, .sleep, .other: return .zeppOS
        case .spo2, .hrv, .skinTemperature, .respiratoryRate: return .ringConn
        }
    }

    /// The window two readings are "the same time" in. Fine for the motion metrics, wider for the
    /// slow overnight ones (the ring samples SpO2/HRV/temperature every few minutes, the strap less).
    public var bucket: TimeInterval {
        switch self {
        case .heartRate, .activeEnergy, .exerciseMinutes, .other: return 5 * 60
        case .steps: return 15 * 60
        case .spo2, .hrv, .skinTemperature, .respiratoryRate: return 30 * 60
        case .sleep: return 30 * 60
        }
    }

    /// The bucket index `t` falls in (aligned to the Unix epoch, so every caller agrees).
    public func bucketIndex(_ t: Date) -> Int64 {
        Int64((t.timeIntervalSince1970 / bucket).rounded(.down))
    }
}

/// Per-bucket arbitration between the two devices' rows.
public enum DualDeviceArbiter {

    /// Of `rows` (both devices mixed), keep per bucket only ONE device's rows: the metric's preferred
    /// device when it has any row in the bucket, otherwise the other device (gap-fill). Order kept.
    /// `preferred` overrides the metric's priority device (Weighted Average's carrier).
    public static func resolve<T>(_ rows: [T], metric: DualMetric, preferred: DeviceOwnershipLog.Family? = nil,
                                  family: (T) -> DeviceOwnershipLog.Family,
                                  start: (T) -> Date) -> [T] {
        let preferred = preferred ?? metric.preferred
        var preferredBuckets = Set<Int64>()
        for row in rows where family(row) == preferred { preferredBuckets.insert(metric.bucketIndex(start(row))) }
        return rows.filter { family($0) == preferred || !preferredBuckets.contains(metric.bucketIndex(start($0))) }
    }

    /// Which of `mine` (all recorded by `family`) may be written to Apple Health now.
    /// - A row at or after `horizon` waits: the other device hasn't synced that far yet and may still
    ///   report the same window (nil: the other device isn't taking part, nothing waits).
    /// - A row is dropped when the other device has a row in the same bucket AND either the other
    ///   device is preferred for the metric, or the other device's row is ALREADY in Health
    ///   (`otherWrittenThrough`: the first write of a window stands, so Health never holds both).
    public static func writable<T>(_ mine: [T], by family: DeviceOwnershipLog.Family, metric: DualMetric,
                                   start: (T) -> Date, otherStarts: [Date], otherWrittenThrough: Date?,
                                   horizon: Date?, preferred: DeviceOwnershipLog.Family? = nil) -> [T] {
        let otherPreferred = (preferred ?? metric.preferred) != family
        var contested = Set<Int64>()
        var contestedWritten = Set<Int64>()
        for t in otherStarts {
            let b = metric.bucketIndex(t)
            contested.insert(b)
            if let written = otherWrittenThrough, t <= written { contestedWritten.insert(b) }
        }
        return mine.filter { row in
            let t = start(row)
            if let horizon, t >= horizon { return false }
            let b = metric.bucketIndex(t)
            guard contested.contains(b) else { return true }
            return !(otherPreferred || contestedWritten.contains(b))
        }
    }
}

/// Steps are stored as untagged delta rows (`StoredStepSample`) shared by both devices, so the dual
/// rule is applied when a row is STORED: one device credits a bucket, never both.
public enum DualStepRule {
    public enum Verdict: Equatable, Sendable {
        /// Store the incoming row; the bucket is now `family`'s.
        case store
        /// Drop the incoming row: the bucket already belongs to the other device.
        case skip
        /// Store the incoming row and remove the other device's rows in the bucket first.
        case replaceOther
    }

    /// `incoming` device wants to credit a bucket that `owner` (nil: nobody) already credited.
    /// `ownerRowsWrittenToHealth`: the owner's rows in that bucket already reached Apple Health.
    public static func verdict(incoming: DeviceOwnershipLog.Family, owner: DeviceOwnershipLog.Family?,
                               ownerRowsWrittenToHealth: Bool,
                               preferred: DeviceOwnershipLog.Family = DualMetric.steps.preferred) -> Verdict {
        guard let owner, owner != incoming else { return .store }
        if ownerRowsWrittenToHealth { return .skip }                // first write stands
        return preferred == incoming ? .replaceOther : .skip
    }
}

/// Sleep: one night, one device.
public enum DualSleepRule {
    /// The strap takes a night when it staged it with native sleep stages and no OTHER-device night
    /// over that window has been written to Apple Health or edited by hand. (A ring night that is
    /// only stored locally is replaced; the ring's raw records stay in the epoch archive.)
    public static func strapTakesNight(hasNativeStages: Bool, contendingRingNightInHealth: Bool,
                                       contendingRingNightEdited: Bool) -> Bool {
        hasNativeStages && !contendingRingNightInHealth && !contendingRingNightEdited
    }

    /// The device that keeps `[start, end)`: the strap when one of its taken nights overlaps, else the ring.
    public static func owner(ofNightFrom start: Date, to end: Date,
                             strapNights: [DateInterval]) -> DeviceOwnershipLog.Family {
        let s = min(start, end), e = max(start, end)
        let overlaps = strapNights.contains { $0.start < max(e, s.addingTimeInterval(1)) && $0.end > s }
        return overlaps ? .zeppOS : .ringConn
    }
}

/// When to sync which device.
public enum DualSyncPlan {
    /// Manual sync order: the strap first, then the ring. The strap goes first so a night it staged
    /// natively is stored before the ring's (sleep priority) — the ring's readings are persisted in
    /// full either way, and an absent device is skipped after its own timeout.
    public static func manual(configured: Set<DeviceOwnershipLog.Family>) -> [DeviceOwnershipLog.Family] {
        [.zeppOS, .ringConn].filter(configured.contains)
    }

    /// Background order: the device that synced least recently first (never synced = first); a tie
    /// goes to the ring, the device that clears its buffer.
    public static func background(configured: Set<DeviceOwnershipLog.Family>,
                                  lastSync: [DeviceOwnershipLog.Family: Date]) -> [DeviceOwnershipLog.Family] {
        [.ringConn, .zeppOS].filter(configured.contains).sorted { a, b in
            let ta = lastSync[a] ?? .distantPast, tb = lastSync[b] ?? .distantPast
            return ta == tb ? (a == .ringConn) : ta < tb
        }
    }

    /// Seconds a second background drain needs to be worth starting (connect + a short drain).
    public static let minimumSecondDrain: TimeInterval = 10

    /// Whether to start the next device's drain with `elapsed` of `budget` used.
    public static func shouldAttemptNext(elapsed: TimeInterval, budget: TimeInterval) -> Bool {
        budget - elapsed >= minimumSecondDrain
    }
}

/// The Dual-Device Mode state composed into `DeviceOwnershipLog` (not persisted with it).
public struct DualDeviceConfig: Equatable, Sendable {
    /// Dual-Device Mode applies to time at or after this (when it was turned on).
    public var since: Date
    /// Nights the strap took (`DualSleepRule`).
    public var strapNights: [DateInterval]
    /// Each device's last completed sync.
    public var lastSync: [DeviceOwnershipLog.Family: Date]
    /// The devices set up on this phone (a saved ring; a saved strap with its key).
    public var configured: Set<DeviceOwnershipLog.Family>
    /// A device that hasn't synced for this long is treated as absent (charging, left at home), so it
    /// never holds the other device's Health writes back.
    public var staleAfter: TimeInterval
    /// The clock the participation rule reads.
    public var now: Date
    /// Weighted Average settings; nil = Priority mode (the default).
    public var blend: DualBlend?

    public static let defaultStaleAfter: TimeInterval = 4 * 3600

    public init(since: Date, strapNights: [DateInterval] = [], lastSync: [DeviceOwnershipLog.Family: Date] = [:],
                configured: Set<DeviceOwnershipLog.Family> = [], staleAfter: TimeInterval = DualDeviceConfig.defaultStaleAfter,
                now: Date = Date(), blend: DualBlend? = nil) {
        self.blend = blend
        self.since = since
        self.strapNights = strapNights
        self.lastSync = lastSync
        self.configured = configured
        self.staleAfter = staleAfter
        self.now = now
    }

    /// Set up AND synced within `staleAfter`.
    public func isParticipating(_ family: DeviceOwnershipLog.Family) -> Bool {
        guard configured.contains(family), let last = lastSync[family] else { return false }
        return now.timeIntervalSince(last) <= staleAfter
    }

    /// `family`'s readings at or after this wait for the other device to sync (nil: nothing waits).
    public func healthHorizon(for family: DeviceOwnershipLog.Family) -> Date? {
        isParticipating(family.other) ? lastSync[family.other] : nil
    }

    /// Step rows (shared by both devices) ending after this wait: until both taking part have synced.
    public var stepHorizon: Date? {
        guard isParticipating(.ringConn), isParticipating(.zeppOS),
              let ring = lastSync[.ringConn], let strap = lastSync[.zeppOS] else { return nil }
        return min(ring, strap)
    }

    /// Whether `[start, end)` lies in Dual-Device time.
    public func covers(_ t: Date) -> Bool { t >= since }
}

// MARK: The decision-28 log, Dual-aware

public extension DeviceOwnershipLog {
    /// Whether `t` is in Dual-Device time (both devices keep what they record).
    func isShared(at t: Date) -> Bool { dual?.covers(t) ?? false }

    /// `rows` (any devices) narrowed to ONE device per window: Dual-Device rows by per-metric priority
    /// (`DualDeviceArbiter.resolve`), every other row by the classic owner-of-its-time rule.
    func resolveOwned<T>(_ rows: [T], metric: DualMetric, timeline: (T) -> SyncDeviceID,
                         start: (T) -> Date) -> [T] {
        guard dual != nil else { return rows.filter { owns(timeline($0), at: start($0)) } }
        var classic: [T] = [], shared: [T] = []
        for row in rows {
            if isShared(at: start(row)) { shared.append(row) } else if owns(timeline(row), at: start(row)) { classic.append(row) }
        }
        let kept = DualDeviceArbiter.resolve(shared, metric: metric, preferred: metric.winner(blend: dual?.blend),
                                             family: { Family(timeline: timeline($0)) }, start: start)
        return (classic + kept).sorted { start($0) < start($1) }
    }

    /// `resolveOwned` for readings, with Weighted Average applied to Dual-Device windows both devices
    /// reported in (`DualBlender.combine`). Priority mode: equal to `resolveOwned`.
    func combineOwned<T>(_ rows: [T], metric: DualMetric, timeline: (T) -> SyncDeviceID, start: (T) -> Date,
                         value: (T) -> Double, rebuild: (T, Double) -> T) -> [T] {
        guard let dual else { return rows.filter { owns(timeline($0), at: start($0)) } }
        var classic: [T] = [], shared: [T] = []
        for row in rows {
            if isShared(at: start(row)) { shared.append(row) } else if owns(timeline(row), at: start(row)) { classic.append(row) }
        }
        let kept = DualBlender.combine(shared, metric: metric, blend: dual.blend,
                                       family: { Family(timeline: timeline($0)) }, start: start,
                                       value: value, rebuild: rebuild)
        return (classic + kept).sorted { start($0) < start($1) }
    }
}
