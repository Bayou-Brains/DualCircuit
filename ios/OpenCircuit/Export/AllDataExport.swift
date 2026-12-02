import Foundation
import SwiftData
import OpenCircuitKit

/// Fork (DualCircuit, build 113): Profile ▸ "Export All Data & Diagnostics" — one `.zip` for the Share
/// Sheet with everything needed to analyse a tester's data off the phone:
///
/// - `summary.json` — app/build, device mode, blend weights, auto/background sync status, ring/strap
///   link + firmware, sample counts per metric per device (temperature explicitly), Apple Health status.
/// - `samples.csv` — every locally stored sample: ISO-8601 time, source (`ringconn`/`helio`), metric,
///   value, unit, Apple Health state. Includes the ring's daytime skin temperature (app-only).
/// - `sleep.csv` — every stored night.
/// - `health_export_full.csv` — the upstream rich export (hypnograms etc.) for the last 30 days.
/// - `diagnostics_log.txt` — sync, background, BLE and temperature breadcrumbs plus the device
///   diagnostics reports, passed through `redact` (no Zepp auth key or other secret can leave).
///
/// Read-only over the store; no BLE, no Health writes, no network.
@MainActor
enum AllDataExport {

    // MARK: Rows

    struct SampleRow: Equatable {
        var start: Date
        var end: Date
        var source: String
        var metric: String
        var value: Double
        var unit: String
        var health: String
    }

    nonisolated static let samplesHeader = "timestamp,end,source,metric,value,unit,healthkit_state"
    nonisolated static let sleepHeader = "night,source,in_bed_start,in_bed_end,sleep_onset,sleep_wake,asleep_min,deep_min,light_min,rem_min,awake_min,efficiency,skin_temp_c,sleep_score"

    /// Metric id for the ring's daytime skin temperature (Trends only, never written to Health).
    nonisolated static let daytimeTemperatureMetric = "temperature_daytime"

