//
//  BunkerSignerModels.swift
//  NostrKit
//
//  NIP-46: Nostr Remote Signing — signer ("bunker") side supporting types.
//

import Foundation
import Synchronization
import CoreNostr

// MARK: - Key Provider

/// Cryptographic operations a NIP-46 signer needs from an identity.
///
/// `BunkerSigner` never sees a private key — it asks a provider to perform
/// operations. Apps keep keys wherever they like (Keychain, Secure Enclave,
/// hardware) and conform their key service to this protocol.
///
/// A bunker uses up to two providers:
/// - **signer keys** encrypt/decrypt the NIP-46 envelope (kind 24133 events)
///   and sign responses.
/// - **user keys** sign `sign_event` payloads and perform the third-party
///   `nip04_*`/`nip44_*` operations, and answer `get_public_key`.
///
/// They MAY be the same identity (the common setup), but a distinct signer
/// keypair avoids p-tagging your real identity on relay traffic.
public protocol NIP46KeyProvider: Sendable {
    /// The hex public key of this identity.
    func publicKey() async throws -> String

    /// Signs the event (filling `id` and `sig`).
    func signEvent(_ event: NostrEvent) async throws -> NostrEvent

    /// NIP-04 encrypts `plaintext` to `peerPublicKey`.
    func nip04Encrypt(plaintext: String, peerPublicKey: String) async throws -> String

    /// NIP-04 decrypts `ciphertext` from `peerPublicKey`.
    func nip04Decrypt(ciphertext: String, peerPublicKey: String) async throws -> String

    /// NIP-44 encrypts `plaintext` to `peerPublicKey`.
    func nip44Encrypt(plaintext: String, peerPublicKey: String) async throws -> String

    /// NIP-44 decrypts `ciphertext` from `peerPublicKey`.
    func nip44Decrypt(ciphertext: String, peerPublicKey: String) async throws -> String
}

/// A `NIP46KeyProvider` backed by an in-memory `KeyPair`.
///
/// Convenient for tests and simple setups. Production signers holding user
/// keys in the Keychain should conform their own key service instead so the
/// key material never lives in a long-lived Swift value.
public struct KeyPairKeyProvider: NIP46KeyProvider {
    private let keyPair: KeyPair

    public init(keyPair: KeyPair) {
        self.keyPair = keyPair
    }

    public func publicKey() async throws -> String {
        keyPair.publicKey
    }

    public func signEvent(_ event: NostrEvent) async throws -> NostrEvent {
        try keyPair.signEvent(event)
    }

    public func nip04Encrypt(plaintext: String, peerPublicKey: String) async throws -> String {
        try keyPair.encrypt(message: plaintext, to: peerPublicKey)
    }

    public func nip04Decrypt(ciphertext: String, peerPublicKey: String) async throws -> String {
        try keyPair.decrypt(message: ciphertext, from: peerPublicKey)
    }

    public func nip44Encrypt(plaintext: String, peerPublicKey: String) async throws -> String {
        try keyPair.encryptNIP44(message: plaintext, to: peerPublicKey)
    }

    public func nip44Decrypt(ciphertext: String, peerPublicKey: String) async throws -> String {
        try keyPair.decryptNIP44(payload: ciphertext, from: peerPublicKey)
    }
}

// MARK: - Encryption Scheme

/// The encryption scheme carried by a NIP-46 envelope.
///
/// The current spec is NIP-44; NIP-04 remains in the wild from older clients.
/// A signer answers in the scheme the request used, so legacy clients can
/// decrypt their responses.
public enum NIP46EncryptionScheme: String, Codable, Sendable {
    case nip44
    case nip04

    /// NIP-04 payloads always carry a `?iv=` suffix; NIP-44 payloads are
    /// plain base64 (which can never contain `?`). This makes discrimination
    /// a cheap string check instead of a trial decrypt.
    public static func detect(fromCiphertext content: String) -> NIP46EncryptionScheme {
        content.contains("?iv=") ? .nip04 : .nip44
    }
}

