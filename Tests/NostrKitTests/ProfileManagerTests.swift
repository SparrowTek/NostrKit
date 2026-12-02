//
//  ProfileManagerTests.swift
//  NostrKitTests
//
//  Changing a profile, a contact list or a mute list. Each of them is one
//  event that replaces the one before it whole, so a change that does not
//  start from what is there erases what it did not know about.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("Profile manager", .timeLimit(.minutes(1)))
struct ProfileManagerTests {

    private let me: KeyPair
    private let alice: PublicKey
    private let bob: PublicKey
    private let carol: PublicKey

    init() throws {
        me = try KeyPair.generate()
        alice = try KeyPair.generate().publicKey
        bob = try KeyPair.generate().publicKey
        carol = try KeyPair.generate().publicKey
    }

    private func event(kind: Int, tags: [[String]] = [], content: String = "", age: TimeInterval = 60) throws -> NostrEvent {
        try me.signEvent(NostrEvent(
            pubkey: me.publicKey,
            createdAt: Date().addingTimeInterval(-age),
            kind: kind,
            tags: tags,
            content: content
        ))
    }

    private func object(_ json: String) throws -> NSDictionary {
        try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
    }

    // MARK: - Profiles

    @Test("changing one field of a profile leaves the rest as it was, whatever it holds")
    func profileContentIsMerged() throws {
        let current = #"{"name":"me","picture":"https://example.com/me.jpg","lud16":"me@example.com","birthday":{"year":1990,"month":5},"pronouns":"they","verified":true,"languages":["en","nl"]}"#

        let updated = try ProfileManager.profileContent(changing: ["about": "new bio"], in: current)

        var expected = try object(current) as? [String: Any] ?? [:]
        expected["about"] = "new bio"
        #expect(try object(updated) == expected as NSDictionary)
    }

    @Test("a profile field is replaced by a new value and removed by an empty one")
    func profileFieldsAreSetAndRemoved() throws {
        let current = #"{"name":"me","about":"old bio","website":"https://example.com","bot":false}"#

        let updated = try ProfileManager.profileContent(
            changing: ["about": "new bio", "website": "", "bot": true, "nip05": "me@example.com"],
            in: current
        )

        #expect(try object(updated) == ["name": "me", "about": "new bio", "bot": true, "nip05": "me@example.com"] as NSDictionary)
        // With no profile to start from, the changes are the profile.
        #expect(try object(ProfileManager.profileContent(changing: ["name": "new"], in: nil)) == ["name": "new"] as NSDictionary)
    }

    @Test("an event that replaces another is dated after it")
    func replacementDate() throws {
        let aheadOfTheClock = try event(kind: 0, age: -300)
        let old = try event(kind: 0, age: 3_600)

        let afterFuture = ProfileManager.replacementDate(after: aheadOfTheClock)
        #expect(Int64(afterFuture.timeIntervalSince1970) > aheadOfTheClock.createdAt)

        #expect(abs(ProfileManager.replacementDate(after: old).timeIntervalSinceNow) < 5)
        #expect(abs(ProfileManager.replacementDate(after: nil).timeIntervalSinceNow) < 5)
    }

    // MARK: - Contact lists

