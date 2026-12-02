import SwiftUI
import SwiftData
import OpenCircuitKit

/// Fork (DualCircuit, build 113): the first section of Profile — automatic-sync status (app-open and
/// background) and the one-tap "Export All Data & Diagnostics" button (`AllDataExport`).
struct AllDataExportSection: View {
    @Environment(\.modelContext) private var modelContext
    @State private var exportURL: URL?
    @State private var exporting = false
    @State private var errorText: String?
    @State private var tick = Date()

    private let timer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    var body: some View {
        Section {
            LabeledContent("Last sync", value: Self.format(ObservabilityStore().lastSuccessfulSync))
            LabeledContent("Auto-sync (app open)", value: foregroundText)
            LabeledContent("Background sync", value: backgroundText)
            if AutoSyncLog.backgroundRefreshStatus != "available" {
                Text("Background App Refresh is off for DualCircuit. Turn it on in iOS Settings ▸ General ▸ Background App Refresh so the ring can sync while the app is closed.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Button {
                runExport()
            } label: {
                HStack {
                    Label("Export All Data & Diagnostics", systemImage: "square.and.arrow.up.on.square")
                    if exporting { Spacer(); ProgressView() }
                }
            }
            .disabled(exporting)
            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Sync & Export")
        } footer: {
            Text("The app syncs automatically when you open it (if the last sync is over 5 minutes old) and in the background when iOS allows. Export makes one .zip with every stored reading (CSV), a summary and a diagnostics log — no passwords or device keys — to share with whoever is helping you debug.")
        }
        .onReceive(timer) { tick = $0 }
        .sheet(isPresented: Binding(get: { exportURL != nil }, set: { if !$0 { exportURL = nil } })) {
            if let exportURL { ShareActivityView(url: exportURL) }
        }
    }

    private var foregroundText: String {
        _ = tick
        guard let e = AutoSyncLog().lastForeground else { return String(localized: "not yet") }
        return AutoSyncLog.describe(e)
    }

    private var backgroundText: String {
        _ = tick
        guard let r = AutoSyncLog().lastBackground() else { return String(localized: "no run yet") }
        return "\(Self.format(r.date)) · \(r.success ? String(localized: "ok") : String(localized: "nothing new"))"
    }

    static func format(_ d: Date?) -> String {
        guard let d else { return "—" }
        return d.formatted(date: Calendar.current.isDateInToday(d) ? .omitted : .abbreviated, time: .shortened)
    }

    private func runExport() {
        exporting = true
        errorText = nil
        // Let the spinner draw before the (bounded, main-actor) store read.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            do {
                exportURL = try AllDataExport.build(store: LocalStore(modelContext))
            } catch {
                errorText = String(localized: "Export failed: ") + error.localizedDescription
            }
            exporting = false
        }
    }
}
