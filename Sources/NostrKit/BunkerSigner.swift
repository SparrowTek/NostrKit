//
//  BunkerSigner.swift
//  NostrKit
//
//  NIP-46: Nostr Remote Signing — the signer ("bunker") side.
//  https://github.com/nostr-protocol/nips/blob/master/46.md
//

import Foundation
import CoreNostr

/// A NIP-46 remote signer ("bunker").
///
/// `BunkerSigner` is the counterpart to ``RemoteSignerManager``: where that
/// class lets an app *ask* a remote signer for signatures, this actor *is*
/// the remote signer. It listens for kind 24133 requests on the configured
/// relays, validates and decrypts them, auto-answers protocol plumbing
/// (`connect`, `ping`, `get_public_key`), and routes signing/encryption
/// operations through an approval flow the host app drives.
///
/// ## Responsibilities split
/// - **This actor**: transport, protocol correctness, replay protection,
///   secret lifecycle, sessions/permissions, response encryption.
/// - **The host app**: key custody (via ``NIP46KeyProvider``), the approval
///   UI (consume ``events``, call ``approve(requestID:)``/``deny(requestID:)``
///   with the ``BunkerApprovalRequest/id`` of the prompt it showed), and
///   session persistence (via ``BunkerSessionStore``).
///
/// ## Example
/// ```swift
/// let signer = BunkerSigner(
///     configuration: BunkerConfiguration(relays: ["wss://relay.nsec.app"]),
///     signerKeys: myKeyService
/// )
/// try await signer.start()
///
/// let uri = try await signer.makeBunkerURI() // show as QR code
///
/// for await event in signer.events {
///     if case .approvalRequired(let request) = event {
///         // present UI, then:
///         try await signer.approve(requestID: request.id)
///     }
/// }
/// ```
public actor BunkerSigner {

    // MARK: - Dependencies

    /// Behavior configuration.
    public let configuration: BunkerConfiguration

    private let signerKeys: any NIP46KeyProvider
    private let userKeys: any NIP46KeyProvider
    private let sessionStore: any BunkerSessionStore
    private let pool: any WalletRelayPool

    // MARK: - State

    private enum Lifecycle {
        case stopped
        /// `start()` is under way: stored state is loading and nothing is
        /// listening yet.
        case starting
        case running
    }

    private var lifecycle = Lifecycle.stopped

    private var running: Bool { lifecycle == .running }

    private var consumeTask: Task<Void, Never>?
    private var requestSubscriptionID: String?

    private var sessions: [String: BunkerClientSession] = [:]

    /// Secrets embedded in issued bunker URIs, awaiting their single use,
    /// each with when it runs out.
    private var issuedSecrets: [String: BunkerIssuedSecret] = [:]

    /// The most secrets kept waiting at once. Each is a way in, and an app
    /// that issues a URI every time a screen appears would otherwise leave
    /// them to pile up; the oldest go first.
    private static let maxIssuedSecrets = 64

    /// The one read of the secrets the session store kept. Whatever is
    /// about to write secrets waits for it, so that nothing is overwritten
    /// before it has been read.
    private var storedSecretsLoad: Task<Void, Never>?

    /// Secrets already consumed by a successful connect. Per spec, further
    /// connect attempts with these are ignored outright.
    private var consumedSecrets = BoundedIDSet(capacity: 512)

    /// Replay protection across subscription restarts (the pool-level
    /// dedup window is bounded too, so both layers matter for a signer
    /// that runs for days).
    private var processedEventIDs = BoundedIDSet(capacity: 2048)
    private var processedRequestIDs = BoundedIDSet(capacity: 2048)

    private struct PendingApproval: Sendable {
        let request: BunkerApprovalRequest
        let scheme: NIP46EncryptionScheme
    }

    /// Requests awaiting the user's decision, by ``BunkerApprovalRequest/id``.
    ///
    /// Not by the id the client put on the request. Two clients are free to
    /// pick the same one, and keyed that way the second request would take
    /// the first one's place: the user would approve the prompt they were
    /// shown and the signer would carry out the other.
    private var pendingApprovals: [BunkerApprovalRequest.ID: PendingApproval] = [:]
    private var approvalTimeoutTasks: [BunkerApprovalRequest.ID: Task<Void, Never>] = [:]

    /// Work finishing off requests away from the consume loop: carrying out
    /// an operation, publishing a response. Tracked so that ``stop()`` can
    /// let it finish before it takes the relays away.
    private var requestTasks: [UUID: Task<Void, Never>] = [:]

    /// What is left of the allowance of responses to clients without a
    /// session. See ``BunkerConfiguration/maxUnknownClientResponsesPerMinute``.
    private var unknownClientResponses: TokenBucket

    /// The answers given lately, to give again to a client that asks again.
    /// See ``BunkerConfiguration/answerRetention``.
    private var recentAnswers = RecentAnswers(capacity: 256)

    /// Re-sends of a `connect` response that has not been heard, by client.
    /// See ``BunkerConfiguration/connectAcknowledgementRepeat``.
    private var connectAcknowledgementTasks: [String: Task<Void, Never>] = [:]

    /// The pause between two sends of the same `connect` response.
    private static let connectAcknowledgementInterval: Duration = .seconds(3)

    /// The least time between two sends of the same answer, however often
    /// the client asks.
    private static let minimumAnswerRepeatInterval: TimeInterval = 2

    private let eventBroadcaster = EventBroadcaster<BunkerSignerEvent>()

    /// Signer events for the host app: approval prompts, connections, and
    /// the outcomes of requests.
    ///
    /// Each read of this property returns a new stream, and every stream
    /// receives every event from then on. A stream ends when its consumer
    /// stops reading it; that takes nothing away from the others, or from a
    /// stream read later. Events raised while nothing is reading are held and
    /// delivered to the next stream, so it is safe to start the signer first
    /// and read its events second.
    ///
    /// A consumer that starts late has still missed the prompts delivered to
    /// an earlier one. ``pendingApprovalRequests()`` returns those that are
    /// still waiting.
    public nonisolated var events: AsyncStream<BunkerSignerEvent> {
        eventBroadcaster.makeStream()
    }

    // MARK: - Initialization

    /// Creates a bunker signer.
    ///
    /// - Parameters:
    ///   - configuration: Relays and behavior knobs.
    ///   - signerKeys: Identity that encrypts/signs the NIP-46 transport.
    ///   - userKeys: Identity that signs `sign_event` payloads and performs
    ///     third-party encryption. Defaults to `signerKeys` (the common
    ///     same-key setup).
    ///   - sessionStore: Persistence for client sessions. Defaults to
    ///     in-memory (sessions lost on restart).
    ///   - pool: The relay pool to ride on. A dedicated pool is created by
    ///     default; pass your own to share connections.
    public init(
        configuration: BunkerConfiguration,
        signerKeys: any NIP46KeyProvider,
        userKeys: (any NIP46KeyProvider)? = nil,
        sessionStore: (any BunkerSessionStore)? = nil,
        pool: RelayPool = RelayPool()
    ) {
        self.configuration = configuration
        self.signerKeys = signerKeys
        self.userKeys = userKeys ?? signerKeys
        self.sessionStore = sessionStore ?? InMemoryBunkerSessionStore()
        self.pool = pool
        self.unknownClientResponses = TokenBucket(perMinute: configuration.maxUnknownClientResponsesPerMinute)
    }

    /// Test seam: run the signer over any `WalletRelayPool` conformance
    /// (e.g. an in-memory relay bus).
    init(
        configuration: BunkerConfiguration,
        signerKeys: any NIP46KeyProvider,
        userKeys: (any NIP46KeyProvider)? = nil,
        sessionStore: (any BunkerSessionStore)? = nil,
        relayPool: any WalletRelayPool
    ) {
        self.configuration = configuration
        self.signerKeys = signerKeys
        self.userKeys = userKeys ?? signerKeys
        self.sessionStore = sessionStore ?? InMemoryBunkerSessionStore()
        self.pool = relayPool
        self.unknownClientResponses = TokenBucket(perMinute: configuration.maxUnknownClientResponsesPerMinute)
    }

    deinit {
        // All state touched here is Sendable, so a nonisolated deinit may
        // read it (`isolated deinit` would need a macOS 15.4 floor).
        consumeTask?.cancel()
        for task in approvalTimeoutTasks.values {
            task.cancel()
        }
        for task in connectAcknowledgementTasks.values {
            task.cancel()
        }
        eventBroadcaster.finish()
    }

    // MARK: - Lifecycle

    /// Starts the bunker: loads stored sessions, connects to the configured
    /// relays, installs NIP-42 auth with the signer identity, and begins
    /// listening for requests.
    ///
    /// Safe to call while offline — the subscription attaches as relays come
    /// up and survives reconnects.
    public func start() async throws {
        guard lifecycle == .stopped else { return }
        guard !configuration.relays.isEmpty else {
            throw BunkerSignerError.noRelaysConfigured
        }

        // Claimed before the first suspension: a second call arriving while
        // this one is still loading returns above instead of starting a
        // second listener.
        lifecycle = .starting

        let signerPubkey: String
        do {
            signerPubkey = try await signerKeys.publicKey()
        } catch {
            lifecycle = .stopped
            throw error
        }

        if let stored = try? await sessionStore.loadSessions() {
            sessions = Dictionary(stored.map { ($0.clientPubkey, $0) }, uniquingKeysWith: { _, newest in newest })
        }

        // URIs issued before the last run ended, if the store keeps them.
        await loadStoredSecretsIfNeeded()

        await installAuthenticator()

        let relays = listeningRelays
        for relay in relays {
            do {
                try await pool.addRelay(url: relay)
            } catch {
                // Not an address, or one relay more than the pool holds.
                nip46Logger.warning("Not listening on bunker relay \(relay): \(error.localizedDescription)")
            }
        }

        // Listen first, connect second. The subscription attaches to each
        // relay as it comes up, so nothing is gained by waiting for the
        // dials — and a relay that is down takes its whole timeout to say
        // so, during which the signer would be deaf on the relays that
        // connected at once.
        lifecycle = .running
        startConsumeLoop(signerPubkey: signerPubkey)
        await pool.connectAll()

        // `stop()` may have run while the relays were being dialed. Its
        // disconnect came too early for the connections those dials have
        // made since.
        guard running else {
            await disconnectPoolIfOwn()
            return
        }

        nip46Logger.info("Bunker signer started", metadata: LogMetadata([
            "signer": signerPubkey.prefix(8).description,
            "relays": String(relays.count),
            "sessions": String(sessions.count)
        ]))
    }

    /// Stops the bunker: pending approvals are denied with an error response
    /// (so clients fail fast instead of timing out), the subscription closes,
    /// and relays disconnect.
    public func stop() async {
        guard running else { return }
        lifecycle = .stopped

        consumeTask?.cancel()
        consumeTask = nil

        for task in approvalTimeoutTasks.values {
            task.cancel()
        }
        approvalTimeoutTasks.removeAll()

        for task in connectAcknowledgementTasks.values {
            task.cancel()
        }
        connectAcknowledgementTasks.removeAll()

        // Answer before tearing the relays down.
        let pending = pendingApprovals
        pendingApprovals.removeAll()
        for approval in pending.values {
            await sendResponse(
                .failure(id: approval.request.clientRequestID, error: "signer stopped"),
                to: approval.request.clientPubkey,
                scheme: approval.scheme
            )
        }

        // And let the answers already on their way get out.
        for task in requestTasks.values {
            await task.value
        }

        if let requestSubscriptionID {
            await pool.closeSubscription(id: requestSubscriptionID)
            self.requestSubscriptionID = nil
        }

        await disconnectPoolIfOwn()

        // Results of signing and decrypting are not kept past the run they
        // were made in.
        recentAnswers.removeAll()
        nip46Logger.info("Bunker signer stopped")
    }

    // MARK: - Connection URIs

    /// Issues a `bunker://` URI containing a fresh single-use secret.
    ///
    /// Display it as a QR code / copyable string. The embedded secret
    /// authorizes exactly one successful `connect`; further attempts reusing
    /// it are ignored per spec. Call again for each new client you want to
    /// let in.
    ///
    /// The secret runs out after ``BunkerConfiguration/issuedSecretLifetime``
    /// whether or not it was used. It outlives this process only if the
    /// session store keeps issued secrets
    /// (``BunkerSessionStore/saveIssuedSecrets(_:)``).
    public func makeBunkerURI() async throws -> String {
        let signerPubkey = try await signerKeys.publicKey()
        // Before anything is written: what the store holds from the last
        // run is added to, not replaced.
        await loadStoredSecretsIfNeeded()
        let secret = Self.generateSecret()
        let lifetime = configuration.issuedSecretLifetime
        let now = Date()
        issuedSecrets[secret] = BunkerIssuedSecret(
            secret: secret,
            issuedAt: now,
            expiresAt: lifetime > 0 ? now.addingTimeInterval(lifetime) : nil
        )
        discardExpiredSecrets()
        await persistIssuedSecrets()

        var components = URLComponents()
        components.scheme = "bunker"
        components.host = signerPubkey
        components.queryItems = configuration.relays.map { URLQueryItem(name: "relay", value: $0) }
            + [URLQueryItem(name: "secret", value: secret)]

        guard let uri = components.string else {
            throw BunkerSignerError.serializationFailed
        }
        return uri
    }

    /// Revokes every issued-but-unused bunker URI secret.
    public func revokeIssuedSecrets() async {
        // Those of an earlier run are revoked with the rest, not read back
        // in afterwards.
        await loadStoredSecretsIfNeeded()
        issuedSecrets.removeAll()
        await persistIssuedSecrets()
    }

    /// How many issued `bunker://` URIs are still waiting to be used.
    public func outstandingBunkerURICount() -> Int {
        discardExpiredSecrets()
        return issuedSecrets.count
    }

    /// Drops the secrets whose time is up, and the oldest of those left if
    /// there are more than ``maxIssuedSecrets``.
    private func discardExpiredSecrets() {
        let now = Date()
        issuedSecrets = issuedSecrets.filter { !$0.value.isExpired(at: now) }

        let excess = issuedSecrets.count - Self.maxIssuedSecrets
        guard excess > 0 else { return }
        let oldest = issuedSecrets.values
            .sorted { $0.issuedAt < $1.issuedAt }
            .prefix(excess)
        for secret in oldest {
            issuedSecrets[secret.secret] = nil
        }
    }

    /// Reads the secrets the store kept from an earlier run, once, and puts
    /// them next to those issued since.
    private func loadStoredSecretsIfNeeded() async {
        if let storedSecretsLoad {
            await storedSecretsLoad.value
            return
        }

        let load = Task { await self.readStoredSecrets() }
        storedSecretsLoad = load
        await load.value
    }

    private func readStoredSecrets() async {
        guard let stored = try? await sessionStore.loadIssuedSecrets() else { return }
        for secret in stored where issuedSecrets[secret.secret] == nil {
            issuedSecrets[secret.secret] = secret
        }
        discardExpiredSecrets()
    }

    private func persistIssuedSecrets() async {
        do {
            try await sessionStore.saveIssuedSecrets(Array(issuedSecrets.values))
        } catch {
            nip46Logger.error("Failed to persist issued bunker secrets", error: error)
        }
    }

    /// Connects to a client that presented a `nostrconnect://` URI (the
    /// client-initiated flow: the user scanned/pasted the client's QR code
    /// into the bunker app).
    ///
    /// Calling this IS the user's consent: the URI's requested permissions
    /// are granted to the session. Present the URI's metadata (name, url,
    /// perms) in your UI and only call this after the user confirms.
    ///
    /// - Returns: The established session.
    /// - Throws: ``BunkerSignerError/clientUnreachable`` if none of the
    ///   relays the client listens on could be connected to, and
    ///   ``BunkerSignerError/publishFailed`` if the connect response could
    ///   not be delivered to one. Either way no session is left behind: the
    ///   client never heard the answer, so on its side there is no
    ///   connection.
    @discardableResult
    public func connect(toClient uriString: String) async throws -> BunkerClientSession {
        guard running else { throw BunkerSignerError.notRunning }
        guard let uri = NIP46.NostrConnectURI(from: uriString) else {
            throw BunkerSignerError.invalidNostrConnectURI
        }

        // Listen where the client listens.
        for relay in uri.relays {
            do {
                try await pool.addRelay(url: relay)
            } catch {
                nip46Logger.warning("Not listening on nostrconnect relay \(relay): \(error.localizedDescription)")
            }
        }
        await pool.connectAll()

        // The client hears nothing that is not sent to one of its own relays.
        guard await !pool.connectedRelayURLs.isDisjoint(with: uri.relays) else {
            releaseRelays(uri.relays)
            throw BunkerSignerError.clientUnreachable
        }

        let permissions = uri.permissions.map { NIP46.parsePermissions($0).map { $0.toString() } } ?? []
        let metadata = NIP46.ClientMetadata(name: uri.name, url: uri.url, image: uri.image).fitForDisplay
        var session = BunkerClientSession(
            clientPubkey: uri.clientPubkey,
            grantedPermissions: permissions,
            requestedPermissions: permissions,
            name: metadata.name,
            url: metadata.url,
            image: metadata.image,
            // Kept with the session, so the next `start()` listens here too.
            relays: uri.relays.uniqued()
        )
        let previous = sessions[uri.clientPubkey]
        if let previous {
            session.grantedPermissions = Array(Set(previous.grantedPermissions + permissions))
        }

        // In place before the response goes out: the client's first request
        // can come straight back, and has to find a session.
        sessions[uri.clientPubkey] = session
        await persistSessions()

        // Spec: the signer sends a `connect` *response* whose result is the
        // URI secret; the client validates the echo. There is no request, so
        // the response id is fresh.
        let acknowledgement = NIP46.Response.success(id: UUID().uuidString, result: uri.secret)
        let delivered = await sendResponse(acknowledgement, to: uri.clientPubkey, scheme: .nip44)
        guard delivered else {
            sessions[uri.clientPubkey] = previous
            await persistSessions()
            releaseRelays(uri.relays)
            throw BunkerSignerError.publishFailed
        }

        // A relay took it. Whether the client was listening is another
        // matter, and it cannot ask: the response goes out again until the
        // client makes itself heard.
        repeatConnectAcknowledgement(acknowledgement, to: uri.clientPubkey)

        emit(.clientConnected(session))
        return session
    }

    // MARK: - Approval Decisions

    /// Approves a pending request: the operation is performed and its
    /// response published to the client.
    ///
    /// - Parameter requestID: The ``BunkerApprovalRequest/id`` of the request.
    /// - Throws: ``BunkerSignerError/unknownRequest(_:)`` if the id is not
    ///   pending (already decided, timed out, or never existed). Operation
    ///   failures are reported to the client and surfaced via ``events``,
    ///   not thrown.
    public func approve(requestID: String) async throws {
        guard let pending = pendingApprovals.removeValue(forKey: requestID) else {
            throw BunkerSignerError.unknownRequest(requestID)
        }
        cancelApprovalTimeout(for: requestID)
        await perform(pending.request, scheme: pending.scheme)
    }

    /// Denies a pending request; the client receives an error response.
    /// Unknown ids are ignored (the request may have just timed out).
    ///
    /// - Parameter requestID: The ``BunkerApprovalRequest/id`` of the request.
    public func deny(requestID: String) async {
        guard let pending = pendingApprovals.removeValue(forKey: requestID) else { return }
        cancelApprovalTimeout(for: requestID)
        await sendResponse(
            .failure(id: pending.request.clientRequestID, error: "user rejected the request"),
            to: pending.request.clientPubkey,
            scheme: pending.scheme
        )
        emit(.requestDenied(requestID: requestID, clientPubkey: pending.request.clientPubkey))
    }

    /// The requests still waiting for a decision, oldest first.
    ///
    /// Each was announced once, through ``events``, to whoever was reading at
    /// the time. An app that begins reading later — a rebuilt screen, a
    /// replaced consumer — asks here for what it missed, so those prompts are
    /// shown instead of running out their timeout unseen.
    public func pendingApprovalRequests() -> [BunkerApprovalRequest] {
        pendingApprovals.values
            .map(\.request)
            .sorted { $0.receivedAt < $1.receivedAt }
    }

    // MARK: - Session Management

    /// All connected client sessions, most recently active first.
    public func activeSessions() -> [BunkerClientSession] {
        sessions.values.sorted { $0.lastActivityAt > $1.lastActivityAt }
    }

    /// Replaces the granted permissions for a client.
    public func setGrantedPermissions(_ permissions: [String], forClient clientPubkey: String) async {
        guard var session = sessions[clientPubkey] else { return }
        session.grantedPermissions = permissions
        sessions[clientPubkey] = session
        await persistSessions()
    }

    /// Removes a client session. The client's future requests are refused
    /// until it connects again, and those of its requests still waiting for
    /// a decision are refused now.
    ///
    /// Relays the signer was listening on for this client alone are let go
    /// of, unless the pool is shared
    /// (``BunkerConfiguration/sharesRelayPool``).
    public func revokeSession(clientPubkey: String) async {
        guard let session = sessions.removeValue(forKey: clientPubkey) else { return }
        await persistSessions()
        forgetAnswers(givenTo: clientPubkey)
        cancelPendingApprovals(ofClient: clientPubkey, answering: "unauthorized")
        releaseRelays(session.relays)
    }

    /// Takes out of the pool the relays among `candidates` that neither the
    /// configuration nor a session names any more.
    ///
    /// A pool holds only so many relays, and every `nostrconnect://` client
    /// brings its own: left in after their sessions ended, they would use up
    /// the room for the next client's. They go once the responses now on
    /// their way have left — a refusal still has to reach the client through
    /// them. A pool the app shares is left alone.
    private func releaseRelays(_ candidates: [String]) {
        guard !configuration.sharesRelayPool, !candidates.isEmpty else { return }

        let outgoing = Array(requestTasks.values)
        finishOutsideConsumeLoop {
            for task in outgoing {
                await task.value
            }
            await self.removeUnlistenedRelays(among: candidates)
        }
    }

    private func removeUnlistenedRelays(among candidates: [String]) async {
        // Looked up now, not when the release was asked for: a client that
        // connected in the meantime keeps the relays it named.
        let listening = Set(listeningRelays)
        for relay in Set(candidates).subtracting(listening) {
            await pool.removeRelay(url: relay)
        }
    }

    /// Disconnects the pool's relays, unless the pool is not the signer's
    /// alone.
    private func disconnectPoolIfOwn() async {
        guard !configuration.sharesRelayPool else { return }
        await pool.disconnectAll()
    }

    /// Drops what is kept for a client whose session is over: the answers it
    /// could have had again, and a `connect` response still being re-sent.
    private func forgetAnswers(givenTo clientPubkey: String) {
        recentAnswers.removeAll(givenTo: clientPubkey)
        connectAcknowledgementTasks.removeValue(forKey: clientPubkey)?.cancel()
    }

    /// Withdraws every request of `clientPubkey` that is waiting for the
    /// user's decision, once the session they were made under is gone. A
    /// prompt left standing could still be approved, and would then be
    /// carried out for a client that is no longer connected.
    ///
    /// - Parameter error: What to tell the client about each one, or `nil`
    ///   to tell it nothing — it ended the session itself and is not
    ///   waiting for an answer.
    private func cancelPendingApprovals(ofClient clientPubkey: String, answering error: String?) {
        for (id, pending) in pendingApprovals where pending.request.clientPubkey == clientPubkey {
            pendingApprovals[id] = nil
            cancelApprovalTimeout(for: id)
            if let error {
                respond(
                    .failure(id: pending.request.clientRequestID, error: error),
                    to: clientPubkey,
                    scheme: pending.scheme
                )
            }
            emit(.requestDenied(requestID: id, clientPubkey: clientPubkey))
        }
    }

    // MARK: - Consume Loop

    private func startConsumeLoop(signerPubkey: String) {
        // The weak-self dance is deliberate: holding the actor strongly
        // across the for-await would keep it alive (and un-deinit-able)
        // forever. Strong references are scoped to single suspension points,
        // so dropping the last external reference deallocates the signer and
        // `isolated deinit` cancels this task, ending the iteration.
        consumeTask = Task { [weak self, maxEventAge = configuration.maxEventAge] in
            while true {
                let stream: AsyncStream<NostrEvent>?
                if let self {
                    guard await self.running else { return }
                    stream = await self.openRequestStream(signerPubkey: signerPubkey, maxEventAge: maxEventAge)
                } else {
                    return
                }

                if let stream {
                    for await event in stream {
                        guard let self else { return }
                        guard await self.running else { return }
                        await self.handleIncoming(event)
                    }
                    // The stream ended normally (subscription closed under a
                    // pool teardown). Re-establish almost immediately — every
                    // tick of delay here is a window where client requests
                    // vanish. The tiny sleep only guards against a hot loop
                    // on a pathological pool.
                    guard let self, await self.running else { return }
                    try? await Task.sleep(for: .milliseconds(100))
                } else {
                    // The subscribe itself failed; back off before retrying.
                    guard let self, await self.running else { return }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    private func openRequestStream(signerPubkey: String, maxEventAge: TimeInterval) async -> AsyncStream<NostrEvent>? {
        do {
            let filter = Filter(
                kinds: [EventKind.remoteSigningRequest.rawValue],
                since: Date().addingTimeInterval(-maxEventAge),
                p: [signerPubkey]
            )
            let subscriptionID = "nip46-" + String(signerPubkey.prefix(12))
            let subscription = try await pool.walletSubscribe(filters: [filter], id: subscriptionID)
            requestSubscriptionID = subscription.id
            return subscription.events
        } catch {
            nip46Logger.warning("Bunker request subscription failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Request Pipeline

    private func handleIncoming(_ event: NostrEvent) async {
        // 1. Right kind, addressed to us (filter should guarantee both, but
        //    relays are not to be trusted on either).
        guard event.kind == EventKind.remoteSigningRequest.rawValue else { return }

        // 2. Authentic: reject forged envelopes before any crypto.
        guard (try? KeyPair.verifyEvent(event)) == true else { return }

        // 3. Fresh: stale events are relay backlog or replays. A client
        //    whose clock is off lands here too, and from its side looks like
        //    a signer that never answers — hence the log line.
        let age = Date().timeIntervalSince1970 - Double(event.createdAt)
        guard age < configuration.maxEventAge, age > -configuration.maxClockSkew else {
            nip46Logger.info("Dropping a request from \(event.pubkey.prefix(8)) dated \(Int(age))s ago, outside the accepted window")
            return
        }

        // 4. Not a duplicate delivery.
        guard processedEventIDs.insert(event.id) else { return }

        // 5. Decrypt with the signer identity, honoring the request's scheme.
        let scheme = NIP46EncryptionScheme.detect(fromCiphertext: event.content)
        if scheme == .nip04 && !configuration.allowNIP04Requests { return }

        let clientPubkey = event.pubkey
        let plaintext: String
        do {
            switch scheme {
            case .nip44:
                plaintext = try await signerKeys.nip44Decrypt(ciphertext: event.content, peerPublicKey: clientPubkey)
            case .nip04:
                plaintext = try await signerKeys.nip04Decrypt(ciphertext: event.content, peerPublicKey: clientPubkey)
            }
        } catch {
            // An envelope we can't read: encrypted to someone else, or noise.
            return
        }

        // The signer may have been stopped while the key service was at work.
        guard running else { return }

        // 6. Decode the JSON-RPC request. No id → nothing to respond to.
        guard let data = plaintext.data(using: .utf8),
              let request = try? JSONDecoder().decode(NIP46.Request.self, from: data) else {
            nip46Logger.warning("Undecodable NIP-46 request from \(clientPubkey.prefix(8))")
            return
        }

        // The client is talking: whatever it was sent has arrived.
        connectAcknowledgementTasks.removeValue(forKey: clientPubkey)?.cancel()

        // 7. Request-id replay protection (bounded window), scoped to the
        //    client: independent clients may legitimately reuse short ids.
        //    A request is never carried out twice. One that was already
        //    answered is answered again with what was said the first time —
        //    a client repeats a request when it did not hear the answer.
        //    One still waiting for the user's decision gets nothing here:
        //    the decision will answer it.
        let requestKey = RecentAnswers.key(client: clientPubkey, requestID: request.id)
        guard processedRequestIDs.insert(requestKey) else {
            repeatAnswer(to: requestKey, of: clientPubkey)
            return
        }

        touchSession(clientPubkey, scheme: scheme)

        guard let method = NIP46.Method(rawValue: request.method) else {
            respond(
                .failure(id: request.id, error: "unsupported method: \(request.method)"),
                to: clientPubkey,
                scheme: scheme
            )
            return
        }

        switch method {
        case .connect:
            await handleConnect(request, from: clientPubkey, scheme: scheme)
        case .getPublicKey:
            await handleGetPublicKey(request, from: clientPubkey, scheme: scheme)
        case .ping:
            respond(.success(id: request.id, result: "pong"), to: clientPubkey, scheme: scheme)
        case .switchRelays:
            handleSwitchRelays(request, from: clientPubkey, scheme: scheme)
        case .logout:
            await handleLogout(request, from: clientPubkey, scheme: scheme)
        case .signEvent, .nip04Encrypt, .nip04Decrypt, .nip44Encrypt, .nip44Decrypt:
            handleOperation(request, method: method, from: clientPubkey, scheme: scheme)
        }
    }

    // MARK: - Method Handlers

    private func handleConnect(_ request: NIP46.Request, from clientPubkey: String, scheme: NIP46EncryptionScheme) async {
        let secret: String? = request.params.count > 1 && !request.params[1].isEmpty ? request.params[1] : nil

        let isKnownClient = sessions[clientPubkey] != nil

        // Spec: attempts to establish a NEW connection with an already-consumed
        // secret are ignored — no response at all. A client that already holds
        // a session is reconnecting, not connecting: clients routinely re-send
        // `connect` with the bunker URI's stored secret on every launch, and
        // going silent on them would strand every pairing after its first use.
        if let secret, consumedSecrets.contains(secret), !isKnownClient {
            nip46Logger.info("Ignoring connect reusing a consumed secret from unknown client \(clientPubkey.prefix(8))")
            return
        }

        // A secret whose time is up is no secret any more.
        discardExpiredSecrets()
        let hasValidSecret = secret.map { issuedSecrets[$0] != nil } ?? false

        let accepted: Bool
        switch configuration.connectPolicy {
        case .acceptAny:
            accepted = true
        case .secretOnly:
            accepted = hasValidSecret
        case .secretOrKnownClient:
            accepted = hasValidSecret || isKnownClient
        }

        guard accepted else {
            respond(.failure(id: request.id, error: "unauthorized"), to: clientPubkey, scheme: scheme)
            return
        }

        if let secret, hasValidSecret {
            issuedSecrets[secret] = nil
            consumedSecrets.insert(secret)
            await persistIssuedSecrets()
        }

        let requested: [String] = request.params.count > 2
            ? NIP46.parsePermissions(request.params[2]).map { $0.toString() }
            : []

        // What the client says about itself. A `bunker://` URI names no
        // client, so this is all there is to label the connection with —
        // and a label is all it is.
        let metadata = request.params.count > 3
            ? NIP46.ClientMetadata(connectParameter: request.params[3])?.fitForDisplay
            : nil

        if var existing = sessions[clientPubkey] {
            existing.lastActivityAt = Date()
            existing.preferredScheme = scheme
            if !requested.isEmpty {
                existing.requestedPermissions = requested
            }
            existing.name = metadata?.name ?? existing.name
            existing.url = metadata?.url ?? existing.url
            existing.image = metadata?.image ?? existing.image
            sessions[clientPubkey] = existing
            await persistSessions()
            emit(.clientReconnected(existing))
        } else {
            // Requested permissions are recorded, NOT granted — a client
            // cannot grant itself anything. The user grants via
            // `setGrantedPermissions` (or per-request approval).
            let session = BunkerClientSession(
                clientPubkey: clientPubkey,
                grantedPermissions: [],
                requestedPermissions: requested,
                name: metadata?.name,
                url: metadata?.url,
                image: metadata?.image,
                preferredScheme: scheme
            )
            sessions[clientPubkey] = session
            await persistSessions()
            emit(.clientConnected(session))
        }

        respond(.success(id: request.id, result: "ack"), to: clientPubkey, scheme: scheme)
    }

    private func handleGetPublicKey(_ request: NIP46.Request, from clientPubkey: String, scheme: NIP46EncryptionScheme) async {
        if configuration.requireSessionForPublicKey && sessions[clientPubkey] == nil {
            respond(.failure(id: request.id, error: "unauthorized"), to: clientPubkey, scheme: scheme)
            return
        }

        do {
            let userPubkey = try await userKeys.publicKey()
            respond(.success(id: request.id, result: userPubkey), to: clientPubkey, scheme: scheme)
        } catch {
            respond(.failure(id: request.id, error: "internal error"), to: clientPubkey, scheme: scheme)
        }
    }

    /// Tells a client which relays to use from now on.
    ///
    /// The answer is always the signer's own relays. They are where it wants
    /// every client to be: a client that connected with `nostrconnect://`
    /// chose relays the signer never picked, and one paired through an old
    /// `bunker://` URI may still be using relays the signer has since moved
    /// away from. A client already on them changes nothing.
    private func handleSwitchRelays(_ request: NIP46.Request, from clientPubkey: String, scheme: NIP46EncryptionScheme) {
        guard sessions[clientPubkey] != nil else {
            respond(.failure(id: request.id, error: "unauthorized"), to: clientPubkey, scheme: scheme)
            return
        }

        guard let relays = try? NIP46.switchRelaysResult(configuration.relays) else {
            respond(.failure(id: request.id, error: "internal error"), to: clientPubkey, scheme: scheme)
            return
        }
        respond(.success(id: request.id, result: relays), to: clientPubkey, scheme: scheme)
    }

    /// Ends a client's session at its own request.
    private func handleLogout(_ request: NIP46.Request, from clientPubkey: String, scheme: NIP46EncryptionScheme) async {
        guard let session = sessions[clientPubkey] else {
            respond(.failure(id: request.id, error: "unauthorized"), to: clientPubkey, scheme: scheme)
            return
        }

        // Acknowledged before the session goes, as the spec asks — and while
        // the client is still one the signer answers without counting.
        respond(.success(id: request.id, result: "ack"), to: clientPubkey, scheme: scheme)

        sessions[clientPubkey] = nil
        await persistSessions()
        forgetAnswers(givenTo: clientPubkey)
        cancelPendingApprovals(ofClient: clientPubkey, answering: nil)
        releaseRelays(session.relays)
        emit(.clientLoggedOut(session))
    }

    private func handleOperation(_ request: NIP46.Request, method: NIP46.Method, from clientPubkey: String, scheme: NIP46EncryptionScheme) {
        guard let session = sessions[clientPubkey] else {
            respond(.failure(id: request.id, error: "unauthorized"), to: clientPubkey, scheme: scheme)
            return
        }

        // Validate parameters STRICTLY before anything touches user keys —
        // a signer that fills in defaults for malformed requests can be
        // tricked into signing something the user never saw.
        var unsignedEvent: NIP46.UnsignedEvent?
        if method == .signEvent {
            guard let json = request.params.first,
                  let data = json.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(NIP46.UnsignedEvent.self, from: data) else {
                respond(
                    .failure(id: request.id, error: "invalid sign_event params: expected {kind, content, tags, created_at}"),
                    to: clientPubkey,
                    scheme: scheme
                )
                return
            }
            unsignedEvent = decoded
        } else {
            guard request.params.count >= 2, Validation.isValidPublicKey(request.params[0]) else {
                respond(
                    .failure(id: request.id, error: "invalid params: expected [pubkey, payload]"),
                    to: clientPubkey,
                    scheme: scheme
                )
                return
            }
        }

        let approval = BunkerApprovalRequest(
            id: UUID().uuidString,
            clientRequestID: request.id,
            clientPubkey: clientPubkey,
            clientName: session.name,
            method: method,
            params: request.params,
            receivedAt: Date(),
            unsignedEvent: unsignedEvent
        )

        if configuration.autoApproveGrantedPermissions,
           session.hasPermission(for: method, eventKind: unsignedEvent?.kind) {
            // Off the consume loop for the same reason responses are: signing
            // goes through the app's key service, which may take its time.
            finishOutsideConsumeLoop {
                await self.perform(approval, scheme: scheme)
            }
            return
        }

        // One client gets only so many prompts on screen at a time.
        let waiting = pendingApprovals.values.count { $0.request.clientPubkey == clientPubkey }
        guard waiting < configuration.maxPendingApprovalsPerClient else {
            respond(
                .failure(id: request.id, error: "too many requests awaiting approval"),
                to: clientPubkey,
                scheme: scheme
            )
            return
        }

        pendingApprovals[approval.id] = PendingApproval(request: approval, scheme: scheme)
        startApprovalTimeout(for: approval.id)
        emit(.approvalRequired(approval))
    }

    // MARK: - Operation Execution

    private func perform(_ request: BunkerApprovalRequest, scheme: NIP46EncryptionScheme) async {
        do {
            let result: String
            switch request.method {
            case .signEvent:
                result = try await performSignEvent(request)
            case .nip04Encrypt, .nip04Decrypt, .nip44Encrypt, .nip44Decrypt:
                guard request.params.count >= 2 else {
                    throw BunkerSignerError.unknownRequest(request.id)
                }
                let peer = request.params[0]
                let payload = request.params[1]
                switch request.method {
                case .nip04Encrypt:
                    result = try await userKeys.nip04Encrypt(plaintext: payload, peerPublicKey: peer)
                case .nip04Decrypt:
                    result = try await userKeys.nip04Decrypt(ciphertext: payload, peerPublicKey: peer)
                case .nip44Encrypt:
                    result = try await userKeys.nip44Encrypt(plaintext: payload, peerPublicKey: peer)
                default:
                    result = try await userKeys.nip44Decrypt(ciphertext: payload, peerPublicKey: peer)
                }
            case .connect, .getPublicKey, .ping, .switchRelays, .logout:
                // Never queued for approval; unreachable by construction.
                throw BunkerSignerError.unknownRequest(request.id)
            }

            touchSession(request.clientPubkey, scheme: scheme)
            await sendResponse(.success(id: request.clientRequestID, result: result), to: request.clientPubkey, scheme: scheme)
            emit(.requestCompleted(requestID: request.id, clientPubkey: request.clientPubkey, method: request.method))
        } catch {
            await sendResponse(.failure(id: request.clientRequestID, error: "operation failed"), to: request.clientPubkey, scheme: scheme)
            emit(.requestFailed(requestID: request.id, clientPubkey: request.clientPubkey, reason: error.localizedDescription))
        }
    }

    private func performSignEvent(_ request: BunkerApprovalRequest) async throws -> String {
        guard let unsigned = request.unsignedEvent else {
            throw BunkerSignerError.unknownRequest(request.id)
        }

        let userPubkey = try await userKeys.publicKey()
        let event = NostrEvent(
            pubkey: userPubkey,
            createdAt: Date(timeIntervalSince1970: TimeInterval(unsigned.created_at)),
            kind: unsigned.kind,
            tags: unsigned.tags,
            content: unsigned.content
        )
        let signed = try await userKeys.signEvent(event)

        let data = try JSONEncoder().encode(signed)
        guard let json = String(data: data, encoding: .utf8) else {
            throw BunkerSignerError.serializationFailed
        }
        return json
    }

    // MARK: - Responses

    /// Sends a response without making the caller wait for it to be
    /// published.
    ///
    /// The consume loop answers through this. Requests are taken one at a
    /// time, in order, so that a client's `connect` is settled before its
    /// next request is looked at — which also means that anything the loop
    /// waits on holds up every client behind it. Publishing is such a wait:
    /// a relay may take seconds to acknowledge, or need retrying.
    ///
    /// A client without a session is answered only as often as
    /// ``BunkerConfiguration/maxUnknownClientResponsesPerMinute`` allows.
    private func respond(_ response: NIP46.Response, to clientPubkey: String, scheme: NIP46EncryptionScheme) {
        if sessions[clientPubkey] == nil, !unknownClientResponses.consume() {
            return
        }

        finishOutsideConsumeLoop {
            await self.sendResponse(response, to: clientPubkey, scheme: scheme)
        }
    }

    /// Runs `work` in a task of its own, kept track of until it finishes.
    private func finishOutsideConsumeLoop(_ work: @escaping @Sendable () async -> Void) {
        let id = UUID()
        requestTasks[id] = Task {
            await work()
            requestTasks[id] = nil
        }
    }

    /// Encrypts, signs and publishes a response, retrying the publish.
    ///
    /// - Returns: Whether a relay took it. When none did, the failure has
    ///   already been reported through ``events``.
    @discardableResult
    private func sendResponse(
        _ response: NIP46.Response,
        to clientPubkey: String,
        scheme: NIP46EncryptionScheme,
        reportingFailure: Bool = true
    ) async -> Bool {
        // Kept whether or not this send gets through: the send that fails is
        // the one the client will ask about.
        if configuration.answerRetention > 0 {
            recentAnswers.record(response, scheme: scheme, for: clientPubkey)
        }

        do {
            let data = try JSONEncoder().encode(response)
            guard let json = String(data: data, encoding: .utf8) else {
                throw BunkerSignerError.serializationFailed
            }

            let ciphertext: String
            switch scheme {
            case .nip44:
                ciphertext = try await signerKeys.nip44Encrypt(plaintext: json, peerPublicKey: clientPubkey)
            case .nip04:
                ciphertext = try await signerKeys.nip04Encrypt(plaintext: json, peerPublicKey: clientPubkey)
            }

            let signerPubkey = try await signerKeys.publicKey()
            let unsigned = NostrEvent(
                pubkey: signerPubkey,
                createdAt: Date(),
                kind: EventKind.remoteSigningRequest.rawValue,
                tags: [["p", clientPubkey]],
                content: ciphertext
            )
            let event = try await signerKeys.signEvent(unsigned)

            try await publishWithRetry(event)
            return true
        } catch {
            guard reportingFailure else { return false }
            nip46Logger.error("Failed to send NIP-46 response", error: error)
            emit(.responsePublishFailed(requestID: response.id, clientPubkey: clientPubkey))
            return false
        }
    }

    /// Gives a client the answer it was already given, if that answer is
    /// still kept and was not sent a moment ago.
    private func repeatAnswer(to requestKey: String, of clientPubkey: String) {
        guard let answer = recentAnswers.answerToRepeat(
            for: requestKey,
            retention: configuration.answerRetention,
            minimumInterval: Self.minimumAnswerRepeatInterval
        ) else { return }

        nip46Logger.debug("Repeating an answer to \(clientPubkey.prefix(8))")
        respond(answer.response, to: clientPubkey, scheme: answer.scheme)
    }

    /// Goes on sending a `connect` response until the client is heard from
    /// or ``BunkerConfiguration/connectAcknowledgementRepeat`` has passed.
    ///
    /// Each send is a new event around the same response. A client that
    /// received an earlier one recognises the id and ignores the rest.
    private func repeatConnectAcknowledgement(_ acknowledgement: NIP46.Response, to clientPubkey: String) {
        connectAcknowledgementTasks.removeValue(forKey: clientPubkey)?.cancel()

        let duration = configuration.connectAcknowledgementRepeat
        guard duration > 0 else { return }

        connectAcknowledgementTasks[clientPubkey] = Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(duration)
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: Self.connectAcknowledgementInterval)
                guard !Task.isCancelled, let self, await self.running else { return }
                await self.sendResponse(acknowledgement, to: clientPubkey, scheme: .nip44, reportingFailure: false)
            }
        }
    }

    private func publishWithRetry(_ event: NostrEvent) async throws {
        let attempts = max(1, configuration.responsePublishAttempts)
        for attempt in 1...attempts {
            // One relay taking the response is enough for it to reach the
            // client; waiting on the others would only delay the next step.
            let results = await pool.publish(event, until: .firstAcceptance)
            if results.contains(where: { $0.success }) { return }
            if attempt < attempts {
                try? await Task.sleep(for: .seconds(Double(attempt)))
            }
        }
        throw BunkerSignerError.publishFailed
    }

    // MARK: - Approval Timeouts

    private func startApprovalTimeout(for requestID: String) {
        approvalTimeoutTasks[requestID] = Task { [weak self, timeout = configuration.approvalTimeout] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.timeoutApproval(requestID)
        }
    }

    private func cancelApprovalTimeout(for requestID: String) {
        approvalTimeoutTasks.removeValue(forKey: requestID)?.cancel()
    }

    private func timeoutApproval(_ requestID: String) async {
        approvalTimeoutTasks.removeValue(forKey: requestID)
        guard let pending = pendingApprovals.removeValue(forKey: requestID) else { return }
        await sendResponse(
            .failure(id: pending.request.clientRequestID, error: "request timed out"),
            to: pending.request.clientPubkey,
            scheme: pending.scheme
        )
        emit(.requestTimedOut(pending.request))
    }

    // MARK: - Helpers

    /// Everywhere the signer has to listen: its own relays, and the ones
    /// each connected client named for itself. A `nostrconnect://` client
    /// publishes its requests to its own relays, and goes on doing so after
    /// the signer has restarted.
    private var listeningRelays: [String] {
        (configuration.relays + sessions.values.flatMap(\.relays)).uniqued()
    }

    private func touchSession(_ clientPubkey: String, scheme: NIP46EncryptionScheme) {
        guard var session = sessions[clientPubkey] else { return }
        session.lastActivityAt = Date()
        session.preferredScheme = scheme
        sessions[clientPubkey] = session
    }

    private func persistSessions() async {
        do {
            try await sessionStore.saveSessions(Array(sessions.values))
        } catch {
            nip46Logger.error("Failed to persist bunker sessions", error: error)
        }
    }

    /// Answers relay AUTH challenges with the signer identity. Several
    /// NIP-46 relays gate kind-24133 REQs behind NIP-42.
    private func installAuthenticator() async {
        let signerKeys = self.signerKeys
        await pool.setAuthenticator { challenge in
            let unsigned = NostrEvent(
                pubkey: try await signerKeys.publicKey(),
                kind: EventKind.clientAuthentication.rawValue,
                tags: [
                    ["relay", challenge.relayURL],
                    ["challenge", challenge.challenge]
                ],
                content: ""
            )
            let signed = try await signerKeys.signEvent(unsigned)
            guard let response = AuthResponse(event: signed, challenge: challenge) else {
                throw AuthenticationError.signingFailed
            }
            return response
        }
    }

    private func emit(_ event: BunkerSignerEvent) {
        eventBroadcaster.send(event)
    }

    private static func generateSecret() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16)
            .map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }
            .joined()
    }
}

private extension NIP46.ClientMetadata {
    /// The metadata cut down to what is fit to put in front of the user:
    /// each field trimmed, empty ones dropped, and any that is longer than a
    /// label or a URL has reason to be left out altogether. The client wrote
    /// all of it, and nothing checks any of it.
    var fitForDisplay: NIP46.ClientMetadata {
        func field(_ value: String?, atMost limit: Int) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty, trimmed.count <= limit else { return nil }
            return trimmed
        }

        return NIP46.ClientMetadata(
            name: field(name, atMost: 100),
            url: field(url, atMost: 2_048),
            image: field(image, atMost: 2_048)
        )
    }
}

