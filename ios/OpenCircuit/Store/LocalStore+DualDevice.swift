import Foundation
import OpenCircuitKit
import SwiftData

// Dual-Device Mode (DualCircuit): the store-side seams. Every function here is a no-op
// unless `log.dual` is set (Dual-Device Mode on); the rules themselves are `OpenCircuitKit/DualDevice.swift`.

extension LocalStore {

    // MARK: Apple Health scalars (HR, HRV, SpO2, respiratory rate, temperature)

    /// `device`'s pending Health rows narrowed by the Dual rules: rows in Dual time are written only
    /// when the other device doesn't win their window (`DualDeviceArbiter.writable`), and only up to
    /// the other device's last sync while it is taking part (it may still report the window).
    /// `writtenThrough` reads another timeline's Health watermark for a kind.
    func dualWritableHealthRows(_ rows: [QuantitySample], device: SyncDeviceID, log: DeviceOwnershipLog,
                                writtenThrough: (SyncDeviceID, MetricKind) -> Date?) -> [QuantitySample] {
        guard let dual = log.dual, !rows.isEmpty else { return rows }
        let family = DeviceOwnershipLog.Family(timeline: device)
        let horizon = dual.healthHorizon(for: family)
        var out: [QuantitySample] = []
        for kind in Set(rows.map(\.kind)) {
            let mine = rows.filter { $0.kind == kind }
            let classic = mine.filter { !dual.covers($0.start) }
            let shared = mine.filter { dual.covers($0.start) }
            guard let lo = shared.map(\.start).min(), let hi = shared.map(\.start).max() else { out += classic; continue }
            let metric = DualMetric(kind)
            let others = ((try? context.fetch(Self.samplesDescriptor(kind: kind, from: lo.addingTimeInterval(-metric.bucket),
                                                                      to: hi.addingTimeInterval(metric.bucket)))) ?? [])
                .filter { DeviceOwnershipLog.Family(timeline: SyncDeviceID(rawValue: $0.deviceID)) != family && $0.value > 0 }
            let otherTimelines = Set(others.map(\.deviceID)).map(SyncDeviceID.init(rawValue:))
            let written = otherTimelines.compactMap { writtenThrough($0, kind) }.max()
            let allowed = DualDeviceArbiter.writable(shared, by: family, metric: metric, start: \.start,
                                                     otherStarts: others.map(\.start),
                                                     otherWrittenThrough: written, horizon: horizon,
                                                     preferred: metric.winner(blend: dual.blend))
            // Weighted Average: a shared window's value is the mix of both devices (no-op in Priority mode).
            let otherReadings: [(start: Date, value: Double)] = others.map { (start: $0.start, value: $0.value) }
            out += classic + DualBlender.mixWritable(allowed, by: family, metric: metric, blend: dual.blend,
                                                     others: otherReadings)
        }
        return out.sorted { $0.start < $1.start }
    }

    // MARK: Steps (untagged rows: one device per 15-min bucket, decided when stored)

    /// Whether the ring may store a step delta ending at `end`. Records the bucket as the ring's.
    func dualRingMayStoreSteps(end: Date, delta: Int = 0, log: DeviceOwnershipLog) -> Bool {
        guard let dual = log.dual, dual.covers(end) else { return true }
        var ledger = DualDeviceMode.stepLedger()
        let bucket = DualMetric.steps.bucketIndex(end)
        if delta > 0 { DualDeviceMode.addStepRaw([bucket: (ring: delta, strap: 0)]) }
        let owner = ledger[bucket]
        let ownerWritten = owner == .zeppOS && stepRows(inBucket: bucket).contains(where: \.healthWritten)
        switch DualStepRule.verdict(incoming: .ringConn, owner: owner, ownerRowsWrittenToHealth: ownerWritten,
                                    preferred: DualMetric.steps.winner(blend: dual.blend)) {
        case .replaceOther:
            removeStepRows(stepRows(inBucket: bucket))
            ledger[bucket] = .ringConn
            DualDeviceMode.setStepLedger(ledger)
            return true
        case .skip:
            return false
        case .store:
            ledger[bucket] = .ringConn
            DualDeviceMode.setStepLedger(ledger)
            return true
        }
    }