// MARK: - Client Sessions

/// A client application connected to the bunker.
public struct BunkerClientSession: Codable, Sendable, Identifiable, Equatable {
    public var id: String { clientPubkey }

    /// The client's ephemeral public key (hex) used for NIP-46 transport.
    public let clientPubkey: String

    /// Permissions the user granted this client (raw `method[:kind]` strings,
    /// e.g. `"sign_event:1"`, `"nip44_encrypt"`). Only granted permissions
    /// auto-approve; everything else prompts, and so does what is in
    /// ``kindsAlwaysAskedAbout``.
    public var grantedPermissions: [String]

    /// Permissions the client asked for (from `connect` params or a
    /// `nostrconnect://` URI). Kept separate from granted so a client can
    /// never grant itself anything.
    public var requestedPermissions: [String]

    /// Client display name, when known (nostrconnect metadata).
    public var name: String?

    /// Client canonical URL, when known.
    public var url: String?

    /// A small image representing the client, when known.
    ///
    /// Like ``name`` and ``url`` this is whatever the client said about
    /// itself. It labels the connection for the user and decides nothing.
    public var image: String?

    /// Relays the client said it listens on, when it said so: a
    /// `nostrconnect://` URI names them, a `connect` request does not.
    ///
    /// The client goes on publishing its requests there, so the bunker
    /// listens there for as long as the session exists — after a restart
    /// too, which is why they are part of what a ``BunkerSessionStore``
    /// persists.
    public var relays: [String]

    /// When the client first connected.
    public let connectedAt: Date

    /// Last time the client sent a valid request.
    public var lastActivityAt: Date

    /// The encryption scheme the client most recently used; responses follow it.
    public var preferredScheme: NIP46EncryptionScheme

    public init(
        clientPubkey: String,
        grantedPermissions: [String] = [],
        requestedPermissions: [String] = [],
        name: String? = nil,
        url: String? = nil,
        image: String? = nil,
        relays: [String] = [],
        connectedAt: Date = Date(),
        lastActivityAt: Date = Date(),
        preferredScheme: NIP46EncryptionScheme = .nip44
    ) {
        self.clientPubkey = clientPubkey
        self.grantedPermissions = grantedPermissions
        self.requestedPermissions = requestedPermissions
        self.name = name
        self.url = url
        self.image = image
        self.relays = relays
        self.connectedAt = connectedAt
        self.lastActivityAt = lastActivityAt
        self.preferredScheme = preferredScheme
    }

    /// Decodes a session, reading one stored before sessions recorded their
    /// relays or image as having none.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.clientPubkey = try container.decode(String.self, forKey: .clientPubkey)
        self.grantedPermissions = try container.decode([String].self, forKey: .grantedPermissions)
        self.requestedPermissions = try container.decode([String].self, forKey: .requestedPermissions)
        self.name = try container.decodeIfPresent(String.self, forKey: .name)
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
        self.image = try container.decodeIfPresent(String.self, forKey: .image)
        self.relays = try container.decodeIfPresent([String].self, forKey: .relays) ?? []
        self.connectedAt = try container.decode(Date.self, forKey: .connectedAt)
        self.lastActivityAt = try container.decode(Date.self, forKey: .lastActivityAt)
        self.preferredScheme = try container.decode(NIP46EncryptionScheme.self, forKey: .preferredScheme)
    }

    /// The kinds of events no permission covers. Whatever a client has been
    /// granted, the user is asked about each one of these:
    ///
    /// - 62, a request to vanish (NIP-62). It has relays delete everything
    ///   its author ever published, and cannot be taken back.
    /// - 24133, the messages of NIP-46 itself. Whoever has those signed can
    ///   speak for the signer, to every client it has.
    public static let kindsAlwaysAskedAbout: Set<Int> = [62, EventKind.remoteSigningRequest.rawValue]

    /// Whether the granted permissions cover `method` (and, for
    /// `sign_event`, the specific event kind).
    ///
    /// `sign_event` without a kind covers every kind there is, except for
    /// ``kindsAlwaysAskedAbout``.
    public func hasPermission(for method: NIP46.Method, eventKind: Int? = nil) -> Bool {
        switch method {
        case .signEvent:
            if let eventKind, Self.kindsAlwaysAskedAbout.contains(eventKind) { return false }
            if grantedPermissions.contains("sign_event") { return true }
            guard let eventKind else { return false }
            return grantedPermissions.contains("sign_event:\(eventKind)")
        default:
            return grantedPermissions.contains(method.rawValue)
        }
    }
}

