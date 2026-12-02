// Fork (DualCircuit): the app-open / launch auto-sync decision, pure so it is unit-tested.
//
// Before build 113 the app-open sync went through the AUTOMATIC drain gate, which also holds every
// automatic drain from 21:00 to 07:00 and, until a morning walk is seen, 07:00–11:00 (`OvernightQuiet`).
// So opening the app in the evening or in the morning silently skipped the sync and the user had to
// tap Sync. An app open is the user being awake and looking at the app, so it now drains unless BOTH
// the session's sleep window AND the clock floor say it is the middle of the night.

import Foundation

public enum AutoSyncPolicy {
    /// Minimum spacing between automatic app-open syncs (and the throttle against a just-finished
    /// background or manual sync). Same 300 s the upstream foreground throttle used.
    public static let cooldown: TimeInterval = 300

    public enum Verdict: String, Sendable, Equatable {
        /// Start a sync now.
        case start
        /// A sync finished less than `cooldown` ago; nothing to do.
        case recentlySynced
        /// A sync, live measurement or workout already holds the link.
        case busy
        /// No saved device to sync.
        case noDevice
        /// Mid-night: the drain is deferred to wake to protect the ring's overnight sleep hand-off.
        case heldOvernight
    }

    /// Whether an app-open sync should start now. `lastSync` is the newest successful sync of the
    /// device being synced (any trigger). Order: device, busy, cooldown, overnight.
    public static func verdict(now: Date, lastSync: Date?, busy: Bool, hasDevice: Bool,
                               inSleepWindow: Bool = false, clockQuiet: Bool = false,
                               cooldown: TimeInterval = cooldown) -> Verdict {
        guard hasDevice else { return .noDevice }
        if busy { return .busy }
        if let lastSync, now.timeIntervalSince(lastSync) < cooldown, lastSync <= now { return .recentlySynced }
        if !appOpenMayDrain(inSleepWindow: inSleepWindow, clockQuiet: clockQuiet) { return .heldOvernight }
        return .start
    }

    /// An app-open drain is held only when the session's sleep window and the clock floor BOTH say
    /// night (e.g. a 03:00 glance at the phone). Evening before bedtime and the morning after wake
    /// drain at once, without waiting for a walk or 11:00.
    public static func appOpenMayDrain(inSleepWindow: Bool, clockQuiet: Bool) -> Bool {
        !(inSleepWindow && clockQuiet)
    }
}
