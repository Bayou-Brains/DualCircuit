import Foundation

/// In-progress or recently-ended nap candidates that are not yet confirmed (the open-tail
/// wait, especially evening sleep that must not be frozen as a nap). Written by the ring's
/// nap pass; the Sleep card shows them as "possible nap, confirming…". No Health write.
enum PendingNapStore {
    static let key = "nap.pending.v1"
    /// Bumped whenever the list changes so SwiftUI views that read `@AppStorage` refresh.
    static let revisionKey = "nap.pending.revision"

    struct Item: Equatable, Codable, Identifiable {
        var start: Date
        var end: Date
        var asleepMin: Int
        var id: TimeInterval { start.timeIntervalSince1970 }
    }

    static func load(defaults: UserDefaults = .standard) -> [Item] {
        guard let data = defaults.data(forKey: key),
              let items = try? JSONDecoder().decode([Item].self, from: data) else { return [] }
        return items.sorted { $0.start < $1.start }
    }

    static func save(_ items: [Item], defaults: UserDefaults = .standard) {
        let unique = Dictionary(items.map { ($0.start, $0) }, uniquingKeysWith: { _, last in last })
            .values.sorted { $0.start < $1.start }
        let data = (try? JSONEncoder().encode(unique)) ?? Data()
        defaults.set(data, forKey: key)
        defaults.set(defaults.integer(forKey: revisionKey) &+ 1, forKey: revisionKey)
    }

    static func clear(defaults: UserDefaults = .standard) {
        save([], defaults: defaults)
    }
}