/// Persistence for bunker client sessions.
///
/// The bunker keeps sessions in memory and writes through on every change;
/// supply a store backed by your app's persistence so connected clients
/// survive restarts.
public protocol BunkerSessionStore: Sendable {
    func loadSessions() async throws -> [BunkerClientSession]
    func saveSessions(_ sessions: [BunkerClientSession]) async throws

    /// The secrets of `bunker://` URIs that were issued and not used yet.
    ///
    /// A store that keeps them lets a URI outlive the process that issued
    /// it: the user copies it, switches to the client app, the system ends
    /// the signer app in the background — and the client's `connect` is
    /// still let in when the signer is next started. A store that does not
    /// (the default) leaves every URI good only for as long as the process
    /// that issued it runs.
    func loadIssuedSecrets() async throws -> [BunkerIssuedSecret]

    /// Replaces the stored secrets with `secrets`: those still unused and
    /// not expired. A secret lets one client in, so it belongs where keys
    /// are kept.
    func saveIssuedSecrets(_ secrets: [BunkerIssuedSecret]) async throws
}

extension BunkerSessionStore {
    /// Keeps no secrets: issued URIs do not survive the process.
    public func loadIssuedSecrets() async throws -> [BunkerIssuedSecret] { [] }

    /// Keeps no secrets.
    public func saveIssuedSecrets(_ secrets: [BunkerIssuedSecret]) async throws {}
}

/// The secret of a `bunker://` URI the signer issued, good for one `connect`.
public struct BunkerIssuedSecret: Codable, Sendable, Hashable {
    /// The secret as it stands in the URI.
    public let secret: String

    /// When the URI was issued.
    public let issuedAt: Date

    /// When it stops being accepted, or `nil` if it does not expire.
    public let expiresAt: Date?

    public init(secret: String, issuedAt: Date = Date(), expiresAt: Date?) {
        self.secret = secret
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
    }

    /// Whether the secret has run out by `date`.
    public func isExpired(at date: Date = Date()) -> Bool {
        expiresAt.map { $0 <= date } ?? false
    }
}

extension BunkerIssuedSecret: CustomStringConvertible, CustomDebugStringConvertible {
    // A secret lets a client in: it is not something to find in a log.
    public var description: String { "BunkerIssuedSecret(…)" }
    public var debugDescription: String { description }
}

/// Ephemeral session store; sessions vanish with the process. Default when no
/// store is supplied.
public actor InMemoryBunkerSessionStore: BunkerSessionStore {
    private var sessions: [BunkerClientSession] = []
    private var issuedSecrets: [BunkerIssuedSecret] = []

    public init() {}

    public func loadSessions() async throws -> [BunkerClientSession] {
        sessions
    }

    public func saveSessions(_ sessions: [BunkerClientSession]) async throws {
        self.sessions = sessions
    }

    public func loadIssuedSecrets() async throws -> [BunkerIssuedSecret] {
        issuedSecrets
    }

    public func saveIssuedSecrets(_ secrets: [BunkerIssuedSecret]) async throws {
        issuedSecrets = secrets
    }
}

// MARK: - Approval

