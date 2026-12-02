import XCTest
import SwiftData
import BackgroundTasks
@testable import OpenCircuit
import OpenCircuitKit

@MainActor
final class AllDataExportTests: XCTestCase {
    private var containers: [ModelContainer] = []

    private func makeStore() throws -> LocalStore {
        let container = try ModelContainer(
            for: StoredSample.self, StoredCursor.self,
            StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            StoredHeadacheEntry.self, StoredHeadacheRisk.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(container)
        return LocalStore(container.mainContext)
    }

    private func suite() -> UserDefaults {
        let name = "AllDataExportTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    // MARK: CSV

    func testSamplesCSVHasISOTimestampsSourceMetricUnitAndHealthState() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = [
            AllDataExport.SampleRow(start: t, end: t, source: "ringconn", metric: "temperature", value: 34.25,
                                    unit: "degC", health: "written"),
            AllDataExport.SampleRow(start: t, end: t.addingTimeInterval(60), source: "helio", metric: "heartRate",
                                    value: 61, unit: "count/min", health: "pending"),
        ]
        let csv = AllDataExport.samplesCSV(rows, timeZone: TimeZone(identifier: "UTC")!)
        let lines = csv.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines[0], AllDataExport.samplesHeader)
        XCTAssertEqual(lines[1], "2027-01-15T08:00:00Z,2027-01-15T08:00:00Z,ringconn,temperature,34.2500,degC,written")
        XCTAssertEqual(lines[2], "2027-01-15T08:00:00Z,2027-01-15T08:01:00Z,helio,heartRate,61,count/min,pending")
    }

    func testCSVFieldQuoting() {
        XCTAssertEqual(AllDataExport.csvField("a,b"), "\"a,b\"")
        XCTAssertEqual(AllDataExport.csvField("say \"hi\""), "\"say \"\"hi\"\"\"")
        XCTAssertEqual(AllDataExport.csvField("plain"), "plain")
    }

    func testSourceAndHealthState() {
        XCTAssertEqual(AllDataExport.source(deviceID: "ringconn"), "ringconn")
        let strap = SyncDeviceID.timeline(for: .zeppOS(model: "Helio Strap"), identityID: "ABC")
        XCTAssertEqual(AllDataExport.source(deviceID: strap.rawValue), "helio")
        let t = Date()
        XCTAssertEqual(AllDataExport.healthState(kind: .temperature, start: t, watermark: t), "written")
        XCTAssertEqual(AllDataExport.healthState(kind: .temperature, start: t, watermark: t.addingTimeInterval(-1)), "pending")
        XCTAssertEqual(AllDataExport.healthState(kind: .temperature, start: t, watermark: nil), "pending")
        XCTAssertEqual(AllDataExport.healthState(kind: .stress, start: t, watermark: t), "not_mirrored")
    }

    // MARK: Redaction

    func testRedactionStripsKeysAndLongHex() {
        let key = "0123456789abcdef0123456789abcdef"
        XCTAssertFalse(AllDataExport.redact("auth key: \(key)").contains(key))
        XCTAssertFalse(AllDataExport.redact("authKey=\(key)").contains(key))
        XCTAssertFalse(AllDataExport.redact("pasted \(key) ok").contains(key))
        XCTAssertFalse(AllDataExport.redact("token: abc.def").contains("abc.def"))
        let spaced = "01 23 45 67 89 ab cd ef 01 23 45 67 89 ab cd ef"
        XCTAssertFalse(AllDataExport.redact("bytes \(spaced)").contains(spaced))
        // Ordinary lines survive.
        let line = "2026-12-02T08:00:00-06:00  [bgtask]  appRefresh: handler INVOKED by iOS"
        XCTAssertEqual(AllDataExport.redact(line), line)
        XCTAssertEqual(AllDataExport.redact("temp 34.25 °C nightly=12"), "temp 34.25 °C nightly=12")
    }

    // MARK: Collect + bundle

