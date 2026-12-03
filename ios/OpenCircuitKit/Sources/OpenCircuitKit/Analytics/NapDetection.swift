// Automatic nap detection — #76.
//
// The ring auto-recognises naps longer than 15 minutes and folds them into daily sleep totals
// (APK: pp.txt:47434 "automatically recognize and record your naps that are longer than 15
// minutes"; `SleepNapModel(start,end,isLongNap,sleepPhases,isEdited)` pp.txt:b3458). We detect
// the same daytime sleep from the SAME motion signal `SleepDetection` already uses — reusing
// `ActivityPeriod.detectFromMotion` over the day's 0x4c `[10:15]` motion 🟢 — then keep only
// stillness blocks that are (a) ≥ 15 min, (b) NOT the main overnight sleep, and (c) not a
// long overnight block (`SleepWindow.isOvernightBlock` applies only at or above
// `ActivityPeriod.minSleepDuration`, so a short early-evening sleep can still be a nap instead of
// disappearing as neither a nap nor a night).

import Foundation

public enum NapDetection {

    /// Minimum length for a stillness block to count as a nap (APK: 15 min).
    public static let minNapDuration: TimeInterval = 15 * 60
    /// A daytime block longer than this is more likely a long sedentary period (a movie, a long
    /// meeting) than a nap; still recorded, but flagged `isLongNap` for the UI to caveat. The app
    /// carries the same `isLongNap` distinction.
    public static let longNapDuration: TimeInterval = 3 * 60 * 60
    /// Minimum share of a candidate block's WORN epochs the ring measured as sleep (sleep-vitals
    /// layout) for it to count as a nap. This is what separates a real nap from awake stillness —
    /// the ring computes sleep-vitals (HRV/SpO₂) only when it detects sleep physiology, and tags
    /// awake epochs (including the sedentary stillness the all-day `0x03` channel surfaces) as
    /// activity (`[8]=0x12/0x13`). Motion alone can't tell them apart. 🟡 Grounded in the captures:
    /// real sleep blocks run 43–67 % sleep-vitals while the awake all-day channel's still runs are
    /// 0–25 %, so 0.35 separates them with margin; verify against an on-device daytime nap.
    public static let minNapSleepVitalsShare = 0.35
    /// A clearly-daytime nap (midpoint before `earlyDaytimeMidpointEndMinutes`) may be confirmed
    /// this soon after it ends, instead of waiting the full `ActivityPeriod.maxSleepPause` hour.
    /// Evening sleep still waits the full hour so it is never frozen as a nap if the night is starting.
    public static let earlyDaytimeSettle: TimeInterval = 15 * 60
    /// Midpoint (minutes since local midnight) must be before this to early-confirm. 18:00 keeps a
    /// 14:00 nap eligible and a 19:00 evening doze on the slow path.
    public static let earlyDaytimeMidpointEndMinutes = 18 * 60

    /// Why a stillness block was not stored as a confirmed nap. For diagnostics only (no PII).
    public enum Rejection: Equatable, Sendable, CustomStringConvertible {
        case tooShort
        case overlapsExcluded
        case longOvernight
        case lowVitalsShare
        case openTail
        case retentionCut
        public var description: String {
            switch self {
            case .tooShort: return "too short"
            case .overlapsExcluded: return "overlaps excluded sleep"
            case .longOvernight: return "long overnight block"
            case .lowVitalsShare: return "sleep-vitals share below 0.35"
            case .openTail: return "still open / confirming"
            case .retentionCut: return "archive retention cut"
            }
        }
    }

    /// A nap the pass can already show, either stored or still confirming.
    public enum Verdict: Equatable, Sendable {
        case confirmed(Nap)
        case pending(Nap)
        public var nap: Nap {
            switch self {
            case .confirmed(let n), .pending(let n): return n
            }
        }
        public var isPending: Bool {
            if case .pending = self { return true }
            return false
        }
    }

