import Foundation
import OpenCircuitKit

/// Per-minute restlessness for a Helio-owned night, from the strap's activity stream
/// (`intensity` and `steps`). The hypnogram still trusts the `0x48` stage table; this strip
/// is only the Movement chart the ring already shows, which was empty on strap nights
/// because `saveHelioNight` never wrote `movementLevels`.
public enum HelioMovement {

    /// A minute with this many steps is painted `.active` (same cut as `HelioInBedLeadIn.stepsThatEndIt`:
    /// turning over is a few steps; walking is not).
    public static let walkStepCut = HelioInBedLeadIn.stepsThatEndIt

    /// Of minutes that moved at all, this percentile of combined energy becomes `.active`.
    /// Matches the ring chart's `SleepDetailMetrics.activePercentile`.
    public static let activePercentile = SleepDetailMetrics.activePercentile

    /// One still/light/active level (0/1/2) per activity minute inside `window`, oldest first.
    /// Minutes the strap did not report are omitted (no fabricated still bars).
    public static func levels(minutes: [ZeppActivityMinute], in window: DateInterval) -> [Int] {
        let scoped = minutes.filter { $0.time >= window.start && $0.time < window.end }
            .sorted { $0.time < $1.time }
        let energies = scoped.map(energy)
        let cut = derivedActiveCut(energies)
        return zip(scoped, energies).map { minute, mag in
            if mag <= 0 { return SleepDetailMetrics.MovementLevel.still.rawValue }
            if minute.steps >= walkStepCut || mag >= cut {
                return SleepDetailMetrics.MovementLevel.active.rawValue
            }
            return SleepDetailMetrics.MovementLevel.light.rawValue
        }
    }

    /// Combined restlessness of one minute: intensity (0…255) plus a small weight on steps so a
    /// one- or two-step turn is visible as Light without becoming Active.
    public static func energy(_ minute: ZeppActivityMinute) -> Int {
        Int(minute.intensity) + Int(minute.steps) * 4
    }

    static func derivedActiveCut(_ energies: [Int]) -> Int {
        let positive = energies.filter { $0 > 0 }.sorted()
        guard !positive.isEmpty else { return .max }
        let idx = Int((Double(positive.count - 1) * activePercentile).rounded())
        return positive[idx]
    }
}
