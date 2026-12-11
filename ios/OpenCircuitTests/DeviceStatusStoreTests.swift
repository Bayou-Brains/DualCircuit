import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// Fork (DualCircuit): the remembered per-device battery / last-updated that Today's dual-device rows
/// show after a relaunch, and the copy that labels them.
@MainActor
final class DeviceStatusStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "DeviceStatusStoreTests.\(UUID().uuidString)")
    }

    func testNothingIsInventedBeforeAReading() {
        XCTAssertNil(DeviceStatusStore.battery(.ringConn, defaults: defaults))
        XCTAssertNil(DeviceStatusStore.lastUpdated(.zeppOS, defaults: defaults))
    }

    func testABatteryReadingIsRememberedPerDevice() {
        DeviceStatusStore.recordBattery(.ringConn, percent: 64, charging: true, at: t0, defaults: defaults)
        DeviceStatusStore.recordBattery(.zeppOS, percent: 22, charging: nil, at: t0.addingTimeInterval(60), defaults: defaults)
        XCTAssertEqual(DeviceStatusStore.battery(.ringConn, defaults: defaults),
                       DeviceBatteryReading(percent: 64, charging: true, readAt: t0))
        XCTAssertEqual(DeviceStatusStore.battery(.zeppOS, defaults: defaults)?.percent, 22)
        XCTAssertNil(DeviceStatusStore.battery(.zeppOS, defaults: defaults)?.charging, "charging unknown stays unknown")
    }

    func testAnImpossiblePercentIsNeverStored() {
        DeviceStatusStore.recordBattery(.ringConn, percent: 255, charging: nil, at: t0, defaults: defaults)
        DeviceStatusStore.recordBattery(.ringConn, percent: -3, charging: nil, at: t0, defaults: defaults)
        XCTAssertNil(DeviceStatusStore.battery(.ringConn, defaults: defaults))
    }

    func testLastUpdatedIsThrottledAndNeverMovesBackwards() {
        DeviceStatusStore.recordUpdate(.ringConn, at: t0, defaults: defaults)
        DeviceStatusStore.recordUpdate(.ringConn, at: t0.addingTimeInterval(10), defaults: defaults)   // inside the spacing
        XCTAssertEqual(DeviceStatusStore.lastUpdated(.ringConn, defaults: defaults), t0)
        DeviceStatusStore.recordUpdate(.ringConn, at: t0.addingTimeInterval(120), defaults: defaults)
        XCTAssertEqual(DeviceStatusStore.lastUpdated(.ringConn, defaults: defaults), t0.addingTimeInterval(120))
        DeviceStatusStore.recordUpdate(.ringConn, at: t0, defaults: defaults)                            // older: ignored
        XCTAssertEqual(DeviceStatusStore.lastUpdated(.ringConn, defaults: defaults), t0.addingTimeInterval(120))
    }

    func testBatteryCopyNeverShowsANumberWithoutAReading() {
        XCTAssertEqual(DualDevicesCard.batteryText(.unknown), String(localized: "Battery unknown"))
        XCTAssertFalse(DualDevicesCard.batteryText(.unknown).contains("%"))
        XCTAssertEqual(DualDevicesCard.batteryText(.current(percent: 64, charging: false)), "64 %")
        XCTAssertTrue(DualDevicesCard.batteryText(.current(percent: 64, charging: true)).contains("64"))
    }

    func testARememberedBatteryIsLabeledWithItsTime() {
        let text = DualDevicesCard.batteryText(.lastKnown(percent: 41, charging: nil, readAt: t0), now: t0.addingTimeInterval(600))
        XCTAssertTrue(text.hasPrefix("41 %"))
        XCTAssertTrue(text.contains("·"), "labeled with when it was read")
    }

    func testSyncButtonNamesWhatItWillDo() {
        XCTAssertEqual(ContentView.dualSyncButtonTitle(.both), String(localized: "Sync both"))
        XCTAssertEqual(ContentView.dualSyncButtonTitle(.ring), String(localized: "Sync ring"))
        XCTAssertEqual(ContentView.dualSyncButtonTitle(.strap), String(localized: "Sync strap"))
        XCTAssertNotEqual(ContentView.dualSyncButtonTitle(.both), String(localized: "Sync from Ring"))
    }
}
