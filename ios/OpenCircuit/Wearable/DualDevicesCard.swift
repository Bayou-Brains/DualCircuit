import SwiftUI
import OpenCircuitKit

/// Fork (DualCircuit): Today's "your devices" card while Dual-Device Mode is on. One row per device
/// (RingConn ring, Helio Strap) with its link state, battery, last sync and last updated. Battery is
/// never invented: with no reading, live or remembered, it says it is unknown, and a remembered value is
/// labeled with when it was read.
@MainActor
enum DualDeviceRows {
    /// A battery reading counts as current for this long after it was read.
    static let strapBatteryFreshFor: TimeInterval = 15 * 60

    static func ring(now: Date = Date()) -> DualDeviceRow {
        let scanner = RingScanner.shared
        let session = scanner.session
        let bluetoothOff: Bool
        let connecting: Bool
        switch scanner.state {
        case .poweredOff, .unauthorized: bluetoothOff = true; connecting = false
        case .scanning, .connecting: bluetoothOff = false; connecting = true
        default: bluetoothOff = false; connecting = false
        }
        let ready = session?.ready == true
        let link = DeviceLinkState.resolve(
            paired: scanner.hasSavedRing, bluetoothOff: bluetoothOff, connecting: connecting,
            linkReady: ready, syncing: session?.syncing == true,
            busy: session?.monitoring == true || session?.workoutHolding == true || session?.userMeasuring == true)
        var live: DeviceBatteryReading?
        if ready, let pct = session?.batteryPercent {
            live = DeviceBatteryReading(percent: pct, charging: session?.charging,
                                        readAt: session?.batteryFetchedAt ?? now)
        }
        return DualDeviceRow.make(
            family: .ringConn, link: link, live: live, liveIsFresh: session?.batteryStale == false,
            persisted: DeviceStatusStore.battery(.ringConn),
            lastSync: DualDeviceMode.lastSync()[.ringConn],
            lastData: DeviceStatusStore.lastUpdated(.ringConn))
    }

    static func strap(now: Date = Date()) -> DualDeviceRow {
        let connection = HelioConnection.shared
        let session = connection.session
        let status = HelioStatus.from(connection: connection.state, phase: session?.phase,
                                      hasKey: HelioKeyStore.shared.hasKey, keyRejected: HelioKeyStore.shared.isRejected,
                                      hasSavedStrap: HelioConnection.hasSavedStrap, endedBusy: connection.endedBusy)
        let k = status.kind
        let link = DeviceLinkState.resolve(
            paired: k != .notSetUp, keyProblem: k == .keyNeeded || k == .keyRejected,
            bluetoothOff: k == .bluetoothOff || k == .bluetoothDenied,
            connecting: k == .searching || k == .connecting || k == .authenticating || k == .settingUp,
            linkReady: k == .ready || k == .syncing, syncing: k == .syncing, busy: k == .strapBusy)
        let saved = DeviceStatusStore.battery(.zeppOS)
        var live: DeviceBatteryReading?
        var fresh = false
        if let pct = session?.batteryPercent, k == .ready || k == .syncing {
            // The session does not time-stamp its battery; the store stamped it when it arrived.
            let readAt = saved?.percent == pct ? (saved?.readAt ?? now) : now
            live = DeviceBatteryReading(percent: pct, charging: session?.charging, readAt: readAt)
            fresh = now.timeIntervalSince(readAt) < strapBatteryFreshFor
        }
        return DualDeviceRow.make(
            family: .zeppOS, link: link, live: live, liveIsFresh: fresh, persisted: saved,
            lastSync: [DualDeviceMode.lastSync()[.zeppOS], session?.lastSyncAt].compactMap { $0 }.max(),
            lastData: DeviceStatusStore.lastUpdated(.zeppOS))
    }
}

