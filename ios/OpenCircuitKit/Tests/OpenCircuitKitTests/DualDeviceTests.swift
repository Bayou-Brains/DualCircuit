import XCTest
@testable import OpenCircuitKit

/// Dual-Device Mode (fork): gap-filling, overlap de-duplication and per-metric priority.
final class DualDeviceTests: XCTestCase {
    typealias Family = DeviceOwnershipLog.Family
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)   // bucket-aligned for 5/15/30 min
    private let strap = SyncDeviceID(rawValue: "zeppos:helio-1")

    private struct Row: Equatable { let family: Family; let start: Date; let value: Double }
    private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
    private func resolve(_ rows: [Row], _ metric: DualMetric) -> [Row] {
        DualDeviceArbiter.resolve(rows, metric: metric, family: \.family, start: \.start)
    }

    // MARK: Priority table

    func testPriorityTable() {
        for m in [DualMetric.heartRate, .activeEnergy, .exerciseMinutes, .steps, .sleep] {
            XCTAssertEqual(m.preferred, .zeppOS, "\(m) prefers the strap")
        }
        for m in [DualMetric.spo2, .hrv, .skinTemperature, .respiratoryRate] {
            XCTAssertEqual(m.preferred, .ringConn, "\(m) prefers the ring")
        }
        XCTAssertEqual(DualMetric(.hrvSDNN), .hrv)
        XCTAssertEqual(DualMetric(.temperature), .skinTemperature)
        XCTAssertEqual(DualMetric(.stress), .other)
    }

    // MARK: Gap-filling

    func testOnlyRingHasDataUsesRing() {
        let rows = [Row(family: .ringConn, start: at(0), value: 60), Row(family: .ringConn, start: at(6), value: 62)]
        XCTAssertEqual(resolve(rows, .heartRate), rows)
    }

    func testOnlyStrapHasDataUsesStrap() {
        let rows = [Row(family: .zeppOS, start: at(0), value: 0.97)]
        XCTAssertEqual(resolve(rows, .spo2), rows, "the ring-preferred metric still gap-fills from the strap")
    }

    func testRingOffForHockeyStrapFillsAndRingResumes() {
        // Ring 0–10 min, ring off 10–60 (strap only), both 60–65.
        let rows = [
            Row(family: .ringConn, start: at(1), value: 70),
            Row(family: .ringConn, start: at(7), value: 72),
            Row(family: .zeppOS, start: at(20), value: 150),
            Row(family: .zeppOS, start: at(40), value: 160),
            Row(family: .ringConn, start: at(61), value: 90),
            Row(family: .zeppOS, start: at(62), value: 92),
        ]
        let kept = resolve(rows, .heartRate)
        XCTAssertEqual(kept.map(\.value), [70, 72, 150, 160, 92])
    }

    // MARK: Overlap de-duplication / per-metric priority

    func testHeartRateOverlapPrefersStrapPerBucket() {
        let rows = [Row(family: .ringConn, start: at(0), value: 60), Row(family: .zeppOS, start: at(2), value: 61),
                    Row(family: .ringConn, start: at(5), value: 63)]
        // Bucket 0 (0–5 min): both → strap. Bucket 1 (5–10): ring only → ring.
        XCTAssertEqual(resolve(rows, .heartRate).map(\.value), [61, 63])
    }

    func testSpO2HRVTemperatureOverlapPreferRing() {
        for metric in [DualMetric.spo2, .hrv, .skinTemperature] {
            let rows = [Row(family: .zeppOS, start: at(1), value: 1), Row(family: .ringConn, start: at(10), value: 2),
                        Row(family: .zeppOS, start: at(31), value: 3)]
            // 0–30 min: both → ring. 30–60: strap only → strap.
            XCTAssertEqual(resolve(rows, metric).map(\.value), [2, 3], "\(metric)")
        }
    }

    func testResolvedOutputNeverHoldsBothDevicesInOneBucket() {
        var rows: [Row] = []
        for i in 0 ..< 200 {
            rows.append(Row(family: i % 3 == 0 ? .ringConn : .zeppOS, start: at(Double(i) * 1.7), value: Double(i)))
        }
        for metric in DualMetric.allCases {
            var seen: [Int64: Family] = [:]
            for row in resolve(rows, metric) {
                let b = metric.bucketIndex(row.start)
                if let f = seen[b] { XCTAssertEqual(f, row.family, "\(metric) bucket \(b) mixes devices") }
                seen[b] = row.family
            }
        }
    }

    // MARK: Health writes (`writable`)

    func testWritableDropsLosingRowsAndWaitsForTheOtherDevice() {
        let ring = [Row(family: .ringConn, start: at(1), value: 60), Row(family: .ringConn, start: at(11), value: 61),
                    Row(family: .ringConn, start: at(40), value: 62)]
        let strapStarts = [at(2)]   // the strap reported bucket 0 only
        let ok = DualDeviceArbiter.writable(ring, by: .ringConn, metric: .heartRate, start: \.start,
                                            otherStarts: strapStarts, otherWrittenThrough: nil, horizon: at(30))
        // bucket 0 → strap wins (ring dropped); 11 min kept; 40 min waits behind the horizon.
        XCTAssertEqual(ok.map(\.value), [61])
    }

    func testWritablePreferredDeviceStillYieldsToAWindowAlreadyInHealth() {
        // The ring was alone and wrote 0–5 min to Health (strap absent); the strap comes back with the
        // same window: the first write stands, so the strap's row is NOT written (no double).
        let strapRows = [Row(family: .zeppOS, start: at(1), value: 70), Row(family: .zeppOS, start: at(6), value: 71)]
        let ok = DualDeviceArbiter.writable(strapRows, by: .zeppOS, metric: .heartRate, start: \.start,
                                            otherStarts: [at(2)], otherWrittenThrough: at(4), horizon: nil)
        XCTAssertEqual(ok.map(\.value), [71])
    }

    func testWritablePreferredDeviceWinsUnwrittenContest() {
        let ringRows = [Row(family: .ringConn, start: at(3), value: 0.95)]
        let ok = DualDeviceArbiter.writable(ringRows, by: .ringConn, metric: .spo2, start: \.start,
                                            otherStarts: [at(10)], otherWrittenThrough: nil, horizon: nil)
        XCTAssertEqual(ok, ringRows, "SpO2: the ring is preferred, so its row is written")
        let strapRows = [Row(family: .zeppOS, start: at(10), value: 0.96)]
        XCTAssertTrue(DualDeviceArbiter.writable(strapRows, by: .zeppOS, metric: .spo2, start: \.start,
                                                 otherStarts: [at(3)], otherWrittenThrough: nil, horizon: nil).isEmpty)
    }

    func testBothDevicesWritingIndependentlyNeverWriteTheSameBucketTwice() {
        // Simulate: each device flushes its own rows against the other's stored rows.
        let ring = (0 ..< 24).map { Row(family: .ringConn, start: at(Double($0) * 5 + 1), value: 1) }
        let strap = (6 ..< 18).map { Row(family: .zeppOS, start: at(Double($0) * 5 + 2), value: 1) }
        for metric in [DualMetric.heartRate, .spo2] {
            let r = DualDeviceArbiter.writable(ring, by: .ringConn, metric: metric, start: \.start,
                                               otherStarts: strap.map(\.start), otherWrittenThrough: nil, horizon: nil)
            let s = DualDeviceArbiter.writable(strap, by: .zeppOS, metric: metric, start: \.start,
                                               otherStarts: ring.map(\.start), otherWrittenThrough: nil, horizon: nil)
            let rb = Set(r.map { metric.bucketIndex($0.start) }), sb = Set(s.map { metric.bucketIndex($0.start) })
            XCTAssertTrue(rb.isDisjoint(with: sb), "\(metric): a bucket reached Health from both devices")
            XCTAssertEqual(rb.union(sb), Set((ring + strap).map { metric.bucketIndex($0.start) }),
                           "\(metric): every bucket with data reaches Health once (gap-fill)")
        }
    }

    // MARK: Steps

    func testStepRuleNeverSums() {
        XCTAssertEqual(DualStepRule.verdict(incoming: .ringConn, owner: nil, ownerRowsWrittenToHealth: false), .store)
        XCTAssertEqual(DualStepRule.verdict(incoming: .zeppOS, owner: .zeppOS, ownerRowsWrittenToHealth: true), .store)
        XCTAssertEqual(DualStepRule.verdict(incoming: .ringConn, owner: .zeppOS, ownerRowsWrittenToHealth: false), .skip)
        XCTAssertEqual(DualStepRule.verdict(incoming: .zeppOS, owner: .ringConn, ownerRowsWrittenToHealth: false), .replaceOther)
        XCTAssertEqual(DualStepRule.verdict(incoming: .zeppOS, owner: .ringConn, ownerRowsWrittenToHealth: true), .skip)
    }

    // MARK: Sleep

    func testSleepPrefersStrapWithNativeStagesElseRing() {
        XCTAssertTrue(DualSleepRule.strapTakesNight(hasNativeStages: true, contendingRingNightInHealth: false, contendingRingNightEdited: false))
        XCTAssertFalse(DualSleepRule.strapTakesNight(hasNativeStages: false, contendingRingNightInHealth: false, contendingRingNightEdited: false))
        XCTAssertFalse(DualSleepRule.strapTakesNight(hasNativeStages: true, contendingRingNightInHealth: true, contendingRingNightEdited: false),
                       "a ring night already in Health stands: no second overlapping session")
        XCTAssertFalse(DualSleepRule.strapTakesNight(hasNativeStages: true, contendingRingNightInHealth: false, contendingRingNightEdited: true))
        let night = DateInterval(start: at(0), duration: 8 * 3600)
        XCTAssertEqual(DualSleepRule.owner(ofNightFrom: at(30), to: at(500), strapNights: [night]), .zeppOS)
        XCTAssertEqual(DualSleepRule.owner(ofNightFrom: at(600), to: at(900), strapNights: [night]), .ringConn)
        XCTAssertEqual(DualSleepRule.owner(ofNightFrom: at(30), to: at(500), strapNights: []), .ringConn)
    }

    // MARK: Sync plan

    func testManualSyncOrderAndAbsentDevice() {
        XCTAssertEqual(DualSyncPlan.manual(configured: [.ringConn, .zeppOS]), [.zeppOS, .ringConn])
        XCTAssertEqual(DualSyncPlan.manual(configured: [.ringConn]), [.ringConn], "ring-only before the strap arrives")
    }

    func testBackgroundSyncsLeastRecentFirstAndRespectsBudget() {
        let plan = DualSyncPlan.background(configured: [.ringConn, .zeppOS],
                                           lastSync: [.ringConn: at(50), .zeppOS: at(10)])
        XCTAssertEqual(plan, [.zeppOS, .ringConn])
        XCTAssertEqual(DualSyncPlan.background(configured: [.ringConn, .zeppOS], lastSync: [.zeppOS: at(10)]),
                       [.ringConn, .zeppOS], "never synced goes first")
        XCTAssertEqual(DualSyncPlan.background(configured: [.ringConn, .zeppOS], lastSync: [:]), [.ringConn, .zeppOS])
        XCTAssertTrue(DualSyncPlan.shouldAttemptNext(elapsed: 15, budget: 28))
        XCTAssertFalse(DualSyncPlan.shouldAttemptNext(elapsed: 20, budget: 28))
    }

    // MARK: Config / horizons

    func testParticipationAndHorizons() {
        var c = DualDeviceConfig(since: t0, lastSync: [.ringConn: at(100), .zeppOS: at(90)],
                                 configured: [.ringConn, .zeppOS], now: at(120))
        XCTAssertEqual(c.healthHorizon(for: .ringConn), at(90))
        XCTAssertEqual(c.healthHorizon(for: .zeppOS), at(100))
        XCTAssertEqual(c.stepHorizon, at(90))
        // The strap goes stale (charging for > 4 h): it never holds the ring back.
        c.now = at(90 + 5 * 60)
        XCTAssertNil(c.healthHorizon(for: .ringConn))
        XCTAssertNil(c.stepHorizon)
        // Not set up yet (before the strap arrives): ring-only behaviour.
        let ringOnly = DualDeviceConfig(since: t0, lastSync: [.ringConn: at(100)], configured: [.ringConn], now: at(101))
        XCTAssertNil(ringOnly.healthHorizon(for: .ringConn))
        XCTAssertNil(ringOnly.stepHorizon)
    }

    // MARK: The log, Dual-aware

    func testOwnershipLogWithoutDualIsUnchanged() throws {
        var log = DeviceOwnershipLog()
        XCTAssertTrue(log.isEmpty)
        XCTAssertFalse(log.owns(strap, at: at(1)))
        log.record(.zeppOS, since: at(10))
        XCTAssertTrue(log.owns(strap, at: at(11)))
        XCTAssertFalse(log.owns(.ringConn, at: at(11)))
        // `dual` is never persisted.
        var withDual = log
        withDual.dual = DualDeviceConfig(since: t0)
        let decoded = try JSONDecoder().decode(DeviceOwnershipLog.self, from: JSONEncoder().encode(withDual))
        XCTAssertEqual(decoded, log)
    }

    func testDualTimeBothDevicesKeepWhatTheyRecord() {
        var log = DeviceOwnershipLog()
        log.dual = DualDeviceConfig(since: at(60))
        XCTAssertFalse(log.isEmpty)
        XCTAssertFalse(log.owns(strap, at: at(30)), "before Dual-Device Mode: the classic rule")
        XCTAssertTrue(log.owns(strap, at: at(61)))
        XCTAssertTrue(log.owns(.ringConn, at: at(61)))
        XCTAssertTrue(log.ownsWholly(.zeppOS, from: at(70), to: at(80)))
        XCTAssertEqual(log.currentStart(of: .zeppOS), at(60))
        XCTAssertEqual(log.currentStart(of: .ringConn), .distantPast)
        XCTAssertTrue(log.isOwn(recordedBy: strap, at: at(70), by: .zeppOS))
        XCTAssertFalse(log.isOwn(recordedBy: strap, at: at(70), by: .ringConn))
        XCTAssertEqual(log.owner(ofNightFrom: at(100), to: at(500)), .ringConn)
        log.dual?.strapNights = [DateInterval(start: at(90), end: at(510))]
        XCTAssertEqual(log.owner(ofNightFrom: at(100), to: at(500)), .zeppOS)
    }

    func testResolveOwnedMixesClassicAndDualRows() {
        var log = DeviceOwnershipLog()
        log.dual = DualDeviceConfig(since: at(60))
        struct S { let id: SyncDeviceID; let start: Date; let v: Int }
        let rows = [S(id: strap, start: at(10), v: 1),          // before Dual: the ring owns it → dropped
                    S(id: .ringConn, start: at(11), v: 2),
                    S(id: .ringConn, start: at(61), v: 3),       // Dual, bucket shared with the strap → strap
                    S(id: strap, start: at(62), v: 4),
                    S(id: .ringConn, start: at(71), v: 5)]       // Dual, ring alone → ring
        let hr = log.resolveOwned(rows, metric: .heartRate, timeline: \.id, start: \.start).map(\.v)
        XCTAssertEqual(hr, [2, 4, 5])
        let spo2 = log.resolveOwned(rows, metric: .spo2, timeline: \.id, start: \.start).map(\.v)
        XCTAssertEqual(spo2, [2, 3, 5], "SpO2: the ring wins its shared 30-min bucket")
    }
}
