// Dual-Device Mode, Weighted Average (DualCircuit). Where BOTH devices report in the same
// window, the default Priority mode keeps one device's readings. Weighted Average instead mixes the two
// with per-metric weights (heart rate, HRV, SpO2, skin temperature, steps). Gap-filling is unchanged:
// where only one device has a reading, that device counts 100 %. Nothing is double-counted: the mix is
// written once, carried by one device's rows (the "carrier", the device with the larger weight).
// Sleep is never averaged (discrete stages): one device per night (`DualSleepRule`).
//
// Pure (Foundation only); tested in `DualBlendTests`.

import Foundation

/// How overlapping windows are combined.
public enum DualCombineMode: String, CaseIterable, Sendable {
    /// One device per window by per-metric priority (the default).
    case priority
    /// The two devices' readings mixed by per-metric weights.
    case weighted
}

/// The Weighted Average settings: the Helio Strap's share per blendable metric (the ring gets the rest).
public struct DualBlend: Equatable, Sendable {
    /// The metrics that can be averaged (continuous values).
    public static let metrics: [DualMetric] = [.heartRate, .hrv, .spo2, .skinTemperature, .steps]

    /// Defaults: heart rate and steps 70 % strap / 30 % ring; HRV, SpO2 and skin temperature 70 % ring / 30 % strap.
    public static let defaultStrapShares: [DualMetric: Double] = [
        .heartRate: 0.7, .steps: 0.7, .hrv: 0.3, .spo2: 0.3, .skinTemperature: 0.3,
    ]

    /// 50/50 for every metric.
    public static var even: DualBlend {
        DualBlend(strapShares: Dictionary(uniqueKeysWithValues: metrics.map { ($0, 0.5) }))
    }

    public var strapShares: [DualMetric: Double]

    public init(strapShares: [DualMetric: Double] = DualBlend.defaultStrapShares) {
        var clamped: [DualMetric: Double] = [:]
        for (metric, share) in strapShares where Self.metrics.contains(metric) {
            clamped[metric] = min(1, max(0, share))
        }
        self.strapShares = clamped
    }

    /// The strap's share of `metric` (0…1), nil when the metric isn't blendable.
    public func strapShare(_ metric: DualMetric) -> Double? {
        guard Self.metrics.contains(metric) else { return nil }
        return strapShares[metric] ?? Self.defaultStrapShares[metric] ?? 0.5
    }

    /// The device whose rows carry the mix in a shared window: the one with the larger weight (a 50/50
    /// tie goes to the metric's priority device). Non-blendable metrics: the priority device.
    public func carrier(_ metric: DualMetric) -> DeviceOwnershipLog.Family {
        guard let share = strapShare(metric) else { return metric.preferred }
        if share > 0.5 { return .zeppOS }
        if share < 0.5 { return .ringConn }
        return metric.preferred
    }

    /// `strap` and `ring` mixed by `metric`'s weights. Non-blendable metrics: the priority device's value.
    public func mix(strap: Double, ring: Double, metric: DualMetric) -> Double {
        let share = strapShare(metric) ?? (metric.preferred == .zeppOS ? 1 : 0)
        return share * strap + (1 - share) * ring
    }

    /// `value` recorded by `family`, mixed with the other device's `otherValue`.
    public func mix(_ value: Double, by family: DeviceOwnershipLog.Family, with otherValue: Double,
                    metric: DualMetric) -> Double {
        family == .zeppOS ? mix(strap: value, ring: otherValue, metric: metric)
                          : mix(strap: otherValue, ring: value, metric: metric)
    }
}

public extension DualMetric {
    /// The device whose rows stand for a shared window: the priority device, or with Weighted
    /// Average the carrier (the device with the larger weight).
    func winner(blend: DualBlend?) -> DeviceOwnershipLog.Family {
        blend?.carrier(self) ?? preferred
    }

    /// Steps are summed per window; every other metric is averaged.
    var isSummed: Bool { self == .steps }
}

/// The Weighted Average arithmetic.
public enum DualBlender {

    /// Of `rows` (both devices mixed, one metric), keep per window only ONE device's rows (gap-fill as
    /// in Priority mode, with the winner by `blend`) and, where both devices reported and the metric is
    /// blendable, rewrite the kept rows' values to the weighted mix:
    /// - averaged metrics: each kept value becomes mix(value, other device's mean in the window);
    /// - steps: the kept rows are scaled so the window's total is mix(strap total, ring total).
    /// `blend` nil = Priority mode (values untouched).
    public static func combine<T>(_ rows: [T], metric: DualMetric, blend: DualBlend?,
                                  family: (T) -> DeviceOwnershipLog.Family, start: (T) -> Date,
                                  value: (T) -> Double, rebuild: (T, Double) -> T) -> [T] {
        let winner = metric.winner(blend: blend)
        let kept = DualDeviceArbiter.resolve(rows, metric: metric, preferred: winner, family: family, start: start)
        guard let blend, blend.strapShare(metric) != nil else { return kept }
        var otherValues: [Int64: [Double]] = [:]
        var keptTotals: [Int64: Double] = [:]
        for row in rows where family(row) != winner {
            otherValues[metric.bucketIndex(start(row)), default: []].append(value(row))
        }
        for row in kept where family(row) == winner {
            keptTotals[metric.bucketIndex(start(row)), default: 0] += value(row)
        }
        return kept.map { row in
            guard family(row) == winner else { return row }
            let b = metric.bucketIndex(start(row))
            guard let others = otherValues[b], !others.isEmpty else { return row }   // gap: 100 % this device
            if metric.isSummed {
                let mine = keptTotals[b] ?? 0
                guard mine > 0 else { return row }
                let target = blend.mix(mine, by: winner, with: others.reduce(0, +), metric: metric)
                return rebuild(row, value(row) * target / mine)
            }
            let otherMean = others.reduce(0, +) / Double(others.count)
            return rebuild(row, blend.mix(value(row), by: winner, with: otherMean, metric: metric))
        }
    }