private extension Sequence where Element: Hashable {
    /// The elements with repeats removed, each kept where it first appears.
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

// MARK: - Recent Answers

/// The responses a signer sent lately, kept so that a client that did not
/// hear one can be given it again.
///
/// Bounded in number and in time: what is in here are results of signing and
/// decrypting, and none of it should outlive its use.
private struct RecentAnswers {
    struct Answer {
        let response: NIP46.Response
        let scheme: NIP46EncryptionScheme
        /// When the answer was first given.
        let answeredAt: Date
        /// When it was last sent.
        var lastSentAt: Date
    }

    private let capacity: Int
    private var answers: [String: Answer] = [:]
    /// Keys in the order they were first recorded, oldest first.
    private var order: [String] = []

    init(capacity: Int) {
        self.capacity = capacity
    }

    /// A request id means something only together with the client that
    /// chose it.
    static func key(client clientPubkey: String, requestID: String) -> String {
        "\(clientPubkey):\(requestID)"
    }

    /// Notes that `response` is being sent to `clientPubkey` now.
    mutating func record(_ response: NIP46.Response, scheme: NIP46EncryptionScheme, for clientPubkey: String, now: Date = Date()) {
        let key = Self.key(client: clientPubkey, requestID: response.id)
        if let known = answers[key] {
            answers[key] = Answer(response: response, scheme: scheme, answeredAt: known.answeredAt, lastSentAt: now)
            return
        }

        answers[key] = Answer(response: response, scheme: scheme, answeredAt: now, lastSentAt: now)
        order.append(key)
        while order.count > capacity {
            answers[order.removeFirst()] = nil
        }
    }

    /// The answer to send again for `key`, if there is one, it is not older
    /// than `retention`, and it was not sent within the last
    /// `minimumInterval` seconds.
    mutating func answerToRepeat(for key: String, retention: TimeInterval, minimumInterval: TimeInterval, now: Date = Date()) -> Answer? {
        guard let answer = answers[key] else { return nil }
        guard now.timeIntervalSince(answer.answeredAt) <= retention else {
            remove(key)
            return nil
        }
        guard now.timeIntervalSince(answer.lastSentAt) >= minimumInterval else { return nil }
        
        // Counted as sent from this moment: the send itself happens a little
        // later, and a second repeat arriving in between is not another
        // reason to send.
        answers[key]?.lastSentAt = now
        return answer
    }

    mutating func removeAll(givenTo clientPubkey: String) {
        let prefix = clientPubkey + ":"
        for key in order where key.hasPrefix(prefix) {
            answers[key] = nil
        }
        order.removeAll { $0.hasPrefix(prefix) }
    }

    mutating func removeAll() {
        answers.removeAll()
        order.removeAll()
    }

    private mutating func remove(_ key: String) {
        answers[key] = nil
        order.removeAll { $0 == key }
    }
}
