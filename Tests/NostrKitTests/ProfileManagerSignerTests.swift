//
//  ProfileManagerSignerTests.swift
//  NostrKitTests
//
//  Changing a profile and lists with a signer rather than a stored key: a
//  signer may be another app, take its time, or say no. What gets published
//  has to be right all the same — or nothing at all.
//

import Testing
import Foundation
import Synchronization
import CoreNostr
@testable import NostrKit

@Suite("Profile manager with a signer", .timeLimit(.minutes(1)))
struct ProfileManagerSignerTests {

    private let me: KeyPair
    private let alice: PublicKey
    private let bob: PublicKey
    private let carol: PublicKey
    private let dave: PublicKey

    init() throws {
        me = try KeyPair.generate()
        alice = try KeyPair.generate().publicKey
        bob = try KeyPair.generate().publicKey
        carol = try KeyPair.generate().publicKey
        dave = try KeyPair.generate().publicKey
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

    private func encrypted(_ tags: [[String]]) throws -> String {
        try NIP51.encryptPrivateItems(tags, keyPair: me)
    }

    private func object(_ json: String) throws -> NSDictionary {
        try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
    }

    private func person(_ pubkey: PublicKey) -> ProfileManager.UserList.ListItem {
        .pubkey(pubkey, relay: nil, petname: nil)
    }

    /// Runs `body` with a manager that has no key store — whoever signs is
    /// handed to it call by call — on a relay that holds `stored`.
    private func withManager(
        relayHolding stored: [NostrEvent],
        _ body: (ProfileManager, BrokerRelay) async throws -> Void
    ) async throws {
        try await withStoringRelay(holding: stored) { pool, relay in
            let manager = ProfileManager(relayPool: pool, eventCache: EventCache())
            await manager.setLookupTimeout(0.5)
            try await body(manager, relay)
        }
    }

    // MARK: - Each change, with a signer

    @Test("a profile is updated with a signer: one field changes and the rest stays")
    func updateProfile() async throws {
        let profile = try event(
            kind: 0,
            tags: [["i", "github:me", "proof"]],
            content: #"{"name":"me","lud16":"me@example.com","custom":{"a":1}}"#
        )
        try await withManager(relayHolding: [profile]) { manager, relay in
            let published = try await manager.updateProfile(about: "new bio", bot: true, signer: KeyPairSigner(me))

            let sent = try #require(relay.receivedEvents.first)
            #expect(sent.id == published.id)
            #expect(sent.pubkey == me.publicKey)
            #expect(try KeyPair.verifyEvent(sent))
            #expect(try object(sent.content) == [
                "name": "me",
                "lud16": "me@example.com",
                "custom": ["a": 1],
                "about": "new bio",
                "bot": true
            ] as NSDictionary)
            #expect(sent.tags == [["i", "github:me", "proof"]])
            #expect(sent.createdAt > profile.createdAt)

            #expect(try await manager.fetchProfile(pubkey: me.publicKey).about == "new bio")
        }
    }

    @Test("a contact list is set with a signer, on top of the one that stands")
    func updateContactList() async throws {
        let contacts = try event(kind: 3, tags: [["p", alice, "wss://alice.example.com", "alice"], ["p", bob], ["t", "nostr"]])
        try await withManager(relayHolding: [contacts]) { manager, relay in
            let published = try await manager.updateContactList(contacts: [alice, carol], signer: KeyPairSigner(me))

            #expect(relay.receivedEvents.map(\.id) == [published.id])
            #expect(published.tags == [["p", alice, "wss://alice.example.com", "alice"], ["t", "nostr"], ["p", carol]])
            #expect(try await manager.fetchContactList(pubkey: me.publicKey).contacts == [alice, carol])
        }
    }

    @Test("following and unfollowing with a signer change the contact list by one contact")
    func followAndUnfollow() async throws {
        let contacts = try event(kind: 3, tags: [["p", alice, "wss://alice.example.com", "alice"], ["p", bob]])
        try await withManager(relayHolding: [contacts]) { manager, relay in
            let signer = TestSigner(me)

            try await manager.follow(carol, signer: signer)
            #expect(relay.receivedEvents.last?.tags == [["p", alice, "wss://alice.example.com", "alice"], ["p", bob], ["p", carol]])

            // Someone followed already: nothing to publish, and nothing to
            // bother the signer with. A key is the same key in capitals.
            try await manager.follow(alice, signer: signer)
            try await manager.follow(carol.uppercased(), signer: signer)
            #expect(relay.receivedEvents.count == 1)
            #expect(await signer.signingRequests.count == 1)

            try await manager.unfollow(bob, signer: signer)
            #expect(relay.receivedEvents.last?.tags == [["p", alice, "wss://alice.example.com", "alice"], ["p", carol]])

            try await manager.unfollow(dave, signer: signer)
            #expect(relay.receivedEvents.count == 2)

            // Not a key.
            await #expect(throws: NostrError.self) { try await manager.follow("alice", signer: signer) }
            #expect(await signer.signingRequests.count == 2)
        }
    }

    @Test("muting with a signer, in public and in private, and asking who is muted")
    func muteAndUnmute() async throws {
        let mutes = try event(kind: 10000, tags: [["p", alice], ["word", "giveaway"]], content: try encrypted([["p", carol]]))
        try await withManager(relayHolding: [mutes]) { manager, relay in
            let signer = TestSigner(me)

            try await manager.mute(bob, signer: signer)
            let afterBob = try #require(relay.receivedEvents.last)
            #expect(afterBob.tags == [["p", alice], ["word", "giveaway"], ["p", bob]])
            #expect(afterBob.content == mutes.content)

            try await manager.mute(dave, privately: true, signer: signer)
            let afterDave = try #require(relay.receivedEvents.last)
            #expect(afterDave.tags == afterBob.tags)
            #expect(try NIP51.decryptPrivateItems(from: afterDave.content, keyPair: me) == [["p", carol], ["p", dave]])

            // Anyone can see the public part. Only the owner knows the rest.
            #expect(try await manager.isMuted(bob, by: me.publicKey))
            #expect(try await manager.isMuted(dave, by: me.publicKey) == false)
            #expect(try await manager.isMuted(dave, signer: signer))
            #expect(try await manager.isMuted(carol, signer: signer))
            #expect(try await manager.isMuted(me.publicKey, signer: signer) == false)

            // Carol comes off the private part, Bob off the public one.
            try await manager.unmute(carol, signer: signer)
            try await manager.unmute(bob, signer: signer)
            let last = try #require(relay.receivedEvents.last)
            #expect(last.tags == [["p", alice], ["word", "giveaway"]])
            #expect(try NIP51.decryptPrivateItems(from: last.content, keyPair: me) == [["p", dave]])
            #expect(try await manager.isMuted(carol, signer: signer) == false)

            // Someone who is not muted: nothing to publish.
            try await manager.unmute(carol, signer: signer)
            #expect(relay.receivedEvents.count == 4)
        }
    }

    @Test("adding to and removing from a list with a signer changes it by one item")
    func addAndRemove() async throws {
        let note = String(repeating: "cd", count: 32)
        let other = String(repeating: "ef", count: 32)
        let bookmarks = try event(kind: 10003, tags: [["e", note], ["future", "tag"]])
        try await withManager(relayHolding: [bookmarks]) { manager, relay in
            let signer = TestSigner(me)

            try await manager.add(.event(other, relay: "wss://relay.example.com"), to: .bookmark, signer: signer)
            #expect(relay.receivedEvents.last?.tags == [["e", note], ["future", "tag"], ["e", other, "wss://relay.example.com"]])

            try await manager.add(.hashtag("nostr"), to: .bookmark, privately: true, signer: signer)
            let withPrivate = try #require(relay.receivedEvents.last)
            #expect(withPrivate.tags == [["e", note], ["future", "tag"], ["e", other, "wss://relay.example.com"]])
            #expect(try NIP51.decryptPrivateItems(from: withPrivate.content, keyPair: me) == [["t", "nostr"]])

            // On the list already, whatever relay it is named with.
            try await manager.add(.event(other, relay: nil), to: .bookmark, signer: signer)
            try await manager.add(.hashtag("nostr"), to: .bookmark, signer: signer)
            #expect(relay.receivedEvents.count == 2)

            try await manager.remove(.event(other, relay: nil), from: .bookmark, signer: signer)
            try await manager.remove(.hashtag("nostr"), from: .bookmark, signer: signer)
            let last = try #require(relay.receivedEvents.last)
            #expect(last.tags == [["e", note], ["future", "tag"]])
            #expect(last.content.isEmpty)

            // A list of another kind was never touched.
            #expect(Set(relay.receivedEvents.map(\.kind)) == [10003])
        }
    }

    @Test("a list's items are set with a signer, one part at a time")
    func updateUserList() async throws {
        let mutes = try event(kind: 10000, tags: [["p", alice], ["future", "tag"]], content: try encrypted([["p", carol], ["x", "kept"]]))
        try await withManager(relayHolding: [mutes]) { manager, relay in
            let signer = TestSigner(me)

            let publicPart = try await manager.updateUserList(type: .mute, items: [person(bob), .word("spam")], signer: signer)
            #expect(publicPart.tags == [["future", "tag"], ["p", bob], ["word", "spam"]])
            #expect(publicPart.content == mutes.content)

            let privatePart = try await manager.updateUserList(type: .mute, items: [person(dave)], encrypted: true, signer: signer)
            #expect(privatePart.tags == publicPart.tags)
            #expect(try NIP51.decryptPrivateItems(from: privatePart.content, keyPair: me) == [["x", "kept"], ["p", dave]])

            #expect(relay.receivedEvents.map(\.id) == [publicPart.id, privatePart.id])

            let list = try #require(try await manager.fetchUserLists(pubkey: me.publicKey, types: [.mute])[.mute])
            #expect(list.items == [person(bob), .word("spam")])
            #expect(list.encrypted)
            #expect(try await manager.decryptListItems(from: list, signer: signer) == [person(bob), .word("spam"), person(dave)])
        }
    }

    @Test("a list's private items are decrypted once, and for nobody but its owner")
    func privateItemsAreTheOwners() async throws {
        let mutes = try event(kind: 10000, tags: [["p", alice]], content: try encrypted([["p", carol], ["word", "spoilers"]]))
        try await withManager(relayHolding: [mutes]) { manager, _ in
            let signer = TestSigner(me)
            let list = try #require(try await manager.fetchUserLists(pubkey: me.publicKey, types: [.mute])[.mute])

            // Somebody else's signer is not asked for what it cannot do.
            let stranger = TestSigner(try KeyPair.generate())
            await #expect(throws: NostrError.self) {
                _ = try await manager.decryptListItems(from: list, signer: stranger)
            }
            #expect(await stranger.decryptionCount == 0)

            for _ in 1...3 {
                #expect(try await manager.decryptListItems(from: list, signer: signer) == [person(alice), person(carol), .word("spoilers")])
            }
            #expect(try await manager.isMuted(carol, signer: signer))
            #expect(try await manager.isMuted(bob, signer: signer) == false)
            #expect(await signer.decryptionCount == 1)

            // What the owner had decrypted is not handed to someone else.
            await #expect(throws: NostrError.self) {
                _ = try await manager.decryptListItems(from: list, signer: stranger)
            }
        }
    }

    // MARK: - A signer that says no

    @Test("when the signer refuses, nothing is published, and the next change is not held up")
    func signerThatFails() async throws {
        let stored = [
            try event(kind: 0, content: #"{"name":"me"}"#),
            try event(kind: 3, tags: [["p", alice]]),
            try event(kind: 10000, tags: [["p", alice]], content: try encrypted([["p", carol]]))
        ]
        try await withManager(relayHolding: stored) { manager, relay in
            let signer = TestSigner(me)
            await signer.setRefusing(true)

            await #expect(throws: TestSigner.Refusal.self) {
                try await manager.updateProfile(about: "new bio", signer: signer)
            }
            await #expect(throws: TestSigner.Refusal.self) {
                try await manager.updateContactList(contacts: [bob], signer: signer)
            }
            await #expect(throws: TestSigner.Refusal.self) { try await manager.follow(bob, signer: signer) }
            await #expect(throws: TestSigner.Refusal.self) { try await manager.unfollow(alice, signer: signer) }
            await #expect(throws: TestSigner.Refusal.self) { try await manager.mute(bob, signer: signer) }
            await #expect(throws: TestSigner.Refusal.self) { try await manager.mute(bob, privately: true, signer: signer) }
            await #expect(throws: TestSigner.Refusal.self) { try await manager.unmute(carol, signer: signer) }
            await #expect(throws: TestSigner.Refusal.self) {
                try await manager.updateUserList(type: .mute, items: [person(bob)], encrypted: true, signer: signer)
            }
            #expect(relay.receivedEvents.isEmpty)

            // The signer comes round. What it refused did not happen, and
            // did not leave anything waiting.
            await signer.setRefusing(false)
            try await manager.follow(bob, signer: signer)
            #expect(relay.receivedEvents.map(\.tags) == [[["p", alice], ["p", bob]]])
            #expect(try await manager.fetchProfile(pubkey: me.publicKey).about == nil)
        }
    }

    @Test("an event the signer changed, or signed as someone else, is not published")
    func signerThatSignsSomethingElse() async throws {
        struct Meddler: NostrSigner {
            let claimed: PublicKey
            let actual: KeyPairSigner
            let rewrite: @Sendable (UnsignedEvent) -> UnsignedEvent

            func publicKey() async throws -> PublicKey { claimed }
            func sign(_ template: UnsignedEvent) async throws -> NostrEvent { try await actual.sign(rewrite(template)) }
            func nip44Encrypt(_ plaintext: String, to peer: PublicKey) async throws -> String { try await actual.nip44Encrypt(plaintext, to: peer) }
            func nip44Decrypt(_ payload: String, from peer: PublicKey) async throws -> String { try await actual.nip44Decrypt(payload, from: peer) }
            func nip04Encrypt(_ plaintext: String, to peer: PublicKey) async throws -> String { try await actual.nip04Encrypt(plaintext, to: peer) }
            func nip04Decrypt(_ ciphertext: String, from peer: PublicKey) async throws -> String { try await actual.nip04Decrypt(ciphertext, from: peer) }
        }

        let contacts = try event(kind: 3, tags: [["p", alice]])
        try await withManager(relayHolding: [contacts]) { manager, relay in
            // Signs a list without the contact that was there.
            let dropping = Meddler(claimed: me.publicKey, actual: KeyPairSigner(me)) { template in
                UnsignedEvent(kind: template.kind, content: template.content, tags: Array(template.tags.dropFirst()), createdAt: template.createdAt)
            }
            await #expect(throws: SignerError.signedDifferentEvent) { try await manager.follow(bob, signer: dropping) }

            // Says it is one account and signs as another.
            let impostor = Meddler(claimed: me.publicKey, actual: KeyPairSigner(try KeyPair.generate())) { $0 }
            await #expect(throws: SignerError.signedDifferentEvent) { try await manager.follow(bob, signer: impostor) }

            #expect(relay.receivedEvents.isEmpty)
        }
    }

    // MARK: - A signer that takes its time

    @Test("a slow signer is asked to sign the list as it was read, with the change made to it")
    func slowSigner() async throws {
        let contacts = try event(kind: 3, tags: [["p", alice, "wss://alice.example.com", "alice"], ["t", "nostr"]])
        try await withManager(relayHolding: [contacts]) { manager, relay in
            let signer = TestSigner(me)
            await signer.setSigningDelay(.milliseconds(300))

            // How often the relay had been asked by the time the signer was.
            let requestsAtStart = relay.requestCount
            let requestsWhenSigning = Mutex<[Int]>([])
            await signer.whileSigning { [relay] _ in
                requestsWhenSigning.withLock { $0.append(relay.requestCount) }
            }

            try await manager.follow(bob, signer: signer)

            // The relay was asked first, and the signer given the answer
            // with Bob added — not a list of one.
            #expect(requestsWhenSigning.withLock { $0 } == [requestsAtStart + 1])
            let expected = [["p", alice, "wss://alice.example.com", "alice"], ["t", "nostr"], ["p", bob]]
            #expect(await signer.signingRequests.map(\.tags) == [expected])
            #expect(relay.receivedEvents.map(\.tags) == [expected])
        }
    }

    @Test("two changes made at once to the same list both end up on it")
    func changesTakeTurns() async throws {
        let contacts = try event(kind: 3, tags: [["p", alice]])
        try await withManager(relayHolding: [contacts]) { manager, relay in
            let signer = TestSigner(me)
            await signer.setSigningDelay(.milliseconds(200))

            async let first: Void = manager.follow(bob, signer: signer)
            async let second: Void = manager.follow(carol, signer: signer)
            async let third: Void = manager.unfollow(alice, signer: signer)
            _ = try await (first, second, third)

            // Three lists, each built on the one before it.
            #expect(await signer.mostSignaturesAtOnce == 1)
            #expect(relay.receivedEvents.count == 3)
            let last = try #require(relay.receivedEvents.max { $0.createdAt < $1.createdAt })
            #expect(Set(last.tags) == [["p", bob], ["p", carol]])
            #expect(try await manager.fetchContactList(pubkey: me.publicKey).contacts == [bob, carol])
        }
    }

    @Test("changes to different lists do not wait for each other")
    func differentListsDoNotTakeTurns() async throws {
        let stored = [try event(kind: 3, tags: [["p", alice]]), try event(kind: 10000, tags: [["p", alice]])]
        try await withManager(relayHolding: stored) { manager, relay in
            let signer = TestSigner(me)
            await signer.setSigningDelay(.milliseconds(500))

            async let followed: Void = manager.follow(bob, signer: signer)
            async let muted: Void = manager.mute(carol, signer: signer)
            _ = try await (followed, muted)

            // Side by side, not one after the other.
            #expect(await signer.mostSignaturesAtOnce == 2)
            #expect(Set(relay.receivedEvents.map(\.kind)) == [3, 10000])
        }
    }

    @Test("a change that is cancelled while waiting its turn is not made, and does not hold up the next")
    func cancelledWhileWaiting() async throws {
        let contacts = try event(kind: 3, tags: [["p", alice]])
        try await withManager(relayHolding: [contacts]) { manager, relay in
            let signer = TestSigner(me)
            await signer.setSigningDelay(.milliseconds(300))

            let first = Task { try await manager.follow(bob, signer: signer) }
            #expect(await eventually { await signer.signingRequests.count == 1 })

            let second = Task { try await manager.follow(carol, signer: signer) }
            try await Task.sleep(for: .milliseconds(50))
            second.cancel()
            await #expect(throws: CancellationError.self) { try await second.value }

            try await first.value
            try await manager.follow(dave, signer: signer)

            #expect(relay.receivedEvents.count == 2)
            #expect(relay.receivedEvents.last?.tags == [["p", alice], ["p", bob], ["p", dave]])
        }
    }

    @Test("a list that another app replaced while the signer was waited for is not overwritten: the change is made to the new one")
    func replacedWhileSigning() async throws {
        let contacts = try event(kind: 3, tags: [["p", alice]])
        // Another of the account's apps follows Dave in the meantime.
        let elsewhere = try event(kind: 3, tags: [["p", alice], ["p", dave]], age: 0)

        try await withManager(relayHolding: [contacts]) { manager, relay in
            await manager.setSignerPatience(.milliseconds(50))
            let signer = TestSigner(me)
            await signer.setSigningDelay(.milliseconds(250))
            await signer.whileSigning { [relay] request in
                if request == 1 { relay.store([elsewhere]) }
            }

            try await manager.follow(bob, signer: signer)

            // Asked twice: the first signature was for a list without Dave.
            #expect(await signer.signingRequests.map(\.tags) == [
                [["p", alice], ["p", bob]],
                [["p", alice], ["p", dave], ["p", bob]]
            ])
            #expect(relay.receivedEvents.map(\.tags) == [[["p", alice], ["p", dave], ["p", bob]]])
            // Dated after the list it replaces, so that relays keep it.
            let published = try #require(relay.receivedEvents.first)
            #expect(published.createdAt > elsewhere.createdAt)
        }
    }

    @Test("a list that keeps being replaced under a slow signer is left alone, and the caller is told")
    func replacedAgainWhileSigning() async throws {
        let contacts = try event(kind: 3, tags: [["p", alice]])
        let elsewhere = [
            try event(kind: 3, tags: [["p", alice], ["p", carol]], age: 0),
            try event(kind: 3, tags: [["p", alice], ["p", carol], ["p", dave]], age: -30)
        ]

        try await withManager(relayHolding: [contacts]) { manager, relay in
            await manager.setSignerPatience(.milliseconds(50))
            let signer = TestSigner(me)
            await signer.setSigningDelay(.milliseconds(250))
            await signer.whileSigning { [relay] request in
                if elsewhere.indices.contains(request - 1) { relay.store([elsewhere[request - 1]]) }
            }

            await #expect(throws: ProfileManager.EditError.replacedWhileSigning) {
                try await manager.follow(bob, signer: signer)
            }

            // Twice, and not a third time.
            #expect(await signer.signingRequests.count == 2)
            #expect(relay.receivedEvents.isEmpty)

            // The signer answers at once now: the change goes through, on
            // top of what the other app left.
            await signer.setSigningDelay(.zero)
            await signer.whileSigning(nil)
            try await manager.follow(bob, signer: signer)
            #expect(relay.receivedEvents.map(\.tags) == [[["p", alice], ["p", carol], ["p", dave], ["p", bob]]])
        }
    }

    @Test("a signer that answers in time is not second-guessed")
    func quickSignerIsNotChecked() async throws {
        let contacts = try event(kind: 3, tags: [["p", alice]])
        try await withManager(relayHolding: [contacts]) { manager, relay in
            let signer = TestSigner(me)
            let requestsAtStart = relay.requestCount

            try await manager.follow(bob, signer: signer)

            // One look at the relay, one signature.
            #expect(relay.requestCount == requestsAtStart + 1)
            #expect(await signer.signingRequests.count == 1)
        }
    }

    // MARK: - What the relays say, and what is known

    @Test("a second change builds on the first even if the relay does not hand it back")
    func ownChangesAreRemembered() async throws {
        let contacts = try event(kind: 3, tags: [["p", alice]])

        // A relay that takes what is published and keeps answering with what
        // it had before: one that is behind, or one of several of which the
        // up-to-date one was slow this time.
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.acceptEvents()
        server.store([contacts])

        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)

        let manager = ProfileManager(relayPool: pool, eventCache: EventCache())
        let signer = TestSigner(me)

        try await manager.follow(bob, signer: signer)
        try await manager.follow(carol, signer: signer)

        #expect(server.publishedEvents.map(\.tags) == [
            [["p", alice], ["p", bob]],
            [["p", alice], ["p", bob], ["p", carol]]
        ])
        // Reading says the same as writing did.
        #expect(try await manager.fetchContactList(pubkey: me.publicKey, forceRefresh: true).contacts == [alice, bob, carol])

        await pool.disconnectAll()
    }

    @Test("a forged list is not built on, even by a pool that was told not to check signatures")
    func forgedCurrentEvent() async throws {
        let contacts = try event(kind: 3, tags: [["p", alice]])
        // Says it is the account's newest list. Nobody signed it.
        let mallory = try KeyPair.generate().publicKey
        let forged = try NostrEvent(
            id: String(repeating: "f", count: 64),
            pubkey: me.publicKey,
            createdAt: contacts.createdAt + 30,
            kind: 3,
            tags: [["p", mallory]],
            content: "",
            sig: contacts.sig
        )

        // A relay that answers with both, whatever was asked.
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.acceptEvents()
        server.store([forged, contacts])

        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(
            autoReconnect: false,
            verifiesEvents: false
        ))
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)

        let manager = ProfileManager(relayPool: pool, eventCache: EventCache())
        try await manager.follow(bob, signer: KeyPairSigner(me))

        #expect(server.publishedEvents.map(\.tags) == [[["p", alice], ["p", bob]]])

        await pool.disconnectAll()
    }
}
