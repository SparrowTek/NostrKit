//
//  RelayScopedSubscriptionTests.swift
//  NostrKitTests
//
//  Subscriptions and fetches that name the relays they are for, against
//  loopback WebSocket relays: the `REQ` reaches the relays named and no
//  others, when it is made, when a relay comes back, and when the pool grows.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("Subscriptions on named relays, over real sockets")
struct RelayScopedSubscriptionTests {

    /// A relay that is up, and its address.
    private struct Relay {
        let server: LoopbackRelayServer
        let url: String

        static func started(storing events: [NostrEvent] = []) async throws -> Relay {
            let server = try LoopbackRelayServer()
            let url = try await server.start()
            server.store(events)
            return Relay(server: server, url: url)
        }
    }

    private func makePool(connectedTo relays: [Relay]) async throws -> NostrKit.RelayPool {
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        for relay in relays {
            try await pool.addRelay(url: relay.url)
            try await pool.connect(to: relay.url)
        }
        return pool
    }

    private func note(_ content: String) throws -> NostrEvent {
        let keyPair = try KeyPair.generate()
        return try keyPair.signEvent(NostrEvent(pubkey: keyPair.publicKey, kind: 1, content: content))
    }

    // MARK: - Where the REQ goes

    @Test("the REQ goes to the relay that is named, and to no other")
    func requestReachesOnlyTheNamedRelay() async throws {
        let named = try await Relay.started()
        let other = try await Relay.started()
        defer { named.server.stop(); other.server.stop() }
        let pool = try await makePool(connectedTo: [named, other])

        let subscription = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "scoped", relays: [named.url])
        #expect(subscription.relayURLs == [named.url])
        #expect(await eventually { named.server.requestedSubscriptionIDs == ["scoped"] })

