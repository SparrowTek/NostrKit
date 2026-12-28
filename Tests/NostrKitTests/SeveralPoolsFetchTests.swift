//
//  SeveralPoolsFetchTests.swift
//  NostrKitTests
//
//  One question put to several pools: what comes back, and who is waited
//  for once somebody has answered.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("Fetching from several pools at once")
struct SeveralPoolsFetchTests {

    private let clock = ContinuousClock()

    private func note(_ content: String) throws -> NostrEvent {
        let keyPair = try KeyPair.generate()
        return try keyPair.signEvent(NostrEvent(pubkey: keyPair.publicKey, kind: 1, content: content))
    }

    /// A pool with one scripted relay, which is not connected yet.
    private func makePool(_ name: String) async throws -> (pool: NostrKit.RelayPool, relay: ScriptedRelayConnection) {
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        let relay = ScriptedRelayConnection(url: "wss://127.0.0.1:1/\(name)")
        try await pool.addRelay(url: relay.url, connection: relay)
        return (pool, relay)
    }

    private func answer(_ relay: ScriptedRelayConnection, with events: [NostrEvent]) async throws {
        #expect(await eventually { await !relay.subscribeCalls.isEmpty })
        let id = try #require(await relay.subscribeCalls.last?.id)
        for event in events {
            await relay.emit(.event(subscriptionId: id, event: event))
        }
        await relay.emit(.eose(subscriptionId: id))
    }

    @Test("every pool is asked, and what two of them have comes once")
    func everyPoolOnce() async throws {
        let first = try LoopbackRelayServer()
        let second = try LoopbackRelayServer()
        let firstURL = try await first.start()
        let secondURL = try await second.start()
        defer {
            first.stop()
            second.stop()
        }
        let both = try note("on both")
        first.store([try note("on the first"), both])
        second.store([both, try note("on the second")])

        var pools: [NostrKit.RelayPool] = []
        for url in [firstURL, secondURL] {
            let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
            try await pool.addRelay(url: url)
            try await pool.connect(to: url)
            pools.append(pool)
        }
        // A pool without relays has nobody to ask, and is no reason to give up.
        pools.append(NostrKit.RelayPool())

        let asked = clock.now
        let fetched = try await NostrKit.RelayPool.fetchEvents(matching: [Filter(kinds: [1])], from: pools, timeout: 30, patience: 20)

        #expect(fetched.map(\.content).sorted() == ["on both", "on the first", "on the second"])
        #expect(clock.now - asked < .seconds(5))
        #expect(await eventually { first.closedSubscriptionIDs.count == 1 && second.closedSubscriptionIDs.count == 1 })

        for pool in pools { await pool.disconnectAll() }
    }

    @Test("once a relay has answered, the relays of the other pools are given patience and no more")
    func patienceIsShared() async throws {
        let (own, prompt) = try await makePool("prompt")
        let (others, silent) = try await makePool("silent")
        try await own.connect(to: prompt.url)
        try await others.connect(to: silent.url)

        let asked = clock.now
        let fetch = Task { try await NostrKit.RelayPool.fetchEvents(matching: [Filter(kinds: [1])], from: [others, own], timeout: 30, patience: 0.4) }
        // The silent relay sends what it has and never says that this is all.
        #expect(await eventually { await !silent.subscribeCalls.isEmpty })
        let id = try #require(await silent.subscribeCalls.last?.id)
        await silent.emit(.event(subscriptionId: id, event: try note("in time")))
        try await answer(prompt, with: [try note("at once")])

        #expect(Set(try await fetch.value.map(\.content)) == ["at once", "in time"])
        #expect(clock.now - asked >= .milliseconds(350))
        #expect(clock.now - asked < .seconds(5))
        // Both were told that it is over.
        #expect(await eventually { await prompt.closedSubscriptionIDs.count == 1 })
        #expect(await eventually { await silent.closedSubscriptionIDs.count == 1 })
    }

    @Test("a pool whose relays cannot be reached is not waited for")
    func unreachablePool() async throws {
        let (own, prompt) = try await makePool("prompt")
        let (others, down) = try await makePool("down")
        try await own.connect(to: prompt.url)
        await down.setConnectShouldFail(true)
        await #expect(throws: (any Error).self) { try await others.connect(to: down.url) }

        let asked = clock.now
        let fetch = Task { try await NostrKit.RelayPool.fetchEvents(matching: [Filter(kinds: [1])], from: [own, others], timeout: 30, patience: 20) }
        try await answer(prompt, with: [try note("one")])

        #expect(try await fetch.value.map(\.content) == ["one"])
        #expect(clock.now - asked < .seconds(5))
    }

    @Test("a relay another pool is only just connecting to is waited for")
    func relayStillBeingDialed() async throws {
        let (own, prompt) = try await makePool("prompt")
        let (others, late) = try await makePool("late")
        try await own.connect(to: prompt.url)
        await late.holdConnects()

        let fetch = Task { try await NostrKit.RelayPool.fetchEvents(matching: [Filter(kinds: [1])], from: [own, others], timeout: 30, patience: 20) }
        try await answer(prompt, with: [try note("one")])
        // Dialed only after the first answer is in: the fetch is still out.
        try await Task.sleep(for: .milliseconds(100))
        let dialing = Task { try? await others.connect(to: late.url) }
        #expect(await eventually { await late.heldConnectCount == 1 })
        await late.releaseConnects()
        try await answer(late, with: [try note("two")])

        #expect(Set(try await fetch.value.map(\.content)) == ["one", "two"])
        await dialing.value
    }

    @Test("a fetch nobody answers ends at its timeout with nothing")
    func nobodyAnswers() async throws {
        let (first, _) = try await makePool("one")
        let (second, silent) = try await makePool("two")
        try await second.connect(to: silent.url)

        let asked = clock.now
        let fetched = try await NostrKit.RelayPool.fetchEvents(matching: [Filter(kinds: [1])], from: [first, second], timeout: 0.4, patience: 0.1)

        #expect(fetched.isEmpty)
        #expect(clock.now - asked >= .milliseconds(350))
        #expect(clock.now - asked < .seconds(5))
    }

    @Test("pools without a single relay cannot be asked")
    func noRelays() async throws {
        await #expect(throws: NostrError.self) {
            try await NostrKit.RelayPool.fetchEvents(matching: [Filter(kinds: [1])], from: [NostrKit.RelayPool(), NostrKit.RelayPool()], patience: 1)
        }
        await #expect(throws: NostrError.self) {
            try await NostrKit.RelayPool.fetchEvents(matching: [Filter(kinds: [1])], from: [], patience: 1)
        }
    }

    @Test("cancelling the fetch closes the subscription in every pool")
    func cancelled() async throws {
        let (first, one) = try await makePool("one")
        let (second, two) = try await makePool("two")
        try await first.connect(to: one.url)
        try await second.connect(to: two.url)

        let fetch = Task { try await NostrKit.RelayPool.fetchEvents(matching: [Filter(kinds: [1])], from: [first, second], timeout: 30, patience: 20) }
        #expect(await eventually { await !one.subscribeCalls.isEmpty })
        #expect(await eventually { await !two.subscribeCalls.isEmpty })

        let cancelled = clock.now
        fetch.cancel()
        await #expect(throws: CancellationError.self) { try await fetch.value }
        #expect(clock.now - cancelled < .seconds(5))
        #expect(await eventually { await one.closedSubscriptionIDs.count == 1 })
        #expect(await eventually { await two.closedSubscriptionIDs.count == 1 })
    }
}
