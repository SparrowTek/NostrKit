import Foundation

/// What a manager remembers of what it fetched: each value for a limited
/// time, and no more than a limited number of them.
///
/// How long a value is good for goes by when it was stored. A date inside it
/// is another matter: a profile says when it was last edited, which for most
/// profiles is long ago, and does not make it any less current.
///
/// The time is measured on a clock that keeps running while the device
/// sleeps, so an hour asleep makes a value an hour older, and setting the
/// device's clock makes it neither younger nor older.
struct ExpiringCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct Entry: Sendable {
        let value: Value
        let storedAt: ContinuousClock.Instant
    }

    /// How long a value is served after it was stored.
    let lifetime: Duration

    /// How many values are kept. Storing one more makes room: what has
    /// expired goes first, and if that is not enough, what was stored
    /// longest ago.
    let capacity: Int

    private var entries: [Key: Entry] = [:]

    /// Creates an empty cache.
    ///
    /// - Parameters:
    ///   - lifetime: How long a value is served after it was stored
    ///   - capacity: How many values are kept, at least one
    init(lifetime: Duration = .seconds(3_600), capacity: Int = 1_000) {
        self.lifetime = lifetime
        self.capacity = max(1, capacity)
    }

    /// The value stored for `key`, unless it was stored longer ago than
    /// ``lifetime``.
    subscript(key: Key) -> Value? {
        guard let entry = entries[key], isFresh(entry) else { return nil }
        return entry.value
    }

    /// How many values are held, counting those that have expired and not
    /// yet made room for others.
    var count: Int {
        entries.count
    }

    /// Stores `value` for `key`, in place of what was stored for it before.
    mutating func store(_ value: Value, for key: Key) {
        entries[key] = Entry(value: value, storedAt: .now)
        if entries.count > capacity {
            makeRoom()
        }
    }

    /// Forgets what is stored for `key`.
    mutating func remove(_ key: Key) {
        entries[key] = nil
    }

    /// Forgets everything.
    mutating func removeAll() {
        entries.removeAll()
    }

    private func isFresh(_ entry: Entry) -> Bool {
        ContinuousClock.now - entry.storedAt < lifetime
    }

    /// Drops what has expired and, if the cache is still over its capacity,
    /// the values stored longest ago — a tenth of them at least, so that a
    /// full cache does not go through all of this for every value stored.
    private mutating func makeRoom() {
        entries = entries.filter { isFresh($0.value) }

        let excess = entries.count - capacity
        guard excess > 0 else { return }

        let oldest = entries
            .sorted { $0.value.storedAt < $1.value.storedAt }
            .prefix(max(excess, capacity / 10))
        for (key, _) in oldest {
            entries[key] = nil
        }
    }
}