struct DualDevicesCard: View {
    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    var body: some View {
        // Re-evaluated every minute so "5 min ago" keeps counting without a state change.
        TimelineView(.periodic(from: .now, by: 60)) { context in
            OCCard {
                HStack(spacing: 8) {
                    KeylineGlyph(.activity, size: 16).foregroundStyle(Theme.accent)
                    Text("YOUR DEVICES").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                }
                row(DualDeviceRows.ring(now: context.date), name: ActiveDeviceChoice.ringConn.displayName, now: context.date)
                Divider()
                row(DualDeviceRows.strap(now: context.date), name: ActiveDeviceChoice.helioStrap.displayName, now: context.date)
            }
        }
    }

    private func row(_ r: DualDeviceRow, name: String, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(name).font(.subheadline.weight(.semibold))
                Spacer()
                HStack(spacing: 5) {
                    if r.link == .syncing { ProgressView().controlSize(.mini) }
                    Circle().fill(Self.color(r.link)).frame(width: 8, height: 8)
                    Text(Self.linkText(r.link)).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: Self.batteryIcon(r.battery)).foregroundStyle(Self.batteryColor(r.battery))
                Text(Self.batteryText(r.battery, now: now)).font(.subheadline.monospacedDigit())
                    .foregroundStyle(r.battery == .unknown ? .secondary : .primary)
            }
            HStack(spacing: 16) {
                stat(String(localized: "Last sync"), r.lastSync, now: now)
                stat(String(localized: "Last updated"), r.lastUpdated, now: now)
                Spacer(minLength: 0)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func stat(_ label: String, _ date: Date?, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(date.map { Self.relative.localizedString(for: $0, relativeTo: now) } ?? String(localized: "Never"))
                .font(.caption.weight(.medium)).foregroundStyle(date == nil ? .secondary : .primary)
        }
    }

    // MARK: Copy (pure, static)

    static func linkText(_ link: DeviceLinkState) -> String {
        switch link {
        case .notPaired: return String(localized: "Not paired")
        case .keyProblem: return String(localized: "Key needed")
        case .bluetoothOff: return String(localized: "Bluetooth off")
        case .disconnected: return String(localized: "Not connected")
        case .connecting: return String(localized: "Connecting…")
        case .connected: return String(localized: "Connected")
        case .syncing: return String(localized: "Syncing…")
        case .busy: return String(localized: "Busy")
        }
    }

    static func color(_ link: DeviceLinkState) -> Color {
        switch link {
        case .connected, .syncing: return .green
        case .connecting, .busy: return .orange
        case .keyProblem, .bluetoothOff: return .red
        case .notPaired, .disconnected: return .secondary
        }
    }

    /// "64 %", "64 %, charging", "64 % · as of 8:41 AM", or "Battery unknown". A remembered value always
    /// says when it was read; nothing is shown as a number unless a device reported it.
    static func batteryText(_ b: DeviceBatteryDisplay, now: Date = Date()) -> String {
        switch b {
        case .unknown:
            return String(localized: "Battery unknown")
        case .current(let p, let charging):
            return charging == true ? String(localized: "\(String(p)) %, charging") : "\(p) %"
        case .lastKnown(let p, let charging, let readAt):
            let base = charging == true ? String(localized: "\(String(p)) %, charging") : "\(p) %"
            let when = readAt.formatted(date: Calendar.current.isDate(readAt, inSameDayAs: now) ? .omitted : .abbreviated,
                                        time: .shortened)
            return base + " · " + String(localized: "as of \(when)")
        }
    }

    static func batteryIcon(_ b: DeviceBatteryDisplay) -> String {
        guard let p = b.percent else { return "battery.0percent" }
        if b.charging == true { return "battery.100percent.bolt" }
        switch p {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    static func batteryColor(_ b: DeviceBatteryDisplay) -> Color {
        guard let p = b.percent else { return .secondary }
        if b.charging == true { return .green }
        return p <= 15 ? .red : .secondary
    }
}
