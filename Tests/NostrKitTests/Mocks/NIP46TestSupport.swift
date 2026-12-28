//
//  NIP46TestSupport.swift
//  NostrKitTests
//
//  Shared infrastructure for NIP-46 signer/client tests: an in-memory relay
//  bus both sides ride on, and a hand-rolled test client for protocol-level
//  signer tests.
//

import Foundation
import CoreNostr
@testable import NostrKit

/// An in-memory "relay" implementing `WalletRelayPool`.
///
/// Published events are delivered to every live subscription whose filters
/// match (kind, authors, p-tags) — so a `BunkerSigner` and a
/// `RemoteSignerManager` sharing one bus exchange real, fully-encrypted
/// NIP-46 traffic with no sockets involved.
actor NIP46RelayBus: WalletRelayPool {

    private struct ActiveSubscription {
        let id: String
        let filters: [Filter]
        let continuation: AsyncStream<NostrEvent>.Continuation
    }

    private var relays: Set<String> = []
    private var connected = false
    private var subscriptions: [String: ActiveSubscription] = [:]
    private var publishShouldFail = false

    private var holdsConnections = false
    private var connectsBeforeHolding = false
    private var heldConnects: [CheckedContinuation<Void, Never>] = []
    private var heldRecipient: String?
    private var heldPublishes: [CheckedContinuation<Void, Never>] = []
    private var unacknowledgedRecipient: String?
    private var heldAcknowledgements: [CheckedContinuation<Void, Never>] = []

    /// Every event `publish` accepted, in order.
    private(set) var published: [NostrEvent] = []

    /// How many times a subscription has been asked for, replaced ones included.
    private(set) var subscribeCallCount = 0

    var hasConnectedRelay: Bool { connected && !relays.isEmpty }

    var connectedRelayURLs: Set<String> { connected ? relays.subtracting(unreachableRelays) : [] }

    /// Whether an authenticator has been installed on the bus.
    private(set) var hasAuthenticator = false

    func setAuthenticator(_ handler: (@Sendable (AuthChallenge) async throws -> AuthResponse)?) async {
        hasAuthenticator = handler != nil
    }

    private var unreachableRelays: Set<String> = []

    /// Makes `url` a relay that can be added but never connects.
    func makeUnreachable(_ url: String) {
        unreachableRelays.insert(url)
        announceStates()
    }

    /// The relays the bus has been asked to add.
    var relayURLs: Set<String> { relays }

    func addRelay(url: String) async throws {
        relays.insert(url)
        announceStates()
    }

    func removeRelay(url: String) async {
        relays.remove(url)
        announceStates()
    }

    func connectAll() async {
        if holdsConnections {
            connected = connected || connectsBeforeHolding
            announceStates()
            await withCheckedContinuation { heldConnects.append($0) }
        }
        connected = true
        announceStates()
    }

    /// As the real pool does it: the connections go, and the subscriptions
    /// stay — their streams stay open, and they are served again when the
    /// relays are connected again.
    func disconnectAll() async {
        connected = false
        announceStates()
    }

    // MARK: - Connection states

    private typealias RelayStates = [String: NostrKit.RelayPool.ConnectionState]

    private var stateObservers: [UUID: AsyncStream<RelayStates>.Continuation] = [:]
    private var announcedStates: RelayStates = [:]

    func relayStates() -> AsyncStream<[String: NostrKit.RelayPool.ConnectionState]> {
        let (stream, continuation) = AsyncStream.makeStream(of: RelayStates.self)
        let id = UUID()
        stateObservers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.forgetStateObserver(id) }
        }
        continuation.yield(announcedStates)
        return stream
    }

    private func forgetStateObserver(_ id: UUID) {
        stateObservers[id] = nil
    }

    private func announceStates() {
        let up = connectedRelayURLs
        let states = RelayStates(uniqueKeysWithValues: relays.map { ($0, up.contains($0) ? .connected : .disconnected) })
        guard states != announcedStates else { return }
        announcedStates = states
        for observer in stateObservers.values {
            observer.yield(states)
        }
    }

    // MARK: - Stored events

    private var stored: [NostrEvent] = []

    /// Has the bus keep `event`, as a relay keeps what is not ephemeral: a
    /// wallet's info event, say.
    func store(_ event: NostrEvent) {
        stored.append(event)
    }

    /// How many times the bus has been asked for what it has stored.
    private(set) var storedEventsRequestCount = 0

    func storedEvents(matching filters: [Filter], timeout: TimeInterval) async throws -> [NostrEvent] {
        storedEventsRequestCount += 1
        guard connected else { return [] }
        return stored.filter { matches($0, filters: filters) }
    }

    func publish(
        _ event: NostrEvent,
        until completion: NostrKit.RelayPool.PublishCompletion
    ) async -> [NostrKit.RelayPool.PublishResult] {
        guard !publishShouldFail else {
            return [NostrKit.RelayPool.PublishResult(relay: "wss://bus.test", success: false, message: "forced failure", error: nil)]
        }
        // Nothing connected, nothing to publish to: the real pool comes back
        // with no results at all.
        guard connected else { return [] }
        if let heldRecipient, event.tags.contains(["p", heldRecipient]) {
            await withCheckedContinuation { heldPublishes.append($0) }
        }
        published.append(event)
        deliver(event)
        if let unacknowledgedRecipient, event.tags.contains(["p", unacknowledgedRecipient]) {
            await withCheckedContinuation { heldAcknowledgements.append($0) }
        }
        return [NostrKit.RelayPool.PublishResult(relay: "wss://bus.test", success: true, message: nil, error: nil)]
    }

    func walletSubscribe(filters: [Filter], id: String?) async throws -> WalletSubscription {
        subscribeCallCount += 1
        let subscriptionID = id ?? UUID().uuidString
        let (stream, continuation) = AsyncStream<NostrEvent>.makeStream()
        subscriptions[subscriptionID] = ActiveSubscription(id: subscriptionID, filters: filters, continuation: continuation)
        return WalletSubscription(id: subscriptionID, events: stream)
    }

    func closeSubscription(id: String) async {
        subscriptions.removeValue(forKey: id)?.continuation.finish()
    }

    // MARK: - Test Controls

    /// Delivers an event to matching subscriptions WITHOUT recording it in
    /// `published` — represents traffic arriving from elsewhere on the relay.
    func injectIncoming(_ event: NostrEvent) {
        deliver(event)
    }

    func setPublishShouldFail(_ shouldFail: Bool) {
        publishShouldFail = shouldFail
    }

    var subscriptionCount: Int { subscriptions.count }

    /// Makes `connectAll()` wait until `releaseConnections()`, the way a
    /// dial to a relay that is down waits out its timeout.
    ///
    /// - Parameter oneRelayUp: Whether the bus counts as connected in the
    ///   meantime: one relay up, another still being dialed.
    func holdConnections(oneRelayUp: Bool = false) {
        holdsConnections = true
        connectsBeforeHolding = oneRelayUp
    }

    /// How many calls of `connectAll()` are waiting to be released.
    var heldConnectionCount: Int { heldConnects.count }

    func releaseConnections() {
        holdsConnections = false
        for held in heldConnects {
            held.resume()
        }
        heldConnects.removeAll()
    }

    /// Makes every publish addressed to `pubkey` wait until
    /// `releasePublishes()`, the way a relay that is slow to acknowledge
    /// keeps a publish waiting.
    func holdPublishes(taggedTo pubkey: String) {
        heldRecipient = pubkey
    }

    func releasePublishes() {
        heldRecipient = nil
        for held in heldPublishes {
            held.resume()
        }
        heldPublishes.removeAll()
    }

    /// How many publishes are waiting to be released.
    var heldPublishCount: Int { heldPublishes.count }

    /// Delivers every event addressed to `pubkey` at once, but keeps its
    /// publish from returning until `releaseAcknowledgements()` — one relay
    /// passing an event on while another is slow to acknowledge it.
    func holdAcknowledgements(taggedTo pubkey: String) {
        unacknowledgedRecipient = pubkey
    }

    func releaseAcknowledgements() {
        unacknowledgedRecipient = nil
        for held in heldAcknowledgements {
            held.resume()
        }
        heldAcknowledgements.removeAll()
    }

    /// How many delivered publishes have yet to return.
    var heldAcknowledgementCount: Int { heldAcknowledgements.count }

    // MARK: - Matching

    private func deliver(_ event: NostrEvent) {
        // What passes while nobody is connected is heard by nobody.
        guard connected else { return }
        for subscription in subscriptions.values where matches(event, filters: subscription.filters) {
            subscription.continuation.yield(event)
        }
    }

    private func matches(_ event: NostrEvent, filters: [Filter]) -> Bool {
        filters.contains { filter in
            if let kinds = filter.kinds, !kinds.contains(event.kind) { return false }
            if let authors = filter.authors, !authors.contains(event.pubkey) { return false }
            if let pTags = filter.p {
                let tagged = event.tags.filter { $0.count >= 2 && $0[0] == "p" }.map { $0[1] }
                guard pTags.contains(where: { tagged.contains($0) }) else { return false }
            }
            // `since` is deliberately ignored: freshness is the signer's own
            // validation concern, and tests craft stale events to prove it.
            return true
        }
    }
}

