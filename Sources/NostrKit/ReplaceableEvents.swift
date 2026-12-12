import Foundation
import CoreNostr

// A profile, a follow list, a mute list, an article: each is one event that
// takes the place of the one before it. Relays do not all learn of a
// replacement, so asking several of them can bring back several versions.

extension NostrEvent {
    /// Whether a relay holding both this event and `other` as versions of
    /// the same replaceable event keeps this one (NIP-01): the one created
    /// later, and of two created in the same second the one with the lower
    /// id.
    func replaces(_ other: NostrEvent) -> Bool {
        createdAt == other.createdAt ? id < other.id : createdAt > other.createdAt
    }
}

extension Sequence<NostrEvent> {
    /// Of several versions of one replaceable event, the one that stands.
    var newestVersion: NostrEvent? {
        self.max { older, newer in newer.replaces(older) }
    }
}