    public struct Nap: Equatable, Sendable {
        public let start: Date
        public let end: Date
        public let segments: [SleepSegment]    // inBed + asleep/awake sub-segments for HealthKit
        public init(start: Date, end: Date, segments: [SleepSegment]) {
            self.start = start; self.end = end; self.segments = segments
        }
        public var duration: TimeInterval { end.timeIntervalSince(start) }
        public var isLongNap: Bool { duration >= NapDetection.longNapDuration }
        /// Time actually asleep within the nap (asleep sub-segments only).
        public var asleep: TimeInterval {
            segments.filter { $0.stage == .asleepCore || $0.stage == .asleepDeep || $0.stage == .asleepREM }
                .reduce(0) { $0 + $1.duration }
        }
    }

    /// Detect daytime naps from a day's records, excluding whatever overlaps the main overnight
    /// sleep block. Pass the already-detected `mainSleep` (e.g. `BulkSleep.mainSleep`) so a nap
    /// can never overlap it; pass `temperatures` to apply the same off-wrist/charging wear gate
    /// the night uses (#41). Naps are returned in chronological order.
    public static func naps(from records: [BulkRecord],
                            mainSleep: ActivityPeriod?,
                            temperatures: [TemperatureSample] = [],
                            epoch: Int = Command.syncEpoch) -> [Nap] {
        naps(from: records, excluding: mainSleep.map { [$0] } ?? [], temperatures: temperatures, epoch: epoch)
    }

    /// `naps(from:mainSleep:)` with any number of excluded spans: a candidate overlapping one of
    /// them is not a nap.
    public static func naps(from records: [BulkRecord],
                            excluding excluded: [ActivityPeriod],
                            temperatures: [TemperatureSample] = [],
                            epoch: Int = Command.syncEpoch) -> [Nap] {
        let timeline = BulkSleep.motionTimeline(from: records, epoch: epoch)
        let periods = ActivityPeriod.detectFromMotion(timeline, temperatureSamples: temperatures)

        return periods.compactMap { p -> Nap? in
            guard p.activity == .sleep else { return nil }
            guard p.duration >= minNapDuration else { return nil }
            // Exclude the main overnight sleep (and anything overlapping it) — no double-count.
            if excluded.contains(where: { p.start < $0.end && p.end > $0.start }) { return nil }
            // A LONG block whose midpoint is overnight is another night, not a nap. Short
            // blocks (under `minSleepDuration`) are allowed through even with an evening
            // midpoint, so a 20–45 min early-evening doze is a nap instead of being dropped as
            // neither a nap nor a main night. Deliberately the TWO-ARGUMENT overnight test.
            if isLongOvernight(p) { return nil }
            // Real nap vs awake stillness: require the block to be predominantly ring-measured
            // sleep, so the all-day channel's activity-tagged sedentary stillness is excluded
            // (motion detection alone classes it as sleep). See `minNapSleepVitalsShare`.
            guard sleepVitalsShare(of: p, in: records, epoch: epoch) >= minNapSleepVitalsShare else {
                return nil
            }

            let segs = napSegments(from: records, period: p, epoch: epoch)
            return Nap(start: p.start, end: p.end, segments: segs)
        }
        .sorted { $0.start < $1.start }
    }

    // MARK: The ring's nap pass (decision 69, #307)

    /// The records the ring's nap pass judges, and whether their oldest record is where retention
    /// cut the archive.
    public struct RingNapInput: Equatable {
        public let records: [BulkRecord]
        /// Retention pruned records within `ActivityPeriod.maxSleepPause` of the oldest one kept, and
        /// this pass did not drain that stretch itself. Sleep there may be the rest of a cluster
        /// that is gone, so its extent is unknown.
        public let headIsRetentionCut: Bool
        public init(records: [BulkRecord], headIsRetentionCut: Bool) {
            self.records = records; self.headIsRetentionCut = headIsRetentionCut
        }
    }