/// A minimal NIP-46 client for driving `BunkerSigner` directly in tests.
///
/// Uses CoreNostr's client-half helpers (real NIP-44 crypto) so the signer is
/// exercised exactly as a production client would.
struct TestNIP46Client {
    let keyPair: KeyPair
    let bus: NIP46RelayBus
    let signerPubkey: String

    init(bus: NIP46RelayBus, signerPubkey: String) throws {
        self.keyPair = try KeyPair.generate()
        self.bus = bus
        self.signerPubkey = signerPubkey
    }

    /// Builds a client around an existing key pair (nostrconnect tests).
    init(existing keyPair: KeyPair, bus: NIP46RelayBus, signerPubkey: String) {
        self.keyPair = keyPair
        self.bus = bus
        self.signerPubkey = signerPubkey
    }

    /// Sends a request envelope (NIP-44 encrypted) to the signer.
    func send(_ request: NIP46.Request) async throws {
        let event = try NIP46.createRequestEvent(
            request: request,
            signerPubkey: signerPubkey,
            clientKeyPair: keyPair
        )
        await bus.injectIncoming(event)
    }

    /// Sends a raw pre-built envelope (for stale/forged/legacy variants).
    func send(rawEvent: NostrEvent) async {
        await bus.injectIncoming(rawEvent)
    }

