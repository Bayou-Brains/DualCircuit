import XCTest
@testable import OpenCircuitKit

// DualCircuit: Weighted Average blending and the Compare statistics. Synthetic values.
final class DualBlendTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_789_862_400)   // bucket-aligned
    private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

    private struct Row: Equatable {
        let family: DeviceOwnershipLog.Family
        let start: Date
        let value: Double
    }

    private func combine(_ rows: [Row], _ metric: DualMetric, _ blend: DualBlend?) -> [Row] {
        DualBlender.combine(rows, metric: metric, blend: blend, family: { $0.family }, start: { $0.start },
                            value: { $0.value }, rebuild: { Row(family: $0.family, start: $0.start, value: $1) })
    }

    // MARK: Settings

    func testDefaultsAndCarriers() {
        let blend = DualBlend()
        XCTAssertEqual(blend.strapShare(.heartRate), 0.7)
        XCTAssertEqual(blend.strapShare(.steps), 0.7)
        XCTAssertEqual(blend.strapShare(.hrv), 0.3)
        XCTAssertEqual(blend.strapShare(.spo2), 0.3)
        XCTAssertEqual(blend.strapShare(.skinTemperature), 0.3)
        XCTAssertNil(blend.strapShare(.sleep), "sleep stages are never averaged")
        XCTAssertNil(blend.strapShare(.activeEnergy))
        XCTAssertEqual(blend.carrier(.heartRate), .zeppOS)
        XCTAssertEqual(blend.carrier(.spo2), .ringConn)
        XCTAssertEqual(DualBlend.even.carrier(.heartRate), .zeppOS, "a 50/50 tie goes to the priority device")
        XCTAssertEqual(DualBlend.even.carrier(.hrv), .ringConn)
        XCTAssertEqual(DualBlend(strapShares: [.heartRate: 1.7]).strapShare(.heartRate), 1, "clamped")
    }

    // MARK: Both devices present

    func testHeartRateBothPresentIsTheWeightedMix() {
        let rows = [Row(family: .zeppOS, start: at(1), value: 80), Row(family: .ringConn, start: at(2), value: 70)]
        let out = combine(rows, .heartRate, DualBlend())
        XCTAssertEqual(out.count, 1, "one row per window: never both")
        XCTAssertEqual(out[0].family, .zeppOS)
        XCTAssertEqual(out[0].value, 0.7 * 80 + 0.3 * 70, accuracy: 1e-9)
    }

    func testSpO2BothPresentIsCarriedByTheRing() {
        let rows = [Row(family: .ringConn, start: at(0), value: 96), Row(family: .zeppOS, start: at(10), value: 94),
                    Row(family: .zeppOS, start: at(20), value: 92)]
        let out = combine(rows, .spo2, DualBlend())
        XCTAssertEqual(out.map(\.family), [.ringConn])
        XCTAssertEqual(out[0].value, 0.7 * 96 + 0.3 * 93, accuracy: 1e-9, "the strap's window mean is mixed in")
    }

    func testStepsBothPresentScaleTheCarrierToTheMixedTotal() {
        let rows = [Row(family: .zeppOS, start: at(1), value: 60), Row(family: .zeppOS, start: at(2), value: 40),
                    Row(family: .ringConn, start: at(5), value: 200)]
        let out = combine(rows, .steps, DualBlend())
        XCTAssertEqual(out.map(\.family), [.zeppOS, .zeppOS])
        XCTAssertEqual(out.map(\.value).reduce(0, +), 0.7 * 100 + 0.3 * 200, accuracy: 1e-9, "never summed: 130")
    }

    // MARK: Gap fill (single device)

    func testASingleDeviceWindowCountsOneHundredPercent() {
        let rows = [Row(family: .ringConn, start: at(1), value: 64), Row(family: .zeppOS, start: at(11), value: 90),
                    Row(family: .ringConn, start: at(21), value: 66)]
        let out = combine(rows, .heartRate, DualBlend())
        XCTAssertEqual(out, rows, "no overlap: every reading kept, values untouched")
    }

    // MARK: Edge weights

    func testOneHundredPercentStrapIsTheStrapAlone() {
        let rows = [Row(family: .zeppOS, start: at(1), value: 80), Row(family: .ringConn, start: at(2), value: 70)]
        let out = combine(rows, .heartRate, DualBlend(strapShares: [.heartRate: 1]))
        XCTAssertEqual(out, [rows[0]])
    }

    func testZeroPercentStrapIsTheRingAlone() {
        let rows = [Row(family: .zeppOS, start: at(1), value: 80), Row(family: .ringConn, start: at(2), value: 70)]
        let out = combine(rows, .heartRate, DualBlend(strapShares: [.heartRate: 0]))
        XCTAssertEqual(out, [rows[1]], "the ring carries the window and keeps its own value")
        let gap = [Row(family: .zeppOS, start: at(31), value: 88)]
        XCTAssertEqual(combine(gap, .heartRate, DualBlend(strapShares: [.heartRate: 0])), gap,
                       "a 0 % device still fills a window the other missed")
    }

    func testPriorityModeIsUnchanged() {
        let rows = [Row(family: .zeppOS, start: at(1), value: 80), Row(family: .ringConn, start: at(2), value: 70)]
        XCTAssertEqual(combine(rows, .heartRate, nil), [rows[0]])
        XCTAssertEqual(combine(rows, .sleep, DualBlend()), [rows[0]], "non-blendable metrics keep priority")
    }

    // MARK: Health writes

    func testMixWritableMixesOnlyWhereTheOtherDeviceReported() {
        let mine = [QuantitySample(kind: .heartRate, start: at(1), value: 80),
                    QuantitySample(kind: .heartRate, start: at(11), value: 90)]
        let out = DualBlender.mixWritable(mine, by: .zeppOS, metric: .heartRate, blend: DualBlend(),
                                          others: [(start: at(3), value: 60), (start: at(4), value: 70)])
        XCTAssertEqual(out[0].value, 0.7 * 80 + 0.3 * 65, accuracy: 1e-9)
        XCTAssertEqual(out[1].value, 90, "gap: 100 % strap")
        XCTAssertEqual(DualBlender.mixWritable(mine, by: .zeppOS, metric: .heartRate, blend: nil,
                                               others: [(start: at(3), value: 60)]), mine)
    }

    func testTheArbiterWritesOnlyTheCarrierInSharedWindows() {
        // HR at 0 % strap: the ring carries, so the strap's row in a shared window is not written.
        let strapRows = [at(1), at(11)]
        let kept = DualDeviceArbiter.writable(strapRows, by: .zeppOS, metric: .heartRate, start: { $0 },
                                              otherStarts: [at(2)], otherWrittenThrough: nil, horizon: nil,
                                              preferred: DualMetric.heartRate.winner(blend: DualBlend(strapShares: [.heartRate: 0])))
        XCTAssertEqual(kept, [at(11)])
    }

    // MARK: Steps arithmetic

    func testStepTargetAndRescale() {
        let blend = DualBlend()
        XCTAssertEqual(DualBlender.stepTarget(ring: 200, strap: 100, blend: blend), 130)
        XCTAssertEqual(DualBlender.stepTarget(ring: 0, strap: 100, blend: blend), 100)
        XCTAssertEqual(DualBlender.stepTarget(ring: 200, strap: 0, blend: blend), 200)
        XCTAssertEqual(DualBlender.stepTarget(ring: 200, strap: 100, blend: DualBlend(strapShares: [.steps: 1])), 100)
        XCTAssertEqual(DualBlender.stepTarget(ring: 200, strap: 100, blend: DualBlend(strapShares: [.steps: 0])), 200)
        let scaled = DualBlender.rescale([10, 20, 30, 40], to: 130)
        XCTAssertEqual(scaled.reduce(0, +), 130)
        XCTAssertEqual(scaled, [13, 26, 39, 52])
        XCTAssertEqual(DualBlender.rescale([7, 7, 7], to: 10).reduce(0, +), 10, "whole steps, total exact")
        XCTAssertEqual(DualBlender.rescale([5, 5], to: 10), [5, 5])
    }

    // MARK: Compare statistics

    func testCoverageAndMeanOffset() {
        // Heart rate (5-min windows): ring in windows 0,1,2; strap in 1,2,3.
        let ring = [DualPoint(date: at(0), value: 60), DualPoint(date: at(5), value: 62), DualPoint(date: at(10), value: 64)]
        let strap = [DualPoint(date: at(6), value: 64), DualPoint(date: at(7), value: 66),
                     DualPoint(date: at(11), value: 63), DualPoint(date: at(16), value: 70)]
        let combined = [DualPoint(date: at(0), value: 60), DualPoint(date: at(6), value: 65),
                        DualPoint(date: at(11), value: 63), DualPoint(date: at(16), value: 70)]
        let stats = DualCompareStats.compute(ring: ring, strap: strap, combined: combined, metric: .heartRate)
        XCTAssertEqual(stats.unionWindows, 4)
        XCTAssertEqual(stats.overlapWindows, 2)
        XCTAssertEqual(stats.ringCoverage, 0.75)
        XCTAssertEqual(stats.strapCoverage, 0.75)
        XCTAssertEqual(stats.combinedCoverage, 1, "gap-filled: no holes")
        XCTAssertEqual(stats.filledByStrap, 1)
        XCTAssertEqual(stats.filledByRing, 1)
        // Overlaps: window 1 strap mean 65 − ring 62 = 3; window 2 strap 63 − ring 64 = −1 → mean 1.
        XCTAssertEqual(stats.meanOffset ?? .nan, 1, accuracy: 1e-9)
    }

    func testCompareWithOnlyTheRing() {
        let ring = [DualPoint(date: at(0), value: 96), DualPoint(date: at(30), value: 97)]
        let stats = DualCompareStats.compute(ring: ring, strap: [], combined: ring, metric: .spo2)
        XCTAssertEqual(stats.ringCoverage, 1)
        XCTAssertEqual(stats.strapCoverage, 0)
        XCTAssertEqual(stats.combinedCoverage, 1)
        XCTAssertNil(stats.meanOffset)
        let empty = DualCompareStats.compute(ring: [], strap: [], combined: [], metric: .spo2)
        XCTAssertEqual(empty.combinedCoverage, 0)
    }

    func testStepWindowsAreSums() {
        let pts = [DualPoint(date: at(1), value: 30), DualPoint(date: at(14), value: 20), DualPoint(date: at(16), value: 5)]
        XCTAssertEqual(DualCompareStats.windows(pts, metric: .steps).map(\.value), [50, 5])
        XCTAssertEqual(DualCompareStats.windows(pts, metric: .heartRate).count, 3)
    }

    // MARK: Composed into the ownership log

    func testCombineOwnedUsesTheConfigsBlend() {
        var log = DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast)])
        log.dual = DualDeviceConfig(since: at(-60), blend: DualBlend())
        let strap = SyncDeviceID.timeline(for: .zeppOS(model: ""), identityID: "blend-test")
        let rows: [(SyncDeviceID, QuantitySample)] = [
            (strap, QuantitySample(kind: .heartRate, start: at(1), value: 80)),
            (.ringConn, QuantitySample(kind: .heartRate, start: at(2), value: 70)),
            (.ringConn, QuantitySample(kind: .heartRate, start: at(-120), value: 50)),   // before Dual: classic owner
        ]
        let out = log.combineOwned(rows, metric: .heartRate, timeline: { $0.0 }, start: { $0.1.start },
                                   value: { $0.1.value },
                                   rebuild: { ($0.0, QuantitySample(kind: $0.1.kind, start: $0.1.start, end: $0.1.end, value: $1)) })
        XCTAssertEqual(out.map(\.1.value), [50, 0.7 * 80 + 0.3 * 70])
        log.dual?.blend = nil
        let priority = log.combineOwned(rows, metric: .heartRate, timeline: { $0.0 }, start: { $0.1.start },
                                        value: { $0.1.value }, rebuild: { r, _ in r })
        XCTAssertEqual(priority.map(\.1.value), [50, 80])
    }
}
