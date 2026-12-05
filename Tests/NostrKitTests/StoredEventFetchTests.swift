//
//  StoredEventFetchTests.swift
//  NostrKitTests
//
//  Asking relays for what they have stored, against a loopback WebSocket
//  relay: when the answer is complete, how long is waited when it is not,
//  and what is left open on the relay afterwards.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("Fetching stored events over a real socket")
struct StoredEventFetchTests {

    /// A pool connected to `servers`, which have all been started.
    private func makePool(connectedTo urls: [String]) async throws -> NostrKit.RelayPool {
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        for url in urls {
            try await pool.addRelay(url: url)
            try await pool.connect(to: url)
        }
        return pool
    }

    private func notes(_ contents: [String]) throws -> [NostrEvent] {
        let keyPair = try KeyPair.generate()
        return try contents.map { content in
            try keyPair.signEvent(NostrEvent(pubkey: keyPair.publicKey, kind: 1, content: content))
        }
    }

    // MARK: - Fetching

    @Test("a fetch returns once the relay has sent what it has, not when the timeout runs out")
    func fetchReturnsAtEndOfStoredEvents() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let stored = try notes(["one", "two", "three"])
        server.store(stored)
        let pool = try await makePool(connectedTo: [url])

        // Many times over: a relay this close answers before the request has
        // finished being sent, and an answer that came "too early" must not
        // be missed and waited for.
        let clock = ContinuousClock()
        for round in 1...20 {
            var fetched: [NostrEvent] = []
            let elapsed = try await clock.measure {
                fetched = try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30)
            }
            #expect(fetched.map(\.id) == stored.map(\.id), "round \(round)")
            #expect(elapsed < .seconds(5), "round \(round) took \(elapsed)")
        }

        // Each fetch closed its subscription on the relay.
        #expect(await eventually { server.closedSubscriptionIDs.count == 20 })
        #expect(Set(server.closedSubscriptionIDs) == Set(server.requestedSubscriptionIDs))

        await pool.disconnectAll()
    }

    @Test("a fetch gives up on a relay that never says it is done, and returns what arrived")
    func fetchTimesOut() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let stored = try notes(["only this"])
        // The event, and then nothing: no EOSE.
        server.answerRequests { subscription, _ in
            stored.compactMap { try? LoopbackRelayServer.eventFrame($0, subscription: subscription) }
        }
        let pool = try await makePool(connectedTo: [url])

        let clock = ContinuousClock()
        var fetched: [NostrEvent] = []
        let elapsed = try await clock.measure {
            fetched = try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 0.5)
        }

        #expect(fetched.map(\.content) == ["only this"])
        #expect(elapsed >= .milliseconds(450))
        #expect(elapsed < .seconds(5))
        #expect(await eventually { server.closedSubscriptionIDs.count == 1 })

        await pool.disconnectAll()
    }

    @Test("a fetch waits for every relay, and no longer for one whose connection is lost")
    func fetchStopsWaitingForADroppedRelay() async throws {
        let prompt = try LoopbackRelayServer()
        let silent = try LoopbackRelayServer()
        let promptURL = try await prompt.start()
        let silentURL = try await silent.start()
        defer {
            prompt.stop()
            silent.stop()
        }
        let stored = try notes(["from the relay that answers"])
        prompt.store(stored)
        let pool = try await makePool(connectedTo: [promptURL, silentURL])

        let fetch = Task { try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30) }

        // One relay has answered in full and the other has said nothing:
        // the fetch is still out.
        #expect(await eventually { prompt.requestCount == 1 && silent.requestCount == 1 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(silent.closedSubscriptionIDs.isEmpty)

        // The silent relay goes away. There is nothing left to wait for.
        let clock = ContinuousClock()
        let dropped = clock.now
        silent.dropConnections()
        let fetched = try await fetch.value

        #expect(fetched.map(\.content) == ["from the relay that answers"])
        #expect(clock.now - dropped < .seconds(5))

        await pool.disconnectAll()
    }

    @Test("a patient fetch waits only so long for the other relays once one has answered")
    func fetchWithPatienceDoesNotWaitForAStraggler() async throws {
        let prompt = try LoopbackRelayServer()
        let silent = try LoopbackRelayServer()
        let promptURL = try await prompt.start()
        let silentURL = try await silent.start()
        defer {
            prompt.stop()
            silent.stop()
        }
        let stored = try notes(["from the relay that answers"])
        prompt.store(stored)
        // The other relay takes the request and never says it is done.
        silent.answerRequests { _, _ in [] }
        let pool = try await makePool(connectedTo: [promptURL, silentURL])

        let clock = ContinuousClock()
        var fetched: [NostrEvent] = []
        let elapsed = try await clock.measure {
            fetched = try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30, patience: 0.4)
        }

        #expect(fetched.map(\.content) == ["from the relay that answers"])
        #expect(elapsed >= .milliseconds(350))
        #expect(elapsed < .seconds(5))
        // Both relays were told the subscription is over.
        #expect(await eventually { prompt.closedSubscriptionIDs.count == 1 && silent.closedSubscriptionIDs.count == 1 })

        await pool.disconnectAll()
    }

    @Test("a patient fetch returns at once when every relay has answered")
    func fetchWithPatienceReturnsWhenAllAnswered() async throws {
        let first = try LoopbackRelayServer()
        let second = try LoopbackRelayServer()
        let firstURL = try await first.start()
        let secondURL = try await second.start()
        defer {
            first.stop()
            second.stop()
        }
        first.store(try notes(["one"]))
        second.store(try notes(["two"]))
        let pool = try await makePool(connectedTo: [firstURL, secondURL])

        let clock = ContinuousClock()
        var fetched: [NostrEvent] = []
        let elapsed = try await clock.measure {
            fetched = try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30, patience: 20)
        }

        #expect(Set(fetched.map(\.content)) == ["one", "two"])
        #expect(elapsed < .seconds(5))

        await pool.disconnectAll()
    }

    @Test("a patient fetch whose relays all stay silent ends at its timeout")
    func fetchWithPatienceStillTimesOut() async throws {
        let silent = try LoopbackRelayServer()
        let url = try await silent.start()
        defer { silent.stop() }
        silent.answerRequests { _, _ in [] }
        let pool = try await makePool(connectedTo: [url])

        let clock = ContinuousClock()
        var fetched: [NostrEvent] = []
        let elapsed = try await clock.measure {
            fetched = try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 0.5, patience: 0.1)
        }

        #expect(fetched.isEmpty)
        #expect(elapsed >= .milliseconds(450))
        #expect(elapsed < .seconds(5))

        await pool.disconnectAll()
    }

    @Test("a fetch does not wait for a relay that refuses the subscription")
    func fetchStopsWaitingForARelayThatRefuses() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.answerRequests { subscription, _ in
            [#"["CLOSED","\#(subscription)","error: could not connect to the database"]"#]
        }
        let pool = try await makePool(connectedTo: [url])

        let clock = ContinuousClock()
        var fetched: [NostrEvent] = []
        let elapsed = try await clock.measure {
            fetched = try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30)
        }

        #expect(fetched.isEmpty)
        // The pool asks again a few times before it takes no for an answer.
        #expect(server.requestCount > 1)
        #expect(elapsed < .seconds(10))

        await pool.disconnectAll()
    }

    @Test("cancelling a fetch ends it at once and closes the subscription on the relay")
    func cancelledFetchClosesItsSubscription() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        // Requests are taken and never answered.
        let pool = try await makePool(connectedTo: [url])

        let fetch = Task { try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 30) }
        #expect(await eventually { server.requestCount == 1 })

        let clock = ContinuousClock()
        let cancelled = clock.now
        fetch.cancel()
        await #expect(throws: CancellationError.self) { try await fetch.value }
        #expect(clock.now - cancelled < .seconds(5))

        // Left open, the relay would go on matching events for a
        // subscription nobody reads, for as long as the connection lasts.
        #expect(await eventually { server.closedSubscriptionIDs == server.requestedSubscriptionIDs })

        await pool.disconnectAll()
    }

    @Test("a fetch from a pool with no relay connected ends at its timeout with nothing")
    func fetchWithNoRelayConnected() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        try await pool.addRelay(url: url)

        let clock = ContinuousClock()
        var fetched: [NostrEvent] = [try notes(["placeholder"])[0]]
        let elapsed = try await clock.measure {
            fetched = try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 0.3)
        }

        #expect(fetched.isEmpty)
        #expect(elapsed >= .milliseconds(250))
        #expect(elapsed < .seconds(5))
    }

    // MARK: - Listening for a while

    @Test("collecting for a timeout listens for all of it, past the end of the stored events")
    func timedSubscribeListensForTheWholeWindow() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let all = try notes(["stored", "published while listening"])
        server.store([all[0]])
        let pool = try await makePool(connectedTo: [url])

        let collecting = Task { try await pool.subscribe(filters: [Filter(kinds: [1])], timeout: 1.0) }
        #expect(await eventually { server.requestCount == 1 })
        let subscription = try #require(server.requestedSubscriptionIDs.first)
        try await Task.sleep(for: .milliseconds(200))
        server.send(try LoopbackRelayServer.eventFrame(all[1], subscription: subscription))

        #expect(try await collecting.value.map(\.content) == ["stored", "published while listening"])
        #expect(await eventually { server.closedSubscriptionIDs == [subscription] })

        await pool.disconnectAll()
    }

    @Test(
        "a timeout that is not a length of time does not crash, and is no wait at all",
        arguments: [0, -1, TimeInterval.nan, -TimeInterval.infinity]
    )
    func degenerateTimeouts(_ timeout: TimeInterval) async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let pool = try await makePool(connectedTo: [url])

        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            _ = try await pool.subscribe(filters: [Filter(kinds: [1])], timeout: timeout)
            _ = try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: timeout)
        }
        #expect(elapsed < .seconds(5))

        await pool.disconnectAll()
    }

    // MARK: - A live subscription

    @Test("a live subscription can be asked when its stored events are in")
    func liveSubscriptionReportsStoredEvents() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let all = try notes(["stored", "new"])
        let pool = try await makePool(connectedTo: [url])

        let subscription = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "feed")
        let events = await subscription.events
        let delivered = StreamRecorder<NostrEvent>()
        let recording = Task { await delivered.record(events) }
        defer { recording.cancel() }
        #expect(await eventually { server.requestCount == 1 })

        // Nothing has been said yet about what is stored.
        #expect(await subscription.hasReceivedStoredEvents == false)
        #expect(await subscription.waitForStoredEvents(timeout: 0.2) == false)

        let waiting = Task { await subscription.waitForStoredEvents() }
        server.send(try LoopbackRelayServer.eventFrame(all[0], subscription: "feed"))
        server.send(LoopbackRelayServer.endOfStoredEventsFrame(subscription: "feed"))

        #expect(await waiting.value)
        #expect(await subscription.hasReceivedStoredEvents)
        // Everything stored was delivered before the wait ended.
        #expect(await delivered.elements.map(\.content) == ["stored"])

        // The subscription stays open for what comes next.
        server.send(try LoopbackRelayServer.eventFrame(all[1], subscription: "feed"))
        #expect(await eventually { await delivered.elements.map(\.content) == ["stored", "new"] })
        #expect(server.closedSubscriptionIDs.isEmpty)

        await pool.closeSubscription(id: "feed")
        await pool.disconnectAll()
    }

    @Test("waiting for stored events ends when the subscription is closed or the waiter is cancelled")
    func waitingEndsWithTheSubscription() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let pool = try await makePool(connectedTo: [url])

        let subscription = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "feed")
        #expect(await eventually { server.requestCount == 1 })

        let cancelled = Task { await subscription.waitForStoredEvents() }
        try await Task.sleep(for: .milliseconds(100))
        cancelled.cancel()
        #expect(await cancelled.value == false)

        let closed = Task { await subscription.waitForStoredEvents() }
        try await Task.sleep(for: .milliseconds(100))
        await pool.closeSubscription(id: "feed")
        #expect(await closed.value == false)
        // And afterwards there is nothing to wait for.
        #expect(await subscription.waitForStoredEvents() == false)

        await pool.disconnectAll()
    }
}
