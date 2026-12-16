// Heart rate over a chosen time range (the heart-rate zoom screen). Pure value math, so the rules
// that decide "time above the line" are covered by `swift test`.
//
// The rules:
//   • Samples are merged from every device and sorted; two readings in the same second become one
//     (their average), so a ring and a strap reading at the same instant draw one point.
//   • Time above the threshold is the time the straight line between two neighbouring samples spends
//     ABOVE the threshold (strictly over it). A pair that crosses the line contributes only the part
//     past the crossing, found by linear interpolation.
//   • A gap longer than `maxGap` between two samples counts for nothing and breaks the line: the
//     device was off, unworn or not syncing, and guessing across it would invent minutes above.
//   • Average is the mean of the merged samples; max and min are the merged extremes.

import Foundation

public enum HeartRateRange {

    /// One heart-rate reading.
    public struct Sample: Equatable, Sendable {
        public let time: Date
        public let bpm: Double
        public init(time: Date, bpm: Double) {
            self.time = time
            self.bpm = bpm
        }
    }

    /// The line the screen highlights by default (bpm).
    public static let defaultThreshold: Double = 150
    /// The longest stretch between two samples that is still joined and counted. The ring's history
    /// is 150 s epochs and the strap's is one minute, so a few missed readings are bridged, but a
    /// device that was off or unworn for longer is never guessed across.
    public static let defaultMaxGap: TimeInterval = 6 * 60
    /// The longest range the screen loads.
    public static let maxSpan: TimeInterval = 24 * 3600
    /// Readings outside this band are sensor noise, never drawn or counted.
    public static let plausibleBPM: ClosedRange<Double> = 30...240

    /// What the range held.
    public struct Stats: Equatable, Sendable {
        /// Seconds the line spent strictly above the threshold.
        public let timeAbove: TimeInterval
        /// Seconds joined by samples no more than `maxGap` apart (the time the stats can speak for).
        public let coveredTime: TimeInterval
        public let max: Double?
        public let min: Double?
        public let average: Double?
        public let sampleCount: Int
        /// When the maximum was reached (the first time, if it repeats).
        public let peakTime: Date?

        public static let empty = Stats(timeAbove: 0, coveredTime: 0, max: nil, min: nil, average: nil,
                                        sampleCount: 0, peakTime: nil)

        /// Share of the covered time spent above the threshold, 0...1, or nil with nothing covered.
        public var fractionAbove: Double? {
            coveredTime > 0 ? Swift.min(1, timeAbove / coveredTime) : nil
        }
    }

    /// A stretch of the line wholly on one side of the threshold, for drawing. Neighbouring runs on
    /// a connected line share their crossing point (at exactly the threshold), so they meet.
    public struct Run: Equatable, Sendable, Identifiable {
        public let id: Int
        public let above: Bool
        public let points: [Sample]
    }

    /// Sort, drop implausible readings, keep only `range` (when given) and merge readings that share a
    /// second into their average.
    public static func merged(_ samples: [Sample], in range: DateInterval? = nil) -> [Sample] {
        let kept = samples.filter { s in
            plausibleBPM.contains(s.bpm) && (range.map { s.time >= $0.start && s.time <= $0.end } ?? true)
        }
        .sorted { $0.time < $1.time }
        var out: [Sample] = []
        var bucket: [Sample] = []
        func flush() {
            guard let first = bucket.first else { return }
            let mean = bucket.reduce(0) { $0 + $1.bpm } / Double(bucket.count)
            out.append(Sample(time: first.time, bpm: mean))
            bucket = []
        }
        for s in kept {
            if let first = bucket.first, s.time.timeIntervalSince(first.time) >= 1 { flush() }
            bucket.append(s)
        }
        flush()
        return out
    }