    /// The strap's step minutes that may be stored. A bucket the ring credited is taken over (the
    /// strap is preferred) by deleting the ring's rows there and their delta from the day, unless
    /// those rows already reached Apple Health (then the strap's minutes for it are dropped).
    func dualStrapStepMinutes(_ minutes: [QuantitySample], log: DeviceOwnershipLog) -> [QuantitySample] {
        guard let dual = log.dual else { return minutes }
        var ledger = DualDeviceMode.stepLedger()
        var verdicts: [Int64: Bool] = [:]
        var changed = false
        var raw: [Int64: (ring: Int, strap: Int)] = [:]
        for minute in minutes where dual.covers(minute.start) {
            let b = DualMetric.steps.bucketIndex(minute.start)
            raw[b] = (0, (raw[b]?.strap ?? 0) + Int(minute.value))
        }
        DualDeviceMode.addStepRaw(raw)
        let winner = DualMetric.steps.winner(blend: dual.blend)
        let kept = minutes.filter { minute in
            guard dual.covers(minute.start) else { return true }
            let bucket = DualMetric.steps.bucketIndex(minute.start)
            if let known = verdicts[bucket] { return known }
            let owner = ledger[bucket]
            var ringRows: [StoredStepSample] = []
            if owner == .ringConn { ringRows = stepRows(inBucket: bucket) }
            let verdict = DualStepRule.verdict(incoming: .zeppOS, owner: owner,
                                               ownerRowsWrittenToHealth: ringRows.contains(where: \.healthWritten),
                                               preferred: winner)
            let keep: Bool
            switch verdict {
            case .skip:
                keep = false
            case .store:
                keep = true
            case .replaceOther:
                removeStepRows(ringRows)
                keep = true
            }
            if keep, ledger[bucket] != .zeppOS { ledger[bucket] = .zeppOS; changed = true }
            verdicts[bucket] = keep
            return keep
        }
        if changed { DualDeviceMode.setStepLedger(ledger) }
        return kept
    }