/// A request awaiting the user's approve/deny decision.
public struct BunkerApprovalRequest: Sendable, Identifiable {
    /// Identifies this request to the signer — pass it to
    /// `BunkerSigner.approve(requestID:)` or `deny(requestID:)`.
    ///
    /// The signer mints it, and no two requests share one. It is not the id
    /// the client put on its request (``clientRequestID``): clients choose
    /// those on their own, often from a short counter, so two clients can
    /// and do pick the same one. A decision keyed by the client's id could
    /// land on a different request than the one the user was shown.
    public let id: String

    /// The id the client gave this request, which its response echoes.
    /// Unique among that client's requests only.
    public let clientRequestID: String

    /// Requesting client's transport pubkey.
    public let clientPubkey: String

    /// Display name of the client, when known.
    public let clientName: String?

    /// The operation being requested.
    public let method: NIP46.Method

    /// Raw positional parameters from the request.
    public let params: [String]

    /// When the request arrived.
    public let receivedAt: Date

    /// The parsed event to sign — populated only for `sign_event`, so
    /// approval UI can show kind/content/tags without re-parsing.
    public let unsignedEvent: NIP46.UnsignedEvent?
}

// MARK: - Signer Events

/// Events the bunker surfaces to the app (approval prompts, connections,
/// request outcomes). Consume via `BunkerSigner.events`.
///
/// A `requestID` on a request's outcome (`requestCompleted`,
/// `requestDenied`, `requestFailed`) is the ``BunkerApprovalRequest/id`` of
/// that request — the same value `approvalRequired` delivered, if the request
/// was put to the user at all.
public enum BunkerSignerEvent: Sendable {
    /// A new client established a session.
    case clientConnected(BunkerClientSession)

    /// A known client re-established its session.
    case clientReconnected(BunkerClientSession)

    /// A client ended its session (`logout`). The session is gone: the
    /// client's further requests are refused until it connects again.
    case clientLoggedOut(BunkerClientSession)

    /// A request needs the user's decision. Respond with
    /// `approve(requestID:)` or `deny(requestID:)` before the approval
    /// timeout, or the request auto-denies.
    case approvalRequired(BunkerApprovalRequest)

    /// A request was performed and its response published.
    case requestCompleted(requestID: String, clientPubkey: String, method: NIP46.Method)

    /// The user denied a request.
    case requestDenied(requestID: String, clientPubkey: String)

    /// A pending request hit the approval timeout and was denied.
    case requestTimedOut(BunkerApprovalRequest)

    /// An approved request failed while executing.
    case requestFailed(requestID: String, clientPubkey: String, reason: String)

    /// A response could not be published to any relay after retries. The
    /// client will treat the request as timed out.
    ///
    /// Any response can fail this way, including ones no approval stands
    /// behind (`connect`, `ping`), so `requestID` here is the id the client
    /// gave its request (``BunkerApprovalRequest/clientRequestID``).
    case responsePublishFailed(requestID: String, clientPubkey: String)
}

// MARK: - Configuration

/// Behavior knobs for `BunkerSigner`.
public struct BunkerConfiguration: Sendable {
    /// How `connect` requests are authorized.
    public enum ConnectPolicy: Sendable, Equatable {
        /// Accept a valid unused secret from an issued bunker URI, or a
        /// reconnect from a client with a stored session. Default — matches
        /// how real clients behave (they may re-`connect` on every launch
        /// without re-presenting the secret).
        case secretOrKnownClient

        /// Only a valid unused secret is accepted; even known clients must
        /// present one.
        case secretOnly

        /// Accept every connect. Testing only — never ship this.
        case acceptAny
    }

    /// Relay URLs the bunker listens on.
    public var relays: [String]

    /// Seconds an approval prompt may sit unanswered before the request is
    /// auto-denied with a timeout error.
    public var approvalTimeout: TimeInterval