    /// Seconds the straight line from `a` to `b` spends strictly above `threshold`. Zero for a
    /// pair further apart than `maxGap` or out of order.
    public static func secondsAbove(_ a: Sample, _ b: Sample, threshold: Double,
                                    maxGap: TimeInterval = defaultMaxGap) -> TimeInterval {
        let dt = b.time.timeIntervalSince(a.time)
        guard dt > 0, dt <= maxGap else { return 0 }
        let aAbove = a.bpm > threshold, bAbove = b.bpm > threshold
        switch (aAbove, bAbove) {
        case (true, true): return dt
        case (false, false): return 0
        case (true, false):
            // Above from the start until the line reaches the threshold.
            return dt * (a.bpm - threshold) / (a.bpm - b.bpm)
        case (false, true):
            // Above from the crossing to the end.
            return dt * (b.bpm - threshold) / (b.bpm - a.bpm)
        }
    }

    /// The range's numbers. `samples` must already be `merged`.
    public static func stats(_ samples: [Sample], threshold: Double = defaultThreshold,
                             maxGap: TimeInterval = defaultMaxGap) -> Stats {
        guard !samples.isEmpty else { return .empty }
        var above: TimeInterval = 0
        var covered: TimeInterval = 0
        for (a, b) in zip(samples, samples.dropFirst()) {
            let dt = b.time.timeIntervalSince(a.time)
            guard dt > 0, dt <= maxGap else { continue }
            covered += dt
            above += secondsAbove(a, b, threshold: threshold, maxGap: maxGap)
        }
        var peak = samples[0]
        var low = samples[0].bpm
        var sum = 0.0
        for s in samples {
            if s.bpm > peak.bpm { peak = s }
            low = Swift.min(low, s.bpm)
            sum += s.bpm
        }
        return Stats(timeAbove: above, coveredTime: covered, max: peak.bpm, min: low,
                     average: sum / Double(samples.count), sampleCount: samples.count, peakTime: peak.time)
    }

    /// The line cut into runs for drawing: a new run at every gap longer than `maxGap` and at every
    /// crossing of `threshold` (where both runs get the interpolated crossing point). `samples` must
    /// already be `merged`.
    public static func runs(_ samples: [Sample], threshold: Double = defaultThreshold,
                            maxGap: TimeInterval = defaultMaxGap) -> [Run] {
        var out: [Run] = []
        var current: [Sample] = []
        var currentAbove: Bool?
        func flush() {
            if let side = currentAbove, !current.isEmpty {
                out.append(Run(id: out.count, above: side, points: current))
            }
            current = []
            currentAbove = nil
        }
        var previous: Sample?
        for s in samples {
            let side = s.bpm > threshold
            if let p = previous {
                let dt = s.time.timeIntervalSince(p.time)
                if dt > maxGap {
                    flush()
                } else if let curSide = currentAbove, curSide != side, s.bpm != p.bpm {
                    let fraction = (threshold - p.bpm) / (s.bpm - p.bpm)
                    let crossing = Sample(time: p.time.addingTimeInterval(dt * Swift.max(0, Swift.min(1, fraction))),
                                          bpm: threshold)
                    if current.last != crossing { current.append(crossing) }
                    flush()
                    current = [crossing]
                    currentAbove = side
                }
            }
            if currentAbove == nil { currentAbove = side }
            current.append(s)
            previous = s
        }
        flush()
        return out
    }

    /// A readable time-axis step for a range of `span` seconds, in minutes: about four to eight labels.
    public static func axisStrideMinutes(for span: TimeInterval) -> Int {
        switch span {
        case ..<(75 * 60): return 10
        case ..<(150 * 60): return 15
        case ..<(5 * 3600): return 30
        case ..<(9 * 3600): return 60
        case ..<(14 * 3600): return 120
        default: return 180
        }
    }

    /// The window around an activity: `before` ahead of its start, its `length`, and `after` once it ends.
    public static func activityWindow(start: Date, length: TimeInterval, before: TimeInterval,
                                      after: TimeInterval) -> DateInterval {
        let from = start.addingTimeInterval(-Swift.max(0, before))
        let to = start.addingTimeInterval(Swift.max(0, length) + Swift.max(0, after))
        return DateInterval(start: from, end: Swift.max(from, to))
    }
}