    nonisolated static func iso(_ date: Date, timeZone: TimeZone = .current) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = timeZone
        return f.string(from: date)
    }

    nonisolated static func csvField(_ s: String) -> String {
        guard s.contains(",") || s.contains("\"") || s.contains("\n") else { return s }
        return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    nonisolated static func number(_ v: Double) -> String {
        if v == v.rounded(), abs(v) < 1e12 { return String(Int64(v)) }
        return String(format: "%.4f", v)
    }

    nonisolated static func samplesCSV(_ rows: [SampleRow], timeZone: TimeZone = .current) -> String {
        var out = [samplesHeader]
        out.reserveCapacity(rows.count + 1)
        for r in rows {
            out.append([iso(r.start, timeZone: timeZone), iso(r.end, timeZone: timeZone), r.source, r.metric,
                        number(r.value), r.unit, r.health].map(csvField).joined(separator: ","))
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// `ringconn` / `helio` for a stored row's timeline id.
    nonisolated static func source(deviceID: String) -> String {
        source(DeviceOwnershipLog.Family(timeline: SyncDeviceID(rawValue: deviceID)))
    }

    nonisolated static func source(_ family: DeviceOwnershipLog.Family) -> String {
        family == .zeppOS ? "helio" : "ringconn"
    }

    /// Apple Health state of a scalar row: `written` once the device's Health watermark for the kind
    /// has passed it, `pending` before, `not_mirrored` for kinds Health never receives from the store.
    nonisolated static func healthState(kind: MetricKind, start: Date, watermark: Date?) -> String {
        guard LocalStore.healthMirroredKinds.contains(kind) else { return "not_mirrored" }
        guard let watermark else { return "pending" }
        return start <= watermark ? "written" : "pending"
    }

    /// metric → source → count.
    nonisolated static func counts(_ rows: [SampleRow]) -> [String: [String: Int]] {
        var out: [String: [String: Int]] = [:]
        for r in rows { out[r.metric, default: [:]][r.source, default: 0] += 1 }
        return out
    }

    // MARK: Redaction

    /// Strips anything that could be a secret from a diagnostics line: long hex runs (the Zepp auth key
    /// is 16 bytes = 32 hex digits), base64-looking blobs, and the value after any key/token/secret
    /// label. Applied to every line of `diagnostics_log.txt`.
    nonisolated static func redact(_ line: String, strict: Bool = true) -> String {
        var s = line
        var patterns: [(String, String)] = [
            // label: value / label=value for secret-ish labels
            (#"(?i)((?:auth[ _-]?key|authkey|secret|token|password|api[ _-]?key|bearer)\s*[:=]?\s*)\S+"#, "$1[redacted]"),
            // 0x-prefixed or bare hex runs of 24+ digits
            (#"(?i)\b(?:0x)?[0-9a-f]{24,}\b"#, "[redacted-hex]"),
            // base64 blobs of 32+ chars
            (#"[A-Za-z0-9+/]{32,}={0,2}"#, "[redacted-b64]"),
        ]
        if strict {
            // spaced hex byte dumps of 16+ bytes ("a1 b2 c3 ..."). Not applied to the RING's report: its
            // frame dumps carry the temperature descriptors we need, and the ring holds no key.
            patterns.append((#"(?i)\b(?:[0-9a-f]{2}[ :]){15,}[0-9a-f]{2}\b"#, "[redacted-bytes]"))
        }
        for (p, t) in patterns {
            s = s.replacingOccurrences(of: p, with: t, options: .regularExpression)
        }
        return s
    }

    nonisolated static func redactAll(_ text: String, strict: Bool = true) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { redact(String($0), strict: strict) }.joined(separator: "\n")
    }

    /// Hourly counts of the ring's temperature readings over the last `hours`: nightly (stored for
    /// Health) vs daytime (app-only). Shows at a glance when the ring delivered temperature.
    nonisolated static func temperatureTimeline(_ rows: [SampleRow], now: Date, hours: Int = 48) -> [String] {
        let cal = Calendar.current
        let from = now.addingTimeInterval(-Double(hours) * 3600)
        var nightly: [Date: Int] = [:], daytime: [Date: Int] = [:]
        var last: [Date: Double] = [:]
        for r in rows where r.start >= from && r.start <= now && r.source == "ringconn" {
            guard let hour = cal.dateInterval(of: .hour, for: r.start)?.start else { continue }
            if r.metric == MetricKind.temperature.rawValue { nightly[hour, default: 0] += 1; last[hour] = r.value }
            else if r.metric == daytimeTemperatureMetric { daytime[hour, default: 0] += 1; last[hour] = r.value }
        }
        let hoursSeen = Set(nightly.keys).union(daytime.keys).sorted()
        var out = ["# Ring temperature readings per hour, last \(hours) h (nightly → Health, daytime → app only)"]
        if hoursSeen.isEmpty { out.append("  (no ring temperature readings in this period)") }
        for h in hoursSeen {
            out.append("  \(iso(h))  nightly=\(nightly[h] ?? 0)  daytime=\(daytime[h] ?? 0)  last=\(String(format: "%.2f", last[h] ?? 0)) °C")
        }
        return out
    }

    // MARK: Collect

    struct Collected {
        var samples: [SampleRow] = []
        var sleepCSV: String = sleepHeader + "\n"
        var nights = 0
    }

    static func collect(store: LocalStore) -> Collected {
        var c = Collected()
        let context = store.context
        let dual = DualDeviceMode.isEnabled()
        let primary: DeviceOwnershipLog.Family = ActiveDeviceChoiceStore.persisted() == .helioStrap ? .zeppOS : .ringConn

        // Scalars (HR, HRV, SpO2, RR, nightly temperature, energy, stress, PAI, …), per timeline.
        let all = (try? context.fetch(FetchDescriptor<StoredSample>(sortBy: [SortDescriptor(\.start)]))) ?? []
        var marks: [String: [String: Date]] = [:]
        for id in Set(all.map(\.deviceID)) {
            var m: [String: Date] = [:]
            for kind in LocalStore.healthMirroredKinds {
                if let d = store.healthWrittenThrough(device: SyncDeviceID(rawValue: id), kind: kind) { m[kind.rawValue] = d }
            }
            marks[id] = m
        }
        for row in all {
            guard let kind = MetricKind(rawValue: row.kindRaw) else { continue }
            let state = healthState(kind: kind, start: row.start, watermark: marks[row.deviceID]?[kind.rawValue])
            c.samples.append(SampleRow(start: row.start, end: row.end, source: source(deviceID: row.deviceID),
                                       metric: kind.rawValue, value: row.value, unit: kind.unit, health: state))
        }

        // Steps (untagged rows: the dual ledger names the bucket's device, else the active device).
        let ledger = dual ? DualDeviceMode.stepLedger() : [:]
        let steps = (try? context.fetch(FetchDescriptor<StoredStepSample>(sortBy: [SortDescriptor(\.start)]))) ?? []
        for row in steps {
            let family = ledger[DualMetric.steps.bucketIndex(row.end)] ?? primary
            c.samples.append(SampleRow(start: row.start, end: row.end, source: source(family), metric: MetricKind.steps.rawValue,
                                       value: Double(row.delta), unit: MetricKind.steps.unit,
                                       health: row.healthWritten ? "written" : "pending"))
        }

        // The ring's daytime skin temperature: app-only by design (#41), never written to Health.
        let daytime = (try? context.fetch(FetchDescriptor<StoredDaytimeTemp>(sortBy: [SortDescriptor(\.time)]))) ?? []
        for row in daytime {
            c.samples.append(SampleRow(start: row.time, end: row.time, source: "ringconn", metric: daytimeTemperatureMetric,
                                       value: row.celsius, unit: MetricKind.temperature.unit, health: "not_mirrored"))
        }
        c.samples.sort { $0.start < $1.start }

        // Sleep, one row per stored night.
        let strapNights = dual ? DualDeviceMode.strapNights() : []
        let nights = (try? context.fetch(FetchDescriptor<StoredSleepSummary>(sortBy: [SortDescriptor(\.night)]))) ?? []
        var lines = [sleepHeader]
        for n in nights {
            let family: DeviceOwnershipLog.Family = dual
                ? (strapNights.contains { $0.contains(n.sleepOnset) || $0.contains(n.night) } ? .zeppOS : .ringConn)
                : primary
            func t(_ d: Date) -> String { d == .distantPast ? "" : iso(d) }
            lines.append([iso(n.night), source(family), t(n.inBedStart), t(n.inBedEnd), t(n.sleepOnset), t(n.sleepWake),
                          "\(n.asleepMin)", "\(n.deepMin)", "\(n.lightMin)", "\(n.remMin)", "\(n.awakeMin)",
                          String(format: "%.3f", n.efficiency), n.skinTempC > 0 ? String(format: "%.2f", n.skinTempC) : "",
                          n.sleepScore > 0 ? "\(n.sleepScore)" : ""].map(csvField).joined(separator: ","))
        }
        c.sleepCSV = lines.joined(separator: "\n") + "\n"
        c.nights = nights.count
        return c
    }

    // MARK: Summary

    nonisolated static func nullable(_ value: Any?) -> Any { value ?? NSNull() }

    static func summary(store: LocalStore, collected: Collected, now: Date = Date(),
                        defaults: UserDefaults = .standard) -> [String: Any] {
        let info = Bundle.main.infoDictionary ?? [:]
        let observability = ObservabilityStore(defaults)
        let autoLog = AutoSyncLog(defaults)
        func t(_ d: Date?) -> Any { nullable(d.map { iso($0) }) }

        var s: [String: Any] = [:]
        s["generated_at"] = iso(now)
        s["time_zone"] = TimeZone.current.identifier
        s["app"] = [
            "name": info["CFBundleDisplayName"] as? String ?? "DualCircuit",
            "bundle_id": Bundle.main.bundleIdentifier ?? "",
            "version": info["CFBundleShortVersionString"] as? String ?? "?",
            "build": info["CFBundleVersion"] as? String ?? "?",
        ]

        let dual = DualDeviceMode.isEnabled(defaults)
        var mode: [String: Any] = [
            "primary_device": ActiveDeviceChoiceStore.persisted(defaults).rawValue,
            "dual_device_mode": dual,
            "configured_devices": DualDeviceMode.configured().map { source($0) }.sorted(),
            "combine_mode": DualDeviceMode.combineMode(defaults).rawValue,
        ]
        var weights: [String: Any] = [:]
        for m in DualBlend.metrics {
            let strap = DualDeviceMode.strapPercent(m, defaults: defaults)
            weights[m.rawValue] = ["ringconn_percent": 100 - strap, "helio_percent": strap]
        }
        mode["weights"] = weights
        s["device_mode"] = mode

        // Sync status.
        var sync: [String: Any] = [
            "last_successful_sync": t(observability.lastSuccessfulSync),
            "last_health_write": t(observability.lastHealthWrite),
            "background_last_run": t(observability.bgLastRun),
            "background_last_scheduled": t(observability.bgLastScheduled),
            "background_app_refresh": AutoSyncLog.backgroundRefreshStatus,
            "auto_sync_cooldown_seconds": Int(AutoSyncPolicy.cooldown),
            "bg_task_identifiers": [BackgroundRefreshScheduler.identifier, BackgroundRefreshScheduler.processingIdentifier],
            "bg_task_permitted_identifiers": info["BGTaskSchedulerPermittedIdentifiers"] as? [String] ?? [],
            "background_modes": info["UIBackgroundModes"] as? [String] ?? [],
        ]
        if let bg = autoLog.lastBackground(observability) {
            sync["last_background_outcome"] = ["at": iso(bg.date), "kind": bg.kind.rawValue,
                                               "success": bg.success, "detail": redact(bg.detail ?? "")] as [String: Any]
        }
        var fg: [String: Any] = [:]
        for (device, e) in autoLog.entries() {
            fg[device] = ["at": iso(e.date), "trigger": e.trigger.rawValue, "outcome": e.outcome,
                          "detail": nullable(e.detail)] as [String: Any]
        }
        sync["last_foreground_auto_sync"] = fg
        if let reg = observability.metricRecords().filter({ $0.source == "bgregister" }).max(by: { $0.date < $1.date }) {
            sync["bg_task_registration"] = reg.detail
        }
        var perDevice: [String: Any] = [:]
        for (family, date) in DualDeviceMode.lastSync(defaults) { perDevice[source(family)] = iso(date) }
        sync["dual_last_sync_per_device"] = perDevice
        s["sync"] = sync

        // Devices (never constructs a driver that isn't already in use).
        var ring: [String: Any] = ["paired": RingScanner.hasSavedRingToRestore]
        if RingScanner.hasSavedRingToRestore, DualDeviceMode.drivesRing(defaults), let r = RingScanner.shared.session {
            let fw = r.firmwareInfo
            ring["connected"] = r.ready
            ring["firmware"] = fw.version
            ring["model"] = fw.modelName
            ring["generation"] = fw.generation.rawValue
            ring["battery_percent"] = nullable(r.batteryPercent)
            ring["live_skin_temperature_c"] = nullable(r.liveTemperature)
            ring["app_open_sync_held_overnight_now"] = r.appOpenSyncHeldOvernight
        }
        var strap: [String: Any] = ["paired": HelioConnection.hasSavedStrap]
        if HelioConnection.hasSavedStrap, DualDeviceMode.drivesStrap(defaults), let h = HelioConnection.shared.session {
            strap["connected"] = h.ready
            strap["firmware"] = nullable(h.firmwareVersion)
            strap["battery_percent"] = nullable(h.batteryPercent)
        }
        s["devices"] = ["ringconn": ring, "helio": strap] as [String: Any]

        // Counts, temperature called out.
        let counts = counts(collected.samples)
        s["sample_counts"] = counts
        s["sleep_nights"] = collected.nights
        let nightly = collected.samples.filter { $0.metric == MetricKind.temperature.rawValue }
        let daytime = collected.samples.filter { $0.metric == daytimeTemperatureMetric }
        func last(_ rows: [SampleRow]) -> Any {
            guard let r = rows.last else { return NSNull() }
            return ["at": iso(r.start), "celsius": r.value, "source": r.source] as [String: Any]
        }
        s["temperature"] = [
            "nightly_samples": counts[MetricKind.temperature.rawValue] ?? [:],
            "nightly_written_to_health": nightly.filter { $0.health == "written" }.count,
            "nightly_pending_health": nightly.filter { $0.health == "pending" }.count,
            "daytime_samples_app_only": daytime.count,
            "last_nightly": last(nightly),
            "last_daytime": last(daytime),
            "explanation": "RingConn skin temperature is a LIVE reading (about every 30–60 s while the ring is connected), not part of the ring's stored history. Readings inside the night window while worn are stored as 'temperature' and written to Apple Health as Body Temperature; daytime readings are kept in the app (Trends) only. Nothing is captured while the app is disconnected from the ring.",
        ] as [String: Any]

        // Apple Health.
        let health = HealthKitWriter()
        var marks: [String: Any] = [:]
        for id in Set(collected.samples.map(\.source)) {
            let timeline: SyncDeviceID = id == "helio"
                ? (HelioConnection.savedPeripheralID.map { SyncDeviceID.timeline(for: .zeppOS(model: HelioSession.displayName), identityID: $0) } ?? .ringConn)
                : .ringConn
            if id == "helio", HelioConnection.savedPeripheralID == nil { continue }
            var m: [String: Any] = [:]
            for kind in LocalStore.healthMirroredKinds { m[kind.rawValue] = t(store.healthWrittenThrough(device: timeline, kind: kind)) }
            marks[id] = m
        }
        s["apple_health"] = [
            "share_authorized": health.isShareAuthorized,
            "share_status_by_metric": health.shareStatusByKind(),
            "ever_authorized": observability.healthEverAuthorized,
            "written_through": marks,
            "temperature_type": "HKQuantityTypeIdentifier.bodyTemperature",
        ] as [String: Any]
        return s
    }

    // MARK: Diagnostics log

    static func diagnosticsLog(store: LocalStore, samples: [SampleRow] = [], now: Date = Date(),
                               defaults: UserDefaults = .standard) -> String {
        let observability = ObservabilityStore(defaults)
        func t(_ d: Date?) -> String { d.map { iso($0) } ?? "—" }
        var s: [String] = ["DualCircuit — diagnostics log", "Generated: \(iso(now)) (\(TimeZone.current.identifier))", ""]

        s.append("# Sync activity (foreground / background / BLE wake), newest first")
        for r in observability.records().sorted(by: { $0.date > $1.date }) {
            s.append("\(t(r.date))  \(r.kind.rawValue)  \(r.success ? "ok" : "FAIL")  \(r.detail ?? "")")
        }
        s.append("")
        s.append("# Breadcrumbs (BLE, persist, temperature, background scheduling, auto-sync), newest first")
        for r in observability.metricRecords().sorted(by: { $0.date > $1.date }) {
            s.append("\(t(r.date))  [\(r.source)]  \(r.detail)")
        }
        s.append("")
        s += temperatureTimeline(samples, now: now)
        s.append("")
        var ringReport = ""
        if RingScanner.hasSavedRingToRestore, DualDeviceMode.drivesRing(defaults), let ring = RingScanner.shared.session {
            ringReport = "# Ring diagnostics report\n"
                + DiagnosticsReport.build(session: ring, store: store, observability: observability, defaults: defaults) + "\n"
        }
        if HelioConnection.hasSavedStrap, DualDeviceMode.drivesStrap(defaults) {
            let h = HelioConnection.shared.session
            s.append("# Strap diagnostics report")
            s.append(DiagnosticsReport.buildForStrap(firmware: h?.firmwareVersion, hardware: h?.hardwareVersion,
                                                     observability: observability))
        }
        return redactAll(s.joined(separator: "\n")) + "\n\n" + redactAll(ringReport, strict: false) + "\n"
    }

    // MARK: Build

    /// Writes the files into a fresh temporary folder and zips it (the system's own zip writer via
    /// `NSFileCoordinator.forUploading`). Returns the `.zip` URL for the Share Sheet.
    static func build(store: LocalStore, now: Date = Date(), defaults: UserDefaults = .standard) throws -> URL {
        let collected = collect(store: store)
        var files: [String: Data] = [:]
        let summary = summary(store: store, collected: collected, now: now, defaults: defaults)
        files["summary.json"] = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        files["samples.csv"] = Data(samplesCSV(collected.samples).utf8)
        files["sleep.csv"] = Data(collected.sleepCSV.utf8)
        files["diagnostics_log.txt"] = Data(diagnosticsLog(store: store, samples: collected.samples, now: now, defaults: defaults).utf8)
        let from = Calendar.current.date(byAdding: .day, value: -LocalStore.sampleRetentionDays, to: now) ?? now
        if case .file(let payload)? = try? ExportBuilder.build(store: store, mode: .dateRange(start: from, end: now), format: .csv, now: now) {
            files["health_export_full.csv"] = payload.data
        }
        return try zip(files, named: "DualCircuit-export-\(stamp(now))")
    }

    nonisolated static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmm"
        return f.string(from: date)
    }

    /// Zip `files` (name → bytes) into `<tmp>/<name>.zip`.
    nonisolated static func zip(_ files: [String: Data], named name: String) throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("all-data-export", isDirectory: true)
        try? fm.removeItem(at: root)
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for (file, data) in files { try data.write(to: folder.appendingPathComponent(file)) }
        let out = root.appendingPathComponent(name + ".zip")
        var coordError: NSError?
        var moveError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordError) { zipped in
            do { try fm.copyItem(at: zipped, to: out) } catch { moveError = error }
        }
        if let coordError { throw coordError }
        if let moveError { throw moveError }
        return out
    }
}