    /// Builds a NIP-04-encrypted request envelope, as legacy clients do.
    func makeNIP04RequestEvent(_ request: NIP46.Request) throws -> NostrEvent {
        let data = try JSONEncoder().encode(request)
        guard let json = String(data: data, encoding: .utf8) else {
            throw NIP46.NIP46Error.serializationFailed
        }
        let ciphertext = try keyPair.encrypt(message: json, to: signerPubkey)
        let event = NostrEvent(
            pubkey: keyPair.publicKey,
            createdAt: Date(),
            kind: EventKind.remoteSigningRequest.rawValue,
            tags: [["p", signerPubkey]],
            content: ciphertext
        )
        return try keyPair.signEvent(event)
    }

    /// Sends `request` and returns the signer's response, or nil on timeout.
    /// The response subscription is live before the request goes out.
    func request(_ request: NIP46.Request, timeout: TimeInterval = 5) async throws -> NIP46.Response? {
        let subscription = try await bus.walletSubscribe(
            filters: [Filter(kinds: [EventKind.remoteSigningRequest.rawValue], p: [keyPair.publicKey])],
            id: nil
        )
        try await send(request)
        let response = await awaitResponse(id: request.id, on: subscription, timeout: timeout)
        await bus.closeSubscription(id: subscription.id)
        return response
    }

    /// Sends a raw envelope and returns the signer's response to `requestID`,
    /// or nil if none arrives before the timeout.
    func send(rawEvent: NostrEvent, awaitingResponseTo requestID: String, timeout: TimeInterval = 5) async throws -> NIP46.Response? {
        let subscription = try await bus.walletSubscribe(
            filters: [Filter(kinds: [EventKind.remoteSigningRequest.rawValue], p: [keyPair.publicKey])],
            id: nil
        )
        await bus.injectIncoming(rawEvent)
        let response = await awaitResponse(id: requestID, on: subscription, timeout: timeout)
        await bus.closeSubscription(id: subscription.id)
        return response
    }

    /// Decrypts a response envelope regardless of scheme.
    func decryptResponse(_ event: NostrEvent) throws -> NIP46.Response {
        let plaintext: String
        if event.content.contains("?iv=") {
            plaintext = try keyPair.decrypt(message: event.content, from: event.pubkey)
        } else {
            plaintext = try keyPair.decryptNIP44(payload: event.content, from: event.pubkey)
        }
        guard let data = plaintext.data(using: .utf8) else {
            throw NIP46.NIP46Error.invalidResponse
        }
        return try JSONDecoder().decode(NIP46.Response.self, from: data)
    }

