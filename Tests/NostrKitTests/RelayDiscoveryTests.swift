//
//  RelayDiscoveryTests.swift
//  NostrKitTests
//
//  Finding out which relays people use, from the relay lists they publish
//  (NIP-65), against a loopback WebSocket relay.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("Relay discovery", .timeLimit(.minutes(1)))
struct RelayDiscoveryTests {

    private func makePool(connectedTo url: String) async throws -> NostrKit.RelayPool {
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)
        return pool
    }

    /// A relay list by `author`, published `age` seconds ago.
    private func relayList(
        by author: KeyPair,
        age: TimeInterval = 0,
        _ relays: [RelayPreference]
    ) throws -> NostrEvent {
        try author.signEvent(NostrEvent(
            pubkey: author.publicKey,
            createdAt: Date().addingTimeInterval(-age),
            kind: EventKind.relayList.rawValue,
            tags: relays.map { $0.toTag() },
            content: ""
        ))
    }

    private func followList(by author: KeyPair, following follows: [PublicKey]) throws -> NostrEvent {
        try author.signEvent(NostrEvent(
            pubkey: author.publicKey,
            kind: EventKind.followList.rawValue,
            tags: follows.map { ["p", $0] },
            content: ""
        ))
    }

    // MARK: - Reading relay lists

    @Test("of several versions of a relay list, the newest is the one that counts")
    func testCurrentRelayLists() throws {
        let alice = try KeyPair.generate()
        let bob = try KeyPair.generate()
        let old = try relayList(by: alice, age: 3_600, [RelayPreference(url: "wss://old.example.com")])
        let current = try relayList(by: alice, [RelayPreference(url: "wss://current.example.com", usage: .write)])
        let bobs = try relayList(by: bob, [RelayPreference(url: "wss://bob.example.com", usage: .read)])
        let note = try alice.signEvent(NostrEvent(pubkey: alice.publicKey, kind: 1, content: "not a relay list"))

        // In whatever order relays happened to send them.
        for events in [[old, current, bobs, note], [note, bobs, current, old]] {
            let lists = NostrKit.RelayDiscovery.currentRelayLists(in: events)

            #expect(Set(lists.keys) == [alice.publicKey, bob.publicKey])
            #expect(lists[alice.publicKey]?.relays == [RelayPreference(url: "wss://current.example.com", usage: .write)])
            #expect(lists[bob.publicKey]?.relays == [RelayPreference(url: "wss://bob.example.com", usage: .read)])
        }
    }

    @Test("relays are ranked by how many users list them, and are as usable as any of those users says")
    func testRecommendations() {
        let lists: [PublicKey: RelayListMetadata] = [
            "alice": RelayListMetadata(relays: [
                RelayPreference(url: "wss://shared.example.com", usage: .read),
                RelayPreference(url: "wss://alice.example.com")
            ]),
            "bob": RelayListMetadata(relays: [
                RelayPreference(url: "wss://shared.example.com", usage: .write),
                RelayPreference(url: "wss://bob.example.com", usage: .read)
            ]),
            "carol": RelayListMetadata(relays: [
                RelayPreference(url: "wss://shared.example.com", usage: .read)
            ])
        ]

        let relays = NostrKit.RelayDiscovery.recommendations(from: lists)

        // Most listed first; between equals, by address.
        #expect(relays.map(\.url) == ["wss://shared.example.com", "wss://alice.example.com", "wss://bob.example.com"])
        #expect(relays.map { $0.recommendedBy ?? [] } == [["alice", "bob", "carol"], ["alice"], ["bob"]])
        #expect(relays.allSatisfy { $0.source == .nip65 })

        // Read by Alice and Carol, written to by Bob.
        #expect(relays[0].metadata.read)
        #expect(relays[0].metadata.write)
        #expect(relays[1].metadata.read)
        #expect(relays[1].metadata.write)
        // Read by Bob, written to by nobody.
        #expect(relays[2].metadata.read)
        #expect(relays[2].metadata.write == false)

        #expect(NostrKit.RelayDiscovery.recommendations(from: [:]).isEmpty)
    }

    // MARK: - Over a socket

    @Test("a user's relays come from the newest relay list a relay has", arguments: [true, false])
    func testRelaysForUser(newestSentFirst: Bool) async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let alice = try KeyPair.generate()
        let old = try relayList(by: alice, age: 86_400, [RelayPreference(url: "wss://abandoned.example.com")])
        let current = try relayList(by: alice, [
            RelayPreference(url: "wss://inbox.example.com", usage: .read),
            RelayPreference(url: "wss://outbox.example.com", usage: .write)
        ])
        server.store(newestSentFirst ? [current, old] : [old, current])
        let pool = try await makePool(connectedTo: url)
        let discovery = NostrKit.RelayDiscovery()

        let relays = try await discovery.discoverRelaysForUser(pubkey: alice.publicKey, using: pool)

        #expect(relays.map(\.url) == ["wss://inbox.example.com", "wss://outbox.example.com"])
        #expect(relays.map(\.metadata.read) == [true, false])
        #expect(relays.map(\.metadata.write) == [false, true])
        #expect(relays.allSatisfy { $0.recommendedBy == [alice.publicKey] })

        // Found once, it is remembered: nothing more is asked of the relay.
        #expect(await discovery.getCachedRelayList(for: alice.publicKey)?.relays.count == 2)
        let requestsSoFar = server.requestCount
        _ = try await discovery.discoverRelaysForUser(pubkey: alice.publicKey, using: pool)
        #expect(server.requestCount == requestsSoFar)

        await pool.disconnectAll()
    }

    @Test("looking up a user who has published no relay list fails, and does not wait forever")
    func testUserWithoutARelayList() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.store([])
        let pool = try await makePool(connectedTo: url)
        let discovery = NostrKit.RelayDiscovery()
        let nobody = try KeyPair.generate().publicKey

        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            await #expect(throws: NostrError.self) {
                try await discovery.discoverRelaysForUser(pubkey: nobody, using: pool)
            }
        }
        // The relay said it had nothing; that is the answer.
        #expect(elapsed < .seconds(3))
        #expect(await eventually { server.closedSubscriptionIDs == server.requestedSubscriptionIDs })

        await pool.disconnectAll()
    }

    @Test("several users' relay lists are gathered into one ranking")
    func testRelaysFromUsers() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let alice = try KeyPair.generate()
        let bob = try KeyPair.generate()
        let stranger = try KeyPair.generate()
        server.store([
            try relayList(by: alice, [RelayPreference(url: "wss://shared.example.com"), RelayPreference(url: "wss://alice.example.com")]),
            try relayList(by: bob, [RelayPreference(url: "wss://shared.example.com")]),
            // Nobody asked about this one, and it gets no say.
            try relayList(by: stranger, [RelayPreference(url: "wss://spam.example.com"), RelayPreference(url: "wss://shared.example.com")])
        ])
        let pool = try await makePool(connectedTo: url)
        let discovery = NostrKit.RelayDiscovery()

        let relays = try await discovery.discoverRelaysFromUsers(
            pubkeys: [alice.publicKey, bob.publicKey],
            using: pool
        )

        #expect(relays.map(\.url) == ["wss://shared.example.com", "wss://alice.example.com"])
        #expect(relays.first?.recommendedBy.map(Set.init) == [alice.publicKey, bob.publicKey])
        #expect(await discovery.getCachedRelayList(for: stranger.publicKey) == nil)

        // And for no users at all there is nothing to ask.
        let requestsSoFar = server.requestCount
        #expect(try await discovery.discoverRelaysFromUsers(pubkeys: [], using: pool).isEmpty)
        #expect(server.requestCount == requestsSoFar)

        await pool.disconnectAll()
    }

    @Test("the relays of the people a user follows are found through the user's follow list")
    func testRelaysFromFollows() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let me = try KeyPair.generate()
        let alice = try KeyPair.generate()
        let bob = try KeyPair.generate()
        let follows = try followList(by: me, following: [alice.publicKey, bob.publicKey])
        let lists = [
            try relayList(by: alice, [RelayPreference(url: "wss://shared.example.com")]),
            try relayList(by: bob, [RelayPreference(url: "wss://shared.example.com"), RelayPreference(url: "wss://bob.example.com")])
        ]
        // A relay that answers what it is asked: the follow list to a
        // request for follow lists, relay lists to a request for those.
        server.answerRequests { subscription, request in
            let stored = request.contains(#""kinds":[3]"#) ? [follows] : lists
            return stored.compactMap { try? LoopbackRelayServer.eventFrame($0, subscription: subscription) }
                + [LoopbackRelayServer.endOfStoredEventsFrame(subscription: subscription)]
        }
        let pool = try await makePool(connectedTo: url)

        let relays = try await NostrKit.RelayDiscovery().discoverRelaysFromFollows(
            userPubkey: me.publicKey,
            using: pool
        )

        #expect(relays.map(\.url) == ["wss://shared.example.com", "wss://bob.example.com"])
        #expect(server.requestCount == 2)

        await pool.disconnectAll()
    }

    @Test("a user with no follow list, or an empty one, has no follows to ask about", arguments: [true, false])
    func testNoFollows(hasEmptyFollowList: Bool) async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let me = try KeyPair.generate()
        server.store(hasEmptyFollowList ? [try followList(by: me, following: [])] : [])
        let pool = try await makePool(connectedTo: url)

        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            await #expect(throws: NostrError.self) {
                try await NostrKit.RelayDiscovery().discoverRelaysFromFollows(userPubkey: me.publicKey, using: pool)
            }
        }
        #expect(elapsed < .seconds(3))

        await pool.disconnectAll()
    }
}
