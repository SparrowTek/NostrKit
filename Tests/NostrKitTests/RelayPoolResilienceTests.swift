//
//  RelayPoolResilienceTests.swift
//  NostrKitTests
//
//  Pool behavior under connection churn, driven through scripted
//  RelayConnection doubles: reconnects must re-establish subscriptions,
//  intentional disconnects must stay down, and server-side CLOSED must be
//  retried (with NIP-42 auth when demanded).
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

/// A scripted `RelayConnection` that records what the pool asks of it and
/// lets tests drop connections / emit relay messages on demand. Mirrors
/// `RelayService`'s stream semantics: each `connect()` mints a fresh
/// messages stream; dropping the connection finishes it.
actor ScriptedRelayConnection: NostrKit.RelayConnection {
    nonisolated let url: String

    private(set) var isConnected = false
    private(set) var connectCallCount = 0
    private(set) var subscribeCalls: [(id: String, filters: [Filter])] = []
    private(set) var closedSubscriptionIDs: [String] = []
    private(set) var publishedEvents: [NostrEvent] = []
    private(set) var sentAuthEvents: [NostrEvent] = []

    var connectShouldFail = false
    private var authenticator: (@Sendable (AuthChallenge) async throws -> AuthResponse)?
    private var continuation: AsyncStream<RelayMessage>.Continuation?
    private var _messages: AsyncStream<RelayMessage>

    init(url: String) {
        self.url = url
        let (stream, continuation) = AsyncStream<RelayMessage>.makeStream()
        self._messages = stream
        self.continuation = continuation
    }

    var messages: AsyncStream<RelayMessage> { _messages }

    var authenticationStatus: AuthenticationStatus { .notAuthenticated }

    func connect() async throws {
        if connectShouldFail {
            throw RelayError.notConnected
        }
        connectCallCount += 1
        if continuation == nil {
            let (stream, continuation) = AsyncStream<RelayMessage>.makeStream()
            self._messages = stream
            self.continuation = continuation
        }
        isConnected = true
    }

    func disconnect() async {
        isConnected = false
        continuation?.finish()
        continuation = nil
    }

    func publishEvent(_ event: NostrEvent) async throws {
        guard isConnected else { throw RelayError.notConnected }
        publishedEvents.append(event)
    }

    func subscribe(id: String, filters: [Filter]) async throws {
        guard isConnected else { throw RelayError.notConnected }
        subscribeCalls.append((id: id, filters: filters))
    }

    func closeSubscription(id: String) async throws {
        closedSubscriptionIDs.append(id)
    }

    func sendAuth(_ event: NostrEvent) async throws {
        sentAuthEvents.append(event)
    }

    func setAuthenticator(_ handler: (@Sendable (AuthChallenge) async throws -> AuthResponse)?) {
        authenticator = handler
    }

    var hasAuthenticator: Bool { authenticator != nil }

    // MARK: - Scripting

    /// Simulates the remote end dropping the connection: the messages stream
    /// finishes, exactly as when a socket dies.
    func dropConnection() {
        isConnected = false
        continuation?.finish()
        continuation = nil
    }

    /// Emits a relay message into the current connection's stream.
    func emit(_ message: RelayMessage) {
        continuation?.yield(message)
    }

    func setConnectShouldFail(_ shouldFail: Bool) {
        connectShouldFail = shouldFail
    }
}

@Suite("RelayPool Resilience")
struct RelayPoolResilienceTests {

