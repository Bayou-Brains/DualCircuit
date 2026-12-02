import XCTest
@testable import OpenCircuitKit

final class AutoSyncPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testStartsWhenStaleAndAwake() {
        XCTAssertEqual(AutoSyncPolicy.verdict(now: now, lastSync: now.addingTimeInterval(-301), busy: false, hasDevice: true), .start)
        XCTAssertEqual(AutoSyncPolicy.verdict(now: now, lastSync: nil, busy: false, hasDevice: true), .start)
    }

    func testCooldownIsFiveMinutes() {
        XCTAssertEqual(AutoSyncPolicy.cooldown, 300)
        XCTAssertEqual(AutoSyncPolicy.verdict(now: now, lastSync: now.addingTimeInterval(-299), busy: false, hasDevice: true), .recentlySynced)
        XCTAssertEqual(AutoSyncPolicy.verdict(now: now, lastSync: now.addingTimeInterval(-300), busy: false, hasDevice: true), .start)
    }

    func testAFutureLastSyncDoesNotBlockForever() {
        // A clock change can leave a "last sync" in the future; it must not suppress auto-sync.
        XCTAssertEqual(AutoSyncPolicy.verdict(now: now, lastSync: now.addingTimeInterval(3600), busy: false, hasDevice: true), .start)
    }

    func testBusyAndNoDeviceNeverStartAnOverlappingSync() {
        XCTAssertEqual(AutoSyncPolicy.verdict(now: now, lastSync: nil, busy: true, hasDevice: true), .busy)
        XCTAssertEqual(AutoSyncPolicy.verdict(now: now, lastSync: nil, busy: false, hasDevice: false), .noDevice)
        XCTAssertEqual(AutoSyncPolicy.verdict(now: now, lastSync: nil, busy: true, hasDevice: false), .noDevice)
    }

    /// The bug behind "I have to tap Sync": the clock floor alone (evening / lie-in) no longer holds an
    /// app-open sync — only the floor AND the sleep window together (the middle of the night).
    func testAppOpenIsHeldOnlyMidNight() {
        XCTAssertTrue(AutoSyncPolicy.appOpenMayDrain(inSleepWindow: false, clockQuiet: true))   // 21:30, still up
        XCTAssertTrue(AutoSyncPolicy.appOpenMayDrain(inSleepWindow: true, clockQuiet: false))
        XCTAssertTrue(AutoSyncPolicy.appOpenMayDrain(inSleepWindow: false, clockQuiet: false))
        XCTAssertFalse(AutoSyncPolicy.appOpenMayDrain(inSleepWindow: true, clockQuiet: true))   // 03:00
        XCTAssertEqual(AutoSyncPolicy.verdict(now: now, lastSync: nil, busy: false, hasDevice: true,
                                              inSleepWindow: true, clockQuiet: true), .heldOvernight)
        XCTAssertEqual(AutoSyncPolicy.verdict(now: now, lastSync: nil, busy: false, hasDevice: true,
                                              inSleepWindow: false, clockQuiet: true), .start)
    }

    func testAutomaticBackgroundGateIsUnchanged() {
        // Background / cadence drains keep the upstream overnight-quiet protection.
        XCTAssertFalse(HistoryDrainCadence.shouldDrain(.automatic, inSleepWindow: false, clockQuiet: true, isDue: true))
        XCTAssertTrue(HistoryDrainCadence.shouldDrain(.manual, inSleepWindow: true, clockQuiet: true, isDue: false))
    }
}
