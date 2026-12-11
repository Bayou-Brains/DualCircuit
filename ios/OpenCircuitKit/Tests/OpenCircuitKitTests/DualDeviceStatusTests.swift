import XCTest
@testable import OpenCircuitKit

final class DualDeviceStatusTests: XCTestCase {
    private typealias F = DeviceOwnershipLog.Family
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
    private let both: Set<F> = [.ringConn, .zeppOS]

    // MARK: Sync target

    func testBothSyncsStrapThenRing() {
        XCTAssertEqual(DualSyncTarget.both.families(configured: both), [.zeppOS, .ringConn])
    }

    func testSingleDeviceTargets() {
        XCTAssertEqual(DualSyncTarget.ring.families(configured: both), [.ringConn])
        XCTAssertEqual(DualSyncTarget.strap.families(configured: both), [.zeppOS])
    }

    func testUnconfiguredDeviceIsNeverVisited() {
        XCTAssertEqual(DualSyncTarget.both.families(configured: [.ringConn]), [.ringConn])
        XCTAssertEqual(DualSyncTarget.strap.families(configured: [.ringConn]), [])
        XCTAssertEqual(DualSyncTarget.both.families(configured: []), [])
    }

    func testAPickWhoseDeviceIsMissingFallsBackToBoth() {
        XCTAssertEqual(DualSyncTarget.strap.effective(configured: [.ringConn]), .both)
        XCTAssertEqual(DualSyncTarget.ring.effective(configured: [.zeppOS]), .both)
        XCTAssertEqual(DualSyncTarget.ring.effective(configured: both), .ring)
        XCTAssertEqual(DualSyncTarget.both.effective(configured: both), .both)
    }

    func testOneDeviceOffersNoChoice() {
        XCTAssertEqual(DualSyncTarget.offered(configured: both), [.both, .ring, .strap])
        XCTAssertEqual(DualSyncTarget.offered(configured: [.ringConn]), [.both])
        XCTAssertEqual(DualSyncTarget.offered(configured: []), [.both])
    }

    // MARK: Link state

    func testLinkPriority() {
        XCTAssertEqual(DeviceLinkState.resolve(paired: false, linkReady: true), .notPaired)
        XCTAssertEqual(DeviceLinkState.resolve(paired: true, keyProblem: true, linkReady: true), .keyProblem)
        XCTAssertEqual(DeviceLinkState.resolve(paired: true, bluetoothOff: true, linkReady: false), .bluetoothOff)
        XCTAssertEqual(DeviceLinkState.resolve(paired: true, linkReady: true), .connected)
        XCTAssertEqual(DeviceLinkState.resolve(paired: true, linkReady: true, syncing: true, busy: true), .syncing)
        XCTAssertEqual(DeviceLinkState.resolve(paired: true, linkReady: true, busy: true), .busy)
        XCTAssertEqual(DeviceLinkState.resolve(paired: true, connecting: true, linkReady: false), .connecting)
        XCTAssertEqual(DeviceLinkState.resolve(paired: true, linkReady: false), .disconnected)
        XCTAssertEqual(DeviceLinkState.resolve(paired: true, linkReady: false, busy: true), .busy)
    }

    func testOnlyAReachableOrReachableSoonDeviceCanSync() {
        XCTAssertTrue(DeviceLinkState.connected.canSync)
        XCTAssertTrue(DeviceLinkState.disconnected.canSync, "a sync reconnects first")
        XCTAssertFalse(DeviceLinkState.syncing.canSync)
        XCTAssertFalse(DeviceLinkState.busy.canSync)
        XCTAssertFalse(DeviceLinkState.notPaired.canSync)
        XCTAssertFalse(DeviceLinkState.keyProblem.canSync)
    }

    // MARK: Battery

    private func status(link: DeviceLinkState = .connected, live: DeviceBatteryReading? = nil, fresh: Bool = true,
                        saved: DeviceBatteryReading? = nil, sync: Date? = nil, data: Date? = nil) -> DualDeviceRow {
        DualDeviceRow.make(family: .ringConn, link: link, live: live, liveIsFresh: fresh, persisted: saved,
                          lastSync: sync, lastData: data)
    }

    func testNoReadingIsUnknownNotZero() {
        let s = status()
        XCTAssertEqual(s.battery, .unknown)
        XCTAssertNil(s.battery.percent)
    }

    func testAFreshLiveReadingOnAnUpLinkIsCurrent() {
        let s = status(live: .init(percent: 64, charging: true, readAt: at(0)),
                       saved: .init(percent: 80, charging: false, readAt: at(-600)))
        XCTAssertEqual(s.battery, .current(percent: 64, charging: true))
    }

    func testAStaleLiveReadingIsLabeledWithItsTime() {
        let s = status(live: .init(percent: 64, charging: nil, readAt: at(-30)), fresh: false)
        XCTAssertEqual(s.battery, .lastKnown(percent: 64, charging: nil, readAt: at(-30)))
    }

    func testADisconnectedDeviceShowsTheRememberedValueWithItsTime() {
        let saved = DeviceBatteryReading(percent: 41, charging: false, readAt: at(-300))
        let s = status(link: .disconnected, saved: saved)
        XCTAssertEqual(s.battery, .lastKnown(percent: 41, charging: false, readAt: at(-300)))
    }

    func testALiveValueOnADownLinkIsNotCalledCurrent() {
        let s = status(link: .disconnected, live: .init(percent: 50, charging: false, readAt: at(-5)))
        XCTAssertEqual(s.battery, .lastKnown(percent: 50, charging: false, readAt: at(-5)))
    }

    func testTheNewestRememberedValueWins() {
        let s = status(link: .disconnected,
                       live: .init(percent: 30, charging: false, readAt: at(-10)),
                       saved: .init(percent: 90, charging: false, readAt: at(-1000)))
        XCTAssertEqual(s.battery.percent, 30)
    }

    func testAnOutOfRangeReadingIsNeverShown() {
        XCTAssertEqual(status(live: .init(percent: 255, charging: nil, readAt: at(0))).battery, .unknown)
        XCTAssertEqual(status(saved: .init(percent: -1, charging: nil, readAt: at(0))).battery, .unknown)
        // A bad live value does not hide a good remembered one.
        let s = status(link: .disconnected, live: .init(percent: 200, charging: nil, readAt: at(0)),
                       saved: .init(percent: 55, charging: nil, readAt: at(-60)))
        XCTAssertEqual(s.battery, .lastKnown(percent: 55, charging: nil, readAt: at(-60)))
    }

    // MARK: Last sync / last updated

    func testLastUpdatedIsNeverEarlierThanLastSync() {
        XCTAssertEqual(status(sync: at(-5), data: at(-60)).lastUpdated, at(-5))
        XCTAssertEqual(status(sync: at(-60), data: at(-5)).lastUpdated, at(-5))
        XCTAssertEqual(status(sync: at(-60)).lastSync, at(-60))
    }

    func testNothingReceivedIsNil() {
        let s = status()
        XCTAssertNil(s.lastSync)
        XCTAssertNil(s.lastUpdated)
    }
}
