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
import Synchronization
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
    private var endsStreamsLate = false
    private var lingering: [AsyncStream<RelayMessage>.Continuation] = []
    private var holdsConnects = false
    private var heldConnects: [CheckedContinuation<Void, Never>] = []
    private var holdsNextSubscribe = false
    private var heldSubscribe: (id: String, continuation: CheckedContinuation<Void, Never>)?
    private(set) var openSubscriptionIDs: Set<String> = []

    init(url: String) {
        self.url = url
        let (stream, continuation) = AsyncStream<RelayMessage>.makeStream()
        self._messages = stream
        self.continuation = continuation
    }

    var messages: AsyncStream<RelayMessage> { _messages }

    private(set) var authenticationStatus = AuthenticationStatus.notAuthenticated

    func connect() async throws {
        if connectShouldFail {
            throw RelayError.notConnected
        }
        connectCallCount += 1
        if holdsConnects {
            await withCheckedContinuation { heldConnects.append($0) }
            // Told to fail while it was held: the dial comes to nothing late.
            if connectShouldFail {
                throw RelayError.notConnected
            }
        }
        if continuation == nil {
            let (stream, continuation) = AsyncStream<RelayMessage>.makeStream()
            self._messages = stream
            self.continuation = continuation
        }
        isConnected = true
    }

    func disconnect() async {
        isConnected = false
        if endsStreamsLate, let continuation {
            lingering.append(continuation)
        } else {
            continuation?.finish()
        }
        continuation = nil
    }

    func publishEvent(_ event: NostrEvent) async throws {
        guard isConnected else { throw RelayError.notConnected }
        publishedEvents.append(event)
    }

    func subscribe(id: String, filters: [Filter]) async throws {
        guard isConnected else { throw RelayError.notConnected }
        if holdsNextSubscribe {
            holdsNextSubscribe = false
            await withCheckedContinuation { heldSubscribe = (id, $0) }
        }
        subscribeCalls.append((id: id, filters: filters))
        openSubscriptionIDs.insert(id)
    }

    func closeSubscription(id: String) async throws {
        closedSubscriptionIDs.append(id)
        openSubscriptionIDs.remove(id)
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

    /// Sets where the NIP-42 handshake stands, as the relay service reports it.
    func setAuthenticationStatus(_ status: AuthenticationStatus) {
        authenticationStatus = status
    }

    /// Makes `connect()` wait until `releaseConnects()`: a dial that takes
    /// its time. It takes no notice of a `disconnect()` in the meantime,
    /// which can also come a moment too late for the real service.
    func holdConnects() {
        holdsConnects = true
    }

    func releaseConnects() {
        holdsConnects = false
        for held in heldConnects {
            held.resume()
        }
        heldConnects.removeAll()
    }

    /// How many dials are waiting to be released.
    var heldConnectCount: Int { heldConnects.count }

    /// Makes the next `REQ` wait until `releaseSubscribe()` before it goes
    /// out: a socket that is slow to take it.
    func holdNextSubscribe() {
        holdsNextSubscribe = true
    }

    /// The subscription whose `REQ` is waiting to go out.
    var heldSubscriptionID: String? { heldSubscribe?.id }

    func releaseSubscribe() {
        heldSubscribe?.continuation.resume()
        heldSubscribe = nil
    }

    /// Makes `disconnect()` leave the old connection's stream open until
    /// `endLingeringStreams()`, so that whoever is reading it learns of the
    /// disconnect late — after the next connection is already up.
    func endStreamsLate() {
        endsStreamsLate = true
    }

    func endLingeringStreams() {
        for continuation in lingering {
            continuation.finish()
        }
        lingering.removeAll()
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

        // Not before the relay has accepted the client's answer to its
        // challenge: asked again any sooner, it would close the subscription
        // again.
        try await Task.sleep(for: .milliseconds(1_300))
        #expect(await connection.subscribeCalls.count == 1)

        await connection.setAuthenticationStatus(.authenticated(since: Date()))
        #expect(await eventually(timeout: 1) {
            await connection.subscribeCalls.count == 2
        })
    }

    @Test("a subscription closed for lack of authentication is asked for again at once when the handshake is already through")
    func authRequiredWhenAlreadyAuthenticated() async throws {
        let pool = makePool()
        await pool.setAuthenticator(keyPair: try KeyPair.generate())

        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)

        _ = try await pool.subscribe(filters: [Filter(kinds: [24133])], id: "auth-sub")
        #expect(await connection.subscribeCalls.count == 1)

        // The `REQ` and the handshake crossed: by the time the relay's
        // refusal is read, the relay has accepted the client.
        await connection.setAuthenticationStatus(.authenticated(since: Date()))
        let closed = ContinuousClock.now
        await connection.emit(.closed(subscriptionId: "auth-sub", message: "auth-required: subscribe to this kind"))

        #expect(await eventually(timeout: 1) {
            await connection.subscribeCalls.count == 2
        })
        #expect(ContinuousClock.now - closed < .milliseconds(700))
    }

    @Test("a subscription closed for lack of authentication is not waited for once authentication has failed")
    func authRequiredWhenAuthenticationFails() async throws {
        let pool = makePool()
        await pool.setAuthenticator(keyPair: try KeyPair.generate())

        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)

        let subscription = try await pool.subscribe(filters: [Filter(kinds: [24133])], id: "auth-sub")
        #expect(await connection.subscribeCalls.count == 1)
        #expect(await !subscription.hasReceivedStoredEvents)

        await connection.setAuthenticationStatus(.failed(reason: "restricted: not on the allow list"))
        await connection.emit(.closed(subscriptionId: "auth-sub", message: "auth-required: subscribe to this kind"))

        // Whoever waits for the relay's stored events is let go: none are
        // coming. The relay is not asked again.
        #expect(await subscription.waitForStoredEvents(timeout: 2))
        #expect(await connection.subscribeCalls.count == 1)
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

    // MARK: - Waiting on Acknowledgements

    /// A second relay for tests that need two. Unroutable, like `relayURL`.
    private let secondRelayURL = "wss://127.0.0.1:2"

    /// A pool connected to two scripted relays.
    private func makePoolWithTwoRelays() async throws -> (
        pool: NostrKit.RelayPool,
        first: ScriptedRelayConnection,
        second: ScriptedRelayConnection
    ) {
        let pool = makePool()
        let first = ScriptedRelayConnection(url: relayURL)
        let second = ScriptedRelayConnection(url: secondRelayURL)
        try await pool.addRelay(url: relayURL, connection: first)
        try await pool.addRelay(url: secondRelayURL, connection: second)
        try await pool.connect(to: relayURL)
        try await pool.connect(to: secondRelayURL)
        return (pool, first, second)
    }

    /// Whether `event` has been handed to both relays.
    private func reachedBoth(
        _ event: NostrEvent,
        _ first: ScriptedRelayConnection,
        _ second: ScriptedRelayConnection
    ) async -> Bool {
        await eventually {
            let reachedFirst = await first.publishedEvents.contains { $0.id == event.id }
            let reachedSecond = await second.publishedEvents.contains { $0.id == event.id }
            return reachedFirst && reachedSecond
        }
    }

    @Test("publishing until the first acceptance does not wait on a relay that never answers")
    func publishReturnsOnFirstAcceptance() async throws {
        let (pool, prompt, silent) = try await makePoolWithTwoRelays()
        let event = try signedEvent("request", keyPair: KeyPair.generate())

        let clock = ContinuousClock()
        let started = clock.now
        async let results = pool.publish(event, until: .firstAcceptance)

        // Both relays are sent the event; only one of them ever answers.
        #expect(await reachedBoth(event, prompt, silent))
        await prompt.emit(.ok(eventId: event.id, accepted: true, message: nil))

        let answered = await results
        #expect(answered.map(\.relay) == [relayURL])
        #expect(answered.map(\.success) == [true])
        // Giving up on the silent relay's acknowledgement takes five seconds.
        #expect(clock.now - started < .seconds(3))
    }

    @Test("a rejection does not end the wait for an acceptance")
    func publishWaitsPastARejection() async throws {
        let (pool, refusing, accepting) = try await makePoolWithTwoRelays()
        let event = try signedEvent("request", keyPair: KeyPair.generate())

        async let results = pool.publish(event, until: .firstAcceptance)
        #expect(await reachedBoth(event, refusing, accepting))

        await refusing.emit(.ok(eventId: event.id, accepted: false, message: "blocked: not on the allow list"))
        try await Task.sleep(for: .milliseconds(200))
        await accepting.emit(.ok(eventId: event.id, accepted: true, message: nil))

        let answered = await results
        #expect(Set(answered.map(\.relay)) == [relayURL, secondRelayURL])
        #expect(answered.filter(\.success).map(\.relay) == [secondRelayURL])
    }

    @Test("publishing until every relay has answered returns all of their results")
    func publishWaitsForEveryRelay() async throws {
        let (pool, quick, slow) = try await makePoolWithTwoRelays()
        let event = try signedEvent("note", keyPair: KeyPair.generate())

        async let results = pool.publish(event)
        #expect(await reachedBoth(event, quick, slow))

        await quick.emit(.ok(eventId: event.id, accepted: true, message: nil))
        try await Task.sleep(for: .milliseconds(200))
        await slow.emit(.ok(eventId: event.id, accepted: true, message: nil))

        let answered = await results
        #expect(Set(answered.map(\.relay)) == [relayURL, secondRelayURL])
        #expect(answered.map(\.success) == [true, true])
    }

    @Test("a relay still unanswered when the publish returned is scored on its answer all the same")
    func lateAnswersStillCount() async throws {
        let (pool, prompt, late) = try await makePoolWithTwoRelays()
        let event = try signedEvent("request", keyPair: KeyPair.generate())

        async let results = pool.publish(event, until: .firstAcceptance)
        #expect(await reachedBoth(event, prompt, late))
        await prompt.emit(.ok(eventId: event.id, accepted: true, message: nil))
        _ = await results

        // The other relay turns the event down after the caller has moved on.
        await late.emit(.ok(eventId: event.id, accepted: false, message: "rate-limited: slow down"))
        #expect(await eventually {
            guard let score = await pool.getRelay(secondRelayURL)?.healthScore else { return false }
            return abs(score - 0.95) < 0.000_1
        })
    }

    // MARK: - Publishing With Nothing Connected

    @Test("a publish after disconnectAll does not bring the relays back up")
    func publishRespectsAnIntentionalDisconnect() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)
        await pool.disconnectAll()
        let dials = await connection.connectCallCount

        // What a response still in flight does when its owner shuts down.
        let results = await pool.publish(try signedEvent("late", keyPair: KeyPair.generate()))

        #expect(results.isEmpty)
        #expect(await connection.connectCallCount == dials)
        #expect(await connection.isConnected == false)
        #expect(await connection.publishedEvents.isEmpty)
    }

    // MARK: - Authentication (NIP-42)

    private static let authRequired = "auth-required: we only accept events from authenticated users"

    @Test("an event refused for lack of authentication is sent again once the relay has authenticated the client")
    func publishIsRetriedAfterAuthentication() async throws {
        let pool = makePool()
        await pool.setAuthenticator(keyPair: try KeyPair.generate())
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)
        let event = try signedEvent("needs auth", keyPair: KeyPair.generate())

        async let results = pool.publish(event)
        #expect(await eventually { await connection.publishedEvents.count == 1 })
        await connection.emit(.ok(eventId: event.id, accepted: false, message: Self.authRequired))

        // The relay accepts the client's AUTH; the event goes out again.
        await connection.setAuthenticationStatus(.authenticated(since: Date()))
        #expect(await eventually { await connection.publishedEvents.count == 2 })
        await connection.emit(.ok(eventId: event.id, accepted: true, message: nil))

        #expect(await results.map(\.success) == [true])
        #expect(await connection.publishedEvents.map(\.id) == [event.id, event.id])
    }

    @Test("an event refused for lack of authentication is not sent again when authentication fails")
    func publishIsNotRetriedWhenAuthenticationFails() async throws {
        let pool = makePool()
        await pool.setAuthenticator(keyPair: try KeyPair.generate())
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)
        await connection.setAuthenticationStatus(.failed(reason: "restricted: not on the allow list"))

        let results = await publish(
            try signedEvent("needs auth", keyPair: KeyPair.generate()),
            through: pool,
            to: connection,
            answering: false,
            message: Self.authRequired
        )

        #expect(results?.map(\.success) == [false])
        #expect(await connection.publishedEvents.count == 1)
    }

    @Test("without an authenticator, a refusal for lack of authentication is final")
    func publishIsNotRetriedWithoutAnAuthenticator() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)
        await connection.setAuthenticationStatus(.authenticated(since: Date()))

        let results = await publish(
            try signedEvent("needs auth", keyPair: KeyPair.generate()),
            through: pool,
            to: connection,
            answering: false,
            message: Self.authRequired
        )

        #expect(results?.map(\.success) == [false])
        #expect(await connection.publishedEvents.count == 1)
    }

    // MARK: - Monitors, Delegate, Relay Information

    @Test("a connection that ends after the relay was connected again does not take the new one down")
    func supersededMonitorLeavesTheLiveConnectionAlone() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)

        // The relay is disconnected and connected again, and only then does
        // the first connection's stream end.
        await connection.endStreamsLate()
        await pool.disconnect(from: relayURL)
        try await pool.connect(to: relayURL)
        let dials = await connection.connectCallCount
        #expect(await pool.getRelay(relayURL)?.state == .connected)

        await connection.endLingeringStreams()

        // The old connection's monitor has nothing to say about the new one.
        try await Task.sleep(for: .milliseconds(400))
        #expect(await pool.getRelay(relayURL)?.state == .connected)
        #expect(await connection.connectCallCount == dials)
    }

    @Test("a connection that ends while the relay is being dialed again does not leave the relay down")
    func monitorOfAnEndedConnectionStandsDownDuringTheNextDial() async throws {
        // A wait long enough to tell a timer that was left behind from the
        // one the test is about.
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(
            initialReconnectDelay: 0.4,
            maxReconnectDelay: 0.4,
            backoffMultiplier: 1.0
        ))
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)

        // The relay is disconnected and dialed again, and the first
        // connection's stream ends while that dial is still under way.
        await connection.endStreamsLate()
        await pool.disconnect(from: relayURL)
        await connection.holdConnects()
        async let dialing: Void = pool.connect(to: relayURL)
        #expect(await eventually { await connection.heldConnectCount == 1 })

        await connection.endLingeringStreams()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await pool.getRelay(relayURL)?.state == .connecting)

        await connection.releaseConnects()
        try await dialing
        #expect(await pool.getRelay(relayURL)?.state == .connected)
        #expect(await connection.connectCallCount == 2)

        // The new connection is lost at once. It is dialed again.
        await connection.dropConnection()
        #expect(await eventually(timeout: 3) { await connection.connectCallCount == 3 })
        #expect(await eventually { await pool.getRelay(relayURL)?.state == .connected })
    }

    @Test("a delegate set on the pool hears about connections")
    func delegateIsNotified() async throws {
        let pool = makePool()
        let delegate = RecordingPoolDelegate()
        await pool.setDelegate(delegate)

        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)
        #expect(delegate.connected == [relayURL])

        await pool.disconnect(from: relayURL)
        #expect(delegate.disconnected == [relayURL])
    }

    @Test("a relay information document decodes, snake_case fields included")
    func relayInformationDecoding() throws {
        // The example from NIP-11, abridged.
        let document = Data("""
        {
          "name": "JellyFish",
          "description": "Stay Immortal!",
          "pubkey": "bf2bee5281149c7c350f5d12ae32f514c7864ff10805182f4178538c2c421007",
          "contact": "hi@dezh.tech",
          "supported_nips": [1, 9, 11, 13, 17, 40, 42, 59, 70],
          "software": "https://github.com/dezh-tech/immortal",
          "version": "immortal - 0.0.9",
          "limitation": {
            "max_message_length": 70000,
            "max_subscriptions": 350,
            "max_limit": 5000,
            "max_subid_length": 256,
            "max_event_tags": 2000,
            "max_content_length": 70000,
            "min_pow_difficulty": 0,
            "auth_required": false,
            "payment_required": true,
            "created_at_lower_limit": 94608000,
            "created_at_upper_limit": 300
          }
        }
        """.utf8)

        let information = try RelayInformation(document: document)

        #expect(information.name == "JellyFish")
        #expect(information.supportedNips == [1, 9, 11, 13, 17, 40, 42, 59, 70])
        #expect(information.limitation?.maxMessageLength == 70000)
        #expect(information.limitation?.maxSubscriptions == 350)
        #expect(information.limitation?.authRequired == false)
        #expect(information.limitation?.paymentRequired == true)
        #expect(information.limitation?.createdAtUpperLimit == 300)
    }

    @Test("a publish with nothing connected dials the relays nobody disconnected")
    func publishDialsRelaysThatAreMerelyDown() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)

        let results = await publish(
            try signedEvent("first", keyPair: KeyPair.generate()),
            through: pool,
            to: connection,
            answering: true
        )

        #expect(results?.map(\.success) == [true])
        #expect(await connection.connectCallCount == 1)
    }

    // MARK: - Relay states

    private typealias RelayStates = [String: NostrKit.RelayPool.ConnectionState]

    @Test("relayStates() opens with how things stand, and reports every change after that")
    func relayStatesAreReported() async throws {
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)

        let states = StreamRecorder<RelayStates>()
        let stream = await pool.relayStates()
        let recording = Task { await states.record(stream) }
        defer { recording.cancel() }
        #expect(await eventually { await states.elements == [[relayURL: .disconnected]] })

        try await pool.connect(to: relayURL)
        #expect(await eventually { await states.elements.last == [relayURL: .connected] })
        #expect(await states.elements == [[relayURL: .disconnected], [relayURL: .connecting], [relayURL: .connected]])

        // The relay hangs up.
        await connection.dropConnection()
        #expect(await eventually { await states.elements.last == [relayURL: .disconnected] })

        // The pool grows, and shrinks.
        let other = "wss://127.0.0.1:2"
        try await pool.addRelay(url: other, connection: ScriptedRelayConnection(url: other))
        #expect(await eventually { await states.elements.last == [relayURL: .disconnected, other: .disconnected] })

        await pool.removeRelay(url: relayURL)
        #expect(await eventually { await states.elements.last == [other: .disconnected] })
    }

    @Test("every reader of relayStates() has a stream of its own, and one going away ends no other")
    func relayStatesHaveIndependentReaders() async throws {
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)

        let first = StreamRecorder<RelayStates>()
        let firstStream = await pool.relayStates()
        let firstRecording = Task { await first.record(firstStream) }
        let second = StreamRecorder<RelayStates>()
        let secondStream = await pool.relayStates()
        let secondRecording = Task { await second.record(secondStream) }
        defer { secondRecording.cancel() }
        #expect(await eventually { await first.elements.count == 1 })
        #expect(await eventually { await second.elements.count == 1 })

        firstRecording.cancel()
        await firstRecording.value

        try await pool.connect(to: relayURL)
        #expect(await eventually { await second.elements.last == [relayURL: .connected] })
        #expect(await first.elements == [[relayURL: .disconnected]])

        // Someone who starts watching now is told how things are now.
        let late = StreamRecorder<RelayStates>()
        let lateStream = await pool.relayStates()
        let lateRecording = Task { await late.record(lateStream) }
        defer { lateRecording.cancel() }
        #expect(await eventually { await late.elements == [[relayURL: .connected]] })
    }

    @Test("with reconnection on, a relay that drops is reported as reconnecting and then as connected again")
    func relayStatesFollowAReconnect() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)

        let states = StreamRecorder<RelayStates>()
        let stream = await pool.relayStates()
        let recording = Task { await states.record(stream) }
        defer { recording.cancel() }
        #expect(await eventually { await states.elements == [[relayURL: .connected]] })

        await connection.dropConnection()

        #expect(await eventually(timeout: 3) {
            let seen = await states.elements.compactMap { $0[relayURL] }
            return seen.contains(.reconnecting) && seen.last == .connected && seen.count > 2
        })
        await pool.disconnectAll()
    }

    // MARK: - A relay that leaves while it is being dialed

    @Test("a relay removed while it was being dialed is not left with a connection nobody owns")
    func removalDuringADial() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        await connection.holdConnects()
        try await pool.addRelay(url: relayURL, connection: connection)

        let dialing = Task { try await pool.connect(to: relayURL) }
        #expect(await eventually { await connection.heldConnectCount == 1 })

        await pool.removeRelay(url: relayURL)
        await connection.releaseConnects()

        // The dial went through — and found the relay gone.
        await #expect(throws: NostrError.self) {
            try await dialing.value
        }
        #expect(await connection.isConnected == false)
        #expect(await pool.getRelay(relayURL) == nil)

        // No reconnect was set in motion on its account.
        try await Task.sleep(for: .milliseconds(300))
        #expect(await connection.connectCallCount == 1)
    }

    @Test("a relay removed and added again while the first was being dialed is not marked connected by that dial")
    func replacementDuringADial() async throws {
        let pool = makePool()
        let old = ScriptedRelayConnection(url: relayURL)
        await old.holdConnects()
        try await pool.addRelay(url: relayURL, connection: old)

        let dialing = Task { try await pool.connect(to: relayURL) }
        #expect(await eventually { await old.heldConnectCount == 1 })

        await pool.removeRelay(url: relayURL)
        let replacement = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: replacement)

        await old.releaseConnects()
        await #expect(throws: NostrError.self) {
            try await dialing.value
        }

        #expect(await old.isConnected == false)
        #expect(await pool.getRelay(relayURL)?.state == .disconnected)
        #expect(await replacement.connectCallCount == 0)

        // The relay the pool has now connects as usual.
        try await pool.connect(to: relayURL)
        #expect(await pool.getRelay(relayURL)?.state == .connected)
        #expect(await replacement.isConnected)
        await pool.disconnectAll()
    }

    @Test("a relay disconnected on purpose while it was being dialed stays down")
    func disconnectDuringADial() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        await connection.holdConnects()
        try await pool.addRelay(url: relayURL, connection: connection)

        let dialing = Task { try await pool.connect(to: relayURL) }
        #expect(await eventually { await connection.heldConnectCount == 1 })

        await pool.disconnect(from: relayURL)
        await connection.releaseConnects()

        await #expect(throws: RelayError.self) {
            try await dialing.value
        }
        #expect(await connection.isConnected == false)
        #expect(await pool.getRelay(relayURL)?.state == .disconnected)

        // And is not dialed again behind the caller's back.
        try await Task.sleep(for: .milliseconds(300))
        #expect(await connection.connectCallCount == 1)

        // Until the caller says so.
        try await pool.connect(to: relayURL)
        #expect(await pool.getRelay(relayURL)?.state == .connected)
        await pool.disconnectAll()
    }

    @Test("whoever waits for somebody else's dial and is cancelled is let go at once")
    func cancelledWhileJoiningADial() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        await connection.holdConnects()
        let dialing = Task { try await pool.connect(to: relayURL) }
        #expect(await eventually { await connection.connectCallCount == 1 })

        let joining = Task { try await pool.connect(to: relayURL) }
        try await Task.sleep(for: .milliseconds(50))
        joining.cancel()

        await #expect(throws: CancellationError.self) {
            try await joining.value
        }
        // The dial itself goes on.
        await connection.releaseConnects()
        try await dialing.value
        #expect(await pool.getRelay(relayURL)?.state == .connected)
    }

    @Test("a relay disconnected and dialed again while it was being dialed is up once, and is heard")
    func redialDuringADial() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        await connection.holdConnects()
        try await pool.addRelay(url: relayURL, connection: connection)
        let subscription = try await pool.subscribe(filters: [Filter(kinds: [24133])], id: "requests")
        let received = StreamRecorder<NostrEvent>()
        let recording = Task { await received.record(subscription.events) }
        defer { recording.cancel() }

        let firstDial = Task { try await pool.connect(to: relayURL) }
        #expect(await eventually { await connection.heldConnectCount == 1 })

        // An app that is back in the foreground makes its connections anew.
        await pool.disconnectAll()
        await pool.startConnecting()
        #expect(await eventually { await connection.heldConnectCount == 2 })

        // Both dials end on the one connection there is.
        await connection.releaseConnects()
        try await firstDial.value
        #expect(await pool.getRelay(relayURL)?.state == .connected)
        #expect(await eventually { await !connection.subscribeCalls.isEmpty })

        // It stays up, and what the relay sends on it arrives.
        try await Task.sleep(for: .milliseconds(300))
        #expect(await pool.getRelay(relayURL)?.state == .connected)
        #expect(await connection.connectCallCount == 2)
        let event = try signedEvent("still there?", keyPair: KeyPair.generate())
        await connection.emit(.event(subscriptionId: "requests", event: event))
        #expect(await eventually { await received.elements.map(\.id) == [event.id] })
        await pool.disconnectAll()
    }

    // MARK: - Subscriptions that are closed while a relay comes up

    @Test("a subscription closed while its request goes out is closed on the relay too")
    func closingWhileTheRequestGoesOut() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        try await pool.connect(to: relayURL)

        await connection.holdNextSubscribe()
        let subscribing = Task { try await pool.subscribe(filters: [Filter(kinds: [1])], id: "short") }
        #expect(await eventually { await connection.heldSubscriptionID == "short" })
        await pool.closeSubscription(id: "short")
        await connection.releaseSubscribe()
        _ = try await subscribing.value

        #expect(await connection.openSubscriptionIDs.isEmpty)
        await pool.disconnectAll()
    }

    @Test("a subscription closed before its turn on a relay that comes up is not opened there")
    func closingBeforeTheRequestGoesOut() async throws {
        let pool = makePool()
        let connection = ScriptedRelayConnection(url: relayURL)
        try await pool.addRelay(url: relayURL, connection: connection)
        for id in ["one", "other"] {
            _ = try await pool.subscribe(filters: [Filter(kinds: [1])], id: id)
        }

        // The relay comes up, and is slow to take the first request.
        await connection.holdNextSubscribe()
        let dialing = Task { try await pool.connect(to: relayURL) }
        #expect(await eventually { await connection.heldSubscriptionID != nil })
        let first = try #require(await connection.heldSubscriptionID)
        let second = first == "one" ? "other" : "one"

        await pool.closeSubscription(id: second)
        await connection.releaseSubscribe()
        try await dialing.value

        #expect(await connection.openSubscriptionIDs == [first])
        await pool.disconnectAll()
    }
}

/// A pool delegate that remembers what it was told.
final class RecordingPoolDelegate: RelayPoolDelegate {
    private let state = Mutex((connected: [String](), disconnected: [String]()))

    var connected: [String] { state.withLock { $0.connected } }
    var disconnected: [String] { state.withLock { $0.disconnected } }

    func relayPool(_ pool: NostrKit.RelayPool, didConnectTo relay: String) async {
        state.withLock { $0.connected.append(relay) }
    }

    func relayPool(_ pool: NostrKit.RelayPool, didDisconnectFrom relay: String) async {
        state.withLock { $0.disconnected.append(relay) }
    }

    func relayPool(_ pool: NostrKit.RelayPool, relay: String, becameUnhealthyWithScore score: Double) async {}

    func relayPool(_ pool: NostrKit.RelayPool, subscription: String, receivedEOSEFromAllRelays: Bool) async {}
}
