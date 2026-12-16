import XCTest
@testable import OpenCircuitKit

final class HeartRateRangeTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func s(_ seconds: TimeInterval, _ bpm: Double) -> HeartRateRange.Sample {
        HeartRateRange.Sample(time: t0.addingTimeInterval(seconds), bpm: bpm)
    }

    // MARK: Time above

    func testAPairWhollyAboveCountsItsWholeSpan() {
        XCTAssertEqual(HeartRateRange.secondsAbove(s(0, 160), s(60, 170), threshold: 150), 60, accuracy: 1e-9)
    }

    func testAPairWhollyBelowCountsNothing() {
        XCTAssertEqual(HeartRateRange.secondsAbove(s(0, 120), s(60, 140), threshold: 150), 0)
    }

    func testExactlyOnTheLineIsNotAbove() {
        XCTAssertEqual(HeartRateRange.secondsAbove(s(0, 150), s(60, 150), threshold: 150), 0)
    }

    func testARisingCrossingCountsOnlyThePartPastTheLine() {
        // 140 → 160 over 60 s crosses 150 halfway: 30 s above.
        XCTAssertEqual(HeartRateRange.secondsAbove(s(0, 140), s(60, 160), threshold: 150), 30, accuracy: 1e-9)
    }

    func testAFallingCrossingCountsOnlyThePartBeforeTheLine() {
        // 170 → 140 over 60 s reaches 150 two thirds of the way: 40 s above.
        XCTAssertEqual(HeartRateRange.secondsAbove(s(0, 170), s(60, 140), threshold: 150), 40, accuracy: 1e-9)
    }

    func testAGapLongerThanTheCapCountsNothingEvenWhenBothEndsAreAbove() {
        XCTAssertEqual(HeartRateRange.secondsAbove(s(0, 170), s(3600, 175), threshold: 150, maxGap: 360), 0)
    }

    func testAGapExactlyAtTheCapIsStillCounted() {
        XCTAssertEqual(HeartRateRange.secondsAbove(s(0, 170), s(360, 175), threshold: 150, maxGap: 360), 360,
                       accuracy: 1e-9)
    }

    func testStatsAddUpPairsAndSkipTheGap() {
        // 0–60 above (60 s), 60–120 crossing down at 150 halfway (30 s), then a 30-minute hole with both
        // ends above (0 s), then 1920–1980 above (60 s).
        let samples = HeartRateRange.merged([s(0, 160), s(60, 170), s(120, 130), s(1920, 165), s(1980, 168)])
        let stats = HeartRateRange.stats(samples, threshold: 150, maxGap: 360)
        XCTAssertEqual(stats.timeAbove, 60 + 30 + 0 + 60, accuracy: 1e-9)
        XCTAssertEqual(stats.coveredTime, 60 + 60 + 60, accuracy: 1e-9)
        XCTAssertEqual(stats.max, 170)
        XCTAssertEqual(stats.min, 130)
        XCTAssertEqual(stats.average!, (160 + 170 + 130 + 165 + 168) / 5.0, accuracy: 1e-9)
        XCTAssertEqual(stats.sampleCount, 5)
        XCTAssertEqual(stats.peakTime, t0.addingTimeInterval(60))
    }

    func testAThresholdChangeMovesTheTotal() {
        let samples = HeartRateRange.merged([s(0, 140), s(60, 160), s(120, 160)])
        XCTAssertEqual(HeartRateRange.stats(samples, threshold: 150).timeAbove, 30 + 60, accuracy: 1e-9)
        XCTAssertEqual(HeartRateRange.stats(samples, threshold: 130).timeAbove, 120, accuracy: 1e-9)
        XCTAssertEqual(HeartRateRange.stats(samples, threshold: 170).timeAbove, 0)
    }

    func testEmptyAndSingleSampleRangesHaveNoTimeAbove() {
        XCTAssertEqual(HeartRateRange.stats([]), .empty)
        let one = HeartRateRange.stats([s(0, 180)])
        XCTAssertEqual(one.timeAbove, 0)
        XCTAssertEqual(one.max, 180)
        XCTAssertNil(one.fractionAbove)
    }

    // MARK: Merging

    func testMergeSortsDropsNoiseClipsAndAveragesTheSameSecond() {
        let range = DateInterval(start: t0, end: t0.addingTimeInterval(120))
        let merged = HeartRateRange.merged([s(60, 150), s(0, 100), s(0.4, 110), s(30, 8), s(30, 300), s(500, 120), s(-10, 90)],
                                           in: range)
        XCTAssertEqual(merged, [s(0, 105), s(60, 150)])
    }

    // MARK: Runs for drawing

    func testRunsSplitAtEachCrossingAndShareTheCrossingPoint() {
        let runs = HeartRateRange.runs([s(0, 140), s(60, 160), s(120, 140)], threshold: 150, maxGap: 360)
        XCTAssertEqual(runs.map(\.above), [false, true, false])
        XCTAssertEqual(runs[0].points, [s(0, 140), s(30, 150)])
        XCTAssertEqual(runs[1].points, [s(30, 150), s(60, 160), s(90, 150)])
        XCTAssertEqual(runs[2].points, [s(90, 150), s(120, 140)])
    }

    func testRunsBreakAtALongGapWithoutJoiningAcrossIt() {
        let runs = HeartRateRange.runs([s(0, 160), s(60, 165), s(4000, 170), s(4060, 172)], threshold: 150, maxGap: 360)
        XCTAssertEqual(runs.count, 2)
        XCTAssertTrue(runs.allSatisfy(\.above))
        XCTAssertEqual(runs[0].points.last, s(60, 165))
        XCTAssertEqual(runs[1].points.first, s(4000, 170))
    }

    func testRunsAcrossAGapThatAlsoChangesSideAddNoCrossing() {
        let runs = HeartRateRange.runs([s(0, 120), s(4000, 170)], threshold: 150, maxGap: 360)
        XCTAssertEqual(runs.map(\.above), [false, true])
        XCTAssertEqual(runs.map(\.points.count), [1, 1])
    }

    // MARK: Windows and axis

    func testTheActivityWindowIsAnHourEitherSideOfATwoHourGame() {
        let start = t0
        let w = HeartRateRange.activityWindow(start: start, length: 2 * 3600, before: 3600, after: 3600)
        XCTAssertEqual(w.start, start.addingTimeInterval(-3600))
        XCTAssertEqual(w.end, start.addingTimeInterval(3 * 3600))
        XCTAssertEqual(w.duration, 4 * 3600)
    }

    func testTheAxisStepGrowsWithTheRange() {
        XCTAssertEqual(HeartRateRange.axisStrideMinutes(for: 3600), 10)
        XCTAssertEqual(HeartRateRange.axisStrideMinutes(for: 2 * 3600), 15)
        XCTAssertEqual(HeartRateRange.axisStrideMinutes(for: 4 * 3600), 30)
        XCTAssertEqual(HeartRateRange.axisStrideMinutes(for: 8 * 3600), 60)
        XCTAssertEqual(HeartRateRange.axisStrideMinutes(for: 12 * 3600), 120)
        XCTAssertEqual(HeartRateRange.axisStrideMinutes(for: 24 * 3600), 180)
    }
}