        // Something the other relay does get, sent after: when it has
        // arrived there, a `REQ` for "scoped" would have arrived before it.
        _ = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "everywhere")
        #expect(await eventually { other.server.requestedSubscriptionIDs.contains("everywhere") })
        #expect(other.server.requestedSubscriptionIDs == ["everywhere"])
        #expect(await eventually { named.server.requestedSubscriptionIDs == ["scoped", "everywhere"] })

        await pool.disconnectAll()
    }

    @Test("a fetch from named relays returns what they have, and nothing the others have")
    func fetchFromNamedRelays() async throws {
        let first = try note("on the first relay")
        let second = try note("on the second relay")
        let third = try note("on the third relay")
        let relays = [
            try await Relay.started(storing: [first]),
            try await Relay.started(storing: [second]),
            try await Relay.started(storing: [third])
        ]
        defer { relays.forEach { $0.server.stop() } }
        let pool = try await makePool(connectedTo: relays)

        let fromSecond = try await pool.fetchEvents(matching: [Filter(kinds: [1])], from: [relays[1].url], timeout: 10)
        #expect(fromSecond.map(\.id) == [second.id])

        let fromTwo = try await pool.fetchEvents(matching: [Filter(kinds: [1])], from: [relays[0].url, relays[2].url], timeout: 10)
        #expect(Set(fromTwo.map(\.id)) == [first.id, third.id])

        let fromAll = try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 10)
        #expect(Set(fromAll.map(\.id)) == [first.id, second.id, third.id])

        // The relay that was not named was asked once: by the last fetch.
        #expect(relays[1].server.requestCount == 2)
        #expect(relays[0].server.requestCount == 2)

        // Each fetch closed what it opened, where it opened it.
        #expect(await eventually { relays[1].server.closedSubscriptionIDs.count == 2 })
        #expect(Set(relays[1].server.closedSubscriptionIDs) == Set(relays[1].server.requestedSubscriptionIDs))

        await pool.disconnectAll()
    }

    @Test("a relay marked as not read from is asked when it is named")
    func namingOverridesTheReadMarker() async throws {
        let stored = try note("kept on a relay the pool only writes to")
        let writeOnly = try await Relay.started(storing: [stored])
        defer { writeOnly.server.stop() }
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        try await pool.addRelay(url: writeOnly.url, metadata: NostrKit.RelayPool.RelayMetadata(read: false, write: true))
        try await pool.connect(to: writeOnly.url)

        // Asked of the pool as a whole, the relay is passed over.
        #expect(try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 0.3).isEmpty)
        #expect(writeOnly.server.requestCount == 0)

        // Asked by name, it answers.
        let fetched = try await pool.fetchEvents(matching: [Filter(kinds: [1])], from: [writeOnly.url], timeout: 10)
        #expect(fetched.map(\.id) == [stored.id])

        await pool.disconnectAll()
    }

    // MARK: - Over time

    @Test("the subscription is taken up again when its relay comes back, and not by the others")
    func resubscribesOnItsOwnRelayOnly() async throws {
        let named = try await Relay.started()
        let other = try await Relay.started()
        defer { named.server.stop(); other.server.stop() }
        let pool = try await makePool(connectedTo: [named, other])

        _ = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "scoped", relays: [named.url])
        #expect(await eventually { named.server.requestCount == 1 })

        // Both relays drop the client, and it connects to both again.
        named.server.dropConnections()
        other.server.dropConnections()
        #expect(await eventually { await pool.connectedRelays.isEmpty })
        try await pool.connect(to: other.url)
        try await pool.connect(to: named.url)

        #expect(await eventually { named.server.requestedSubscriptionIDs == ["scoped", "scoped"] })
        #expect(other.server.requestCount == 0)

        await pool.disconnectAll()
    }

    @Test("a relay that joins the pool later is not asked, and one that is named before it connects is")
    func relaysThatComeLater() async throws {
        let named = try await Relay.started()
        let late = try await Relay.started()
        defer { named.server.stop(); late.server.stop() }

        // The named relay is in the pool and not connected when the
        // subscription is made.
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        try await pool.addRelay(url: named.url)
        _ = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "scoped", relays: [named.url])
        #expect(named.server.requestCount == 0)

        try await pool.connect(to: named.url)
        #expect(await eventually { named.server.requestedSubscriptionIDs == ["scoped"] })

        // A relay added afterwards is none of the subscription's business.
        try await pool.addRelay(url: late.url)
        try await pool.connect(to: late.url)
        _ = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "everywhere")
        #expect(await eventually { late.server.requestedSubscriptionIDs.contains("everywhere") })
        #expect(late.server.requestedSubscriptionIDs == ["everywhere"])

        await pool.disconnectAll()
    }

    @Test("events arrive from the named relay as they are published there")
    func liveEventsFromTheNamedRelay() async throws {
        let named = try await Relay.started()
        let other = try await Relay.started()
        defer { named.server.stop(); other.server.stop() }
        let pool = try await makePool(connectedTo: [named, other])

        let subscription = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "scoped", relays: [named.url])
        let everywhere = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "everywhere")
        let recorder = StreamRecorder<NostrEvent>()
        let recording = Task { await recorder.record(await subscription.events) }
        let everywhereRecorder = StreamRecorder<NostrEvent>()
        let everywhereRecording = Task { await everywhereRecorder.record(await everywhere.events) }
        #expect(await eventually { named.server.requestCount == 2 && other.server.requestCount == 1 })

        let wanted = try note("from the relay that was asked")
        named.server.send(try LoopbackRelayServer.eventFrame(wanted, subscription: "scoped"))
        #expect(await eventually { await recorder.elements.contains { $0.id == wanted.id } })

        // The other relay sends an event under the same subscription id. It
        // was never asked, and what it volunteers is not taken. The event it
        // sends after that, for the subscription it does have, says when the
        // first has been dealt with: a socket delivers in order.
        let unasked = try note("from a relay that was not asked")
        let marker = try note("for the subscription that is open there")
        other.server.send(try LoopbackRelayServer.eventFrame(unasked, subscription: "scoped"))
        other.server.send(try LoopbackRelayServer.eventFrame(marker, subscription: "everywhere"))
        #expect(await eventually { await everywhereRecorder.elements.contains { $0.id == marker.id } })

        #expect(await recorder.elements.map(\.id) == [wanted.id])

        await pool.closeSubscription(id: subscription.id)
        await pool.closeSubscription(id: everywhere.id)
        await recording.value
        await everywhereRecording.value
        await pool.disconnectAll()
    }

    // MARK: - Refusals

    @Test("naming a relay that is not in the pool is an error, not a subscription to nothing")
    func strangerIsRefused() async throws {
        let known = try await Relay.started()
        defer { known.server.stop() }
        let pool = try await makePool(connectedTo: [known])

        await #expect(throws: NostrError.self) {
            try await pool.subscribe(filters: [Filter(kinds: [1])], relays: [known.url, "wss://not-in-the-pool.example"])
        }
        await #expect(throws: NostrError.self) {
            try await pool.fetchEvents(matching: [Filter(kinds: [1])], from: ["wss://not-in-the-pool.example"])
        }
        await #expect(throws: NostrError.self) {
            try await pool.subscribe(filters: [Filter(kinds: [1])], relays: [])
        }

        // Nothing was sent on account of a refused subscription.
        #expect(known.server.requestCount == 0)

        await pool.disconnectAll()
    }
}