    /// A pool with fast backoff so reconnect behavior is observable in
    /// test-scale time.
    private func makePool() -> NostrKit.RelayPool {
        NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(
            initialReconnectDelay: 0.05,
            maxReconnectDelay: 0.2,
            backoffMultiplier: 1.0
        ))
    }

    /// NIP-11 fetches go to this unroutable localhost port and fail fast.
    private let relayURL = "wss://127.0.0.1:1"

    @Test("subscriptions are re-established after a connection drop")
    func resubscribeAfterReconnect() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)

        _ = try await pool.subscribe(filters: [Filter(kinds: [24133])], id: "bunker-sub")
        #expect(await connection.subscribeCalls.count == 1)

        // The socket dies. The pool must reconnect AND re-REQ the
        // subscription — a bunker that silently loses its subscription is
        // deaf forever.
        await connection.dropConnection()

        #expect(await eventually(timeout: 3) {
            await connection.subscribeCalls.count >= 2
        })
        let calls = await connection.subscribeCalls
        #expect(calls.allSatisfy { $0.id == "bunker-sub" })
        #expect(await connection.connectCallCount >= 2)
    }

    @Test("an intentional disconnect stays down — no auto-reconnect resurrection")
    func intentionalDisconnectStaysDown() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)
        #expect(await connection.connectCallCount == 1)

        await pool.disconnect(from: relayURL)

        // Give several backoff periods a chance to (wrongly) fire.
        try await Task.sleep(for: .milliseconds(400))
        #expect(await connection.connectCallCount == 1)
        #expect(await pool.getRelay(relayURL)?.state == .disconnected)

        // An explicit connect re-arms everything.
        try await pool.connect(to: relayURL)
        #expect(await connection.connectCallCount == 2)
    }

    @Test("subscribing while offline succeeds and attaches when the relay connects")
    func attachPendingSubscription() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)

        // No relay connected yet — a bunker starting in airplane mode.
        let subscription = try await pool.subscribe(filters: [Filter(kinds: [24133])], id: "offline-sub")
        #expect(subscription.id == "offline-sub")
        #expect(await connection.subscribeCalls.isEmpty)

        try await pool.connect(to: relayURL)
        #expect(await eventually {
            await connection.subscribeCalls.contains { $0.id == "offline-sub" }
        })
    }

    @Test("a server-side CLOSED triggers a bounded resubscribe")
    func closedTriggersResubscribe() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)

        _ = try await pool.subscribe(filters: [Filter(kinds: [24133])], id: "closable")
        #expect(await connection.subscribeCalls.count == 1)

        await connection.emit(.closed(subscriptionId: "closable", message: "server restarting"))

        #expect(await eventually(timeout: 3) {
            await connection.subscribeCalls.count >= 2
        })
    }

    @Test("auth-required CLOSED without an authenticator is not retried")
    func authRequiredWithoutAuthenticator() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)

        _ = try await pool.subscribe(filters: [Filter(kinds: [24133])], id: "auth-sub")
        #expect(await connection.subscribeCalls.count == 1)

        await connection.emit(.closed(subscriptionId: "auth-sub", message: "auth-required: subscribe to this kind"))

        try await Task.sleep(for: .seconds(1.5))
        #expect(await connection.subscribeCalls.count == 1)
    }

    @Test("auth-required CLOSED with an authenticator waits for auth then resubscribes")
    func authRequiredWithAuthenticator() async throws {
        let pool = makePool()
        let keyPair = try KeyPair.generate()
        await pool.setAuthenticator(keyPair: keyPair)

        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)

        // connect(to:) must have propagated the authenticator.
        #expect(await connection.hasAuthenticator)

        _ = try await pool.subscribe(filters: [Filter(kinds: [24133])], id: "auth-sub")
        #expect(await connection.subscribeCalls.count == 1)

        await connection.emit(.closed(subscriptionId: "auth-sub", message: "auth-required: subscribe to this kind"))

        #expect(await eventually(timeout: 3) {
            await connection.subscribeCalls.count >= 2
        })
    }

    @Test("repeated CLOSED gives up after the retry budget instead of looping forever")
    func closedRetryBudget() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)

        _ = try await pool.subscribe(filters: [Filter(kinds: [24133])], id: "stubborn")

        // The relay closes the subscription every time we re-REQ it.
        for _ in 0..<6 {
            await connection.emit(.closed(subscriptionId: "stubborn", message: "not welcome"))
            try await Task.sleep(for: .milliseconds(400))
        }

        // 1 initial + at most 3 retries.
        let calls = await connection.subscribeCalls.count
        #expect(calls <= 4, "expected bounded retries, got \(calls) REQs")
    }

    @Test("reconnect after drop also re-arms the authenticator on the fresh connection")
    func reconnectKeepsAuthenticator() async throws {
        let pool = makePool()
        let keyPair = try KeyPair.generate()
        await pool.setAuthenticator(keyPair: keyPair)

        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)
        #expect(await connection.hasAuthenticator)

        await connection.dropConnection()
        #expect(await eventually(timeout: 3) {
            await connection.connectCallCount >= 2
        })
        #expect(await connection.hasAuthenticator)
    }

    // MARK: - Publishing and Health

    /// Publishes `event` through `pool` and has the relay answer it.
    ///
    /// - Returns: The pool's results, or `nil` if the event never reached
    ///   the relay.
    private func publish(
        _ event: NostrEvent,
        through pool: NostrKit.RelayPool,
        to connection: ScriptedRelayConnection,
        answering accepted: Bool,
        message: String? = nil
    ) async -> [NostrKit.RelayPool.PublishResult]? {
        let alreadyPublished = await connection.publishedEvents.count
        async let results = pool.publish(event)

        let reachedRelay = await eventually {
            await connection.publishedEvents.count == alreadyPublished + 1
        }
        guard reachedRelay else {
            _ = await results
            return nil
        }

        await connection.emit(.ok(eventId: event.id, accepted: accepted, message: message))
        return await results
    }

    private func signedEvent(_ content: String, keyPair: KeyPair) throws -> NostrEvent {
        try keyPair.signEvent(NostrEvent(pubkey: keyPair.publicKey, kind: 24133, content: content))
    }

    @Test("a relay that keeps rejecting events is still published to")
    func publishContinuesAfterRejections() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)
        let keyPair = try KeyPair.generate()

        // Enough rejections to sink the health score under the "healthy"
        // line. `mute:` is routine for ephemeral kinds such as NIP-46 and
        // NIP-47 traffic: nobody was subscribed when the event arrived.
        for attempt in 1...12 {
            let event = try signedEvent("rejected \(attempt)", keyPair: keyPair)
            let results = await publish(
                event,
                through: pool,
                to: connection,
                answering: false,
                message: "mute: no one was listening to your ephemeral event"
            )
            #expect(results?.map(\.success) == [false], "publish \(attempt) never reached the relay")
        }
        #expect(await pool.healthyRelays.isEmpty)

        // The relay is connected, and it is the only way to reach whoever
        // listens there: the next event must still go out.
        let event = try signedEvent("accepted", keyPair: keyPair)
        let results = await publish(event, through: pool, to: connection, answering: true)
        #expect(results?.map(\.success) == [true])
    }

    @Test("each publish outcome moves the health score once, and successes earn it back")
    func healthScoreFollowsPublishOutcomes() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)
        let keyPair = try KeyPair.generate()

        _ = await publish(
            try signedEvent("rejected", keyPair: keyPair),
            through: pool,
            to: connection,
            answering: false,
            message: "rate-limited: slow down"
        )
        let afterRejection = try #require(await pool.getRelay(relayURL)?.healthScore)
        #expect(abs(afterRejection - 0.95) < 0.000_1, "one rejection should cost 0.05, score is \(afterRejection)")

        _ = await publish(try signedEvent("accepted", keyPair: keyPair), through: pool, to: connection, answering: true)
        let afterSuccess = try #require(await pool.getRelay(relayURL)?.healthScore)
        #expect(afterSuccess > afterRejection)
    }

    @Test("an OK that answers no pending publish leaves the health score alone")
    func unsolicitedOKDoesNotAffectHealth() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)
        let keyPair = try KeyPair.generate()

        // What the relay's answer to a NIP-42 AUTH event looks like from the
        // pool's side: an OK for an id it never published.
        let unknownID = String(repeating: "ab", count: 32)
        for _ in 0..<3 {
            await connection.emit(.ok(eventId: unknownID, accepted: false, message: "restricted: not allowed"))
        }

        // Messages are handled in order, so once this publish has been
        // answered the three OKs before it have been too.
        let results = await publish(try signedEvent("accepted", keyPair: keyPair), through: pool, to: connection, answering: true)
        #expect(results?.map(\.success) == [true])
        #expect(await pool.getRelay(relayURL)?.healthScore == 1.0)
    }
}
