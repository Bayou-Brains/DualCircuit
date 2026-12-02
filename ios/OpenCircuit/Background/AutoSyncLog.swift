import Foundation
import UIKit
import OpenCircuitKit

/// Fork (DualCircuit, build 113): what the automatic syncs did, for the Profile status rows and the
/// Export All Data bundle. The app-open/launch decision is persisted here (one entry per device); the
/// background runs are already in `ObservabilityStore` (`bgLastRun` + the task log), read back here.
struct AutoSyncLog {
    enum Trigger: String, Codable, Sendable {
        case launch, foreground
    }

    struct Entry: Codable, Equatable {
        var date: Date
        var trigger: Trigger
        var device: String          // "ringconn" / "helio"
        var outcome: String         // `AutoSyncPolicy.Verdict.rawValue`
        var detail: String?
    }

    static let key = "autosync.foreground.v1"
    static let observabilitySource = "autosync"

    let defaults: UserDefaults
    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Record one app-open decision. Also a breadcrumb in the metric log (the diagnostics export).
    func record(_ verdict: AutoSyncPolicy.Verdict, trigger: Trigger, device: String,
                detail: String? = nil, at now: Date = Date()) {
        var all = entries()
        all[device] = Entry(date: now, trigger: trigger, device: device, outcome: verdict.rawValue, detail: detail)
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: Self.key) }
        let extra = detail.map { " (\($0))" } ?? ""
        ObservabilityStore(defaults).recordMetricEvent(
            source: Self.observabilitySource,
            detail: "\(trigger.rawValue) \(device): \(verdict.rawValue)\(extra)", at: now)
    }

    func entries() -> [String: Entry] {
        guard let data = defaults.data(forKey: Self.key),
              let all = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return all
    }

    /// The newest app-open decision across devices.
    var lastForeground: Entry? { entries().values.max { $0.date < $1.date } }

    /// The newest background (BGTask / BLE wake) run in the task log, if any.
    func lastBackground(_ observability: ObservabilityStore? = nil) -> TaskRecord? {
        (observability ?? ObservabilityStore(defaults)).records()
            .filter { $0.kind != .foreground }
            .max { $0.date < $1.date }
    }

    /// One plain sentence for a status row.
    static func describe(_ entry: Entry, relativeTo now: Date = Date()) -> String {
        let when = entry.date.formatted(date: .omitted, time: .shortened)
        let what: String
        switch AutoSyncPolicy.Verdict(rawValue: entry.outcome) {
        case .start: what = String(localized: "synced automatically")
        case .recentlySynced: what = String(localized: "already up to date")
        case .busy: what = String(localized: "waited — device busy")
        case .noDevice: what = String(localized: "device not connected yet")
        case .heldOvernight: what = String(localized: "paused overnight (tap Sync to pull now)")
        case nil: what = entry.outcome
        }
        let trigger = entry.trigger == .launch ? String(localized: "app launch") : String(localized: "app open")
        return "\(when) · \(trigger): \(what)"
    }

    /// iOS's Background App Refresh switch for this app, in words (background sync needs it on).
    @MainActor
    static var backgroundRefreshStatus: String {
        switch UIApplication.shared.backgroundRefreshStatus {
        case .available: return "available"
        case .denied: return "denied"
        case .restricted: return "restricted"
        @unknown default: return "unknown"
        }
    }
}
