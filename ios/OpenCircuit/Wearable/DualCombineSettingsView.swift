import SwiftUI
import OpenCircuitKit

/// DualCircuit: Profile ▸ Device, Dual-Device Mode on — how overlapping readings are combined
/// (Priority or Weighted Average), the per-metric weights, and the way to the Compare view.
struct DualCombineSection: View {
    @State private var mode = DualDeviceMode.combineMode()
    @State private var percents: [DualMetric: Int] = DualCombineSection.loadPercents()

    static func loadPercents() -> [DualMetric: Int] {
        var out: [DualMetric: Int] = [:]
        for metric in DualBlend.metrics { out[metric] = DualDeviceMode.strapPercent(metric) }
        return out
    }

    static func name(_ metric: DualMetric) -> String {
        switch metric {
        case .heartRate: return String(localized: "Heart Rate")
        case .hrv: return String(localized: "HRV")
        case .spo2: return String(localized: "SpO₂")
        case .skinTemperature: return String(localized: "Skin Temperature")
        case .steps: return String(localized: "Steps")
        default: return metric.rawValue
        }
    }

    var body: some View {
        Section {
            Picker("Overlapping readings", selection: $mode) {
                Text("Priority").tag(DualCombineMode.priority)
                Text("Weighted Average").tag(DualCombineMode.weighted)
            }
            .pickerStyle(.segmented)
            .onChange(of: mode) { _, newMode in DualDeviceMode.setCombineMode(newMode) }
            NavigationLink {
                DualCompareView()
            } label: {
                Label("Compare devices", systemImage: "chart.line.uptrend.xyaxis")
            }
        } header: {
            Text("Combining both devices")
        } footer: {
            Text(mode == .priority ? Self.priorityFooter : Self.weightedFooter)
        }
        if mode == .weighted {
            Section {
                ForEach(DualBlend.metrics, id: \.self) { metric in
                    weightRow(metric)
                }
                Button("Reset all to 50/50") {
                    DualDeviceMode.resetWeights(even: true)
                    percents = Self.loadPercents()
                }
                Button("Restore defaults") {
                    DualDeviceMode.resetWeights(even: false)
                    percents = Self.loadPercents()
                }
            } header: {
                Text("Weights (RingConn vs Helio Strap)")
            } footer: {
                Text(Self.weightsFooter)
            }
        }
    }

    private func weightRow(_ metric: DualMetric) -> some View {
        let strap = percents[metric] ?? 50
        let binding = Binding<Double>(
            get: { Double(percents[metric] ?? 50) },
            set: { newValue in
                let snapped = Int((newValue / 5).rounded()) * 5
                percents[metric] = snapped
                DualDeviceMode.setStrapPercent(snapped, for: metric)
            })
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(Self.name(metric))
                Spacer()
                Text("Ring \(100 - strap)% · Strap \(strap)%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: binding, in: 0...100, step: 5) {
                Text(Self.name(metric))
            } minimumValueLabel: {
                Text("Ring").font(.caption2)
            } maximumValueLabel: {
                Text("Strap").font(.caption2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    static let priorityFooter = String(localized: "Priority: where both devices recorded the same window, one device's reading is used (heart rate and steps from the strap; HRV, SpO₂ and skin temperature from the ring). Where only one device recorded, its reading fills the gap.")
    static let weightedFooter = String(localized: "Weighted Average: where both devices recorded the same window, their readings are mixed by the weights below and written to Apple Health once. Where only one device recorded, it counts 100 %. Sleep always comes from one device per night (the strap when it staged the night), because sleep stages can't be averaged.")
    static let weightsFooter = String(localized: "Each window's value = Ring % × the ring's reading + Strap % × the strap's. Changes apply to readings written from now on; what is already in Apple Health stays.")
}
