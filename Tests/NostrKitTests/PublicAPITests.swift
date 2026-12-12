//
//  PublicAPITests.swift
//  NostrKitTests
//
//  What an app can reach. This file imports NostrKit the way an app does —
//  without `@testable`, and without CoreNostr beside it — so it compiles only
//  as long as the entry points the documentation shows are public.
//

import Testing
import Foundation
import NostrKit

@Suite("What an app can reach with `import NostrKit`")
struct PublicAPITests {

    @Test("the pool an app gets by that name is NostrKit's")
    func relayPool() async throws {
        // CoreNostr has an older class of the same name. An app that imports
        // NostrKit alone must get this one: only this one has these members.
        let pool = RelayPool(configuration: RelayPool.Configuration(autoReconnect: false))
        try await pool.addRelay(url: "wss://relay.example.com", metadata: RelayPool.RelayMetadata(read: true, write: false))

        #expect(await pool.connectedRelays.isEmpty)
        await pool.removeRelay(url: "wss://relay.example.com")
        await pool.disconnectAll()
    }

    @Test("relay discovery can be created, and told about a relay by hand")
    func relayDiscovery() async throws {
        let discovery = RelayDiscovery()
        #expect(await !discovery.bootstrapRelays.isEmpty)
        #expect(await discovery.getCachedRelayList(for: String(repeating: "a", count: 64)) == nil)

        let typedIn = RelayDiscovery.DiscoveredRelay(url: "wss://relay.example.com", source: .manual)
        #expect(typedIn.metadata.read)
        #expect(typedIn.metadata.write)
        #expect(typedIn.recommendedBy == nil)

        let pool = RelayPool(configuration: RelayPool.Configuration(autoReconnect: false))
        let added = try await pool.addDiscoveredRelays([typedIn, typedIn], limit: 1)
        #expect(added == ["wss://relay.example.com"])
        await pool.disconnectAll()
    }

    @Test("the pieces a relay connection is kept up with can be created")
    func resilience() async {
        let configuration = ResilienceConfiguration(initialDelay: 1, maxDelay: 4, backoffMultiplier: 2, jitterFactor: 0, maxAttempts: 3)

        let backoff = BackoffManager(config: configuration)
        #expect(await backoff.nextDelay() == 1)
        #expect(await backoff.nextDelay() == 2)

        let subscriptions = SubscriptionStateManager()
        await subscriptions.recordSubscription(id: "feed", filters: [Filter(kinds: [1])])
        #expect(await subscriptions.count == 1)

        let relay = ResilientRelayService(url: "wss://relay.example.com", config: configuration)
        #expect(await !relay.state.isConnected)
    }

    @Test("caches, queries and what was received can be described")
    func values() async throws {
        let cache = EventCache(configuration: .memory(maxEvents: 10))
        #expect(await cache.statistics().totalEvents == 0)

        let filter = QueryBuilder().textNotes().hashtags("Nostr").limit(5).build()
        #expect(filter.kinds == [1])
        #expect(filter.limit == 5)

        let received = EncryptionManager.EncryptedContent(content: "payload", method: .nip44)
        #expect(received.ephemeralKey == nil)

        let key = EncryptionManager.GroupKey(groupId: "club", key: Data(repeating: 1, count: 32), createdAt: Date(), members: [], version: 1)
        #expect(key.version == 1)
    }
}