    func testCollectIncludesNightlyAndDaytimeTemperatureAndSteps() throws {
        let store = try makeStore()
        let t = Date().addingTimeInterval(-3600)
        store.context.insert(StoredSample(kindRaw: MetricKind.temperature.rawValue, start: t, end: t, value: 34.1))
        store.context.insert(StoredSample(kindRaw: MetricKind.heartRate.rawValue, start: t, end: t, value: 58))
        store.context.insert(StoredDaytimeTemp(time: t.addingTimeInterval(60), celsius: 33.2))
        store.context.insert(StoredStepSample(start: t, end: t.addingTimeInterval(900), delta: 420))
        try store.context.save()

        let c = AllDataExport.collect(store: store)
        let counts = AllDataExport.counts(c.samples)
        XCTAssertEqual(counts["temperature"]?["ringconn"], 1)
        XCTAssertEqual(counts[AllDataExport.daytimeTemperatureMetric]?["ringconn"], 1)
        XCTAssertEqual(counts["heartRate"]?["ringconn"], 1)
        XCTAssertEqual(counts["steps"]?.values.reduce(0, +), 1)
        let temp = try XCTUnwrap(c.samples.first { $0.metric == "temperature" })
        XCTAssertEqual(temp.unit, "degC")
        XCTAssertEqual(temp.health, "pending")
        XCTAssertEqual(c.samples.first { $0.metric == AllDataExport.daytimeTemperatureMetric }?.health, "not_mirrored")
        XCTAssertEqual(c.samples.map(\.start), c.samples.map(\.start).sorted())

        let timeline = AllDataExport.temperatureTimeline(c.samples, now: Date())
        XCTAssertTrue(timeline.contains { $0.contains("nightly=1") && $0.contains("daytime=1") })
    }

    func testBuildWritesAZipWithEveryFile() throws {
        let store = try makeStore()
        let t = Date().addingTimeInterval(-600)
        store.context.insert(StoredSample(kindRaw: MetricKind.temperature.rawValue, start: t, end: t, value: 34.0))
        try store.context.save()
        let defaults = suite()
        AutoSyncLog(defaults).record(.start, trigger: .launch, device: "ringconn")

        let url = try AllDataExport.build(store: store, defaults: defaults)
        XCTAssertEqual(url.pathExtension, "zip")
        let data = try Data(contentsOf: url)
        XCTAssertEqual(Array(data.prefix(2)), [0x50, 0x4B], "a zip starts with PK")
        let text = String(decoding: data, as: UTF8.self)
        for name in ["summary.json", "samples.csv", "sleep.csv", "diagnostics_log.txt"] {
            XCTAssertTrue(text.contains(name), "zip should contain \(name)")
        }

        let summary = AllDataExport.summary(store: store, collected: AllDataExport.collect(store: store), defaults: defaults)
        let json = try JSONSerialization.data(withJSONObject: summary)
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: json))
        let temperature = try XCTUnwrap(summary["temperature"] as? [String: Any])
        XCTAssertEqual((temperature["nightly_samples"] as? [String: Int])?["ringconn"], 1)
        let sync = try XCTUnwrap(summary["sync"] as? [String: Any])
        XCTAssertNotNil((sync["last_foreground_auto_sync"] as? [String: Any])?["ringconn"])
        XCTAssertEqual(sync["auto_sync_cooldown_seconds"] as? Int, 300)
    }

    // MARK: Auto-sync log

    func testAutoSyncLogRecordsAndDescribes() {
        let d = suite()
        let log = AutoSyncLog(d)
        XCTAssertNil(log.lastForeground)
        log.record(.heldOvernight, trigger: .foreground, device: "ringconn", at: Date(timeIntervalSince1970: 100))
        log.record(.start, trigger: .launch, device: "helio", at: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(log.lastForeground?.device, "helio")
        XCTAssertEqual(log.entries()["ringconn"]?.outcome, "heldOvernight")
        XCTAssertTrue(AutoSyncLog.describe(log.entries()["ringconn"]!).contains("tap Sync"))
        XCTAssertTrue(ObservabilityStore(d).metricRecords().contains { $0.source == AutoSyncLog.observabilitySource })
    }

    // MARK: BGTask identifiers

    func testBGTaskIdentifiersMatchInfoPlistAndTheDualCircuitBundle() throws {
        let permitted = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
        XCTAssertTrue(permitted.contains(BackgroundRefreshScheduler.identifier))
        XCTAssertTrue(permitted.contains(BackgroundRefreshScheduler.processingIdentifier))
        for id in permitted + [BackgroundRefreshScheduler.identifier, BackgroundRefreshScheduler.processingIdentifier,
                               HelioConnection.restoreIdentifier, RingScanner.restoreIdentifier] {
            XCTAssertTrue(id.hasPrefix("com.bayoubrains.dualcircuit."), id)
            XCTAssertFalse(id.lowercased().contains("opencircuit"), id)
        }
        let modes = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])
        for mode in ["bluetooth-central", "fetch", "processing"] { XCTAssertTrue(modes.contains(mode), mode) }
    }
}
