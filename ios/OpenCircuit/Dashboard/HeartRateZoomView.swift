// Fork (DualCircuit, build 116): heart rate over a chosen time range, in full detail.
//
// Every stored heart-rate reading in the range, from the ring and the strap (not hourly averages,
// and not the one-device-per-moment view the day charts use), drawn as a green line with the parts
// above the line (150 bpm unless changed) in red and filled down to it. The headline is the time
// spent above that line in the range; max, average and min sit under it. The math, gaps included,
// is `HeartRateRange` in OpenCircuitKit.
//
// Ranges: "Activity" (a start time, its length and a margin before and after: 1 h + 2 h + 1 h by
// default), the last 1, 4 or 12 hours, or a custom start and end of up to 24 hours. Reads through the
// store off the main actor whenever the range changes and after every finished sync (`SyncRevision`).

import SwiftUI
import SwiftData
import Charts
import OpenCircuitKit

struct HeartRateZoomView: View {

    enum Preset: String, CaseIterable, Identifiable {
        case activity, lastHour, last4Hours, last12Hours, custom
        var id: String { rawValue }
        var label: String {
            switch self {
            case .activity: return String(localized: "Activity")
            case .lastHour: return String(localized: "1 h")
            case .last4Hours: return String(localized: "4 h")
            case .last12Hours: return String(localized: "12 h")
            case .custom: return String(localized: "Custom")
            }
        }
        var hours: Double? {
            switch self {
            case .lastHour: return 1
            case .last4Hours: return 4
            case .last12Hours: return 12
            case .activity, .custom: return nil
            }
        }
    }

    enum Source: String, CaseIterable, Identifiable {
        case both, ring, strap
        var id: String { rawValue }
        var label: String {
            switch self {
            case .both: return String(localized: "Both")
            case .ring: return DeviceOwnershipLog.Family.ringConn.deviceName
            case .strap: return DeviceOwnershipLog.Family.zeppOS.deviceName
            }
        }
    }

    /// The readings in a range, split by device so the picker can show one of them.
    struct Loaded: Equatable {
        let range: DateInterval
        let ring: [HeartRateRange.Sample]
        let strap: [HeartRateRange.Sample]
    }

    /// One drawn point of the line (or its red fill).
    struct ChartPoint: Identifiable {
        let id: Int
        let run: Int
        let above: Bool
        let time: Date
        let bpm: Double
    }

    /// Everything the chart and the numbers need, worked out once per render.
    struct Display {
        let samples: [HeartRateRange.Sample]
        let stats: HeartRateRange.Stats
        let line: [ChartPoint]
        let fill: [ChartPoint]
        let dots: [ChartPoint]
    }

    static let thresholdKey = "hrZoom.threshold.v1"
    static let activityMinutesKey = "hrZoom.activityMinutes.v1"
    static let marginMinutesKey = "hrZoom.marginMinutes.v1"

    @Environment(\.modelContext) private var modelContext
    @AppStorage(HeartRateZoomView.thresholdKey) private var threshold: Double = HeartRateRange.defaultThreshold
    @AppStorage(HeartRateZoomView.activityMinutesKey) private var activityMinutes = 120
    @AppStorage(HeartRateZoomView.marginMinutesKey) private var marginMinutes = 60

    @State private var preset: Preset = .activity
    @State private var activityStart = HeartRateZoomView.defaultActivityStart()
    @State private var customStart = Date().addingTimeInterval(-4 * 3600)
    @State private var customEnd = Date()
    @State private var now = Date()
    @State private var source: Source = .both
    @State private var loaded: Loaded?
    @State private var selectedTime: Date?

    private static let lengthChoices = [30, 45, 60, 75, 90, 120, 150, 180, 240]
    private static let marginChoices = [0, 15, 30, 45, 60, 90, 120]

    /// Three hours ago on the quarter hour, so the default Activity window (1 h + 2 h + 1 h) ends now.
    static func defaultActivityStart(now: Date = Date()) -> Date {
        let back = now.addingTimeInterval(-3 * 3600)
        let quarter: TimeInterval = 15 * 60
        return Date(timeIntervalSinceReferenceDate: (back.timeIntervalSinceReferenceDate / quarter).rounded(.down) * quarter)
    }

    // MARK: Range