    @Test("a contact list keeps what it says about the contacts that stay, and everything that is not a contact")
    func contactListIsCarriedOver() throws {
        let current = try event(
            kind: 3,
            tags: [
                ["p", alice, "wss://alice.example.com", "alice"],
                ["p", bob],
                ["t", "nostr"],
                ["p", alice]
            ],
            content: #"{"wss://relay.example.com":{"read":true,"write":true}}"#
        )

        // Bob is dropped and Carol added.
        let updated = try ProfileManager.contactListEvent(
            contacts: [alice, carol],
            relayList: [:],
            replacing: current,
            keyPair: me
        )

        #expect(updated.kind == 3)
        #expect(updated.tags == [
            ["p", alice, "wss://alice.example.com", "alice"],
            ["t", "nostr"],
            ["p", carol]
        ])
        #expect(updated.content == current.content)
        #expect(updated.createdAt > current.createdAt)
        #expect(ProfileManager.ContactList(from: updated)?.contacts == [alice, carol])
    }

    @Test("a contact list's relays are replaced when new ones are given, and a first list starts empty")
    func contactListRelays() throws {
        let current = try event(kind: 3, tags: [["p", alice]], content: "old")

        let updated = try ProfileManager.contactListEvent(
            contacts: [alice],
            relayList: ["wss://new.example.com": ProfileManager.ContactList.RelayUsage(read: true, write: false)],
            replacing: current,
            keyPair: me
        )
        #expect(try object(updated.content) == ["wss://new.example.com": ["read": true, "write": false]] as NSDictionary)

        let first = try ProfileManager.contactListEvent(contacts: [bob, alice], relayList: [:], replacing: nil, keyPair: me)
        #expect(first.tags == [alice, bob].sorted().map { ["p", $0] })
        #expect(first.content.isEmpty)
    }

    // MARK: - Mute lists

    /// A mute list with public entries of several kinds, and Carol and a
    /// word muted in private.
    private func muteList(encryptedWith encrypt: (String) throws -> String) throws -> NostrEvent {
        let privateTags = [["p", carol], ["word", "spoilers"], ["x", "something else"]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: privateTags), as: UTF8.self)
        return try event(
            kind: 10000,
            tags: [["p", alice], ["t", "politics"], ["word", "giveaway"], ["e", String(repeating: "ab", count: 32)], ["future", "tag"]],
            content: try encrypt(json)
        )
    }

    private func nip44(_ json: String) throws -> String {
        try me.encryptNIP44(message: json, to: me.publicKey)
    }

    @Test("muting adds one entry and leaves every other entry, public and private, as it was")
    func muting() throws {
        let current = try muteList(encryptedWith: nip44)

        let updated = try #require(try ProfileManager.muteListEvent(muting: bob, in: current, keyPair: me))

        #expect(updated.kind == 10000)
        #expect(updated.tags == current.tags + [["p", bob]])
        // The private part, untouched to the byte.
        #expect(updated.content == current.content)
        #expect(updated.createdAt > current.createdAt)
    }

    @Test("muting someone who is muted already, in public or in private, changes nothing")
    func mutingTwice() throws {
        let current = try muteList(encryptedWith: nip44)

        #expect(try ProfileManager.muteListEvent(muting: alice, in: current, keyPair: me) == nil)
        #expect(try ProfileManager.muteListEvent(muting: carol, in: current, keyPair: me) == nil)
    }

    @Test("the first mute makes a list of one")
    func firstMute() throws {
        let list = try #require(try ProfileManager.muteListEvent(muting: alice, in: nil, keyPair: me))

        #expect(list.tags == [["p", alice]])
        #expect(list.content.isEmpty)
        #expect(try ProfileManager.muteListEvent(unmuting: alice, in: nil, keyPair: me) == nil)
    }

    @Test("unmuting removes the entry from the public part and leaves the rest")
    func unmutingAPublicEntry() throws {
        let current = try muteList(encryptedWith: nip44)

        let updated = try #require(try ProfileManager.muteListEvent(unmuting: alice, in: current, keyPair: me))

        #expect(updated.tags == current.tags.filter { $0 != ["p", alice] })
        #expect(updated.content == current.content)
        #expect(try ProfileManager.muteListEvent(unmuting: bob, in: current, keyPair: me) == nil)
    }

    @Test("unmuting someone muted in private removes them there and keeps the other private entries")
    func unmutingAPrivateEntry() throws {
        for encrypt in [nip44, { try self.me.encrypt(message: $0, to: self.me.publicKey) }] {
            let current = try muteList(encryptedWith: encrypt)

            let updated = try #require(try ProfileManager.muteListEvent(unmuting: carol, in: current, keyPair: me))

            #expect(updated.tags == current.tags)
            #expect(try ProfileManager.privateTags(in: updated.content, keyPair: me) == [["word", "spoilers"], ["x", "something else"]])
            // Written back the way lists are encrypted now.
            #expect(!updated.content.contains("?iv="))
        }
    }

    @Test("a private part that cannot be read is neither rewritten nor guessed at")
    func unreadablePrivatePart() throws {
        let current = try event(kind: 10000, tags: [["p", alice]], content: "not something that decrypts")

        // Alice is in the part that can be read, and comes off it.
        let updated = try #require(try ProfileManager.muteListEvent(unmuting: alice, in: current, keyPair: me))
        #expect(updated.tags.isEmpty)
        #expect(updated.content == current.content)

        // Whether Bob is on the list cannot be told.
        #expect(throws: (any Error).self) {
            try ProfileManager.muteListEvent(unmuting: bob, in: current, keyPair: me)
        }
        // Muting him is safe either way.
        let muted = try #require(try ProfileManager.muteListEvent(muting: bob, in: current, keyPair: me))
        #expect(muted.tags == [["p", alice], ["p", bob]])
        #expect(muted.content == current.content)
    }

    // MARK: - Against a relay

    /// Runs `body` with a manager that signs as `me`, connected to a relay
    /// that has `stored`, takes what is published to it, and serves that
    /// too from then on.
    private func withManager(
        relayStoring stored: [NostrEvent],
        answering: Bool = true,
        _ body: (ProfileManager, LoopbackRelayServer) async throws -> Void
    ) async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.acceptEvents()
        if answering {
            // What it has of the kinds that were asked for, and then EOSE.
            server.answerRequests { [weak server] subscription, request in
                let held = stored + (server?.publishedEvents ?? [])
                let matching = held.filter { Self.kinds(askedForIn: request).contains($0.kind) }
                return matching.compactMap { try? LoopbackRelayServer.eventFrame($0, subscription: subscription) }
                    + [LoopbackRelayServer.endOfStoredEventsFrame(subscription: subscription)]
            }
        }

        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)

        try await withIsolatedKeyStore { keyStore in
            try await keyStore.store(me, for: "main")
            let manager = ProfileManager(relayPool: pool, eventCache: EventCache(), keyStore: keyStore)
            // A relay that stays silent is waited for this long, not five
            // seconds.
            await manager.setLookupTimeout(0.5)
            try await body(manager, server)
        }
        await pool.disconnectAll()
    }

    /// The kinds a client's `REQ` frame asks for, in any of its filters.
    private static func kinds(askedForIn request: String) -> Set<Int> {
        guard let parts = try? JSONSerialization.jsonObject(with: Data(request.utf8)) as? [Any] else { return [] }
        let filters = parts.dropFirst(2).compactMap { $0 as? [String: Any] }
        return Set(filters.flatMap { $0["kinds"] as? [Int] ?? [] })
    }

    @Test("updating one profile field publishes the whole profile, with that field changed")
    func updateProfileKeepsTheRest() async throws {
        let profile = try event(
            kind: 0,
            tags: [["i", "github:me", "proof"]],
            content: #"{"name":"me","picture":"https://example.com/me.jpg","lud16":"me@example.com","custom":{"a":1}}"#
        )
        try await withManager(relayStoring: [profile]) { manager, server in
            let published = try await manager.updateProfile(about: "new bio", using: "main")

            let sent = try #require(server.publishedEvents.first)
            #expect(sent.id == published.id)
            #expect(sent.kind == 0)
            #expect(try object(sent.content) == [
                "name": "me",
                "picture": "https://example.com/me.jpg",
                "lud16": "me@example.com",
                "custom": ["a": 1],
                "about": "new bio"
            ] as NSDictionary)
            // The identities attached to the profile stay attached.
            #expect(sent.tags == [["i", "github:me", "proof"]])
            #expect(sent.createdAt > profile.createdAt)

            let fetched = try await manager.fetchProfile(pubkey: me.publicKey)
            #expect(fetched.about == "new bio")
        }
    }

    @Test("a profile that cannot be read is not replaced")
    func updateProfileNeedsTheCurrentProfile() async throws {
        // The relay takes requests and never answers them.
        try await withManager(relayStoring: [], answering: false) { manager, server in
            await #expect(throws: NostrError.self) {
                try await manager.updateProfile(about: "new bio", using: "main")
            }
            #expect(server.publishedEvents.isEmpty)
        }
    }

    @Test("following and unfollowing change the contact list on the relays by one contact")
    func followAndUnfollow() async throws {
        let contacts = try event(kind: 3, tags: [["p", alice, "wss://alice.example.com", "alice"], ["p", bob]])
        try await withManager(relayStoring: [contacts]) { manager, server in
            try await manager.follow(carol, using: "main")

            let afterFollow = try #require(server.publishedEvents.last)
            #expect(afterFollow.tags == [["p", alice, "wss://alice.example.com", "alice"], ["p", bob], ["p", carol]])

            // Following someone already followed publishes nothing.
            try await manager.follow(alice, using: "main")
            #expect(server.publishedEvents.count == 1)

            // Not a key.
            await #expect(throws: NostrError.self) { try await manager.follow("alice", using: "main") }
            #expect(server.publishedEvents.count == 1)
        }

        try await withManager(relayStoring: [contacts]) { manager, server in
            try await manager.unfollow(bob, using: "main")
            #expect(server.publishedEvents.last?.tags == [["p", alice, "wss://alice.example.com", "alice"]])

            try await manager.unfollow(carol, using: "main")
            #expect(server.publishedEvents.count == 1)
        }
    }

    @Test("following is refused when the contact list cannot be read, rather than publishing a list of one")
    func followNeedsTheCurrentList() async throws {
        try await withManager(relayStoring: [], answering: false) { manager, server in
            await #expect(throws: NostrError.self) {
                try await manager.follow(alice, using: "main")
            }
            await #expect(throws: NostrError.self) {
                _ = try await manager.fetchContactList(pubkey: me.publicKey)
            }
            #expect(server.publishedEvents.isEmpty)
        }
    }

    @Test("muting someone after looking at another list keeps the mute list")
    func muteAfterFetchingAnotherList() async throws {
        let mutes = try event(kind: 10000, tags: [["p", alice], ["p", bob], ["word", "giveaway"]])
        let bookmarks = try event(kind: 10003, tags: [["e", String(repeating: "cd", count: 32)]])
        try await withManager(relayStoring: [mutes, bookmarks]) { manager, server in
            // Only the bookmarks are asked for, and cached.
            let lists = try await manager.fetchUserLists(pubkey: me.publicKey, types: [.bookmark])
            #expect(lists.keys.map(\.rawValue) == ["bookmark"])
            // That the mute list was not asked about does not mean there is none.
            #expect(try await manager.isMuted(alice, by: me.publicKey))

            try await manager.mute(carol, using: "main")

            let published = try #require(server.publishedEvents.last)
            #expect(published.kind == 10000)
            #expect(published.tags == [["p", alice], ["p", bob], ["word", "giveaway"], ["p", carol]])
            #expect(try await manager.isMuted(carol, by: me.publicKey))

            try await manager.unmute(alice, using: "main")
            #expect(server.publishedEvents.last?.tags == [["p", bob], ["word", "giveaway"], ["p", carol]])
        }
    }

    @Test("a profile that was fetched is served from the cache, however long ago it was last edited")
    func profilesAreCached() async throws {
        let profile = try event(kind: 0, content: #"{"name":"me"}"#, age: 2 * 365 * 86_400)
        try await withManager(relayStoring: [profile]) { manager, server in
            let first = try await manager.fetchProfile(pubkey: me.publicKey)
            #expect(first.name == "me")
            let requests = server.requestCount

            for _ in 1...3 {
                let again = try await manager.fetchProfile(pubkey: me.publicKey)
                #expect(again.name == "me")
            }
            #expect(server.requestCount == requests)

            let refreshed = try await manager.fetchProfile(pubkey: me.publicKey, forceRefresh: true)
            #expect(refreshed.name == "me")
            #expect(server.requestCount == requests + 1)
        }
    }
}