    /// Maximum age (seconds) of an incoming request event. Older events are
    /// replays or relay backlog and are dropped.
    public var maxEventAge: TimeInterval

    /// Tolerated clock skew (seconds) for events dated in the future.
    public var maxClockSkew: TimeInterval

    /// Whether NIP-04-encrypted requests from legacy clients are accepted.
    public var allowNIP04Requests: Bool

    /// When true, requests covered by a session's granted permissions are
    /// performed without prompting.
    public var autoApproveGrantedPermissions: Bool

    /// When true, `get_public_key` requires an established session; when
    /// false anyone who can reach the signer pubkey learns the user pubkey.
    public var requireSessionForPublicKey: Bool

    /// Connect authorization policy.
    public var connectPolicy: ConnectPolicy

    /// Total attempts to publish a response before reporting failure.
    public var responsePublishAttempts: Int

    /// How many of one client's requests may wait for the user's decision at
    /// a time. Further ones are refused at once, so a client cannot bury the
    /// user in prompts.
    public var maxPendingApprovalsPerClient: Int

    /// How many responses a minute go to clients that have no session:
    /// refusals, mostly, and pongs. Anyone who knows the signer's key can
    /// make it publish one of those for every event they send, and learns
    /// from the answer that the signer is online. Past this rate they get
    /// silence.
    public var maxUnknownClientResponsesPerMinute: Int

    /// Seconds an answer is kept so that it can be given again.
    ///
    /// A response is one ephemeral event: if the client is not listening when
    /// it passes through the relay, it is gone. A client that hears nothing
    /// sends its request again, under the same request id, and within this
    /// time gets the answer it was given the first time — the same signed
    /// event, not a second signature. Zero turns this off: a repeated id is
    /// then ignored.
    public var answerRetention: TimeInterval

    /// Seconds the signer goes on re-sending its `connect` response to a
    /// client it connected to from a `nostrconnect://` URI, until that
    /// client is heard from.
    ///
    /// The client makes no request in that flow that could be repeated: all
    /// it does is wait for this one response, and a client app that was in
    /// the background when it went out has missed it. Zero sends it once.
    public var connectAcknowledgementRepeat: TimeInterval

    /// Seconds the secret of an issued `bunker://` URI is accepted for.
    ///
    /// A URI that was copied and never used would otherwise let in whoever
    /// came by it, for as long as the signer runs. An hour by default: long
    /// enough to pair a client at leisure. Zero or less means a secret is
    /// good until it is used or revoked.
    public var issuedSecretLifetime: TimeInterval

    /// Whether the relay pool the signer was given is used by other parts of
    /// the app as well.
    ///
    /// The signer treats its pool as its own unless told otherwise: stopping
    /// disconnects every relay in it, and a relay only a revoked session
    /// needed is removed from it. With this set the signer does neither — it
    /// closes its own subscription and leaves the pool as it is.
    public var sharesRelayPool: Bool

    public init(
        relays: [String],
        approvalTimeout: TimeInterval = 60,
        maxEventAge: TimeInterval = 300,
        maxClockSkew: TimeInterval = 60,
        allowNIP04Requests: Bool = true,
        autoApproveGrantedPermissions: Bool = true,
        requireSessionForPublicKey: Bool = true,
        connectPolicy: ConnectPolicy = .secretOrKnownClient,
        responsePublishAttempts: Int = 3,
        maxPendingApprovalsPerClient: Int = 10,
        maxUnknownClientResponsesPerMinute: Int = 30,
        answerRetention: TimeInterval = 600,
        connectAcknowledgementRepeat: TimeInterval = 120,
        issuedSecretLifetime: TimeInterval = 3600,
        sharesRelayPool: Bool = false
    ) {
        self.relays = relays
        self.approvalTimeout = approvalTimeout
        self.maxEventAge = maxEventAge
        self.maxClockSkew = maxClockSkew
        self.allowNIP04Requests = allowNIP04Requests
        self.autoApproveGrantedPermissions = autoApproveGrantedPermissions
        self.requireSessionForPublicKey = requireSessionForPublicKey
        self.connectPolicy = connectPolicy
        self.responsePublishAttempts = responsePublishAttempts
        self.maxPendingApprovalsPerClient = maxPendingApprovalsPerClient
        self.maxUnknownClientResponsesPerMinute = maxUnknownClientResponsesPerMinute
        self.answerRetention = answerRetention
        self.connectAcknowledgementRepeat = connectAcknowledgementRepeat
        self.issuedSecretLifetime = issuedSecretLifetime
        self.sharesRelayPool = sharesRelayPool
    }
}