    /// `mine` (recorded by `family`, already allowed into Apple Health by `DualDeviceArbiter.writable`)
    /// with each value mixed with the other device's mean in its window, where the other device has
    /// readings there. Averaged metrics only (steps are mixed when stored, `stepTarget`).
    public static func mixWritable(_ mine: [QuantitySample], by family: DeviceOwnershipLog.Family,
                                   metric: DualMetric, blend: DualBlend?,
                                   others: [(start: Date, value: Double)]) -> [QuantitySample] {
        guard let blend, blend.strapShare(metric) != nil, !metric.isSummed, !others.isEmpty else { return mine }
        var byBucket: [Int64: [Double]] = [:]
        for o in others { byBucket[metric.bucketIndex(o.start), default: []].append(o.value) }
        return mine.map { s in
            guard let vals = byBucket[metric.bucketIndex(s.start)], !vals.isEmpty else { return s }
            let mixed = blend.mix(s.value, by: family, with: vals.reduce(0, +) / Double(vals.count), metric: metric)
            return QuantitySample(kind: s.kind, start: s.start, end: s.end, value: mixed)
        }
    }

    /// A step window's total: the mix of both devices' totals when both reported, else the one that did.
    public static func stepTarget(ring: Int, strap: Int, blend: DualBlend) -> Int {
        if ring <= 0 { return max(0, strap) }
        if strap <= 0 { return ring }
        return Int(blend.mix(strap: Double(strap), ring: Double(ring), metric: .steps).rounded())
    }

    /// `deltas` scaled to sum to `target`, proportionally, whole steps (largest remainders first).
    public static func rescale(_ deltas: [Int], to target: Int) -> [Int] {
        let total = deltas.reduce(0, +)
        if total == target { return deltas }
        guard total > 0, target >= 0 else { return deltas }
        let exact = deltas.map { Double($0) * Double(target) / Double(total) }
        var out = exact.map { Int($0.rounded(.down)) }
        var left = target - out.reduce(0, +)
        let order = exact.indices.sorted { (exact[$0] - Double(out[$0])) > (exact[$1] - Double(out[$1])) }
        for i in order where left > 0 { out[i] += 1; left -= 1 }
        return out
    }
}

// MARK: Compare view statistics

/// One point of a Compare series (a window's start and its mean, or sum for steps).
public struct DualPoint: Equatable, Sendable {
    public let date: Date
    public let value: Double
    public init(date: Date, value: Double) { self.date = date; self.value = value }
}

/// How well the two devices agree on a day, window by window (`DualMetric.bucket`).
public struct DualCompareStats: Equatable, Sendable {
    /// Windows each series has a reading in.
    public let ringWindows: Int
    public let strapWindows: Int
    public let combinedWindows: Int
    /// Windows either device covered, and both.
    public let unionWindows: Int
    public let overlapWindows: Int
    /// Coverage of the windows either device covered (0…1).
    public let ringCoverage: Double
    public let strapCoverage: Double
    public let combinedCoverage: Double
    /// Windows the ring missed that the strap filled, and the other way round.
    public let filledByStrap: Int
    public let filledByRing: Int
    /// Mean of (strap − ring) over the windows both covered; nil without overlap.
    public let meanOffset: Double?

    /// `points` grouped into `metric`'s windows: per window its mean (its sum for steps), oldest first.
    public static func windows(_ points: [DualPoint], metric: DualMetric) -> [DualPoint] {
        var groups: [Int64: [Double]] = [:]
        for p in points { groups[metric.bucketIndex(p.date), default: []].append(p.value) }
        return groups.keys.sorted().map { b in
            let vals = groups[b] ?? []
            let v = metric.isSummed ? vals.reduce(0, +) : vals.reduce(0, +) / Double(max(vals.count, 1))
            return DualPoint(date: Date(timeIntervalSince1970: Double(b) * metric.bucket), value: v)
        }
    }

    public static func compute(ring: [DualPoint], strap: [DualPoint], combined: [DualPoint],
                               metric: DualMetric) -> DualCompareStats {
        func byWindow(_ pts: [DualPoint]) -> [Int64: Double] {
            var out: [Int64: Double] = [:]
            for p in windows(pts, metric: metric) { out[metric.bucketIndex(p.date)] = p.value }
            return out
        }
        let r = byWindow(ring), s = byWindow(strap), c = byWindow(combined)
        let union = Set(r.keys).union(s.keys)
        let overlap = Set(r.keys).intersection(s.keys)
        let n = Double(max(union.count, 1))
        let offsets = overlap.compactMap { b -> Double? in
            guard let sv = s[b], let rv = r[b] else { return nil }
            return sv - rv
        }
        return DualCompareStats(
            ringWindows: r.count, strapWindows: s.count, combinedWindows: c.count,
            unionWindows: union.count, overlapWindows: overlap.count,
            ringCoverage: union.isEmpty ? 0 : Double(r.count) / n,
            strapCoverage: union.isEmpty ? 0 : Double(s.count) / n,
            combinedCoverage: union.isEmpty ? 0 : Double(union.filter { c[$0] != nil }.count) / n,
            filledByStrap: union.subtracting(r.keys).count,
            filledByRing: union.subtracting(s.keys).count,
            meanOffset: offsets.isEmpty ? nil : offsets.reduce(0, +) / Double(offsets.count))
    }
}