    /// Decision 69b: the ring judges naps over the retained archive union, so a nap split across
    /// drains and orphan banks is judged whole once the archive holds all of it. `drained` is this
    /// pass's own slice: it adds only what retention already dropped (a backlog over 30 h), so a
    /// nap the drain alone would have judged is never lost to the archive's window.
    public static func ringNapInput(archive: [BulkRecord], drained: [BulkRecord],
                                    retention: TimeInterval = EpochArchive.retention) -> RingNapInput {
        var byCounter: [UInt32: BulkRecord] = [:]
        for r in drained { byCounter[r.counter] = r }
        for r in archive { byCounter[r.counter] = r }
        let records = byCounter.values.sorted { $0.counter < $1.counter }
        guard let head = archive.map(\.counter).min(), let newest = archive.map(\.counter).max() else {
            return RingNapInput(records: records, headIsRetentionCut: false)
        }
        let pause = UInt32(ActivityPeriod.maxSleepPause)
        let pruned = TimeInterval(newest - head) > retention - ActivityPeriod.maxSleepPause
        let drainedHead = drained.contains { $0.counter < head + pause }
        return RingNapInput(records: records, headIsRetentionCut: pruned && !drainedHead)
    }

    /// The ring's naps over `input` (decision 69).
    ///
    /// 69a: a clustered sleep block excludes naps as a main sleep only if
    /// `SleepWindow.isOvernightBlock(start:end:)` accepts it. Over one daytime drain the longest
    /// still cluster is the nap itself, and once it passed an hour it excluded itself (#307). Every
    /// overnight block is excluded, not only the longest, because the archive can hold two nights.
    /// A stored night is also kept out by `LocalStore.saveNap`'s `overlapsStoredNight`.
    ///
    /// At a retention cut, nothing within `maxSleepPause` of the head (or in a cluster starting
    /// there) is judged: it may be a night's tail whose start is gone. Each such nap was judged
    /// whole on the earlier passes, while it sat further from the head.
    ///
    /// 69d, the tail twin: a sleep cluster whose end is within `maxSleepPause` of the newest record
    /// (any layout, worn or not) is still open and is not judged on this pass. It is judged on a
    /// later pass once the records extend past it, or never if it becomes overnight. Without this an
    /// evening sleep in progress kept a daytime midpoint until it passed 21:00 and was stored, and
    /// written to Health, as a nap of up to about 3 h; and a daytime nap in progress was rewritten on
    /// every pass. The cost: a nap is stored about an hour after it ends. A candidate ending inside
    /// that last hour is left for later the same way, whichever detector saw it. An archive whose
    /// newest record is old (no drain for hours) did extend past its naps, so they are judged.
    public static func ringNaps(from input: RingNapInput,
                                temperatures: [TemperatureSample] = [],
                                epoch: Int = Command.syncEpoch) -> [Nap] {
        ringNapVerdicts(from: input, temperatures: temperatures, epoch: epoch).compactMap {
            if case .confirmed(let nap) = $0 { return nap }
            return nil
        }
    }

    /// Confirmed naps plus in-progress / recently-ended candidates the UI can show as
    /// "possible nap, confirming…". Evening sleep still in the open tail is pending, never
    /// confirmed — that is what stops a 19:00 doze being frozen as a nap if the night is starting.
    public static func pendingRingNaps(from input: RingNapInput,
                                       temperatures: [TemperatureSample] = [],
                                       epoch: Int = Command.syncEpoch) -> [Nap] {
        ringNapVerdicts(from: input, temperatures: temperatures, epoch: epoch).compactMap {
            if case .pending(let nap) = $0 { return nap }
            return nil
        }
    }