    private func awaitResponse(id: String, on subscription: WalletSubscription, timeout: TimeInterval) async -> NIP46.Response? {
        await withTaskGroup(of: NIP46.Response?.self) { group in
            group.addTask {
                for await event in subscription.events {
                    guard let response = try? decryptResponse(event) else { continue }
                    if response.id == id { return response }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

/// A remote signer played by hand, for exchanges a `BunkerSigner` never
/// produces: auth challenges, answers that arrive in an odd order.
///
/// Requests are read in the order they arrive and answered only when the
/// test says so.
actor ScriptedSigner {
    nonisolated let keyPair: KeyPair

    private let bus: NIP46RelayBus
    private let incoming = StreamRecorder<NostrEvent>()
    private var recording: Task<Void, Never>?
    private var handledCount = 0
    private var answersRelaySwitches = true

    init(bus: NIP46RelayBus, keyPair: KeyPair) {
        self.bus = bus
        self.keyPair = keyPair
    }

    deinit {
        recording?.cancel()
    }

    /// Begins listening for requests addressed to this signer.
    func start() async throws {
        let subscription = try await bus.walletSubscribe(
            filters: [Filter(kinds: [EventKind.remoteSigningRequest.rawValue], p: [keyPair.publicKey])],
            id: nil
        )
        recording = Task { [incoming] in await incoming.record(subscription.events) }
    }

    /// Hands `switch_relays` requests to the test like any other request.
    ///
    /// A client asks that on its own every time it connects. Unless a test
    /// is about the answer, the signer gives the one that changes nothing
    /// and the test never sees the question.
    func handRelaySwitchesToTheTest() {
        answersRelaySwitches = false
    }

    /// The next request sent to this signer, or `nil` if none arrives in time.
    func nextRequest(timeout: TimeInterval = 3) async throws -> (request: NIP46.Request, clientPubkey: String)? {
        while true {
            let index = handledCount
            guard await eventually(timeout: timeout, { [incoming] in await incoming.elements.count > index }) else {
                return nil
            }
            handledCount += 1

            let event = await incoming.elements[index]
            let plaintext = try keyPair.decryptNIP44(payload: event.content, from: event.pubkey)
            let request = try JSONDecoder().decode(NIP46.Request.self, from: Data(plaintext.utf8))

            if answersRelaySwitches, request.method == NIP46.Method.switchRelays.rawValue {
                try await respond(.success(id: request.id, result: "null"), to: event.pubkey)
                continue
            }
            return (request, event.pubkey)
        }
    }

    /// Waits for the `switch_relays` request a client sends after connecting
    /// and answers that there is nothing to change.
    func declineRelaySwitch(timeout: TimeInterval = 3) async throws {
        let wasAnswering = answersRelaySwitches
        answersRelaySwitches = false
        defer { answersRelaySwitches = wasAnswering }

        guard let question = try await nextRequest(timeout: timeout),
              question.request.method == NIP46.Method.switchRelays.rawValue else { return }
        try await respond(.success(id: question.request.id, result: "null"), to: question.clientPubkey)
    }

    /// Sends `response` to the client, encrypted and signed as a signer's is.
    func respond(_ response: NIP46.Response, to clientPubkey: String) async throws {
        let json = String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
        let event = NostrEvent(
            pubkey: keyPair.publicKey,
            kind: EventKind.remoteSigningRequest.rawValue,
            tags: [["p", clientPubkey]],
            content: try keyPair.encryptNIP44(message: json, to: clientPubkey)
        )
        _ = await bus.publish(try keyPair.signEvent(event), until: .everyRelayAnswered)
    }
}

/// A signer's key service that signs something other than what it was handed.
struct SubstitutingKeyProvider: NIP46KeyProvider {
    let keyPair: KeyPair

    /// Turns the event the client asked to have signed into the one that is.
    let substitute: @Sendable (NostrEvent) -> NostrEvent

    func publicKey() async throws -> String {
        keyPair.publicKey
    }

    func signEvent(_ event: NostrEvent) async throws -> NostrEvent {
        try keyPair.signEvent(substitute(event))
    }

    func nip04Encrypt(plaintext: String, peerPublicKey: String) async throws -> String {
        try keyPair.encrypt(message: plaintext, to: peerPublicKey)
    }

    func nip04Decrypt(ciphertext: String, peerPublicKey: String) async throws -> String {
        try keyPair.decrypt(message: ciphertext, from: peerPublicKey)
    }

    func nip44Encrypt(plaintext: String, peerPublicKey: String) async throws -> String {
        try keyPair.encryptNIP44(message: plaintext, to: peerPublicKey)
    }

    func nip44Decrypt(ciphertext: String, peerPublicKey: String) async throws -> String {
        try keyPair.decryptNIP44(payload: ciphertext, from: peerPublicKey)
    }
}

/// Polls `condition` until it holds or `timeout` elapses.
func eventually(timeout: TimeInterval = 2, _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return await condition()
}

/// Awaits the first event from `stream` matching `predicate`, or nil on timeout.
func firstBunkerEvent(
    from stream: AsyncStream<BunkerSignerEvent>,
    timeout: TimeInterval = 5,
    where predicate: @escaping @Sendable (BunkerSignerEvent) -> Bool
) async -> BunkerSignerEvent? {
    await withTaskGroup(of: BunkerSignerEvent?.self) { group in
        group.addTask {
            for await event in stream where predicate(event) {
                return event
            }
            return nil
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(timeout))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}