    /// Weighted Average: each step bucket ending at one of `ends` (Dual time) has its stored rows scaled so
    /// the bucket totals the mix of both devices' raw totals (`DualBlender.stepTarget`); a bucket only one
    /// device reported keeps that device's count. Rows already in Apple Health are never changed (first
    /// write stands). No-op in Priority mode.
    func dualRebalanceSteps(ending ends: [Date], log: DeviceOwnershipLog) {
        guard let dual = log.dual, let blend = dual.blend else { return }
        let raw = DualDeviceMode.stepRaw()
        let buckets = Set(ends.filter(dual.covers).map(DualMetric.steps.bucketIndex))
        for bucket in buckets {
            guard let totals = raw[bucket], totals.ring > 0, totals.strap > 0 else { continue }
            let rows = stepRows(inBucket: bucket).sorted { $0.start < $1.start }
            guard !rows.isEmpty, !rows.contains(where: \.healthWritten) else { continue }
            let target = DualBlender.stepTarget(ring: totals.ring, strap: totals.strap, blend: blend)
            let scaled = DualBlender.rescale(rows.map(\.delta), to: target)
            for (row, newDelta) in zip(rows, scaled) where newDelta != row.delta {
                let day = Calendar.current.startOfDay(for: row.end)
                let descriptor = FetchDescriptor<StoredDaily>(predicate: #Predicate { $0.day == day })
                if let daily = try? context.fetch(descriptor).first {
                    daily.steps = max(0, daily.steps + newDelta - row.delta)
                    daily.updatedAt = Date()
                }
                if newDelta > 0 { row.delta = newDelta } else { context.delete(row) }
            }
        }
    }

    /// Ring step rows are filed under the bucket of their END (`addDailySteps`).
    /// The strap's one-minute rows are filed by their START (a minute ending on the boundary belongs to the
    /// bucket it was walked in), as `dualStrapStepMinutes` files them.
    private func stepRows(inBucket bucket: Int64) -> [StoredStepSample] {
        let lo = Date(timeIntervalSince1970: Double(bucket) * DualMetric.steps.bucket)
        let hi = lo.addingTimeInterval(DualMetric.steps.bucket)
        let descriptor = FetchDescriptor<StoredStepSample>(predicate: #Predicate { $0.end >= lo && $0.end <= hi })
        return ((try? context.fetch(descriptor)) ?? []).filter { row in
            let isMinute = row.end.timeIntervalSince(row.start) <= 60 && row.end > row.start
            return DualMetric.steps.bucketIndex(isMinute ? row.start : row.end) == bucket
        }
    }

    private func removeStepRows(_ rows: [StoredStepSample]) {
        for row in rows {
            let day = Calendar.current.startOfDay(for: row.end)
            let descriptor = FetchDescriptor<StoredDaily>(predicate: #Predicate { $0.day == day })
            if let daily = try? context.fetch(descriptor).first {
                daily.steps = max(0, daily.steps - row.delta)
                daily.updatedAt = Date()
            }
            context.delete(row)
        }
    }

    /// Pending step rows that may go to Apple Health now: in Dual time, only those ending by the
    /// moment BOTH taking-part devices have synced past (the other could still claim the bucket).
    func dualSettledStepRows(_ rows: [StoredStepSample], log: DeviceOwnershipLog) -> [StoredStepSample] {
        guard let dual = log.dual, let horizon = dual.stepHorizon else { return rows }
        return rows.filter { !dual.covers($0.end) || $0.end <= horizon }
    }

    // MARK: Sleep

    /// The strap asks to take the night `window` (it staged it with native stages). Taken when no
    /// other-device night over it is in Apple Health or edited by hand (`DualSleepRule`); a ring night
    /// only stored locally is removed so the strap's night is stored in its place (the ring's raw
    /// records stay in the epoch archive). Returns whether the strap now keeps the night.
    @MainActor
    func dualClaimNightForStrap(_ window: DateInterval, log: DeviceOwnershipLog) -> Bool {
        guard let dual = log.dual, dual.covers(window.start), window.end > window.start else { return false }
        if log.owner(ofNightFrom: window.start, to: window.end) == .zeppOS { return true }
        let start = window.start, end = window.end
        let overlapping = FetchDescriptor<StoredSleepSummary>(
            predicate: #Predicate { $0.inBedStart < end && $0.inBedEnd > start })
        let contending = ((try? context.fetch(overlapping)) ?? []).filter { $0.inBedEnd > $0.inBedStart }
        let inHealth = contending.contains { mirroredNight(night: $0.night) != nil }
        let edited = contending.contains(where: \.isManuallyEdited)
        guard DualSleepRule.strapTakesNight(hasNativeStages: true, contendingRingNightInHealth: inHealth,
                                            contendingRingNightEdited: edited) else { return false }
        for row in contending { context.delete(row) }
        try? context.save()
        DualDeviceMode.addStrapNight(window)
        return true
    }

    /// The ring's night ending at `end` may go to Apple Health: in Dual time, once the strap (taking
    /// part) has synced past it, so a strap night that will take it over is never written second.
    @MainActor
    static func dualAllowsRingNightWrite(end: Date) -> Bool {
        guard let dual = ownershipLog().dual, dual.covers(end), let horizon = dual.healthHorizon(for: .ringConn) else { return true }
        return end <= horizon
    }

    // MARK: Naps

    /// In Dual time both devices may detect the same nap: keep one per overlap (the first offered),
    /// and none that overlaps a nap already in Apple Health.
    func dualDedupedNaps(_ naps: [StoredNap], log: DeviceOwnershipLog) -> [StoredNap] {
        guard let dual = log.dual else { return naps }
        let writtenDescriptor = FetchDescriptor<StoredNap>(predicate: #Predicate { $0.healthWritten == true })
        var taken: [DateInterval] = ((try? context.fetch(writtenDescriptor)) ?? [])
            .filter { $0.effectiveEnd > $0.effectiveStart }
            .map { DateInterval(start: $0.effectiveStart, end: $0.effectiveEnd) }
        return naps.filter { nap in
            guard dual.covers(nap.effectiveStart), !nap.isManuallyAdded, !nap.isManuallyEdited,
                  nap.effectiveEnd > nap.effectiveStart else { return true }
            let span = DateInterval(start: nap.effectiveStart, end: nap.effectiveEnd)
            if taken.contains(where: { $0.start < span.end && $0.end > span.start }) { return false }
            taken.append(span)
            return true
        }
    }
}

// MARK: - Compare view (DualCircuit)

extension LocalStore {

    /// `kind`'s readings in `[from, to)` per device, and the Combined stream (`ownedSamples`: the priority
    /// device or the weighted average where both recorded, the one device elsewhere).
    func dualCompareSeries(kind: MetricKind, from: Date, to: Date, scale: (Double) -> Double) -> DualCompareSeries {
        let rows = ((try? context.fetch(Self.samplesDescriptor(kind: kind, from: from, to: to))) ?? []).filter { $0.value > 0 }
        var ring: [DualPoint] = [], strap: [DualPoint] = []
        for row in rows {
            let point = DualPoint(date: row.start, value: scale(row.value))
            if DeviceOwnershipLog.Family(timeline: SyncDeviceID(rawValue: row.deviceID)) == .ringConn {
                ring.append(point)
            } else {
                strap.append(point)
            }
        }
        // Fork (build 113): the ring's skin temperature by day lives in the separate, app-only
        // `StoredDaytimeTemp` table (#41) — without it the ring line was empty all day and read as
        // "temperature doesn't work". Shown on the ring's line; never part of the Health-bound
        // combined line (only nightly readings reach Health).
        if kind == .temperature {
            ring += ((try? daytimeTemperatures(from: from, to: to)) ?? [])
                .filter { $0.celsius > 0 }
                .map { DualPoint(date: $0.time, value: scale($0.celsius)) }
            ring.sort { $0.date < $1.date }
        }
        let combined = ((try? ownedSamples(kind: kind, from: from, to: to)) ?? [])
            .filter { $0.value > 0 }
            .map { DualPoint(date: $0.start, value: scale($0.value)) }
        return DualCompareSeries(metric: DualMetric(kind), ring: ring, strap: strap, combined: combined)
    }

    /// Steps in `[from, to)`: each device's raw 15-min totals (Dual time) and the stored, combined rows.
    /// Before Dual mode there is one device: its rows are the primary device's.
    func dualCompareSteps(from: Date, to: Date) -> DualCompareSeries {
        let metric = DualMetric.steps
        let descriptor = FetchDescriptor<StoredStepSample>(predicate: #Predicate { $0.end > from && $0.end <= to })
        let rows = (try? context.fetch(descriptor)) ?? []
        let combined = rows.filter { $0.delta > 0 }.map { row -> DualPoint in
            let isMinute = row.end.timeIntervalSince(row.start) <= 60 && row.end > row.start
            return DualPoint(date: isMinute ? row.start : row.end.addingTimeInterval(-1), value: Double(row.delta))
        }
        let lo = metric.bucketIndex(from), hi = metric.bucketIndex(to)
        let raw = DualDeviceMode.stepRaw().filter { $0.key >= lo && $0.key < hi }
        if raw.isEmpty {
            let primaryIsRing = ActiveDeviceChoiceStore.shared.isRing
            return DualCompareSeries(metric: metric, ring: primaryIsRing ? combined : [],
                                     strap: primaryIsRing ? [] : combined, combined: combined)
        }
        var ring: [DualPoint] = [], strap: [DualPoint] = []
        for (bucket, totals) in raw.sorted(by: { $0.key < $1.key }) {
            let date = Date(timeIntervalSince1970: Double(bucket) * metric.bucket)
            if totals.ring > 0 { ring.append(DualPoint(date: date, value: Double(totals.ring))) }
            if totals.strap > 0 { strap.append(DualPoint(date: date, value: Double(totals.strap))) }
        }
        return DualCompareSeries(metric: metric, ring: ring, strap: strap, combined: combined)
    }

    /// The night before `morning` (midpoint within 12 h of it) as each device staged it, ring first, with
    /// which one the app kept and whether it is in Apple Health.
    func dualCompareNights(morningOf morning: Date) -> [DualCompareNight] {
        let lo = morning.addingTimeInterval(-12 * 3600), hi = morning.addingTimeInterval(12 * 3600)
        func inWindow(_ start: Date, _ end: Date) -> Bool {
            let mid = start.addingTimeInterval(end.timeIntervalSince(start) / 2)
            return mid >= lo && mid < hi
        }
        let log = Self.ownershipLog()
        let stored = ((try? context.fetch(FetchDescriptor<StoredSleepSummary>(
            predicate: #Predicate { $0.inBedEnd > lo && $0.inBedStart < hi }))) ?? [])
            .filter { $0.inBedEnd > $0.inBedStart && inWindow($0.inBedStart, $0.inBedEnd) }
            .max { $0.asleepMin < $1.asleepMin }
        var keptFamily: DeviceOwnershipLog.Family?
        var inHealth = false
        if let stored {
            keptFamily = log.dual != nil
                ? log.owner(ofNightFrom: stored.inBedStart, to: stored.inBedEnd)
                : (ActiveDeviceChoiceStore.shared.isRing ? .ringConn : .zeppOS)
            inHealth = mirroredNight(night: stored.night) != nil
        }
        var out: [DualCompareNight] = []
        let candidates = DualDeviceMode.nightCandidates().filter { inWindow($0.start, $0.end) }
        for family in [DeviceOwnershipLog.Family.ringConn, .zeppOS] {
            var segments = candidates.filter { $0.device == family }.max { $0.end < $1.end }?.hypnogram ?? []
            if segments.isEmpty, family == keptFamily, let stored {
                segments = SleepHypnogramCodec.decode(stored.hypnogramData)
            }
            guard !segments.isEmpty else { continue }
            let kept = family == keptFamily
            out.append(DualCompareNight(device: family, segments: segments, kept: kept, inHealth: kept && inHealth))
        }
        return out
    }
}