    public static func ringNapVerdicts(from input: RingNapInput,
                                       temperatures: [TemperatureSample] = [],
                                       epoch: Int = Command.syncEpoch) -> [Verdict] {
        guard let first = input.records.first else { return [] }
        let clusters = BulkSleep.sleepClusters(from: input.records, temperatures: temperatures, epoch: epoch)
        var excluded = clusters.filter { isLongOvernight($0) }
        var openTail = [] as [ActivityPeriod]
        if input.headIsRetentionCut {
            let head = first.date(epoch: epoch)
            let reach = head.addingTimeInterval(ActivityPeriod.maxSleepPause)
            let end = clusters.filter { $0.start < reach }.map(\.end).max() ?? reach
            excluded.append(ActivityPeriod(activity: .sleep, start: head, end: max(end, reach)))
        }
        if let last = input.records.last {
            let newest = last.date(epoch: epoch)
            let openFrom = newest.addingTimeInterval(-ActivityPeriod.maxSleepPause)
            for cluster in clusters where cluster.end > openFrom {
                if isEarlyConfirmable(cluster, newest: newest) { continue }
                openTail.append(cluster)
                excluded.append(cluster)
            }
        }
        let confirmed = naps(from: input.records, excluding: excluded, temperatures: temperatures, epoch: epoch)
        var verdicts: [Verdict] = confirmed.map { .confirmed($0) }
        // Pending: open-tail clusters that would otherwise be naps (duration, vitals, not a
        // long overnight, not overlapping a confirmed night / confirmed nap).
        for cluster in openTail {
            guard cluster.duration >= minNapDuration else { continue }
            if isLongOvernight(cluster) { continue }
            if excluded.contains(where: { $0.start != cluster.start && $0.end != cluster.end
                                            && cluster.start < $0.end && cluster.end > $0.start
                                            && isLongOvernight($0) }) { continue }
            if confirmed.contains(where: { cluster.start < $0.end && cluster.end > $0.start }) { continue }
            guard sleepVitalsShare(of: cluster, in: input.records, epoch: epoch) >= minNapSleepVitalsShare else {
                continue
            }
            let segs = napSegments(from: input.records, period: cluster, epoch: epoch)
            verdicts.append(.pending(Nap(start: cluster.start, end: cluster.end, segments: segs)))
        }
        return verdicts.sorted { $0.nap.start < $1.nap.start }
    }

    /// A long overnight block is a night, not a nap. Short blocks are never excluded on midpoint
    /// alone, so a 20–45 min early-evening sleep is not dropped.
    public static func isLongOvernight(_ period: ActivityPeriod) -> Bool {
        period.duration >= ActivityPeriod.minSleepDuration
            && SleepWindow.isOvernightBlock(start: period.start, end: period.end)
    }

    /// Clearly-daytime, already ended, and settled for `earlyDaytimeSettle`. Evening starts stay
    /// on the one-hour path so an in-progress night is never confirmed as a nap.
    public static func isEarlyConfirmable(_ period: ActivityPeriod, newest: Date,
                                          calendar: Calendar = .current) -> Bool {
        guard period.end < newest,
              newest.timeIntervalSince(period.end) >= earlyDaytimeSettle else { return false }
        let mid = period.start.addingTimeInterval(period.duration / 2)
        let midMinutes = minutesSinceMidnight(mid, calendar: calendar)
        let startMinutes = minutesSinceMidnight(period.start, calendar: calendar)
        return midMinutes >= 9 * 60 && midMinutes < earlyDaytimeMidpointEndMinutes
            && startMinutes < earlyDaytimeMidpointEndMinutes
    }