    /// The range to show, or nil when the custom end is not after its start.
    private var range: DateInterval? {
        switch preset {
        case .activity:
            return HeartRateRange.activityWindow(start: activityStart, length: TimeInterval(activityMinutes * 60),
                                                 before: TimeInterval(marginMinutes * 60),
                                                 after: TimeInterval(marginMinutes * 60))
        case .lastHour, .last4Hours, .last12Hours:
            let hours = preset.hours ?? 4
            return DateInterval(start: now.addingTimeInterval(-hours * 3600), end: now)
        case .custom:
            guard customEnd > customStart else { return nil }
            let end = min(customEnd, customStart.addingTimeInterval(HeartRateRange.maxSpan))
            return DateInterval(start: customStart, end: end)
        }
    }

    private struct LoadKey: Equatable {
        let range: DateInterval?
        let revision: Int
    }

    // MARK: Body

    var body: some View {
        let display = makeDisplay()
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
                rangeCard
                if let range {
                    summaryCard(display, range: range)
                    chartCard(display, range: range)
                    thresholdCard
                } else {
                    Text("Pick an end after the start.")
                        .font(.callout).foregroundStyle(.red)
                }
            }
            .padding(16)
        }
        .background(Theme.pageBackground)
        .navigationTitle("Heart Rate Zoom")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: preset) { _, _ in
            now = Date()
            selectedTime = nil
        }
        .task(id: LoadKey(range: range, revision: SyncRevision.shared.count)) { await load() }
    }

    // MARK: Cards

    private var rangeCard: some View {
        OCCard {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Range", selection: $preset) {
                    ForEach(Preset.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)

                switch preset {
                case .activity:
                    DatePicker("Activity starts", selection: $activityStart, in: ...Date(),
                               displayedComponents: [.date, .hourAndMinute])
                    Picker("Length", selection: $activityMinutes) {
                        ForEach(Self.choices(Self.lengthChoices, keeping: activityMinutes), id: \.self) {
                            Text(Self.minutesText($0)).tag($0)
                        }
                    }
                    Picker("Before and after", selection: $marginMinutes) {
                        ForEach(Self.choices(Self.marginChoices, keeping: marginMinutes), id: \.self) {
                            Text($0 == 0 ? String(localized: "None") : Self.minutesText($0)).tag($0)
                        }
                    }
                case .custom:
                    DatePicker("From", selection: $customStart, in: ...Date(),
                               displayedComponents: [.date, .hourAndMinute])
                    DatePicker("To", selection: $customEnd, in: ...Date(),
                               displayedComponents: [.date, .hourAndMinute])
                    if customEnd.timeIntervalSince(customStart) > HeartRateRange.maxSpan {
                        Text("A range can be up to 24 hours, so this shows the first 24.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                case .lastHour, .last4Hours, .last12Hours:
                    EmptyView()
                }

                if let range {
                    Text(Self.rangeText(range))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let loaded, !loaded.ring.isEmpty, !loaded.strap.isEmpty {
                    Picker("Device", selection: $source) {
                        ForEach(Source.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
            }
        }
    }

    private func summaryCard(_ display: Display, range: DateInterval) -> some View {
        let stats = display.stats
        return OCCard {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Time above \(Self.bpmText(threshold)) bpm"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                    Text(Self.durationText(stats.timeAbove))
                        .font(.system(size: 44, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(stats.timeAbove > 0 ? Color.red : Color.primary)
                    if let fraction = stats.fractionAbove {
                        Text(String(localized: "\(fraction.formatted(.percent.precision(.fractionLength(0)))) of the time with readings"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(alignment: .top) {
                    statBlock(String(localized: "Max"), stats.max)
                    Spacer()
                    statBlock(String(localized: "Average"), stats.average)
                    Spacer()
                    statBlock(String(localized: "Min"), stats.min)
                }
                if let peak = stats.peakTime {
                    Text(String(localized: "Peak at \(peak.formatted(date: .omitted, time: .shortened)) · \(String(stats.sampleCount)) readings"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func statBlock(_ label: String, _ value: Double?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value.map { Self.bpmText($0) } ?? "—")
                    .font(.title2.weight(.semibold)).monospacedDigit()
                Text("bpm").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func chartCard(_ display: Display, range: DateInterval) -> some View {
        OCCard {
            VStack(alignment: .leading, spacing: 8) {
                if loaded == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 260)
                } else if display.samples.isEmpty {
                    Text("No heart-rate readings in this range.")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    chart(display, range: range)
                        .frame(height: 280)
                        .accessibilityElement()
                        .accessibilityLabel(chartSummary(display))
                    Text("Drag across the chart to read any moment. Gaps of more than 6 minutes with no reading are left blank and never counted as time above.")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func chart(_ display: Display, range: DateInterval) -> some View {
        let selected = selectedSample(in: display.samples)
        let stride = HeartRateRange.axisStrideMinutes(for: range.duration)
        return Chart {
            ForEach(display.fill) { p in
                AreaMark(x: .value("Time", p.time),
                         yStart: .value("Threshold", threshold),
                         yEnd: .value("Heart rate", p.bpm),
                         series: .value("Run", p.run))
                    .foregroundStyle(Color.red.opacity(0.35))
                    .interpolationMethod(.linear)
            }
            ForEach(display.line) { p in
                LineMark(x: .value("Time", p.time), y: .value("Heart rate", p.bpm),
                         series: .value("Run", p.run))
                    .foregroundStyle(p.above ? Color.red : Color.green)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    .interpolationMethod(.linear)
            }
            ForEach(display.dots) { p in
                PointMark(x: .value("Time", p.time), y: .value("Heart rate", p.bpm))
                    .foregroundStyle(p.above ? Color.red : Color.green)
                    .symbolSize(16)
            }
            RuleMark(y: .value("Threshold", threshold))
                .foregroundStyle(Color.red)
                .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                .annotation(position: .top, alignment: .trailing, spacing: 2) {
                    Text(Self.bpmText(threshold))
                        .font(.caption2.weight(.semibold)).foregroundStyle(.red)
                }
            if let selected {
                RuleMark(x: .value("Selected", selected.time))
                    .foregroundStyle(Color.secondary.opacity(0.6))
                PointMark(x: .value("Selected", selected.time), y: .value("Heart rate", selected.bpm))
                    .foregroundStyle(selected.bpm > threshold ? Color.red : Color.green)
                    .symbolSize(60)
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        VStack(spacing: 0) {
                            Text("\(Self.bpmText(selected.bpm)) bpm").font(.caption.weight(.semibold))
                            Text(selected.time.formatted(date: .omitted, time: .shortened))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    }
            }
        }
        .chartXScale(domain: range.start...range.end)
        .chartYScale(domain: yDomain(display.stats))
        .chartXAxis {
            AxisMarks(values: .stride(by: .minute, count: stride)) { _ in
                AxisGridLine()
                AxisTick()
                AxisValueLabel(format: .dateTime.hour().minute())
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading)
        }
        .chartXSelection(value: $selectedTime)
    }

    private var thresholdCard: some View {
        OCCard {
            Stepper(value: $threshold, in: 100...200, step: 5) {
                Text("Line at \(Self.bpmText(threshold)) bpm")
            }
        }
    }

    // MARK: Data

    @MainActor
    private func load() async {
        guard let requested = range else { return }
        let container = modelContext.container
        let result = await Task.detached { Self.fetch(container: container, range: requested) }.value
        guard !Task.isCancelled, requested == range else { return }
        loaded = result
        if result.ring.isEmpty || result.strap.isEmpty { source = .both }
    }

    /// Every stored heart-rate row in `range`, from both devices, on a fresh context off the main actor
    /// (the `DayTimeline.fetch` pattern, through the store's own descriptor).
    nonisolated static func fetch(container: ModelContainer, range: DateInterval) -> Loaded {
        let context = ModelContext(container)
        let descriptor = LocalStore.samplesDescriptor(kind: .heartRate, from: range.start,
                                                      to: range.end.addingTimeInterval(1))
        let rows = (try? context.fetch(descriptor)) ?? []
        var ring: [HeartRateRange.Sample] = []
        var strap: [HeartRateRange.Sample] = []
        for row in rows where row.value > TrendsEngine.minValidHR {
            let sample = HeartRateRange.Sample(time: row.start, bpm: row.value)
            if row.deviceID == SyncDeviceID.ringConn.rawValue { ring.append(sample) } else { strap.append(sample) }
        }
        return Loaded(range: range, ring: ring, strap: strap)
    }

    private func makeDisplay() -> Display {
        guard let loaded, let range else {
            return Display(samples: [], stats: .empty, line: [], fill: [], dots: [])
        }
        let chosen: [HeartRateRange.Sample]
        switch source {
        case .both: chosen = loaded.ring + loaded.strap
        case .ring: chosen = loaded.ring
        case .strap: chosen = loaded.strap
        }
        let samples = HeartRateRange.merged(chosen, in: range)
        let stats = HeartRateRange.stats(samples, threshold: threshold)
        var line: [ChartPoint] = []
        var fill: [ChartPoint] = []
        var dots: [ChartPoint] = []
        var next = 0
        for run in HeartRateRange.runs(samples, threshold: threshold) {
            for p in run.points {
                let point = ChartPoint(id: next, run: run.id, above: run.above, time: p.time, bpm: p.bpm)
                next += 1
                line.append(point)
                if run.above { fill.append(point) }
                if run.points.count == 1 { dots.append(point) }
            }
        }
        return Display(samples: samples, stats: stats, line: line, fill: fill, dots: dots)
    }

    /// The reading nearest the finger, if one is within the gap cap.
    private func selectedSample(in samples: [HeartRateRange.Sample]) -> HeartRateRange.Sample? {
        guard let selectedTime, !samples.isEmpty else { return nil }
        var lo = 0, hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if samples[mid].time < selectedTime { lo = mid + 1 } else { hi = mid }
        }
        let candidates = [lo - 1, lo].filter { samples.indices.contains($0) }.map { samples[$0] }
        guard let best = candidates.min(by: {
            abs($0.time.timeIntervalSince(selectedTime)) < abs($1.time.timeIntervalSince(selectedTime))
        }), abs(best.time.timeIntervalSince(selectedTime)) <= HeartRateRange.defaultMaxGap else { return nil }
        return best
    }

    private func yDomain(_ stats: HeartRateRange.Stats) -> ClosedRange<Double> {
        let low = min(stats.min ?? threshold - 40, threshold) - 10
        let high = max(stats.max ?? threshold + 20, threshold) + 10
        let lo = max(30, (low / 10).rounded(.down) * 10)
        let hi = max(lo + 20, (high / 10).rounded(.up) * 10)
        return lo...hi
    }

    private func chartSummary(_ display: Display) -> String {
        String(localized: "Heart rate chart. \(Self.durationText(display.stats.timeAbove)) above \(Self.bpmText(threshold)) bpm, max \(display.stats.max.map { Self.bpmText($0) } ?? "—") bpm.")
    }

    // MARK: Formatting

    /// Keeps a stored choice that is no longer on the list selectable.
    private static func choices(_ base: [Int], keeping value: Int) -> [Int] {
        base.contains(value) ? base : (base + [value]).sorted()
    }

    static func bpmText(_ bpm: Double) -> String { String(Int(bpm.rounded())) }

    static func minutesText(_ minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds.rounded())
        guard whole > 0 else { return Duration.seconds(0).formatted(.units(allowed: [.minutes], width: .abbreviated)) }
        return Duration.seconds(whole).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated,
                                                        maximumUnitCount: 2))
    }

    static func rangeText(_ range: DateInterval) -> String {
        let calendar = Calendar.current
        let start = range.start.formatted(date: calendar.isDateInToday(range.start) ? .omitted : .abbreviated,
                                          time: .shortened)
        let end = calendar.isDate(range.start, inSameDayAs: range.end)
            ? range.end.formatted(date: .omitted, time: .shortened)
            : range.end.formatted(date: .abbreviated, time: .shortened)
        return String(localized: "\(start) to \(end) (\(minutesText(Int(range.duration / 60))))")
    }
}

/// The way into the zoom from the heart-rate detail.
struct HeartRateZoomEntryRow: View {
    var body: some View {
        NavigationLink {
            HeartRateZoomView()
        } label: {
            OCCard {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.title3)
                        .foregroundStyle(Color.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Zoom in on heart rate").font(.body.weight(.semibold)).foregroundStyle(.primary)
                        Text("Pick a time range, like a game with an hour either side, and see every reading and your time above 150 bpm.")
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
    }
}
