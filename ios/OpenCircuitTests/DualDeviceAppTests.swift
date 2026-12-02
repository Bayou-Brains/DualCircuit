import SwiftData
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// DualCircuit: Dual-Device Mode end to end through the store. The pure rules are tested in
// OpenCircuitKitTests/DualDeviceTests; these check the store seams use them. Every reading is synthetic.

private let dMidnight: TimeInterval = 1_789_862_400          // 2026-09-20T00:00:00Z (bucket-aligned)
private func dAt(_ hours: Double) -> Date { Date(timeIntervalSince1970: dMidnight + hours * 3600) }
private let dStrap = SyncDeviceID.timeline(for: .zeppOS(model: ""), identityID: "dual-test-strap")

@MainActor
final class DualDeviceAppTests: XCTestCase {
    private let ownership = OwnershipOverride()
    private var containers: [ModelContainer] = []
    private let suite = "test.DualDeviceAppTests"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
        UserDefaults.standard.removeObject(forKey: DualDeviceMode.stepLedgerKey)
        UserDefaults.standard.removeObject(forKey: DualDeviceMode.stepRawKey)
    }

    override func tearDown() {
        ownership.restore()
        containers.removeAll()
        UserDefaults().removePersistentDomain(forName: suite)
        UserDefaults.standard.removeObject(forKey: DualDeviceMode.stepLedgerKey)
        UserDefaults.standard.removeObject(forKey: DualDeviceMode.stepRawKey)
        defaults = nil
        super.tearDown()
    }

    private func makeStore() throws -> LocalStore {
        let container = try ModelContainer(
            for: StoredSample.self, StoredCursor.self, StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(container)
        return LocalStore(container.mainContext)
    }

    /// Dual mode on since the day before, both devices set up and synced at noon (unless overridden).
    private func installDual(lastSync: [DeviceOwnershipLog.Family: Date]? = nil,
                             configured: Set<DeviceOwnershipLog.Family> = [.ringConn, .zeppOS],
                             blend: DualBlend? = nil) {
        var log = DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast)])
        let synced = lastSync ?? [.ringConn: dAt(12), .zeppOS: dAt(12)]
        log.dual = DualDeviceConfig(since: dAt(-24), lastSync: synced, configured: configured, now: dAt(12), blend: blend)
        ownership.install(log)
    }

    private func series(_ kind: MetricKind, from: Double, to: Double, everyMinutes: Double,
                        value: Double) -> [QuantitySample] {
        let step = everyMinutes * 60
        let lo = dAt(from).timeIntervalSince1970
        let hi = dAt(to).timeIntervalSince1970
        return stride(from: lo, to: hi, by: step).map {
            let t = Date(timeIntervalSince1970: $0)
            return QuantitySample(kind: kind, start: t, end: t, value: value)
        }
    }

    private func isStrap(_ sample: QuantitySample) -> Bool { sample.value == 70 || sample.value == 97 }

    // MARK: Mode switch

    func testDualModeIsOffByDefaultAndTurningItOnStartsDualTimeNow() {
        XCTAssertFalse(DualDeviceMode.isEnabled(defaults))
        XCTAssertNil(DualDeviceMode.config(now: dAt(1), defaults: defaults, configured: [.ringConn]))

        DualDeviceMode.setEnabled(true, now: dAt(0), defaults: defaults)
        DualDeviceMode.recordSync(.ringConn, at: dAt(0.5), defaults: defaults)
        let config = DualDeviceMode.config(now: dAt(1), defaults: defaults, configured: [.ringConn])
        XCTAssertEqual(config?.since, dAt(0))
        XCTAssertEqual(config?.lastSync[.ringConn], dAt(0.5))
        XCTAssertTrue(DualDeviceMode.drivesRing(defaults))
        XCTAssertTrue(DualDeviceMode.drivesStrap(defaults), "dual mode drives the strap too")

        DualDeviceMode.setEnabled(false, now: dAt(2), defaults: defaults)
        XCTAssertNil(DualDeviceMode.config(now: dAt(3), defaults: defaults, configured: [.ringConn]))
    }

    // MARK: Read path (what the app shows)

    func testHeartRateGapFillsAndPrefersTheStrapWhereBothRecorded() throws {
        installDual()
        let store = try makeStore()
        _ = try store.ingest(series(.heartRate, from: 0, to: 1, everyMinutes: 10, value: 60), device: .ringConn)
        _ = try store.ingest(series(.heartRate, from: 0, to: 0.25, everyMinutes: 1, value: 70), device: dStrap)

        let owned = try store.ownedSamples(kind: .heartRate, from: .distantPast, to: .distantFuture)
        XCTAssertEqual(owned.filter(isStrap).count, 15, "the strap's quarter hour, all of it")
        XCTAssertEqual(owned.filter { !isStrap($0) }.count, 4, "the ring fills 0:20-0:50 where the strap had nothing")
        XCTAssertFalse(owned.contains { !isStrap($0) && $0.start < dAt(0.25) }, "never both devices in one window")
    }

    func testSpO2PrefersTheRingAndFillsFromTheStrap() throws {
        installDual()
        let store = try makeStore()
        _ = try store.ingest(series(.spo2, from: 0, to: 1, everyMinutes: 30, value: 96), device: .ringConn)
        _ = try store.ingest([QuantitySample(kind: .spo2, start: dAt(0.1), end: dAt(0.1), value: 97),
                              QuantitySample(kind: .spo2, start: dAt(1.2), end: dAt(1.2), value: 97)], device: dStrap)

        let owned = try store.ownedSamples(kind: .spo2, from: .distantPast, to: .distantFuture)
        XCTAssertEqual(owned.map(\.start), [dAt(0), dAt(0.5), dAt(1.2)])
        XCTAssertEqual(owned.filter(isStrap).map(\.start), [dAt(1.2)], "the strap only fills the ring's gap")
    }

    // MARK: Apple Health (no double counting)

    func testHealthGetsOneDevicePerWindowAndTheUnionCoversBoth() throws {
        installDual()
        let store = try makeStore()
        _ = try store.ingest(series(.heartRate, from: 0, to: 1, everyMinutes: 10, value: 60), device: .ringConn)
        _ = try store.ingest(series(.heartRate, from: 0, to: 0.25, everyMinutes: 1, value: 70), device: dStrap)

        let ring = try store.pendingHealthSamples(device: .ringConn, kinds: [.heartRate])
        let strap = try store.pendingHealthSamples(device: dStrap, kinds: [.heartRate])
        XCTAssertEqual(strap.count, 15)
        let expected = [1200.0, 1800, 2400, 3000].map { Date(timeIntervalSince1970: dMidnight + $0) }
        XCTAssertEqual(ring.map(\.start), expected)
        let ringBuckets = Set(ring.map { DualMetric.heartRate.bucketIndex($0.start) })
        let strapBuckets = Set(strap.map { DualMetric.heartRate.bucketIndex($0.start) })
        XCTAssertTrue(ringBuckets.isDisjoint(with: strapBuckets))
    }

    func testRingHealthWritesWaitForTheStrapToSyncPastThemUnlessTheStrapIsAbsent() throws {
        installDual(lastSync: [.ringConn: dAt(12), .zeppOS: dAt(10.5)])
        let store = try makeStore()
        _ = try store.ingest(series(.heartRate, from: 10, to: 11, everyMinutes: 10, value: 60), device: .ringConn)
        let held = try store.pendingHealthSamples(device: .ringConn, kinds: [.heartRate])
        XCTAssertFalse(held.isEmpty)
        XCTAssertTrue(held.allSatisfy { $0.start <= dAt(10.5) }, "the strap may still report after its last sync")

        installDual(lastSync: [.ringConn: dAt(12), .zeppOS: dAt(2)])
        XCTAssertEqual(try store.pendingHealthSamples(device: .ringConn, kinds: [.heartRate]).count, 6,
                       "a strap silent for over 4 h never holds the ring back")

        installDual(lastSync: [.ringConn: dAt(12)], configured: [.ringConn])
        XCTAssertEqual(try store.pendingHealthSamples(device: .ringConn, kinds: [.heartRate]).count, 6,
                       "ring-only today (strap not set up yet) works as before")
    }

    // MARK: Steps

    func testStepsUseOneDevicePerBucketAndAreNeverSummed() throws {
        installDual()
        let store = try makeStore()
        try store.addDailySteps(300, day: dAt(0.2), windowStart: dAt(0.1))   // ring, 0:00-0:15 bucket
        try store.addDailySteps(50, day: dAt(0.4), windowStart: dAt(0.3))    // ring, 0:15-0:30 bucket
        let strapMinutes = (5..<15).map { minute -> QuantitySample in
            let t = dAt(Double(minute) / 60)
            return QuantitySample(kind: .steps, start: t, end: t.addingTimeInterval(60), value: 20)
        }
        _ = try store.ingestHelioStepMinutes(strapMinutes, device: dStrap)
        try store.addDailySteps(100, day: dAt(0.22), windowStart: dAt(0.2))  // ring again, strap's bucket

        let day = Calendar.current.startOfDay(for: dAt(0.1))
        let daily = try store.context.fetch(FetchDescriptor<StoredDaily>()).first { $0.day == day }
        XCTAssertEqual(daily?.steps, 250, "strap 200 replaces the ring's 300 in its bucket; the ring's 50 fills the next")
        XCTAssertEqual(try store.pendingStepSamples().map(\.delta).reduce(0, +), 250)
    }

    func testStepRowsWaitUntilBothDevicesSyncedPastThem() throws {
        installDual(lastSync: [.ringConn: dAt(12), .zeppOS: dAt(10.3)])
        let store = try makeStore()
        try store.addDailySteps(40, day: dAt(10.2), windowStart: dAt(10.1))
        try store.addDailySteps(60, day: dAt(11.2), windowStart: dAt(11.1))
        XCTAssertEqual(try store.pendingStepSamples().map(\.delta), [40], "the strap may still claim 11:00-11:15")
        installDual(lastSync: [.ringConn: dAt(12), .zeppOS: dAt(3)])
        XCTAssertEqual(try store.pendingStepSamples().map(\.delta), [40, 60], "a strap silent for over 4 h holds nothing")
    }

    // MARK: Sleep

    func testARingNightWaitsForTheStrapOnlyWhileTheStrapTakesPart() {
        installDual(lastSync: [.ringConn: dAt(12), .zeppOS: dAt(9)])
        XCTAssertTrue(LocalStore.dualAllowsRingNightWrite(end: dAt(7)))
        XCTAssertFalse(LocalStore.dualAllowsRingNightWrite(end: dAt(11)), "the strap may still bring a staged night")
        installDual(lastSync: [.ringConn: dAt(12), .zeppOS: dAt(2)])
        XCTAssertTrue(LocalStore.dualAllowsRingNightWrite(end: dAt(11)), "a strap silent for over 4 h holds nothing")
        installDual(lastSync: [.ringConn: dAt(12)], configured: [.ringConn])
        XCTAssertTrue(LocalStore.dualAllowsRingNightWrite(end: dAt(7)), "no strap yet: the ring's night goes straight in")
    }

    // MARK: Weighted Average

    func testWeightedSettingsRoundTrip() {
        XCTAssertNil(DualDeviceMode.blend(defaults), "Priority is the default")
        DualDeviceMode.setCombineMode(.weighted, defaults: defaults)
        XCTAssertEqual(DualDeviceMode.blend(defaults), DualBlend(), "defaults: HR/steps 70 % strap, HRV/SpO2/temp 70 % ring")
        DualDeviceMode.setStrapPercent(25, for: .heartRate, defaults: defaults)
        XCTAssertEqual(DualDeviceMode.blend(defaults)?.strapShare(.heartRate), 0.25)
        DualDeviceMode.resetWeights(even: true, defaults: defaults)
        XCTAssertEqual(DualDeviceMode.blend(defaults), DualBlend.even)
        DualDeviceMode.setEnabled(true, now: dAt(0), defaults: defaults)
        XCTAssertEqual(DualDeviceMode.config(now: dAt(1), defaults: defaults, configured: [.ringConn])?.blend, DualBlend.even)
    }

    func testWeightedHeartRateIsMixedInTheAppAndInHealthOnce() throws {
        installDual(blend: DualBlend())
        let store = try makeStore()
        _ = try store.ingest(series(.heartRate, from: 0, to: 1, everyMinutes: 10, value: 60), device: .ringConn)
        _ = try store.ingest(series(.heartRate, from: 0, to: 0.25, everyMinutes: 1, value: 70), device: dStrap)

        let owned = try store.ownedSamples(kind: .heartRate, from: .distantPast, to: .distantFuture)
        let shared = owned.filter { $0.start < dAt(0.25) }
        XCTAssertEqual(shared.count, 15, "one device's rows per window")
        // Windows 0:00 and 0:10 had both: 0.7 × 70 + 0.3 × 60 = 67; 0:05 only the strap: 70.
        XCTAssertEqual(shared.filter { abs($0.value - 67) < 1e-9 }.count, 10)
        XCTAssertEqual(shared.filter { $0.value == 70 }.count, 5)
        XCTAssertEqual(owned.filter { $0.start >= dAt(0.25) }.map(\.value), [60, 60, 60, 60], "ring gap-fill at 100 %")

        let strapHealth = try store.pendingHealthSamples(device: dStrap, kinds: [.heartRate])
        let ringHealth = try store.pendingHealthSamples(device: .ringConn, kinds: [.heartRate])
        XCTAssertEqual(strapHealth.map(\.value), shared.map(\.value), "Health gets the same mixed values")
        XCTAssertEqual(ringHealth.count, 4, "the ring writes only its gap windows: nothing twice")
    }

    func testWeightedStepsMixBothTotalsAndNeverSum() throws {
        installDual(blend: DualBlend())
        let store = try makeStore()
        try store.addDailySteps(300, day: dAt(0.2), windowStart: dAt(0.1))   // ring, 0:00-0:15
        try store.addDailySteps(50, day: dAt(0.4), windowStart: dAt(0.3))    // ring, 0:15-0:30 (alone)
        let strapMinutes = (5..<15).map { minute -> QuantitySample in
            let t = dAt(Double(minute) / 60)
            return QuantitySample(kind: .steps, start: t, end: t.addingTimeInterval(60), value: 20)
        }
        _ = try store.ingestHelioStepMinutes(strapMinutes, device: dStrap)
        let day = Calendar.current.startOfDay(for: dAt(0.1))
        func daily() throws -> Int? { try store.context.fetch(FetchDescriptor<StoredDaily>()).first { $0.day == day }?.steps }
        XCTAssertEqual(try daily(), 230 + 50, "0.7 × 200 + 0.3 × 300 = 230, plus the ring-only window")
        XCTAssertEqual(try store.pendingStepSamples().map(\.delta).reduce(0, +), 280)

        try store.addDailySteps(100, day: dAt(0.22), windowStart: dAt(0.2))  // the ring reports more there
        XCTAssertEqual(try daily(), 260 + 50, "0.7 × 200 + 0.3 × 400 = 260")
    }

    func testWeightedStepsAtZeroPercentStrapKeepTheRing() throws {
        installDual(blend: DualBlend(strapShares: [.steps: 0]))
        let store = try makeStore()
        try store.addDailySteps(300, day: dAt(0.2), windowStart: dAt(0.1))
        let strapMinutes = (5..<15).map { minute -> QuantitySample in
            let t = dAt(Double(minute) / 60)
            return QuantitySample(kind: .steps, start: t, end: t.addingTimeInterval(60), value: 20)
        }
        _ = try store.ingestHelioStepMinutes(strapMinutes, device: dStrap)
        XCTAssertEqual(try store.pendingStepSamples().map(\.delta), [300], "the ring alone at 0 % strap")
    }

    // MARK: Compare

    func testCompareSeriesSplitsDevicesAndReportsCoverage() throws {
        installDual()
        let store = try makeStore()
        _ = try store.ingest(series(.heartRate, from: 0, to: 1, everyMinutes: 10, value: 60), device: .ringConn)
        _ = try store.ingest(series(.heartRate, from: 0, to: 0.25, everyMinutes: 1, value: 70), device: dStrap)
        let s = store.dualCompareSeries(kind: .heartRate, from: dAt(0), to: dAt(24), scale: { $0 })
        XCTAssertEqual(s.ring.count, 6)
        XCTAssertEqual(s.strap.count, 15)
        XCTAssertEqual(s.stats.combinedCoverage, 1, "no holes in the combined stream")
        XCTAssertEqual(s.stats.overlapWindows, 2)
        XCTAssertEqual(s.stats.meanOffset ?? .nan, 10, accuracy: 1e-9)
    }

    func testCompareNightsShowBothDevicesAndWhichWasKept() throws {
        installDual()
        let store = try makeStore()
        let ring = [SleepSegment(start: dAt(-2), end: dAt(6), stage: .asleepCore)]
        let strap = [SleepSegment(start: dAt(-1.5), end: dAt(6.5), stage: .asleepDeep)]
        let saved = UserDefaults.standard.data(forKey: DualDeviceMode.nightCandidatesKey)
        defer { UserDefaults.standard.set(saved, forKey: DualDeviceMode.nightCandidatesKey) }
        UserDefaults.standard.removeObject(forKey: DualDeviceMode.nightCandidatesKey)
        DualDeviceMode.recordNightCandidate(.ringConn, segments: ring)
        DualDeviceMode.recordNightCandidate(.zeppOS, segments: strap)
        let nights = store.dualCompareNights(morningOf: dAt(0))
        XCTAssertEqual(nights.map(\.device), [.ringConn, .zeppOS])
        XCTAssertEqual(nights.map(\.segments), [ring, strap])
    }
}
