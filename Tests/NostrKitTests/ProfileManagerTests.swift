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
        let updated = try ProfileManager.contactListTemplate(
            contacts: [alice, carol],
            relayList: [:],
            replacing: current
        )

        #expect(updated.kind == 3)
        #expect(updated.tags == [
            ["p", alice, "wss://alice.example.com", "alice"],
            ["t", "nostr"],
            ["p", carol]
        ])
        #expect(updated.content == current.content)
        #expect(updated.created_at > current.createdAt)
        #expect(ProfileManager.ContactList(from: updated.unsigned(by: me.publicKey))?.contacts == [alice, carol])
    }

    @Test("a contact list's relays are replaced when new ones are given, and a first list starts empty")
    func contactListRelays() throws {
        let current = try event(kind: 3, tags: [["p", alice]], content: "old")

        let updated = try ProfileManager.contactListTemplate(
            contacts: [alice],
            relayList: ["wss://new.example.com": ProfileManager.ContactList.RelayUsage(read: true, write: false)],
            replacing: current
        )
        #expect(try object(updated.content) == ["wss://new.example.com": ["read": true, "write": false]] as NSDictionary)

        let first = try ProfileManager.contactListTemplate(contacts: [bob, alice], relayList: [:], replacing: nil)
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

    /// The mute list with `pubkey` on it, or `nil` if that changes nothing.
    private func muting(_ pubkey: PublicKey, privately: Bool = false, in current: NostrEvent?) async throws -> UnsignedEvent? {
        try await ProfileManager.listTemplate(
            adding: .pubkey(pubkey, relay: nil, petname: nil),
            to: .mute,
            privately: privately,
            in: current,
            signer: KeyPairSigner(me)
        )
    }

    /// The mute list without `pubkey`, or `nil` if that changes nothing.
    private func unmuting(_ pubkey: PublicKey, in current: NostrEvent?) async throws -> UnsignedEvent? {
        try await ProfileManager.listTemplate(
            removing: .pubkey(pubkey, relay: nil, petname: nil),
            from: .mute,
            in: current,
            signer: KeyPairSigner(me)
        )
    }

    @Test("muting adds one entry and leaves every other entry, public and private, as it was")
    func muting() async throws {
        let current = try muteList(encryptedWith: nip44)

        let updated = try #require(try await muting(bob, in: current))

        #expect(updated.kind == 10000)
        #expect(updated.tags == current.tags + [["p", bob]])
        // The private part, untouched to the byte.
        #expect(updated.content == current.content)
        #expect(updated.created_at > current.createdAt)
    }

    @Test("muting someone who is muted already, in public or in private, changes nothing")
    func mutingTwice() async throws {
        let current = try muteList(encryptedWith: nip44)

        #expect(try await muting(alice, in: current) == nil)
        #expect(try await muting(carol, in: current) == nil)
        #expect(try await muting(alice, privately: true, in: current) == nil)
        #expect(try await muting(carol, privately: true, in: current) == nil)
    }

    @Test("the first mute makes a list of one")
    func firstMute() async throws {
        let list = try #require(try await muting(alice, in: nil))

        #expect(list.tags == [["p", alice]])
        #expect(list.content.isEmpty)
        #expect(try await unmuting(alice, in: nil) == nil)
    }

    @Test("muting in private adds the entry where only the owner can read it, and keeps what is there")
    func mutingPrivately() async throws {
        let current = try muteList(encryptedWith: nip44)

        let updated = try #require(try await muting(bob, privately: true, in: current))

        #expect(updated.tags == current.tags)
        #expect(!updated.content.contains(bob))
        #expect(try NIP51.decryptPrivateItems(from: updated.content, keyPair: me) == [
            ["p", carol], ["word", "spoilers"], ["x", "something else"], ["p", bob]
        ])

        // A first private mute makes a list with nothing in its tags.
        let first = try #require(try await muting(bob, privately: true, in: nil))
        #expect(first.tags.isEmpty)
        #expect(try NIP51.decryptPrivateItems(from: first.content, keyPair: me) == [["p", bob]])
    }

    @Test("unmuting removes the entry from the public part and leaves the rest")
    func unmutingAPublicEntry() async throws {
        let current = try muteList(encryptedWith: nip44)

        let updated = try #require(try await unmuting(alice, in: current))

        #expect(updated.tags == current.tags.filter { $0 != ["p", alice] })
        #expect(updated.content == current.content)
        #expect(try await unmuting(bob, in: current) == nil)
    }

    @Test("unmuting someone muted in private removes them there and keeps the other private entries")
    func unmutingAPrivateEntry() async throws {
        for encrypt in [nip44, { try self.me.encrypt(message: $0, to: self.me.publicKey) }] {
            let current = try muteList(encryptedWith: encrypt)

            let updated = try #require(try await unmuting(carol, in: current))

            #expect(updated.tags == current.tags)
            #expect(try NIP51.decryptPrivateItems(from: updated.content, keyPair: me) == [["word", "spoilers"], ["x", "something else"]])
            // Written back the way lists are encrypted now.
            #expect(!updated.content.contains("?iv="))
        }
    }

    @Test("a private part that cannot be read is neither rewritten nor guessed at")
    func unreadablePrivatePart() async throws {
        let current = try event(kind: 10000, tags: [["p", alice]], content: "not something that decrypts")

        // Alice is in the part that can be read, and comes off it.
        let updated = try #require(try await unmuting(alice, in: current))
        #expect(updated.tags.isEmpty)
        #expect(updated.content == current.content)

        // Whether Bob is on the list cannot be told.
        await #expect(throws: (any Error).self) {
            try await unmuting(bob, in: current)
        }
        // Muting him in public is safe either way.
        let muted = try #require(try await muting(bob, in: current))
        #expect(muted.tags == [["p", alice], ["p", bob]])
        #expect(muted.content == current.content)
        // In private it would mean writing the private part anew, without
        // what is in it.
        await #expect(throws: (any Error).self) {
            try await muting(bob, privately: true, in: current)
        }
    }

    // MARK: - Lists

    @Test("setting a list's public items leaves its private part, and the tags that are not items, as they were")
    func settingPublicItems() async throws {
        let current = try muteList(encryptedWith: nip44)

        let updated = try await ProfileManager.listTemplate(
            type: .mute,
            items: [.pubkey(bob, relay: nil, petname: nil), .word("spam")],
            name: nil,
            encrypted: false,
            replacing: current,
            signer: KeyPairSigner(me)
        )

        #expect(updated.kind == 10000)
        #expect(updated.tags == [["future", "tag"], ["p", bob], ["word", "spam"]])
        #expect(updated.content == current.content)
        #expect(updated.created_at > current.createdAt)
    }

    @Test("setting a list's private items leaves its public part, and the private tags that are not items, as they were")
    func settingPrivateItems() async throws {
        for encrypt in [nip44, { try self.me.encrypt(message: $0, to: self.me.publicKey) }] {
            let current = try muteList(encryptedWith: encrypt)

            let updated = try await ProfileManager.listTemplate(
                type: .mute,
                items: [.pubkey(bob, relay: nil, petname: nil)],
                name: "Muted",
                encrypted: true,
                replacing: current,
                signer: KeyPairSigner(me)
            )

            #expect(updated.tags == [["name", "Muted"]] + current.tags)
            #expect(try NIP51.decryptPrivateItems(from: updated.content, keyPair: me) == [["x", "something else"], ["p", bob]])
            #expect(!updated.content.contains("?iv="))

            // No private items, and nothing else in private: no private part.
            let emptied = try await ProfileManager.listTemplate(
                type: .mute,
                items: [],
                name: nil,
                encrypted: true,
                replacing: try event(kind: 10000, tags: [["p", alice]], content: try encrypt(#"[["p","\#(carol)"]]"#)),
                signer: KeyPairSigner(me)
            )
            #expect(emptied.tags == [["p", alice]])
            #expect(emptied.content.isEmpty)
        }
    }

    @Test("a private part that cannot be read is not replaced by a set of private items")
    func settingPrivateItemsNeedsThePrivatePart() async throws {
        let current = try event(kind: 10000, tags: [["p", alice]], content: "not something that decrypts")

        await #expect(throws: (any Error).self) {
            try await ProfileManager.listTemplate(
                type: .mute,
                items: [.pubkey(bob, relay: nil, petname: nil)],
                name: nil,
                encrypted: true,
                replacing: current,
                signer: KeyPairSigner(me)
            )
        }
    }

    @Test("a URL is written as a relay in a list of relays, and as a reference everywhere else")
    func urlsInLists() async throws {
        let page = ProfileManager.UserList.ListItem.relay("https://example.com/page")
        let relay = ProfileManager.UserList.ListItem.relay("wss://relay.example.com")

        #expect(page.tag(in: .bookmark) == ["r", "https://example.com/page"])
        #expect(relay.tag(in: .searchRelays) == ["relay", "wss://relay.example.com"])
        #expect(relay.tag(in: .blockedRelays) == ["relay", "wss://relay.example.com"])

        // A bookmarked page stays a bookmarked page when another is added.
        let bookmarks = try event(kind: 10003, tags: [["e", String(repeating: "cd", count: 32)], ["r", "https://example.com/page"]])
        let added = try #require(try await ProfileManager.listTemplate(
            adding: .relay("https://example.com/other"),
            to: .bookmark,
            in: bookmarks,
            signer: KeyPairSigner(me)
        ))
        #expect(added.tags == bookmarks.tags + [["r", "https://example.com/other"]])

        // A relay this library wrote the old way is found, and taken off.
        let searchRelays = try event(kind: 10007, tags: [["r", "wss://old.example.com"], ["relay", "wss://relay.example.com"]])
        #expect(try await ProfileManager.listTemplate(
            adding: .relay("wss://old.example.com"),
            to: .searchRelays,
            in: searchRelays,
            signer: KeyPairSigner(me)
        ) == nil)
        let removed = try #require(try await ProfileManager.listTemplate(
            removing: .relay("wss://old.example.com"),
            from: .searchRelays,
            in: searchRelays,
            signer: KeyPairSigner(me)
        ))
        #expect(removed.tags == [["relay", "wss://relay.example.com"]])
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
