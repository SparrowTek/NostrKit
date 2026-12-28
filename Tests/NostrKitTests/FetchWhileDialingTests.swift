//
//  FetchWhileDialingTests.swift
//  NostrKitTests
//
//  Asking a pool whose relays are not all up yet — the moment after an app
//  was opened, when everything is asked at once: whose answers a fetch
//  waits for, and whose it does not.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("Fetching while relays are being dialed")
struct FetchWhileDialingTests {

    private static let promptURL = "wss://127.0.0.1:1/prompt"
    private static let lateURL = "wss://127.0.0.1:1/late"

    private func note(_ content: String) throws -> NostrEvent {
        let keyPair = try KeyPair.generate()
        return try keyPair.signEvent(NostrEvent(pubkey: keyPair.publicKey, kind: 1, content: content))
    }

    /// A pool of two scripted relays, of which the first is connected and
    /// the second has not been dialed.
    private func makePool() async throws -> (pool: NostrKit.RelayPool, prompt: ScriptedRelayConnection, late: ScriptedRelayConnection) {
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(
            initialReconnectDelay: 0.05,
            maxReconnectDelay: 0.05,
            backoffMultiplier: 1
        ))
        let prompt = ScriptedRelayConnection(url: Self.promptURL)
        let late = ScriptedRelayConnection(url: Self.lateURL)
        try await pool.addRelay(url: Self.promptURL, connection: prompt)
        try await pool.addRelay(url: Self.lateURL, connection: late)
        try await pool.connect(to: Self.promptURL)
        return (pool, prompt, late)
    }

    /// Has `connection` send `event` and the end of its stored events for the
    /// request it was sent last.
    private func answer(_ connection: ScriptedRelayConnection, with event: NostrEvent) async throws {
        #expect(await eventually { await !connection.subscribeCalls.isEmpty })
        let id = try #require(await connection.subscribeCalls.last?.id)
        await connection.emit(.event(subscriptionId: id, event: event))
        await connection.emit(.eose(subscriptionId: id))
    }

    // MARK: - Over a real socket

    @Test("a relay that is still being dialed is waited for", arguments: [nil, 20])
    func relayBeingDialed(patience: TimeInterval?) async throws {
        let prompt = try LoopbackRelayServer()
        let late = try LoopbackRelayServer()
        let promptURL = try await prompt.start()
        let lateURL = try await late.start()
        defer {
            prompt.stop()
            late.stop()
        }
        prompt.store([try note("from the relay that is up")])
        late.store([try note("from the relay that is not up yet")])
        late.holdHandshakes()

        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        try await pool.addRelay(url: promptURL)
        try await pool.addRelay(url: lateURL)
        let dialing = Task { await pool.connectAll() }
        #expect(await eventually { await pool.getRelay(promptURL)?.state == .connected })
        #expect(await eventually { late.heldHandshakeCount > 0 })

        let fetch = Task {
            if let patience {
                try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30, patience: patience)
            } else {
                try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30)
            }
        }
        // One relay has said all it has to say; the other has yet to pick up.
        #expect(await eventually { prompt.requestCount == 1 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(prompt.closedSubscriptionIDs.isEmpty)

        let clock = ContinuousClock()
        let released = clock.now
        late.releaseHandshakes()
        let fetched = try await fetch.value

        #expect(Set(fetched.map(\.content)) == ["from the relay that is up", "from the relay that is not up yet"])
        #expect(clock.now - released < .seconds(5))

        await dialing.value
        await pool.disconnectAll()
    }

    // MARK: - With scripted relays

    @Test("a relay that is being dialed is waited for only as long as patience lasts")
    func patienceEnds() async throws {
        let (pool, prompt, late) = try await makePool()
        await late.holdConnects()
        let dialing = Task { try? await pool.connect(to: Self.lateURL) }
        #expect(await eventually { await late.heldConnectCount == 1 })

        let clock = ContinuousClock()
        let asked = clock.now
        let fetch = Task { try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30, patience: 0.4) }
        try await answer(prompt, with: try note("one"))

        #expect(try await fetch.value.map(\.content) == ["one"])
        #expect(clock.now - asked >= .milliseconds(350))
        #expect(clock.now - asked < .seconds(5))

        await late.releaseConnects()
        await dialing.value
        await pool.disconnectAll()
    }

    @Test("a relay that turns out not to be reachable is not waited for any longer")
    func dialFails() async throws {
        let (pool, prompt, late) = try await makePool()
        await late.holdConnects()
        let dialing = Task { try? await pool.connect(to: Self.lateURL) }
        #expect(await eventually { await late.heldConnectCount == 1 })

        let fetch = Task { try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30) }
        try await answer(prompt, with: try note("one"))
        try await Task.sleep(for: .milliseconds(100))

        let clock = ContinuousClock()
        let failed = clock.now
        await late.setConnectShouldFail(true)
        await late.releaseConnects()

        #expect(try await fetch.value.map(\.content) == ["one"])
        #expect(clock.now - failed < .seconds(5))

        await dialing.value
        await pool.disconnectAll()
    }

    @Test("a relay that could not be reached before is not waited for when it is tried again")
    func dialedAgainAfterAFailure() async throws {
        let (pool, prompt, late) = try await makePool()
        await late.setConnectShouldFail(true)
        await #expect(throws: (any Error).self) { try await pool.connect(to: Self.lateURL) }

        // The pool tries again by itself, and this time nobody says anything.
        await late.holdConnects()
        await late.setConnectShouldFail(false)
        #expect(await eventually { await late.heldConnectCount == 1 })

        let clock = ContinuousClock()
        let asked = clock.now
        let fetch = Task { try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30, patience: 20) }
        try await answer(prompt, with: try note("one"))

        #expect(try await fetch.value.map(\.content) == ["one"])
        #expect(clock.now - asked < .seconds(5))

        await late.releaseConnects()
        await pool.disconnectAll()
    }

    @Test("a relay that is taken down or out while it is being dialed is not waited for", arguments: [true, false])
    func dialGivenUp(isRemoved: Bool) async throws {
        let (pool, prompt, late) = try await makePool()
        await late.holdConnects()
        let dialing = Task { try? await pool.connect(to: Self.lateURL) }
        #expect(await eventually { await late.heldConnectCount == 1 })

        let fetch = Task { try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30) }
        try await answer(prompt, with: try note("one"))
        try await Task.sleep(for: .milliseconds(100))

        let clock = ContinuousClock()
        let givenUp = clock.now
        if isRemoved {
            await pool.removeRelay(url: Self.lateURL)
        } else {
            await pool.disconnect(from: Self.lateURL)
        }

        #expect(try await fetch.value.map(\.content) == ["one"])
        #expect(clock.now - givenUp < .seconds(5))

        await late.releaseConnects()
        await dialing.value
        await pool.disconnectAll()
    }

    @Test("a relay that begins to be dialed while a fetch is out is waited for too")
    func dialBeginsLater() async throws {
        let (pool, prompt, late) = try await makePool()
        await late.holdConnects()

        let fetch = Task { try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30, patience: 20) }
        #expect(await eventually { await !prompt.subscribeCalls.isEmpty })
        let dialing = Task { try? await pool.connect(to: Self.lateURL) }
        #expect(await eventually { await late.heldConnectCount == 1 })
        try await answer(prompt, with: try note("one"))
        try await Task.sleep(for: .milliseconds(100))

        await late.releaseConnects()
        try await answer(late, with: try note("two"))

        #expect(Set(try await fetch.value.map(\.content)) == ["one", "two"])

        await dialing.value
        await pool.disconnectAll()
    }

    // MARK: - Beginning to connect

    @Test("relays that are told to connect count as being dialed at once, and nobody waits for them")
    func startConnecting() async throws {
        let (pool, prompt, late) = try await makePool()
        await late.holdConnects()

        await pool.startConnecting()
        #expect(await pool.getRelay(Self.lateURL)?.state == .connecting)
        // One that is connected stays as it is, and one dial at a time is enough.
        #expect(await pool.getRelay(Self.promptURL)?.state == .connected)
        await pool.startConnecting()
        #expect(await eventually { await late.heldConnectCount == 1 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(await late.heldConnectCount == 1)
        #expect(await prompt.connectCallCount == 1)

        await late.releaseConnects()
        #expect(await eventually { await pool.getRelay(Self.lateURL)?.state == .connected })
        await pool.disconnectAll()
    }

    @Test("a fetch right after the connections were made anew has what every relay has")
    func fetchAfterReconnecting() async throws {
        let (pool, prompt, late) = try await makePool()
        try await pool.connect(to: Self.lateURL)
        await late.holdConnects()

        await pool.disconnectAll()
        await pool.startConnecting()
        let fetch = Task { try await NostrKit.RelayPool.fetchEvents(matching: [Filter(kinds: [1])], from: [pool], timeout: 30, patience: 20) }
        try await answer(prompt, with: try note("one"))
        try await Task.sleep(for: .milliseconds(100))
        await late.releaseConnects()
        try await answer(late, with: try note("two"))

        #expect(Set(try await fetch.value.map(\.content)) == ["one", "two"])
        await pool.disconnectAll()
    }

    @Test("only the relays that are named are connected to, and one the pool does not have is passed over")
    func startConnectingToSome() async throws {
        let (pool, _, _) = try await makePool()
        await pool.disconnectAll()

        let unknown = "wss://127.0.0.1:1/unknown"
        await pool.startConnecting(to: [Self.lateURL, unknown])
        #expect(await eventually { await pool.getRelay(Self.lateURL)?.state == .connected })
        #expect(await pool.getRelay(Self.promptURL)?.state == .disconnected)
        #expect(await pool.getRelay(unknown) == nil)
        await pool.disconnectAll()
    }

    @Test("a relay that cannot be reached is tried again, whoever began to dial it")
    func startConnectingFails() async throws {
        let (pool, _, late) = try await makePool()
        await late.setConnectShouldFail(true)

        await pool.startConnecting()
        #expect(await eventually { await pool.getRelay(Self.lateURL)?.failureCount ?? 0 >= 2 })
        await late.setConnectShouldFail(false)
        #expect(await eventually { await pool.getRelay(Self.lateURL)?.state == .connected })
        await pool.disconnectAll()
    }

    @Test("a subscription on named relays does not wait for one it does not name")
    func namedRelays() async throws {
        let (pool, prompt, late) = try await makePool()
        await late.holdConnects()
        let dialing = Task { try? await pool.connect(to: Self.lateURL) }
        #expect(await eventually { await late.heldConnectCount == 1 })

        let clock = ContinuousClock()
        let asked = clock.now
        let fetch = Task { try await pool.fetchEvents(matching: [Filter(kinds: [1])], from: [Self.promptURL], timeout: 30) }
        try await answer(prompt, with: try note("one"))

        #expect(try await fetch.value.map(\.content) == ["one"])
        #expect(clock.now - asked < .seconds(5))

        await late.releaseConnects()
        await dialing.value
        await pool.disconnectAll()
    }
}
