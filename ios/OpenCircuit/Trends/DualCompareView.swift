import SwiftUI
import SwiftData
import Charts
import OpenCircuitKit

/// DualCircuit: the Compare screen — RingConn vs Helio Strap vs the Combined stream the app
/// and Apple Health use, for one metric and one day, with coverage and the mean offset between the two.
struct DualCompareView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var metric: CompareMetric = .heartRate
    @State private var dayOffset = 0
    @State private var series: DualCompareSeries?
    @State private var nights: [DualCompareNight] = []

    private var dayStart: Date {
        Calendar.current.date(byAdding: .day, value: -dayOffset, to: Calendar.current.startOfDay(for: Date())) ?? Date()
    }

    var body: some View {
        List {
            Section {
                Picker("Metric", selection: $metric) {
                    ForEach(CompareMetric.allCases) { m in Text(m.shortTitle).tag(m) }
                }
                .pickerStyle(.segmented)
                daySelector
            }
            if metric == .sleep {
                sleepSection
            } else if let series {
                chartSection(series)
                summarySection(series)
            } else {
                ProgressView()
            }
            if let note = strapNote {
                Section { Text(note).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Compare")
        .task(id: "\(metric.rawValue)-\(dayOffset)-\(DualDeviceMode.combineMode().rawValue)") { load() }
    }

    // MARK: Day

    private var daySelector: some View {
        HStack {
            Button { dayOffset += 1 } label: { Image(systemName: "chevron.left") }
                .disabled(dayOffset >= 30)
                .accessibilityLabel("Previous day")
            Spacer()
            Text(dayTitle).font(.headline)
            Spacer()
            Button { dayOffset = max(0, dayOffset - 1) } label: { Image(systemName: "chevron.right") }
                .disabled(dayOffset == 0)
                .accessibilityLabel("Next day")
        }
        .buttonStyle(.borderless)
    }

    private var dayTitle: String {
        switch dayOffset {
        case 0: return String(localized: "Today")
        case 1: return String(localized: "Yesterday")
        default: return dayStart.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        }
    }

    // MARK: Continuous metrics

    private func chartSection(_ s: DualCompareSeries) -> some View {
        Section {
            if s.ring.isEmpty && s.strap.isEmpty {
                Text("No \(metric.title) readings for this day.").foregroundStyle(.secondary)
            } else {
                Chart {
                    ForEach(s.ringWindows, id: \.date) { p in
                        LineMark(x: .value("Time", p.date), y: .value(metric.title, p.value), series: .value("Device", "RingConn"))
                            .foregroundStyle(by: .value("Device", "RingConn"))
                            .interpolationMethod(.monotone)
                    }
                    ForEach(s.strapWindows, id: \.date) { p in
                        LineMark(x: .value("Time", p.date), y: .value(metric.title, p.value), series: .value("Device", "Helio Strap"))
                            .foregroundStyle(by: .value("Device", "Helio Strap"))
                            .interpolationMethod(.monotone)
                    }
                    ForEach(s.combinedWindows, id: \.date) { p in
                        LineMark(x: .value("Time", p.date), y: .value(metric.title, p.value), series: .value("Device", "Combined"))
                            .foregroundStyle(by: .value("Device", "Combined"))
                            .lineStyle(StrokeStyle(lineWidth: 2.5, dash: [5, 3]))
                            .interpolationMethod(.monotone)
                    }
                }
                .chartForegroundStyleScale(["RingConn": Color.orange, "Helio Strap": Color.blue, "Combined": Color.purple])
                .chartLegend(position: .top, alignment: .leading)
                .chartYScale(domain: .automatic(includesZero: metric == .steps))
                .frame(height: 240)
            }
        } header: {
            Text("\(metric.title) (\(metric.unit)) · \(Int(DualMetric(metric.kind ?? .heartRate).bucket / 60))-min windows")
        }
    }

    private func summarySection(_ s: DualCompareSeries) -> some View {
        Section {
            HStack(spacing: 8) {
                statTile("RingConn", s.stats.ringCoverage, color: .orange)
                statTile("Helio Strap", s.stats.strapCoverage, color: .blue)
                statTile("Combined", s.stats.combinedCoverage, color: .purple)
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
            LabeledContent("Holes filled") {
                Text("\(s.stats.filledByStrap) by the strap · \(s.stats.filledByRing) by the ring")
                    .font(.footnote.monospacedDigit())
            }
            LabeledContent("Mean offset (strap − ring)") {
                if let offset = s.stats.meanOffset {
                    Text("\(offset >= 0 ? "+" : "")\(offset, specifier: metric.offsetFormat) \(metric.unit) over \(s.stats.overlapWindows) windows")
                        .font(.footnote.monospacedDigit())
                } else {
                    Text("No overlapping windows").font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Coverage (of windows either device recorded)")
        } footer: {
            Text(DualDeviceMode.combineMode() == .weighted
                 ? String(localized: "Combined = the weighted average where both recorded, the one device elsewhere.")
                 : String(localized: "Combined = the priority device where both recorded, the one device elsewhere."))
        }
    }

    private func statTile(_ title: String, _ coverage: Double, color: Color) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(coverage, format: .percent.precision(.fractionLength(0)))
                .font(.title3.bold().monospacedDigit())
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: Sleep

    @ViewBuilder
    private var sleepSection: some View {
        if nights.isEmpty {
            Section { Text("No night recorded before this day's morning.").foregroundStyle(.secondary) }
        } else {
            let lo = nights.map(\.start).min() ?? dayStart
            let hi = nights.map(\.end).max() ?? dayStart
            ForEach(nights) { night in
                Section {
                    Chart(night.segments, id: \.start) { seg in
                        RectangleMark(xStart: .value("Start", seg.start), xEnd: .value("End", seg.end),
                                      y: .value("Stage", Self.stageName(seg.stage)))
                            .foregroundStyle(Self.stageColor(seg.stage))
                    }
                    .chartXScale(domain: lo...max(hi, lo.addingTimeInterval(60)))
                    .chartYScale(domain: ["Awake", "REM", "Core", "Deep"])
                    .frame(height: 120)
                    Text("Bed \(night.start.formatted(date: .omitted, time: .shortened)) · Wake \(night.end.formatted(date: .omitted, time: .shortened)) · \(Self.asleepText(night.segments))")
                        .font(.footnote.monospacedDigit())
                } header: {
                    HStack {
                        Text(night.device == .ringConn ? "RingConn" : "Helio Strap")
                        Spacer()
                        if night.inHealth {
                            Label("Written to Apple Health", systemImage: "heart.text.square.fill").foregroundStyle(.pink)
                        } else if night.kept {
                            Label("Kept in the app", systemImage: "checkmark.circle")
                        } else {
                            Text("Not used")
                        }
                    }
                }
            }
        }
    }

    static func stageName(_ stage: SleepStage) -> String {
        switch stage {
        case .awake, .inBed: return "Awake"
        case .asleepREM: return "REM"
        case .asleepCore: return "Core"
        case .asleepDeep: return "Deep"
        }
    }

    static func stageColor(_ stage: SleepStage) -> Color {
        switch stage {
        case .awake, .inBed: return .orange
        case .asleepREM: return .cyan
        case .asleepCore: return .blue
        case .asleepDeep: return .indigo
        }
    }

    static func asleepText(_ segments: [SleepSegment]) -> String {
        let minutes = segments.filter { $0.stage != .awake && $0.stage != .inBed }
            .reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) } / 60
        return String(localized: "\(Int(minutes) / 60)h \(Int(minutes) % 60)m asleep")
    }

    // MARK: Notes and loading

    private var strapNote: String? {
        if !HelioConnection.hasSavedStrap {
            return String(localized: "Helio Strap data will appear here once the strap is paired (Profile ▸ Device ▸ Amazfit Helio Strap). Until then the ring's readings are shown and used as they are.")
        }
        if !DualDeviceMode.isEnabled() {
            return String(localized: "Turn on Both (RingConn + Helio Strap) in Profile ▸ Device to combine the two devices.")
        }
        if metric != .sleep, let series, series.strap.isEmpty, !series.ring.isEmpty {
            return String(localized: "No Helio Strap readings for this day yet.")
        }
        return nil
    }

    private func load() {
        let store = LocalStore(modelContext)
        let from = dayStart
        let to = Calendar.current.date(byAdding: .day, value: 1, to: from) ?? from.addingTimeInterval(86_400)
        if metric == .sleep {
            nights = store.dualCompareNights(morningOf: from)
            return
        }
        series = metric == .steps ? store.dualCompareSteps(from: from, to: to)
                                  : store.dualCompareSeries(kind: metric.kind ?? .heartRate, from: from, to: to,
                                                            scale: metric.scale)
    }
}

/// The metrics the Compare view offers.
enum CompareMetric: String, CaseIterable, Identifiable {
    case heartRate, hrv, spo2, skinTemp, steps, sleep
    var id: String { rawValue }

    var kind: MetricKind? {
        switch self {
        case .heartRate: return .heartRate
        case .hrv: return .hrvSDNN
        case .spo2: return .spo2
        case .skinTemp: return .temperature
        case .steps: return .steps
        case .sleep: return nil
        }
    }

    var shortTitle: String {
        switch self {
        case .heartRate: return "HR"
        case .hrv: return "HRV"
        case .spo2: return "SpO₂"
        case .skinTemp: return "Temp"
        case .steps: return "Steps"
        case .sleep: return "Sleep"
        }
    }

    var title: String {
        switch self {
        case .heartRate: return String(localized: "Heart Rate")
        case .hrv: return String(localized: "HRV")
        case .spo2: return String(localized: "SpO₂")
        case .skinTemp: return String(localized: "Skin Temperature")
        case .steps: return String(localized: "Steps")
        case .sleep: return String(localized: "Sleep")
        }
    }

    var unit: String {
        switch self {
        case .heartRate: return "bpm"
        case .hrv: return "ms"
        case .spo2: return "%"
        case .skinTemp: return "°C"
        case .steps: return "steps"
        case .sleep: return ""
        }
    }

    var offsetFormat: String { self == .skinTemp ? "%.2f" : "%.1f" }

    /// SpO₂ is stored as a fraction (0…1) on some paths; shown in percent.
    var scale: (Double) -> Double {
        self == .spo2 ? { $0 <= 1 ? $0 * 100 : $0 } : { $0 }
    }
}

/// One metric's day: each device's readings, the Combined stream, their windows and the statistics.
struct DualCompareSeries {
    let metric: DualMetric
    let ring: [DualPoint]
    let strap: [DualPoint]
    let combined: [DualPoint]

    var ringWindows: [DualPoint] { DualCompareStats.windows(ring, metric: metric) }
    var strapWindows: [DualPoint] { DualCompareStats.windows(strap, metric: metric) }
    var combinedWindows: [DualPoint] { DualCompareStats.windows(combined, metric: metric) }
    var stats: DualCompareStats { DualCompareStats.compute(ring: ring, strap: strap, combined: combined, metric: metric) }
}

/// One device's staging of a night, for the stacked sleep comparison.
struct DualCompareNight: Identifiable {
    let device: DeviceOwnershipLog.Family
    let segments: [SleepSegment]
    let kept: Bool
    let inHealth: Bool
    var id: String { "\(device.rawValue)-\(start.timeIntervalSince1970)" }
    var start: Date { segments.map(\.start).min() ?? .distantPast }
    var end: Date { segments.map(\.end).max() ?? .distantPast }
}
