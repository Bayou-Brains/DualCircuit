import XCTest
@testable import ZeppKit

/// Strap nights write a Movement strip from per-minute intensity and steps,
/// not from the 0x48 hypnogram.
final class HelioMovementTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

    private let still = 0
    private let light = 1
    private let active = 2

    private func minute(at m: Double, intensity: UInt8, steps: UInt8 = 0, kind: UInt8 = 0x78) -> ZeppActivityMinute {
        ZeppActivityMinute(
            time: at(m), kind: kind, intensity: intensity, steps: steps,
            rawHeartRate: 55, unknown4: 0, sleep: 0, deepSleep: 0, rem: 0
        )
    }

    private func levels(_ minutes: [ZeppActivityMinute]) -> [Int] {
        let window = DateInterval(start: at(0), end: at(Double(minutes.count + 1)))
        return HelioMovement.levels(minutes: minutes, in: window)
    }

    func testStillMinutesStayStill() {
        let mins = (0..<10).map { minute(at: Double($0), intensity: 0, steps: 0) }
        XCTAssertEqual(levels(mins), Array(repeating: still, count: 10))
    }

    func testWalkingStepsAreActive() {
        let mins = [minute(at: 0, intensity: 0, steps: 0),
                    minute(at: 1, intensity: 2, steps: 12),
                    minute(at: 2, intensity: 0, steps: 0)]
        XCTAssertEqual(levels(mins), [still, active, still])
    }

    func testAHeldPostureShiftIsLightNotStill() {
        // All-zero floor, then a constant mid intensity held for several minutes,
        // plus a couple of larger spikes so the 80th-percentile Active cut sits above the hold.
        var mins = (0..<8).map { minute(at: Double($0), intensity: 0) }
        mins += (8..<16).map { minute(at: Double($0), intensity: 20) }
        mins += (16..<22).map { minute(at: Double($0), intensity: 80) }
        let out = levels(mins)
        XCTAssertTrue(out[0..<8].allSatisfy { $0 == still })
        XCTAssertTrue(out[8..<16].allSatisfy { $0 == light },
                      "a held intensity shift must show as Light, not Still")
        XCTAssertTrue(out[16...].allSatisfy { $0 == active })
    }
}