// MARK: - Refusals

/// Why a ``BunkerSigner`` does not do what a client asks, in the words it
/// tells the client.
///
/// NIP-46 has a field for an error and leaves it to the signer what to put
/// there. A client that does not know the words cannot tell somebody saying
/// no from nobody saying anything, and gives up on a request it only had to
/// make again. ``RemoteSignerManager`` knows these.
enum BunkerRefusal: String {
    /// The user was asked, and said no.
    case declined = "user rejected the request"

    /// The user was asked, and had not answered when the prompt was taken
    /// down (``BunkerConfiguration/approvalTimeout``).
    case undecided = "request timed out"

    /// The user was not asked: they have as many requests from this client
    /// in front of them as it may make at a time
    /// (``BunkerConfiguration/maxPendingApprovalsPerClient``).
    case tooManyUndecided = "too many requests awaiting approval"

    /// The signer was stopped before the user had answered.
    case signerStopped = "signer stopped"

    /// The client is not connected, or not any more. To `connect`: the
    /// secret is not one that lets a client in, or not any more.
    case unauthorized = "unauthorized"
}

extension NIP46.Response {
    /// The answer to a request that is not carried out.
    static func refusal(id: String, _ reason: BunkerRefusal) -> NIP46.Response {
        .failure(id: id, error: reason.rawValue)
    }

    /// What to throw for the request this answers, or `nil` if it was
    /// carried out.
    ///
    /// - Parameter failure: The error for a reason that is not one of the
    ///   signer's known ones, made from its words
    func error(or failure: (String) -> NIP46.NIP46Error) -> NIP46.NIP46Error? {
        guard let error else { return nil }
        return switch BunkerRefusal(rawValue: error) {
        case .declined: .declined
        // Nobody has decided. To the caller that is the same as no answer
        // at all: the request can be made again.
        case .undecided, .tooManyUndecided: .timeout
        case .signerStopped: .signerDisconnected
        case .unauthorized: .unauthorized
        case nil: failure(error)
        }
    }
}

// MARK: - Errors

/// Errors thrown by `BunkerSigner`'s public API.
public enum BunkerSignerError: Error, LocalizedError, Sendable, Equatable {
    case notRunning
    case noRelaysConfigured
    case unknownRequest(String)
    case invalidNostrConnectURI
    case serializationFailed
    case publishFailed
    case clientUnreachable

    public var errorDescription: String? {
        switch self {
        case .notRunning:
            return "The bunker signer is not running"
        case .noRelaysConfigured:
            return "No relays configured for the bunker signer"
        case .unknownRequest(let id):
            return "No pending request with id \(id)"
        case .invalidNostrConnectURI:
            return "Invalid nostrconnect:// URI"
        case .serializationFailed:
            return "Failed to serialize NIP-46 payload"
        case .publishFailed:
            return "Failed to publish response to any relay"
        case .clientUnreachable:
            return "None of the relays the client listens on could be reached"
        }
    }
}

// MARK: - Bounded ID Set