    static func minutesSinceMidnight(_ date: Date, calendar: Calendar) -> Int {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    /// Diagnostic reason a period was not a confirmed nap, if any. No timestamps or identifiers.
    public static func rejection(of period: ActivityPeriod,
                                 records: [BulkRecord],
                                 excluded: [ActivityPeriod],
                                 newest: Date?,
                                 epoch: Int = Command.syncEpoch) -> Rejection? {
        if period.activity != .sleep || period.duration < minNapDuration { return .tooShort }
        if excluded.contains(where: { period.start < $0.end && period.end > $0.start }) {
            return isLongOvernight(period) ? .longOvernight : .overlapsExcluded
        }
        if isLongOvernight(period) { return .longOvernight }
        if sleepVitalsShare(of: period, in: records, epoch: epoch) < minNapSleepVitalsShare {
            return .lowVitalsShare
        }
        if let newest, period.end > newest.addingTimeInterval(-ActivityPeriod.maxSleepPause),
           !isEarlyConfirmable(period, newest: newest) {
            return .openTail
        }
        return nil
    }

    /// Fraction of a candidate block's WORN epochs the ring measured as sleep (sleep-vitals layout).
    /// Awake/activity epochs (`[8]=0x12/0x13`) and the off-wrist idle template don't count, so a
    /// sedentary-but-awake still block — the all-day channel's false-nap source — scores ~0.
    private static func sleepVitalsShare(of period: ActivityPeriod,
                                         in records: [BulkRecord],
                                         epoch: Int) -> Double {
        let worn = records.filter {
            let t = $0.date(epoch: epoch)
            return t >= period.start && t <= period.end && $0.layout != .idle
        }
        guard !worn.isEmpty else { return 0 }
        return Double(worn.filter { $0.layout == .sleepVitals }.count) / Double(worn.count)
    }

    /// HealthKit segments for a nap: a full-window `inBed` envelope plus the sleep sub-blocks inside
    /// it. Per-nap Deep/Light/REM STAGING (RingConn parity — their `SleepNapModel` carries a
    /// `sleepPhases` hypnogram) when the classifier can produce it; a COARSE asleep/awake split when
    /// the short / low-signal window gives it nothing to stage (or its gates strip the sleep). The
    /// fallback keeps a nap the classifier can't stage; NapDetection's own gates remain the authority
    /// on whether this block is a nap at all. Staging refines the stage breakdown and MAY shift the
    /// asleep-vs-awake split (so credited minutes can differ from the coarse path), but never removes
    /// the nap or its boundaries.
    private static func napSegments(from records: [BulkRecord],
                                    period: ActivityPeriod,
                                    epoch: Int) -> [SleepSegment] {
        let window = DateInterval(start: period.start, end: period.end)
        let inWindow = records.filter {
            let t = $0.date(epoch: epoch)
            return t >= period.start && t <= period.end
        }

        // Try the SAME classifier the night uses. If it yields real Deep/Light/REM, keep a
        // full-window inBed envelope + the staged sub-segments (clipped to the nap).
        let staged = BulkSleep.stagedSegments(from: inWindow, within: window, epoch: epoch)
        let hasStagedSleep = staged.contains {
            $0.stage == .asleepCore || $0.stage == .asleepDeep || $0.stage == .asleepREM
        }
        if hasStagedSleep {
            var out: [SleepSegment] = [SleepSegment(start: period.start, end: period.end, stage: .inBed)]
            for seg in staged where seg.stage != .inBed {
                let s = max(seg.start, period.start), e = min(seg.end, period.end)
                if e > s { out.append(SleepSegment(start: s, end: e, stage: seg.stage)) }
            }
            return out.sorted { $0.start < $1.start }
        }

        // Coarse fallback: inBed envelope + the motion-detected asleep/awake sub-blocks.
        let timeline = BulkSleep.motionTimeline(from: inWindow, epoch: epoch)
        let periods = ActivityPeriod.detectFromMotion(timeline)
        var segs = [SleepSegment(start: period.start, end: period.end, stage: .inBed)]
        for p in periods where p.start < period.end && p.end > period.start {
            let s = max(p.start, period.start), e = min(p.end, period.end)
            if e <= s { continue }
            segs.append(SleepSegment(start: s, end: e,
                                     stage: p.activity == .sleep ? .asleepCore : .awake))
        }
        // No interior detection (e.g. a short uniform nap) → treat the whole window as asleep.
        if segs.count == 1 {
            segs.append(SleepSegment(start: period.start, end: period.end, stage: .asleepCore))
        }
        return segs
    }
}