/// Insertion-ordered string set with a size cap: oldest members are evicted
/// first. Used for replay-protection windows (event ids, request ids,
/// consumed secrets) that must not grow without bound in long-lived signers.
struct BoundedIDSet: Sendable {
    private var members: Set<String> = []
    private var order: [String] = []
    private let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    /// Inserts `id`. Returns `true` when it was not already present.
    /// Eviction trims in batches so array compaction amortizes.
    @discardableResult
    mutating func insert(_ id: String) -> Bool {
        guard members.insert(id).inserted else { return false }
        order.append(id)
        if order.count > capacity + 256 {
            let overflow = order.count - capacity
            for evicted in order.prefix(overflow) {
                members.remove(evicted)
            }
            order.removeFirst(overflow)
        }
        return true
    }

    func contains(_ id: String) -> Bool {
        members.contains(id)
    }
}


// MARK: - Token Bucket

/// An allowance of so many events a minute, refilled continuously.
struct TokenBucket: Sendable {
    private let capacity: Double
    private var available: Double
    private var lastRefill: ContinuousClock.Instant

    init(perMinute: Int) {
        capacity = Double(max(0, perMinute))
        available = capacity
        lastRefill = ContinuousClock.now
    }

    /// Takes one event out of the allowance.
    ///
    /// - Returns: Whether there was one left to take.
    mutating func consume() -> Bool {
        let now = ContinuousClock.now
        let elapsed = now - lastRefill
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        available = min(capacity, available + seconds / 60 * capacity)
        lastRefill = now

        guard available >= 1 else { return false }
        available -= 1
        return true
    }
}

// MARK: - Event Broadcaster

/// Fans a sequence of events out to any number of consumers.
///
/// Every consumer gets a stream of its own, so one of them going away — its
/// task cancelled, its stream dropped — ends that stream and no other. A
/// single shared `AsyncStream` cannot offer that: cancelling whoever is
/// reading it finishes it for good, and whoever reads next is handed a
/// stream that never yields.
///
/// Events sent while nobody is listening are kept, up to a limit, and handed
/// to the next consumer to arrive. What is sent between a signer starting
/// and its app beginning to read is not lost that way.
final class EventBroadcaster<Element: Sendable>: Sendable {
    private struct State {
        var consumers: [UUID: AsyncStream<Element>.Continuation] = [:]
        var undelivered: [Element] = []
        var isFinished = false
    }

    private let state = Mutex(State())
    private let undeliveredLimit: Int

    /// - Parameter undeliveredLimit: How many events to keep while there is
    ///   no consumer. Past that, the oldest are dropped.
    init(undeliveredLimit: Int = 256) {
        self.undeliveredLimit = max(1, undeliveredLimit)
    }

    /// A new stream of every event sent from here on, opening with whatever
    /// was sent while there were no consumers.
    func makeStream() -> AsyncStream<Element> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Element.self)
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { $0.consumers[id] = nil }
        }

        let isFinished = state.withLock { state in
            guard !state.isFinished else { return true }
            for element in state.undelivered {
                continuation.yield(element)
            }
            state.undelivered.removeAll()
            state.consumers[id] = continuation
            return false
        }
        if isFinished {
            continuation.finish()
        }
        return stream
    }

    /// Delivers `element` to every consumer, or keeps it for the next one.
    func send(_ element: Element) {
        state.withLock { state in
            guard !state.isFinished else { return }
            guard !state.consumers.isEmpty else {
                state.undelivered.append(element)
                let excess = state.undelivered.count - undeliveredLimit
                if excess > 0 {
                    state.undelivered.removeFirst(excess)
                }
                return
            }
            for consumer in state.consumers.values {
                consumer.yield(element)
            }
        }
    }

    /// Ends every consumer's stream, and any stream made afterwards.
    func finish() {
        let consumers = state.withLock { state in
            state.isFinished = true
            state.undelivered.removeAll()
            defer { state.consumers.removeAll() }
            return Array(state.consumers.values)
        }
        // Outside the lock: finishing a stream runs its termination handler,
        // which takes the lock itself.
        for consumer in consumers {
            consumer.finish()
        }
    }
}
