//
//  RemoteSignerManager.swift
//  NostrKit
//
//  NIP-46: Nostr Remote Signing
//

import Foundation
import CoreNostr
import Combine
import OSLog

// MARK: - RemoteSignerManager

/// Manages connections to remote signers using the NIP-46 protocol.
///
/// `RemoteSignerManager` enables applications to request cryptographic operations
/// (signing, encryption, decryption) from a remote signer ("bunker") without
/// exposing private keys to the client application.
///
/// ## Overview
///
/// NIP-46 separates key storage from applications, allowing users to keep their
/// private keys in a secure signer application while still using other Nostr clients.
///
/// ### Key Features
/// - Event signing without exposing private keys
/// - NIP-04 and NIP-44 encryption/decryption via remote signer
/// - Two connection flows: bunker-initiated and client-initiated
/// - Automatic reconnection with exponential backoff
/// - Auth challenge handling for web-based signers
///
/// ## Auth Challenges
///
/// A signer may answer a request by asking the user to authenticate at a URL
/// first. That is not the request's answer, and the call that made the
/// request does not return for it: ``connectionState`` becomes
/// ``ConnectionState/authRequired(_:)`` so the app can show the URL, and the
/// call returns once the user has authenticated and the signer has sent its
/// real response.
///
/// ## Connection Flows
///
/// ### Bunker-Initiated (bunker://)
/// The user provides a `bunker://` URI from their signer application:
/// ```swift
/// let uri = "bunker://pubkey?relay=wss://relay.example.com&secret=..."
/// try await signerManager.connect(bunkerURI: uri)
/// ```
///
/// ### Client-Initiated (nostrconnect://)
/// Your app creates a `nostrconnect://` URI for the user to scan:
/// ```swift
/// let uri = try signerManager.createNostrConnectURI(
///     relays: ["wss://relay.example.com"],
///     permissions: [NIP46.Permission(method: .signEvent)],
///     name: "My App"
/// )
/// // Show uri.toString() as a QR code, then:
/// try await signerManager.waitForConnection(uri: uri)
/// ```
///
/// ## A Signer That Is Not Always There
///
/// A signer app on a phone runs only while it is on screen and for a short
/// while after. For that case:
///
/// - ``resume()`` brings a saved pairing back at launch without asking the
///   signer anything, so requests can be made whether or not it is awake.
/// - ``retransmission`` repeats a request until it is answered, so one made
///   while the signer slept is answered when it wakes.
/// - ``refreshConnections()`` reopens the relay connections when the app
///   itself comes back from the background, where iOS let them die.
/// - ``pendingRequestCount`` and ``lastResponseAt`` say whether the signer is
///   answering, for the app to show.
/// - ``hasRelayConnection`` says whether anything can reach the signer at
///   all right now. The relays reconnect by themselves; nothing has to be
///   called when they drop.
///
/// ## Example Usage
///
/// ```swift
/// // One for the app: `@State` of the app or of its root view
/// let signerManager = RemoteSignerManager()
///
/// // Connect using bunker URI
/// try await signerManager.connect(bunkerURI: "bunker://...")
///
/// // Sign an event
/// let unsigned = NIP46.UnsignedEvent(
///     kind: 1,
///     content: "Hello Nostr!",
///     tags: []
/// )
/// let signedEvent = try await signerManager.signEvent(unsigned)
///
/// // Get the user's public key
/// let pubkey = try await signerManager.getPublicKey()
/// ```
@MainActor
@Observable
public class RemoteSignerManager {
    
    // MARK: - Types
    
    /// Represents a connection to a remote signer.
    public struct SignerConnection: Codable, Identifiable, Sendable {
        /// Unique identifier for this connection.
        public let id: String
        
        /// The remote signer's public key (hex format).
        public let signerPubkey: String
        
        /// Relay URLs for communication.
        ///
        /// Where the connection started out is not necessarily where it
        /// stays: the signer decides, and says so in answer to
        /// `switch_relays`. See ``RemoteSignerManager/switchRelays(timeout:)``.
        public var relays: [String]
        
        /// The secret for connection authentication.
        public let secret: String?
        
        /// Optional human-readable alias for this connection.
        public let alias: String?
        
        /// Timestamp when this connection was established.
        public let createdAt: Date
        
        /// The user's public key (may differ from signer pubkey).
        public var userPubkey: String?
        
        /// Creates a new signer connection.
        public init(
            signerPubkey: String,
            relays: [String],
            secret: String?,
            alias: String? = nil,
            userPubkey: String? = nil
        ) {
            self.id = UUID().uuidString
            self.signerPubkey = signerPubkey
            self.relays = relays
            self.secret = secret
            self.alias = alias
            self.createdAt = Date()
            self.userPubkey = userPubkey
        }
    }
    
    /// The state of the pairing with the signer.
    ///
    /// This is about the pairing, not about the sockets under it. A pairing
    /// that is ``connected`` stays so while its relays are down for a
    /// moment: they are dialed again without anyone asking, and
    /// ``RemoteSignerManager/hasRelayConnection`` is what says whether one
    /// is up.
    public enum ConnectionState: Equatable, Sendable {
        /// No active connection.
        case disconnected
        
        /// Currently establishing connection.
        case connecting
        
        /// Successfully connected and ready for operations.
        case connected
        
        /// Waiting for the remote signer to connect (client-initiated flow).
        case waitingForSigner
        
        /// Authentication required - user must visit the provided URL.
        case authRequired(URL)
        
        /// Connection attempt failed with an error.
        case failed(String)
        
        public static func == (lhs: ConnectionState, rhs: ConnectionState) -> Bool {
            switch (lhs, rhs) {
            case (.disconnected, .disconnected),
                 (.connecting, .connecting),
                 (.connected, .connected),
                 (.waitingForSigner, .waitingForSigner):
                return true
            case (.authRequired(let lhsURL), .authRequired(let rhsURL)):
                return lhsURL == rhsURL
            case (.failed(let lhsMsg), .failed(let rhsMsg)):
                return lhsMsg == rhsMsg
            default:
                return false
            }
        }
    }
    
    /// How long a request waits for the signer before it fails with
    /// `NIP46.NIP46Error.timeout`.
    public struct RequestTimeouts: Sendable, Equatable {
        /// For requests a person may have to approve on the signer: signing,
        /// encrypting, decrypting.
        ///
        /// The default outlasts the minute a ``BunkerSigner`` leaves a prompt
        /// on screen. When the user does not answer it, the signer says so,
        /// and that should arrive before this gives up waiting for it. The
        /// request then fails with the same error, only sooner.
        public var approval: TimeInterval
        
        /// For requests the signer answers by itself: `connect`,
        /// `get_public_key`, `ping`.
        public var automatic: TimeInterval
        
        /// For a request the signer has answered with an auth challenge.
        /// From the challenge on, the user has this long to authenticate at
        /// the URL it named.
        public var authentication: TimeInterval
        
        public init(
            approval: TimeInterval = 90,
            automatic: TimeInterval = 30,
            authentication: TimeInterval = 300
        ) {
            self.approval = approval
            self.automatic = automatic
            self.authentication = authentication
        }
        
        /// The timeout a request for `method` starts out with.
        func timeout(forMethod method: String) -> TimeInterval {
            switch NIP46.Method(rawValue: method) {
            case .signEvent, .nip04Encrypt, .nip04Decrypt, .nip44Encrypt, .nip44Decrypt:
                approval
            default:
                automatic
            }
        }
    }
    
    /// How requests the signer has not answered are sent again.
    ///
    /// A request is one ephemeral event. If the signer is not listening when
    /// it passes through the relay — its app is suspended, its socket died —
    /// the request is gone, and so is the response if the client was the one
    /// not listening. With retransmission on, a request that is still waiting
    /// is published again at every interval, as a new event carrying the same
    /// request and the same request id. A signer that already handled the id
    /// recognises it (``BunkerSigner`` answers with what it answered before);
    /// one that was asleep sees it for the first time.
    ///
    /// Only requests that are safe to deliver twice are repeated: `connect`,
    /// whose secret can be used once, and `logout` never are.
    public struct Retransmission: Sendable, Equatable {
        /// Whether unanswered requests are repeated. Off by default: a signer
        /// that does not recognise a repeated id may prompt its user again.
        public var isEnabled: Bool
        
        /// Seconds between two sends of the same request.
        public var interval: TimeInterval
        
        public init(isEnabled: Bool = false, interval: TimeInterval = 5) {
            self.isEnabled = isEnabled
            self.interval = interval
        }
        
        /// Repeats every unanswered request each `interval` seconds.
        public static func every(_ interval: TimeInterval) -> Retransmission {
            Retransmission(isEnabled: true, interval: interval)
        }
    }
    
    /// Thrown when a request is not sent because this manager's own limit on
    /// requests per minute is used up. Nothing is wrong with the connection;
    /// the same request succeeds a little later.
    public struct RateLimitExceeded: LocalizedError, Sendable, Equatable {
        /// The limit the manager was created with.
        public let maxRequestsPerMinute: Int
        
        public var errorDescription: String? {
            "Too many requests to the signer. Please wait."
        }
    }
    
    // MARK: - Published Properties
    
    /// The currently active signer connection.
    public private(set) var activeConnection: SignerConnection?
    
    /// The current connection state.
    public private(set) var connectionState: ConnectionState = .disconnected
    
    /// The user's public key from the remote signer.
    public private(set) var userPublicKey: String?
    
    /// Indicates whether an operation is currently in progress.
    public private(set) var isLoading = false
    
    /// The most recent error that occurred.
    public private(set) var lastError: Error?
    
    /// How long requests wait for the signer. A request already under way
    /// keeps the timeout it started with.
    public var requestTimeouts = RequestTimeouts()
    
    /// Whether and how often unanswered requests are sent again.
    public var retransmission = Retransmission() {
        didSet { retransmissionSettingsChanged() }
    }
    
    /// A way to the signer that is tried before the relays, for a signer on
    /// this device.
    ///
    /// It gets everything the app asks for once a pairing exists. What it
    /// does not answer goes out over the relays as if it had not been there.
    /// Pairing itself, and what the manager settles with the signer on its
    /// own account, always happens over relays.
    public var localTransport: (any NIP46LocalTransport)?
    
    /// How many requests are waiting for the signer's answer.
    ///
    /// Counts what a caller is waiting for. What the manager asks on its own
    /// account in the background (`switch_relays`) is left out, so that the
    /// number is zero when the app has asked for nothing.
    public var pendingRequestCount: Int {
        pendingRequests.values.count { $0.countsAsPending }
    }
    
    /// When the signer last answered anything. `nil` until it has, in this
    /// launch.
    public private(set) var lastResponseAt: Date?
    
    /// The pairing's relays that are connected right now.
    ///
    /// Requests and their answers travel through these. While there are
    /// none, nothing reaches the signer. The relays are being dialed again
    /// by themselves, ``connectionState`` stays what it was — the pairing
    /// has not changed — and a request made in the meantime fails at once,
    /// unless ``retransmission`` is on: then it waits, and goes out the
    /// moment a relay is back.
    public private(set) var connectedRelays: Set<String> = []
    
    /// Whether any of the pairing's relays is connected right now.
    public var hasRelayConnection: Bool {
        !connectedRelays.isEmpty
    }
    
    // MARK: - Private Properties
    
    private let relayPool: any WalletRelayPool
    private let keychain: any WalletStorage
    
    /// Client keypair used for encryption with the signer.
    private var clientKeyPair: KeyPair?

    /// The standing response subscription id. One subscription serves every
    /// request; responses are routed to their waiters by request id.
    private var responseSubscription: String?

    /// Task draining the standing subscription and routing responses.
    @ObservationIgnored private var responseListenerTask: Task<Void, Never>?
    
    /// Task following the pool's connections for ``connectedRelays``.
    @ObservationIgnored private var relayStateTask: Task<Void, Never>?
    
    /// The relays this manager has put into the pool: those of the pairing
    /// in use, or of the one being made. See ``useRelays(_:)``.
    private var poolRelays: Set<String> = []
    
    /// What kept the saved pairing from being read, when something did: the
    /// Keychain is not available while the device is locked. While this is
    /// set, nothing is known about whether a pairing is saved.
    private var loadFailure: (any Error)?
    
    /// Whether ``resume()`` was asked for and could not read the Keychain.
    /// ``refreshConnections()`` then makes up for it.
    private var resumeIsOwed = false

    /// A request whose response has not arrived yet.
    private struct PendingRequest {
        let continuation: CheckedContinuation<NIP46.Response, Error>
        
        /// What was asked, of whom and as whom: everything needed to ask
        /// again.
        let request: NIP46.Request
        let signerPubkey: String
        let clientKeyPair: KeyPair
        
        /// Whether a caller is waiting for it — see ``pendingRequestCount``.
        let countsAsPending: Bool
        
        /// When the request was last published.
        var lastSentAt: Date
        
        /// Whether sending the request a second time is harmless.
        var isRepeatable: Bool {
            switch NIP46.Method(rawValue: request.method) {
            case .signEvent, .ping, .getPublicKey,
                 .nip04Encrypt, .nip04Decrypt, .nip44Encrypt, .nip44Decrypt:
                true
            default:
                // `connect` spends a secret, `logout` ends the session, and
                // a method this version does not know is not second-guessed.
                // `switch_relays` is asked again at the next connection.
                false
            }
        }
        
        /// Fails the request when its time is up. Replaced when an auth
        /// challenge restarts the clock.
        var timeout: Task<Void, Never>
        
        /// Set once the signer has asked the user to authenticate.
        var authChallenge: PendingAuthChallenge?
    }
    
    private struct PendingAuthChallenge {
        let url: URL
        
        /// The connection state the challenge took the place of, put back
        /// when the request is settled.
        let displacedState: ConnectionState
    }
    
    /// Requests awaiting a response, keyed by request id. MainActor
    /// isolation makes claim-and-resume atomic between the router, the
    /// timeout, cancellation and teardown — each id resumes exactly once,
    /// through ``settleRequest(_:with:)``.
    private var pendingRequests: [String: PendingRequest] = [:]

    /// Recently seen response ids (bounded) so relay re-deliveries are
    /// dropped instead of accumulating forever.
    private var processedResponses = BoundedIDSet(capacity: 1024)
    
    /// Rate limiter for requests.
    private var rateLimiter: SignerRateLimiter
    
    /// Asks the signer, once a connection is up, whether it wants the
    /// connection on other relays. See ``switchRelays()``.
    @ObservationIgnored private var relaySwitchTask: Task<Void, Never>?
    
    /// Set by ``resume()``, which asks the signer nothing: the question about
    /// relays is put when the signer is first heard from.
    private var asksForRelaysWhenSignerAnswers = false
    
    /// Publishes waiting requests again at every ``Retransmission/interval``.
    /// Runs only while there is something to repeat.
    @ObservationIgnored private var retransmissionTask: Task<Void, Never>?
    
    /// The read of the saved pairing that `init` starts. Everything that
    /// depends on the saved pairing waits for it, so that it is read once and
    /// never lands on top of a connection made in the meantime.
    @ObservationIgnored private var initialLoad: Task<Void, Never>?
    
    /// The limit ``rateLimiter`` was created with, to report in
    /// ``RateLimitExceeded``.
    private let maxRequestsPerMinute: Int
    
    /// The Keychain keys of this manager's pairing.
    private let connectionKey: String
    private let clientKeyKey: String
    
    /// Reconnection state.
    @ObservationIgnored private var reconnectionTask: Task<Void, Never>?
    private var reconnectionAttempts: Int = 0
    private var isAutoReconnectEnabled: Bool = true
    
    // MARK: - Constants
    
    private static let keychainService = "com.nostrkit.nip46"
    
    /// How long the question about relays, which the manager asks unbidden,
    /// waits for an answer. Signers that do not know the method often say
    /// nothing at all.
    private static let relayQuestionTimeout: TimeInterval = 30
    
    /// The Keychain key for `name` in `namespace`. Without a namespace it is
    /// the name itself, which is what every version so far has used.
    private static func storageKey(_ name: String, namespace: String?) -> String {
        guard let namespace, !namespace.isEmpty else { return name }
        return "\(name).\(namespace)"
    }
    
    /// A request sent within this many seconds is not sent again on account
    /// of a relay having come back.
    private static let recentSendWindow: TimeInterval = 0.5
    
    /// How long `logout()` waits for the signer to acknowledge it. Logging
    /// out does not depend on the answer, so it is not worth a long wait.
    private static let logoutAcknowledgementTimeout: TimeInterval = 5
    
    /// Maximum reconnection attempts.
    private static let maxReconnectionAttempts: Int = 10
    
    /// Base delay for exponential backoff (1 second).
    private static let baseReconnectionDelay: TimeInterval = 1.0
    
    /// Maximum delay between reconnection attempts (5 minutes).
    private static let maxReconnectionDelay: TimeInterval = 300.0
    
    // MARK: - Initialization
    
    /// Creates a new remote signer manager.
    ///
    /// The manager reads any previously saved pairing from the Keychain in
    /// the background. ``activeConnection`` and ``userPublicKey`` are set
    /// once that has happened: call ``resume()`` (or ``reconnect()``) and
    /// read them when it returns, rather than straight after `init`.
    ///
    /// - Parameters:
    ///   - maxRequestsPerMinute: How many requests the manager lets through
    ///     in a minute before it refuses with ``RateLimitExceeded``.
    ///   - storageNamespace: Tells this manager's saved pairing apart from
    ///     another's — pass one per account to keep several pairings in one
    ///     app. `nil` is the one unnamed pairing every earlier version kept.
    public convenience init(maxRequestsPerMinute: Int = 30, storageNamespace: String? = nil) {
        self.init(
            relayPool: RelayPool(),
            keychain: KeychainWrapper(service: Self.keychainService),
            maxRequestsPerMinute: maxRequestsPerMinute,
            storageNamespace: storageNamespace
        )
    }
    
    /// Creates a manager on relays and a store of the caller's choosing.
    ///
    /// Tests come in here, and find everything as an app does — the read of
    /// the saved pairing that is under way when this returns included.
    init(
        relayPool: any WalletRelayPool,
        keychain: any WalletStorage,
        maxRequestsPerMinute: Int = 30,
        storageNamespace: String? = nil
    ) {
        self.relayPool = relayPool
        self.keychain = keychain
        self.rateLimiter = SignerRateLimiter(maxRequestsPerMinute: maxRequestsPerMinute)
        self.maxRequestsPerMinute = maxRequestsPerMinute
        self.connectionKey = Self.storageKey("signer_connection", namespace: storageNamespace)
        self.clientKeyKey = Self.storageKey("client_keypair", namespace: storageNamespace)
        
        initialLoad = Task { [weak self] in
            await self?.loadConnection()
        }
        followRelayStates()
    }
    
    deinit {
        // Each of these waits on something that outlives the manager — a
        // stream of the pool's, a timer — and would wait there for good.
        // They are not observed, so a nonisolated deinit may read them.
        relayStateTask?.cancel()
        responseListenerTask?.cancel()
        retransmissionTask?.cancel()
        reconnectionTask?.cancel()
        relaySwitchTask?.cancel()
        initialLoad?.cancel()
    }
    
    // MARK: - Connection Management
    
    /// Connects to a remote signer using a bunker:// URI.
    ///
    /// This is the bunker-initiated flow where the signer provides credentials to the client.
    ///
    /// - Parameters:
    ///   - uri: A bunker URI in the format `bunker://<pubkey>?relay=...&secret=...`
    ///   - alias: Optional human-readable name for this connection
    ///   - permissions: Permissions to ask the signer for up front, so the
    ///     user is not prompted for each request they cover
    ///   - metadata: How this app describes itself to the signer. A
    ///     `bunker://` URI says nothing about the client, so without this
    ///     the signer can only show the user an anonymous key.
    ///
    /// - Throws: `NIP46.NIP46Error.unauthorized` if the signer does not take
    ///   the link; another `NIP46.NIP46Error` if the connection fails for
    ///   another reason. A signer may also leave a link that has been used
    ///   before without an answer, and then this is `.timeout`
    ///
    /// ## Example
    ///
    /// ```swift
    /// let uri = "bunker://abc123...?relay=wss://relay.example.com&secret=xyz"
    /// try await signerManager.connect(
    ///     bunkerURI: uri,
    ///     alias: "My Signer",
    ///     metadata: NIP46.ClientMetadata(name: "My App", url: "https://myapp.example.com")
    /// )
    /// ```
    public func connect(
        bunkerURI uri: String,
        alias: String? = nil,
        permissions: [NIP46.Permission]? = nil,
        metadata: NIP46.ClientMetadata? = nil
    ) async throws {
        guard let bunkerURI = NIP46.BunkerURI(from: uri) else {
            throw NIP46.NIP46Error.invalidURI
        }
        
        await initialLoad?.value
        connectionState = .connecting
        isLoading = true
        defer { isLoading = false }
        
        do {
            // Generate or load client keypair
            let clientKP = try await clientKeyPair(forPairingWith: bunkerURI.signerPubkey)
            self.clientKeyPair = clientKP
            await installAuthenticator(clientKeyPair: clientKP)
            try await useRelays(bunkerURI.relays)
            
            // Listening before the relays are dialed: each is asked for the
            // signer's responses the moment it connects, and the connect
            // request goes out as soon as one of them has.
            try await subscribeToResponses(signerPubkey: bunkerURI.signerPubkey, clientKeyPair: clientKP)
            await relayPool.connectToAnyRelay()
            
            // Send connect request
            let connectRequest = NIP46.connectRequest(
                signerPubkey: bunkerURI.signerPubkey,
                secret: bunkerURI.secret,
                permissions: permissions,
                metadata: metadata
            )
            
            let response = try await sendRequest(
                connectRequest,
                signerPubkey: bunkerURI.signerPubkey,
                clientKeyPair: clientKP
            )
            
            // A signer accepts with "ack", or by echoing the secret. Anything
            // else is not an acceptance, whether or not it names an error.
            guard let result = response.result, result == "ack" || result == bunkerURI.secret else {
                nip46Logger.warning("The signer did not accept the connection", metadata: LogMetadata([
                    "reason": response.error ?? "none given"
                ]))
                throw response.error { _ in .unauthorized } ?? .unauthorized
            }
            
            // Create and store connection
            var connection = SignerConnection(
                signerPubkey: bunkerURI.signerPubkey,
                relays: bunkerURI.relays,
                secret: bunkerURI.secret,
                alias: alias
            )
            
            // Get the user's public key
            let userPubkey = try await requestUserPublicKey(
                signerPubkey: bunkerURI.signerPubkey,
                clientKeyPair: clientKP
            )
            connection.userPubkey = userPubkey
            self.userPublicKey = userPubkey
            
            // The key is stored only now, with the connection it belongs to.
            // Stored any earlier, a failed attempt would have replaced the
            // key an existing pairing still depends on.
            activeConnection = connection
            await saveConnection()
            await saveClientKeyPair()
            
            connectionState = .connected
            lastResponseAt = Date()
            askSignerForRelays()
            
            nip46Logger.info("Connected to remote signer", metadata: LogMetadata([
                "signer": bunkerURI.signerPubkey.prefix(8).description,
                "relays": String(bunkerURI.relays.count)
            ]))
            
        } catch {
            connectionState = .failed(error.localizedDescription)
            lastError = error
            throw error
        }
    }
    
    /// Creates a nostrconnect:// URI for the signer to connect to.
    ///
    /// Use this for the client-initiated flow where your app displays a QR code
    /// for the user to scan with their signer application.
    ///
    /// - Parameters:
    ///   - relays: Relay URLs where the client is listening
    ///   - permissions: Optional permissions to request
    ///   - name: Optional application name
    ///   - url: Optional application URL
    ///   - image: Optional application image URL
    ///
    /// - Returns: A `NostrConnectURI` that can be displayed as a QR code
    ///
    /// ## Example
    ///
    /// ```swift
    /// let uri = try signerManager.createNostrConnectURI(
    ///     relays: ["wss://relay.example.com"],
    ///     permissions: [NIP46.Permission(method: .signEvent)],
    ///     name: "My App"
    /// )
    /// // Display uri.toString() as QR code
    /// ```
    public func createNostrConnectURI(
        relays: [String],
        permissions: [NIP46.Permission]? = nil,
        name: String? = nil,
        url: String? = nil,
        image: String? = nil
    ) throws -> NIP46.NostrConnectURI {
        // Reuse the stored client keypair when one exists — regenerating on
        // every call would orphan a previously displayed QR code.
        let clientKP: KeyPair
        if let existing = clientKeyPair {
            clientKP = existing
        } else {
            clientKP = try KeyPair.generate()
            self.clientKeyPair = clientKP
        }
        
        // Generate a random secret
        var secretBytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &secretBytes) == errSecSuccess else {
            throw NIP46.NIP46Error.connectionFailed("Failed to generate secret")
        }
        let secret = secretBytes.map { String(format: "%02x", $0) }.joined()
        
        let permString: String?
        if let perms = permissions {
            permString = NIP46.formatPermissions(perms)
        } else {
            permString = nil
        }
        
        return NIP46.NostrConnectURI(
            clientPubkey: clientKP.publicKey,
            relays: relays,
            secret: secret,
            permissions: permString,
            name: name,
            url: url,
            image: image
        )
    }
    
    /// Waits for a remote signer to connect using a nostrconnect:// URI.
    ///
    /// This method blocks until the signer connects or the timeout is reached.
    ///
    /// - Parameters:
    ///   - uri: The NostrConnectURI created by `createNostrConnectURI()`
    ///   - timeout: Maximum time to wait in seconds (default: 300 = 5 minutes)
    ///   - alias: Optional human-readable name for this connection
    ///
    /// - Throws: `NIP46.NIP46Error.timeout` if no connection is established;
    ///   `NIP46.NIP46Error.connectionFailed`, at once, for a URI this manager
    ///   does not have the key of — one made by another manager, or before
    ///   ``logout()`` — because no answer to it could be read
    ///
    /// ## Example
    ///
    /// ```swift
    /// let uri = try signerManager.createNostrConnectURI(relays: ["wss://relay.example.com"])
    /// // Display QR code to user
    /// try await signerManager.waitForConnection(uri: uri, timeout: 120)
    /// // User has connected their signer
    /// ```
    public func waitForConnection(
        uri: NIP46.NostrConnectURI,
        timeout: TimeInterval = 300,
        alias: String? = nil
    ) async throws {
        await initialLoad?.value
        guard let clientKP = clientKeyPair, clientKP.publicKey == uri.clientPubkey else {
            throw NIP46.NIP46Error.connectionFailed("The key this link was made with is not this manager's")
        }
        
        connectionState = .waitingForSigner
        isLoading = true
        defer { isLoading = false }
        
        do {
            await installAuthenticator(clientKeyPair: clientKP)
            try await useRelays(uri.relays)
            
            // Subscribe for incoming connect responses, before the relays
            // are dialed: the signer may answer through whichever of them
            // connects first, and that one must already have been asked.
            let filter = Filter(
                kinds: [EventKind.remoteSigningRequest.rawValue],
                p: [clientKP.publicKey]
            )
            
            let subscription = try await relayPool.walletSubscribe(filters: [filter], id: nil)
            await relayPool.connectToAnyRelay()
            
            // Wait for the signer's connect response. The subscription was
            // opened for this wait alone and is closed however it ends, a
            // cancellation included.
            let outcome: Result<NostrEvent?, any Error>
            do {
                outcome = .success(try await connectResponse(
                    on: subscription,
                    echoing: uri.secret,
                    clientKeyPair: clientKP,
                    timeout: timeout
                ))
            } catch {
                outcome = .failure(error)
            }
            await relayPool.closeSubscription(id: subscription.id)
            
            guard let connectEvent = try outcome.get() else {
                connectionState = .failed("Connection timed out")
                throw NIP46.NIP46Error.timeout
            }
            
            // Create connection from the event
            var connection = SignerConnection(
                signerPubkey: connectEvent.pubkey,
                relays: uri.relays,
                secret: uri.secret,
                alias: alias
            )
            
            // Subscribe to responses from this signer
            try await subscribeToResponses(signerPubkey: connectEvent.pubkey, clientKeyPair: clientKP)
            
            // Get the user's public key
            let userPubkey = try await requestUserPublicKey(
                signerPubkey: connectEvent.pubkey,
                clientKeyPair: clientKP
            )
            connection.userPubkey = userPubkey
            self.userPublicKey = userPubkey
            
            // The connection and the key it was made with are in use, and
            // stored, together.
            clientKeyPair = clientKP
            activeConnection = connection
            await saveConnection()
            await saveClientKeyPair()
            
            connectionState = .connected
            lastResponseAt = Date()
            askSignerForRelays()
            
            nip46Logger.info("Remote signer connected", metadata: LogMetadata([
                "signer": connectEvent.pubkey.prefix(8).description
            ]))
            
        } catch {
            connectionState = .failed(error.localizedDescription)
            lastError = error
            throw error
        }
    }
    
    /// Disconnects from the remote signer.
    ///
    /// This closes all subscriptions and clears the active connection. The
    /// pairing itself stays in the Keychain, so ``reconnect()`` brings the
    /// connection back — in this launch or a later one. To end the pairing
    /// for good, use ``logout()``.
    public func disconnect() async {
        await initialLoad?.value
        connectionState = .disconnected
        resumeIsOwed = false

        // A reconnection attempt waiting out its backoff must not undo this.
        cancelReconnection()
        relaySwitchTask?.cancel()
        relaySwitchTask = nil
        asksForRelaysWhenSignerAnswers = false
        retransmissionTask?.cancel()
        retransmissionTask = nil

        // Cancel response listener
        responseListenerTask?.cancel()
        responseListenerTask = nil

        // Fail any in-flight requests immediately rather than letting their
        // timeouts fire half a minute from now.
        failAllPendingRequests(with: NIP46.NIP46Error.signerDisconnected)

        if let responseSubscription = responseSubscription {
            await relayPool.closeSubscription(id: responseSubscription)
            self.responseSubscription = nil
        }

        // Disconnect from relays
        await relayPool.disconnectAll()

        // Clear state
        activeConnection = nil
        userPublicKey = nil

        nip46Logger.info("Disconnected from remote signer")
    }
    
    /// Ends the pairing with the remote signer and forgets it.
    ///
    /// The signer is told, so that it can drop the session on its side, and
    /// then the connection and the client key made for it are deleted from
    /// the Keychain. Nothing is left for ``reconnect()`` to restore: to use
    /// a signer again, connect with a new `bunker://` or `nostrconnect://`
    /// URI, which also gets a new client key.
    ///
    /// Telling the signer is best effort — it may be unreachable, or not
    /// know the method. Forgetting the pairing does not depend on it.
    ///
    /// - Parameter tellingSigner: Whether the signer is told, which is waited
    ///   for. There is no point in it when the signer has said that it does
    ///   not know this client (`NIP46.NIP46Error.unauthorized`).
    ///
    /// - Throws: An error from the Keychain if the stored pairing could not
    ///   be deleted. The connection is closed and forgotten in memory either
    ///   way.
    public func logout(tellingSigner: Bool = true) async throws {
        await initialLoad?.value
        if tellingSigner, let (connection, clientKP) = try? ensureConnected() {
            _ = try? await sendRequest(
                NIP46.logoutRequest(),
                signerPubkey: connection.signerPubkey,
                clientKeyPair: clientKP,
                timeout: Self.logoutAcknowledgementTimeout,
                countsAsPending: false
            )
        }

        await disconnect()
        clientKeyPair = nil

        // Both are attempted before either failure is reported.
        var failure: (any Error)?
        for key in [connectionKey, clientKeyKey] {
            do {
                try await keychain.remove(key: key)
            } catch {
                nip46Logger.error("Failed to delete \(key) from the Keychain", error: error)
                failure = failure ?? error
            }
        }
        if let failure {
            throw failure
        }

        nip46Logger.info("Logged out of remote signer")
    }
    
    /// Brings the saved pairing back without asking the signer anything.
    ///
    /// Opens the pairing's relays and listens for responses, and leaves the
    /// manager ``ConnectionState/connected``: requests can be made from then
    /// on, whether or not the signer is running. This is the call for app
    /// launch. A signer on a phone is asleep most of the time, and proof that
    /// it is awake — which ``reconnect()`` demands — is not something a
    /// launch can wait for; with ``retransmission`` on, a request made now is
    /// answered when the signer next wakes.
    ///
    /// It is also the point from which ``activeConnection`` and
    /// ``userPublicKey`` can be relied on: the saved pairing has been read
    /// when this returns.
    ///
    /// Calling it while the pairing is already up changes nothing.
    ///
    /// - Returns: `false` if no pairing is saved.
    /// - Throws: `NIP46.NIP46Error` if the saved pairing cannot be used: its
    ///   client key is missing, or none of its relays is a valid address. Or
    ///   the error that kept the Keychain from being read: it is not
    ///   available while the device is locked, and that says nothing about
    ///   whether a pairing is saved. ``refreshConnections()`` then resumes
    ///   once it can be read.
    @discardableResult
    public func resume() async throws -> Bool {
        await initialLoad?.value
        
        // After `disconnect()` there is no connection in memory. It is in
        // the Keychain.
        if activeConnection == nil {
            await loadConnection()
        }
        guard let connection = activeConnection else {
            // A Keychain that cannot be read is not one with nothing in it.
            resumeIsOwed = loadFailure != nil
            if let loadFailure { throw loadFailure }
            return false
        }
        resumeIsOwed = false
        
        // Already up: a pairing in use, or one being made, is left alone.
        if isReadyForRequests, responseSubscription != nil { return true }
        if connectionState == .waitingForSigner || connectionState == .connecting { return true }
        
        let clientKP: KeyPair
        if let storedKeyPair = try? await loadClientKeyPair() {
            clientKP = storedKeyPair
        } else if let existingKeyPair = clientKeyPair {
            clientKP = existingKeyPair
        } else {
            throw NIP46.NIP46Error.connectionFailed("No client keypair available")
        }
        self.clientKeyPair = clientKP
        
        do {
            await installAuthenticator(clientKeyPair: clientKP)
            try await useRelays(connection.relays)
            
            // The first relay to connect is enough to go on, and none at all
            // does not stand in the way either: the pairing is up, and the
            // relays go on being dialed.
            try await subscribeToResponses(signerPubkey: connection.signerPubkey, clientKeyPair: clientKP)
            await relayPool.connectToAnyRelay()
            
            connectionState = .connected
            reconnectionAttempts = 0
            asksForRelaysWhenSignerAnswers = true
            
            nip46Logger.info("Resumed the saved pairing", metadata: LogMetadata([
                "relays": String(connection.relays.count)
            ]))
            return true
        } catch {
            connectionState = .failed(error.localizedDescription)
            lastError = error
            throw error
        }
    }
    
    /// Closes and reopens the relay connections, subscribes again, and sends
    /// every request that is still waiting once more.
    ///
    /// Call it when the app comes back to the front. iOS suspends an app in
    /// the background and its sockets die without notice: they look open,
    /// nothing arrives on them, and what is sent goes nowhere. This replaces
    /// them. Requests that were waiting stay waiting — their callers notice
    /// nothing but the answer.
    ///
    /// While a `nostrconnect://` pairing is being waited for, this is what
    /// lets the signer's answer through after the user switched to the
    /// signer app and back.
    ///
    /// With a pairing that ``resume()`` could not bring up — it failed, or
    /// the Keychain could not be read at the time — this tries again the way
    /// ``resume()`` does. A pairing that was disconnected stays so.
    public func refreshConnections() async {
        await initialLoad?.value
        
        switch connectionState {
        case .connected, .authRequired, .waitingForSigner, .connecting:
            let startedAt = Date()
            await relayPool.disconnectAll()
            await relayPool.connectToAnyRelay()
            
            // The pool sends its subscriptions again on a new connection.
            // One that was lost altogether is made anew.
            if isReadyForRequests, responseSubscription == nil,
               let connection = activeConnection, let clientKP = clientKeyPair {
                try? await subscribeToResponses(signerPubkey: connection.signerPubkey, clientKeyPair: clientKP)
            }
            // What the relay coming back has already sent again is not sent
            // a second time.
            retransmitPendingRequests(sentBefore: startedAt)
            
        case .disconnected:
            // `disconnect()` leaves this state on purpose. Only a pairing
            // that was asked for and could not be read is picked up.
            guard resumeIsOwed else { return }
            _ = try? await resume()
            
        case .failed:
            _ = try? await resume()
        }
    }
    
    /// Reconnects to the previously connected signer and makes sure it
    /// answers.
    ///
    /// Use this to re-establish a connection after ``disconnect()`` or after
    /// network issues, when proof that the signer is reachable is wanted: it
    /// sends a `ping` and fails if no `pong` comes back. To bring a pairing
    /// back whether or not the signer is running — at launch, with a signer
    /// app that may be asleep — use ``resume()``.
    ///
    /// - Throws: `NIP46.NIP46Error` if no previous connection exists or
    ///   reconnection fails; the Keychain's own error if it could not be read
    ///   to find out.
    public func reconnect() async throws {
        await initialLoad?.value
        
        // After `disconnect()` there is no connection in memory. It is in
        // the Keychain.
        if activeConnection == nil {
            await loadConnection()
        }
        guard let connection = activeConnection else {
            throw loadFailure ?? NIP46.NIP46Error.signerDisconnected
        }
        
        // The stored key is the one the stored pairing was made with. A key
        // that is only in memory may belong to a pairing that was started
        // since and never finished.
        let clientKP: KeyPair
        if let storedKeyPair = try? await loadClientKeyPair() {
            clientKP = storedKeyPair
        } else if let existingKeyPair = clientKeyPair {
            clientKP = existingKeyPair
        } else {
            throw NIP46.NIP46Error.connectionFailed("No client keypair available")
        }
        self.clientKeyPair = clientKP
        
        connectionState = .connecting
        
        do {
            await installAuthenticator(clientKeyPair: clientKP)
            try await useRelays(connection.relays)
            
            // Re-subscribe to responses, then reconnect to relays: the ping
            // goes out as soon as one of them is up.
            try await subscribeToResponses(signerPubkey: connection.signerPubkey, clientKeyPair: clientKP)
            await relayPool.connectToAnyRelay()
            
            // Verify connection with ping
            let pingResponse = try await sendRequest(
                NIP46.pingRequest(),
                signerPubkey: connection.signerPubkey,
                clientKeyPair: clientKP
            )
            
            guard pingResponse.result == "pong" else {
                throw NIP46.NIP46Error.connectionFailed("Ping failed")
            }
            
            connectionState = .connected
            reconnectionAttempts = 0
            lastResponseAt = Date()
            askSignerForRelays()
            
            nip46Logger.info("Reconnected to remote signer")
            
        } catch {
            connectionState = .failed(error.localizedDescription)
            lastError = error
            throw error
        }
    }
    
    // MARK: - Relays
    
    /// Asks the signer which relays the connection should use, and moves to
    /// them.
    ///
    /// The signer is the one that decides where the two of them talk: the
    /// relays in a `bunker://` URI may have been retired since it was made,
    /// and those in a `nostrconnect://` URI were this app's pick, not the
    /// signer's. The manager asks on its own each time a connection is
    /// established; call this to ask again in between.
    ///
    /// The connection moves only if at least one of the relays the signer
    /// names can be reached. Otherwise it stays where it works.
    ///
    /// - Parameter timeout: How long to wait for the signer, when the
    ///   method's usual timeout from ``requestTimeouts`` is not the right one.
    /// - Returns: Whether the connection moved to a different set of relays.
    /// - Throws: `NIP46.NIP46Error` if the signer could not be asked, does
    ///   not know the method, or named relays none of which can be reached.
    @discardableResult
    public func switchRelays(timeout: TimeInterval? = nil) async throws -> Bool {
        try await switchRelays(timeout: timeout, countsAsPending: true)
    }
    
    private func switchRelays(timeout: TimeInterval?, countsAsPending: Bool) async throws -> Bool {
        let (connection, clientKP) = try ensureConnected()
        
        let response = try await sendRequest(
            NIP46.switchRelaysRequest(),
            signerPubkey: connection.signerPubkey,
            clientKeyPair: clientKP,
            timeout: timeout,
            countsAsPending: countsAsPending
        )
        if let error = response.error(or: NIP46.NIP46Error.methodNotSupported) {
            throw error
        }
        
        guard let relays = NIP46.relays(fromSwitchRelaysResult: response.result),
              Set(relays) != Set(connection.relays) else {
            return false
        }
        
        // The new relays come up before the old ones go, so there is no
        // moment with nowhere to send a request.
        let added = Set(relays).subtracting(connection.relays)
        for relay in added where (try? await relayPool.addRelay(url: relay)) != nil {
            poolRelays.insert(relay)
        }
        await relayPool.connectAll()
        
        guard await !relayPool.connectedRelayURLs.isDisjoint(with: relays) else {
            for relay in added {
                await relayPool.removeRelay(url: relay)
                poolRelays.remove(relay)
            }
            throw NIP46.NIP46Error.connectionFailed("None of the relays the signer named could be reached")
        }
        
        // The connection may have been closed, or replaced, while the relays
        // were being dialed. It is not this one's to change any more then.
        guard activeConnection?.id == connection.id else { return false }
        
        for relay in Set(connection.relays).subtracting(relays) {
            await relayPool.removeRelay(url: relay)
            poolRelays.remove(relay)
        }
        activeConnection?.relays = relays
        await saveConnection()
        
        nip46Logger.info("Moved to the signer's relays", metadata: LogMetadata([
            "relays": String(relays.count)
        ]))
        return true
    }
    
    /// Asks the signer for its relays in the background, as the spec has
    /// clients do whenever a connection is established. Nothing waits on the
    /// answer: a signer that does not know the method says so or says
    /// nothing, and the connection carries on where it is.
    private func askSignerForRelays() {
        asksForRelaysWhenSignerAnswers = false
        relaySwitchTask?.cancel()
        relaySwitchTask = Task { [weak self] in
            _ = try? await self?.switchRelays(timeout: Self.relayQuestionTimeout, countsAsPending: false)
        }
    }
    
    /// Has the pool answer relays' NIP-42 challenges as this client. Some
    /// relays only carry remote-signing traffic for authenticated clients.
    private func installAuthenticator(clientKeyPair: KeyPair) async {
        await relayPool.setAuthenticator { challenge in
            try CoreNostr.authenticate(challenge: challenge, keyPair: clientKeyPair)
        }
    }
    
    /// Makes the pool hold `relays`, and none the manager added for another
    /// pairing.
    ///
    /// Relays belong to a pairing. Left in the pool, those of an earlier one
    /// — or of an attempt that came to nothing — would be dialed along with
    /// the new one's and sent every request meant for the new signer.
    ///
    /// A relay that cannot be used is passed over, as long as one can.
    ///
    /// - Throws: `NIP46.NIP46Error.connectionFailed` if none of `relays`
    ///   could be added to the pool.
    private func useRelays(_ relays: [String]) async throws {
        for stale in poolRelays.subtracting(relays) {
            await relayPool.removeRelay(url: stale)
        }
        poolRelays.formIntersection(relays)
        
        for relay in relays {
            do {
                try await relayPool.addRelay(url: relay)
                poolRelays.insert(relay)
            } catch {
                nip46Logger.warning("Not using relay \(relay): \(error.localizedDescription)")
            }
        }
        
        guard !poolRelays.isEmpty else {
            throw NIP46.NIP46Error.connectionFailed("None of the pairing's relays can be used")
        }
    }
    
    /// Keeps ``connectedRelays`` in step with the pool.
    private func followRelayStates() {
        relayStateTask = Task { [weak self, relayPool] in
            for await states in await relayPool.relayStates() {
                self?.relayStatesChanged(states)
            }
        }
    }
    
    private func relayStatesChanged(_ states: [String: RelayPool.ConnectionState]) {
        let connected = Set(states.lazy.filter { $0.value == .connected }.map(\.key))
        guard connected != connectedRelays else { return }
        
        let hadNone = connectedRelays.isEmpty
        connectedRelays = connected
        guard isReadyForRequests else { return }
        
        if connected.isEmpty {
            nip46Logger.warning("No relay of the pairing is connected; they are being dialed again")
        } else if hadNone {
            // A relay is back, and the response subscription is on it again.
            // What was waiting goes out now, not at the next interval —
            // except what went out a moment ago anyway.
            retransmitPendingRequests(sentBefore: Date().addingTimeInterval(-Self.recentSendWindow))
        }
    }
    
    // MARK: - Signing Operations
    
    /// Signs an event using the remote signer.
    ///
    /// The signer will add the `id`, `pubkey`, and `sig` fields to the event.
    ///
    /// - Parameters:
    ///   - event: The unsigned event to sign
    ///   - timeout: How long to wait for the signer, when the method's usual
    ///     timeout from ``requestTimeouts`` is not the right one
    ///
    /// - Returns: The fully signed `NostrEvent`
    ///
    /// - Throws: `NIP46.NIP46Error`: `.declined` if the signer's user said
    ///   no; `.timeout` if nobody decided, whether the signer kept quiet or
    ///   said so, and `.signerDisconnected` if it was stopped before
    ///   anybody had — the event can be put to it again; `.unauthorized` if
    ///   the signer does not know this app any more; `.signingFailed` if
    ///   signing fails
    ///
    /// ## Example
    ///
    /// ```swift
    /// let unsigned = NIP46.UnsignedEvent(
    ///     kind: 1,
    ///     content: "Hello Nostr!",
    ///     tags: []
    /// )
    /// let signed = try await signerManager.signEvent(unsigned)
    /// // signed.sig is now populated
    /// ```
    public func signEvent(_ event: NIP46.UnsignedEvent, timeout: TimeInterval? = nil) async throws -> NostrEvent {
        let userPubkey = activeConnection?.userPubkey
        
        isLoading = true
        defer { isLoading = false }
        
        let request = try NIP46.signEventRequest(event: event)
        let response = try await perform(request, timeout: timeout)
        
        if let error = response.error(or: NIP46.NIP46Error.signingFailed) {
            throw error
        }
        
        guard let signedEventJSON = response.result,
              let data = signedEventJSON.data(using: .utf8) else {
            throw NIP46.NIP46Error.invalidResponse
        }
        
        let signedEvent = try JSONDecoder().decode(NostrEvent.self, from: data)
        
        // The caller is going to publish this as the user's own event, so it
        // has to be one: properly signed, by the user's key, and of the kind
        // that was asked for. Content and tags are not compared — signers
        // built on some libraries add tags derived from the content, and
        // refusing those would refuse events the user did mean to sign.
        guard (try? KeyPair.verifyEvent(signedEvent)) == true,
              signedEvent.kind == event.kind,
              userPubkey.map({ $0 == signedEvent.pubkey }) ?? true else {
            throw NIP46.NIP46Error.signingFailed("The signer returned an event other than the one it was asked to sign")
        }
        
        nip46Logger.debug("Event signed", metadata: LogMetadata([
            "kind": String(signedEvent.kind),
            "id": signedEvent.id.prefix(8).description
        ]))
        
        return signedEvent
    }
    
    /// Gets the user's public key from the remote signer.
    ///
    /// - Parameter timeout: How long to wait for the signer, when the
    ///   method's usual timeout from ``requestTimeouts`` is not the right one.
    ///
    /// - Returns: The user's public key in hex format
    ///
    /// - Throws: `NIP46.NIP46Error` if the request fails
    ///
    /// ## Example
    ///
    /// ```swift
    /// let pubkey = try await signerManager.getPublicKey()
    /// print("User pubkey: \(pubkey)")
    /// ```
    public func getPublicKey(timeout: TimeInterval? = nil) async throws -> String {
        isLoading = true
        defer { isLoading = false }
        
        let request = NIP46.getPublicKeyRequest()
        let response = try await perform(request, timeout: timeout)
        
        if let error = response.error(or: NIP46.NIP46Error.connectionFailed) {
            throw error
        }
        
        guard let pubkey = response.result, Validation.isValidPublicKey(pubkey) else {
            throw NIP46.NIP46Error.invalidResponse
        }
        
        self.userPublicKey = pubkey
        
        return pubkey
    }
    
    /// Pings the remote signer to check connectivity.
    ///
    /// - Parameter timeout: How long to wait for the signer, when the
    ///   method's usual timeout from ``requestTimeouts`` is not the right one.
    ///
    /// - Returns: `true` if the signer responds with "pong"
    ///
    /// - Throws: `NIP46.NIP46Error` if the ping fails
    public func ping(timeout: TimeInterval? = nil) async throws -> Bool {
        let request = NIP46.pingRequest()
        let response = try await perform(request, timeout: timeout)
        
        return response.result == "pong"
    }
    
    /// Whether the signer answers over ``localTransport``.
    ///
    /// A signer on this device need not be the one the app is paired with.
    /// This asks it for a sign of life, and nobody else: nothing goes out
    /// over the relays, whatever comes of it.
    public func isReachableLocally() async -> Bool {
        await localResponse(to: NIP46.pingRequest())?.result == "pong"
    }
    
    // MARK: - Encryption Operations
    
    /// Encrypts plaintext using NIP-04 via the remote signer.
    ///
    /// - Parameters:
    ///   - plaintext: The text to encrypt
    ///   - recipientPubkey: The recipient's public key
    ///   - timeout: How long to wait for the signer, when the method's usual
    ///     timeout from ``requestTimeouts`` is not the right one
    ///
    /// - Returns: The encrypted ciphertext
    ///
    /// - Throws: `NIP46.NIP46Error.encryptionFailed` if encryption fails, and
    ///   what ``signEvent(_:timeout:)`` throws when it is not carried out
    public func nip04Encrypt(plaintext: String, recipientPubkey: String, timeout: TimeInterval? = nil) async throws -> String {
        isLoading = true
        defer { isLoading = false }
        
        let request = NIP46.nip04EncryptRequest(thirdPartyPubkey: recipientPubkey, plaintext: plaintext)
        let response = try await perform(request, timeout: timeout)
        
        if let error = response.error(or: NIP46.NIP46Error.encryptionFailed) {
            throw error
        }
        
        guard let ciphertext = response.result else {
            throw NIP46.NIP46Error.invalidResponse
        }
        
        return ciphertext
    }
    
    /// Decrypts NIP-04 ciphertext via the remote signer.
    ///
    /// - Parameters:
    ///   - ciphertext: The encrypted text
    ///   - senderPubkey: The sender's public key
    ///   - timeout: How long to wait for the signer, when the method's usual
    ///     timeout from ``requestTimeouts`` is not the right one
    ///
    /// - Returns: The decrypted plaintext
    ///
    /// - Throws: `NIP46.NIP46Error.decryptionFailed` if decryption fails, and
    ///   what ``signEvent(_:timeout:)`` throws when it is not carried out
    public func nip04Decrypt(ciphertext: String, senderPubkey: String, timeout: TimeInterval? = nil) async throws -> String {
        isLoading = true
        defer { isLoading = false }
        
        let request = NIP46.nip04DecryptRequest(thirdPartyPubkey: senderPubkey, ciphertext: ciphertext)
        let response = try await perform(request, timeout: timeout)
        
        if let error = response.error(or: NIP46.NIP46Error.decryptionFailed) {
            throw error
        }
        
        guard let plaintext = response.result else {
            throw NIP46.NIP46Error.invalidResponse
        }
        
        return plaintext
    }
    
    /// Encrypts plaintext using NIP-44 via the remote signer.
    ///
    /// - Parameters:
    ///   - plaintext: The text to encrypt
    ///   - recipientPubkey: The recipient's public key
    ///   - timeout: How long to wait for the signer, when the method's usual
    ///     timeout from ``requestTimeouts`` is not the right one
    ///
    /// - Returns: The encrypted ciphertext
    ///
    /// - Throws: `NIP46.NIP46Error.encryptionFailed` if encryption fails, and
    ///   what ``signEvent(_:timeout:)`` throws when it is not carried out
    public func nip44Encrypt(plaintext: String, recipientPubkey: String, timeout: TimeInterval? = nil) async throws -> String {
        isLoading = true
        defer { isLoading = false }
        
        let request = NIP46.nip44EncryptRequest(thirdPartyPubkey: recipientPubkey, plaintext: plaintext)
        let response = try await perform(request, timeout: timeout)
        
        if let error = response.error(or: NIP46.NIP46Error.encryptionFailed) {
            throw error
        }
        
        guard let ciphertext = response.result else {
            throw NIP46.NIP46Error.invalidResponse
        }
        
        return ciphertext
    }
    
    /// Decrypts NIP-44 ciphertext via the remote signer.
    ///
    /// - Parameters:
    ///   - ciphertext: The encrypted text
    ///   - senderPubkey: The sender's public key
    ///   - timeout: How long to wait for the signer, when the method's usual
    ///     timeout from ``requestTimeouts`` is not the right one
    ///
    /// - Returns: The decrypted plaintext
    ///
    /// - Throws: `NIP46.NIP46Error.decryptionFailed` if decryption fails, and
    ///   what ``signEvent(_:timeout:)`` throws when it is not carried out
    public func nip44Decrypt(ciphertext: String, senderPubkey: String, timeout: TimeInterval? = nil) async throws -> String {
        isLoading = true
        defer { isLoading = false }
        
        let request = NIP46.nip44DecryptRequest(thirdPartyPubkey: senderPubkey, ciphertext: ciphertext)
        let response = try await perform(request, timeout: timeout)
        
        if let error = response.error(or: NIP46.NIP46Error.decryptionFailed) {
            throw error
        }
        
        guard let plaintext = response.result else {
            throw NIP46.NIP46Error.invalidResponse
        }
        
        return plaintext
    }
    
    // MARK: - Reconnection
    
    /// Enables or disables automatic reconnection.
    public func setAutoReconnect(enabled: Bool) {
        isAutoReconnectEnabled = enabled
        if !enabled {
            cancelReconnection()
        }
    }
    
    /// Cancels any pending reconnection attempts.
    public func cancelReconnection() {
        reconnectionTask?.cancel()
        reconnectionTask = nil
        reconnectionAttempts = 0
    }
    
    /// Gives the connection up for lost: fails every request that is
    /// waiting, and sets about connecting again from the start.
    ///
    /// There is rarely a reason to call this. A relay that drops is dialed
    /// again without it, the response subscription is put back on it, and
    /// requests that are waiting go on waiting — see ``connectedRelays``.
    /// It is for a transport that has been torn down altogether, which is
    /// also when the manager calls it itself: when the stream of the
    /// signer's responses ends.
    public func handleConnectionLost() {
        guard case .connected = connectionState else { return }

        connectionState = .disconnected
        nip46Logger.warning("Connection lost, attempting to reconnect")

        // In-flight requests can't complete without the subscription; fail
        // them now instead of letting each ride out its full timeout.
        failAllPendingRequests(with: NIP46.NIP46Error.signerDisconnected)

        scheduleReconnection()
    }
    
    // MARK: - Private Methods
    
    private func ensureConnected() throws -> (SignerConnection, KeyPair) {
        guard let connection = activeConnection, isReadyForRequests else {
            throw NIP46.NIP46Error.signerDisconnected
        }
        guard let clientKP = clientKeyPair else {
            throw NIP46.NIP46Error.connectionFailed("Client keypair not initialized")
        }
        return (connection, clientKP)
    }
    
    /// Whether a request can go out now. An auth challenge is a request in
    /// progress on a working connection, so it does not stand in the way of
    /// another.
    private var isReadyForRequests: Bool {
        switch connectionState {
        case .connected, .authRequired:
            true
        case .disconnected, .connecting, .waitingForSigner, .failed:
            false
        }
    }
    
    /// Waits for a signer to take up a `nostrconnect://` URI.
    ///
    /// - Returns: The signer's connect response, or `nil` if none arrived
    ///   within `timeout`.
    private func connectResponse(
        on subscription: WalletSubscription,
        echoing secret: String,
        clientKeyPair: KeyPair,
        timeout: TimeInterval
    ) async throws -> NostrEvent? {
        try await withThrowingTaskGroup(of: NostrEvent?.self) { group in
            defer { group.cancelAll() }
            
            group.addTask {
                for await event in subscription.events {
                    // Whoever answers becomes the signer, so the answer has
                    // to be signed by the key it claims to come from.
                    guard (try? KeyPair.verifyEvent(event)) == true,
                          let response = try? NIP46.parseResponseEvent(
                              event: event,
                              clientSecret: clientKeyPair.privateKey,
                              signerPubkey: event.pubkey
                          ) else { continue }
                    
                    // Spec: the client MUST validate the returned secret.
                    // Accepting a bare "ack" here would let anyone who saw
                    // the QR code race the real signer and hijack the
                    // session.
                    if response.result == secret {
                        return event
                    }
                }
                return nil
            }
            
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                return nil
            }
            
            return try await group.next() ?? nil
        }
    }
    
    /// Asks the signer whose key it signs with, as the last step of
    /// connecting.
    ///
    /// A connection is of no use without the answer — the app would not know
    /// whose events it is asking to have signed — so not getting one fails
    /// the connection.
    private func requestUserPublicKey(signerPubkey: String, clientKeyPair: KeyPair) async throws -> String {
        let response = try await sendRequest(
            NIP46.getPublicKeyRequest(),
            signerPubkey: signerPubkey,
            clientKeyPair: clientKeyPair
        )
        guard let pubkey = response.result, Validation.isValidPublicKey(pubkey) else {
            throw response.error(or: NIP46.NIP46Error.connectionFailed)
                ?? .connectionFailed("The signer did not say whose key it signs with")
        }
        return pubkey
    }
    
    /// Has the signer carry out what the app asked for: over
    /// ``localTransport`` if that brings an answer, over the relays if not.
    private func perform(_ request: NIP46.Request, timeout: TimeInterval?) async throws -> NIP46.Response {
        let signerPubkey = activeConnection?.signerPubkey
        if let response = await localResponse(to: request) {
            return response
        }
        try Task.checkCancellation()
        
        let (connection, clientKP) = try ensureConnected()
        // Asking locally can take seconds, and somebody can have signed out
        // and in again by then. What was to be signed as one of them is not
        // for the other's signer.
        guard connection.signerPubkey == signerPubkey else {
            throw NIP46.NIP46Error.signerDisconnected
        }
        
        // The limit is there for the relays' sake: what does not go through
        // them is not counted.
        try enforceRateLimit()
        
        return try await sendRequest(
            request,
            signerPubkey: connection.signerPubkey,
            clientKeyPair: clientKP,
            timeout: timeout
        )
    }
    
    /// The signer's answer to `request` over ``localTransport``, if there is
    /// one and it holds up.
    private func localResponse(to request: NIP46.Request) async -> NIP46.Response? {
        guard let localTransport, let connection = activeConnection, let clientKP = clientKeyPair,
              let requestEvent = try? NIP46.createRequestEvent(
                  request: request,
                  signerPubkey: connection.signerPubkey,
                  clientKeyPair: clientKP
              ),
              let answer = await localTransport.answer(to: requestEvent),
              let response = authenticResponse(
                  in: answer,
                  signerPubkey: connection.signerPubkey,
                  clientSecret: clientKP.privateKey
              ),
              response.id == request.id,
              // Not an answer yet, and the one that follows it would have no
              // way to get here.
              !response.isAuthChallenge else { return nil }
        
        lastResponseAt = Date()
        return response
    }
    
    /// The response in `event`, if the signer wrote it.
    ///
    /// Being able to decrypt an event proves nothing about who wrote it:
    /// requests and responses are encrypted under the same key, so whoever
    /// carries them can hand the client its own request back.
    private func authenticResponse(
        in event: NostrEvent,
        signerPubkey: String,
        clientSecret: String
    ) -> NIP46.Response? {
        guard event.pubkey == signerPubkey,
              event.kind == EventKind.remoteSigningRequest.rawValue,
              (try? KeyPair.verifyEvent(event)) == true else { return nil }
        
        return try? NIP46.parseResponseEvent(event: event, clientSecret: clientSecret, signerPubkey: signerPubkey)
    }
    
    private func enforceRateLimit() throws {
        guard rateLimiter.consume() else {
            throw RateLimitExceeded(maxRequestsPerMinute: maxRequestsPerMinute)
        }
    }
    
    /// Establishes the standing response subscription and its router.
    ///
    /// One subscription serves every request for the connection's lifetime.
    /// Responses are matched to waiting requests by id — no per-request
    /// subscription churn against the relays.
    ///
    /// - Parameter clientKeyPair: The key the requests are made with. The
    ///   signer answers to that one, whichever this manager has come to hold
    ///   in the meantime.
    private func subscribeToResponses(signerPubkey: String, clientKeyPair: KeyPair) async throws {
        // Cancel existing subscription
        responseListenerTask?.cancel()
        responseListenerTask = nil
        if let existing = responseSubscription {
            await relayPool.closeSubscription(id: existing)
            responseSubscription = nil
        }

        // Subscribe to responses addressed to us
        let filter = Filter(
            authors: [signerPubkey],
            kinds: [EventKind.remoteSigningRequest.rawValue],
            p: [clientKeyPair.publicKey]
        )

        let subscription = try await relayPool.walletSubscribe(filters: [filter], id: nil)
        responseSubscription = subscription.id

        let clientSecret = clientKeyPair.privateKey
        responseListenerTask = Task { [weak self] in
            for await event in subscription.events {
                guard let self else { return }
                self.routeResponseEvent(event, signerPubkey: signerPubkey, clientSecret: clientSecret)
            }
            // The stream terminated: the subscription was closed or the pool
            // was torn down underneath us. If this is still the active
            // subscription, the connection is effectively lost.
            self?.responseStreamEnded(subscriptionID: subscription.id)
        }
    }

    /// Routes one incoming event to the request waiting on it.
    private func routeResponseEvent(_ event: NostrEvent, signerPubkey: String, clientSecret: String) {
        // The subscription asks for this author alone, but a relay sends what
        // it pleases.
        guard let response = authenticResponse(
            in: event,
            signerPubkey: signerPubkey,
            clientSecret: clientSecret
        ) else { return }

        // The signer is there. A pairing that was resumed without a word to
        // it can ask now what a connection normally asks at once.
        lastResponseAt = Date()
        if asksForRelaysWhenSignerAnswers, connectionState == .connected {
            askSignerForRelays()
        }

        // An auth challenge is not the answer. The real response follows
        // under the same id, so the challenge neither settles the request
        // nor uses up its id in the dedup window.
        if response.isAuthChallenge {
            noteAuthChallenge(response)
            return
        }

        guard processedResponses.insert(response.id) else { return }
        settleRequest(response.id, with: .success(response))
    }

    /// Records that the signer wants the user to authenticate before it
    /// answers a request, and gives them time to.
    private func noteAuthChallenge(_ challenge: NIP46.Response) {
        // The app is going to open this, and it was written by the signer:
        // only a web address is passed on.
        guard let url = challenge.authURL,
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              var pending = pendingRequests[challenge.id] else { return }

        pending.timeout.cancel()
        pending.timeout = timeoutTask(for: challenge.id, after: requestTimeouts.authentication)
        pending.authChallenge = PendingAuthChallenge(
            url: url,
            displacedState: pending.authChallenge?.displacedState ?? connectionState
        )
        pendingRequests[challenge.id] = pending

        connectionState = .authRequired(url)
    }

    private func responseStreamEnded(subscriptionID: String) {
        guard responseSubscription == subscriptionID else { return }
        responseSubscription = nil
        handleConnectionLost()
    }

    /// Ends a request, resuming whoever is waiting on it with `result`.
    ///
    /// Everything that can end a request comes through here — its response,
    /// its timeout, a failed publish, cancellation, teardown — and whichever
    /// gets here first is the one that counts.
    private func settleRequest(_ requestID: String, with result: Result<NIP46.Response, any Error>) {
        guard let pending = pendingRequests.removeValue(forKey: requestID) else { return }
        pending.timeout.cancel()

        // The request's auth challenge is over with it. Unless the connection
        // has moved on in the meantime, it goes back to how it was.
        if let challenge = pending.authChallenge, connectionState == .authRequired(challenge.url) {
            connectionState = challenge.displacedState
        }

        pending.continuation.resume(with: result)
    }

    /// Fails every in-flight request with `error`.
    private func failAllPendingRequests(with error: Error) {
        for requestID in Array(pendingRequests.keys) {
            settleRequest(requestID, with: .failure(error))
        }
    }

    /// Sends `request` to the signer and waits for its response.
    ///
    /// - Parameter timeout: How long to wait, when the method's usual timeout
    ///   from ``requestTimeouts`` is not the right one.
    private func sendRequest(
        _ request: NIP46.Request,
        signerPubkey: String,
        clientKeyPair: KeyPair,
        timeout: TimeInterval? = nil,
        countsAsPending: Bool = true
    ) async throws -> NIP46.Response {
        // Create request event
        let requestEvent = try NIP46.createRequestEvent(
            request: request,
            signerPubkey: signerPubkey,
            clientKeyPair: clientKeyPair
        )

        nip46Logger.debug("Sending request", metadata: LogMetadata([
            "method": request.method,
            "id": request.id.prefix(8).description
        ]))

        // The standing response subscription must be live before the request
        // goes out, or a fast signer's response can slip past us.
        if responseSubscription == nil {
            try await subscribeToResponses(signerPubkey: signerPubkey, clientKeyPair: clientKeyPair)
        }

        let requestID = request.id
        let timeout = timeout ?? requestTimeouts.timeout(forMethod: request.method)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NIP46.Response, Error>) in
                // The waiter is in place before the request leaves. A relay
                // can deliver the response while the publish is still
                // waiting for another relay to acknowledge the request, and
                // a response nobody is waiting for is thrown away.
                pendingRequests[requestID] = PendingRequest(
                    continuation: continuation,
                    request: request,
                    signerPubkey: signerPubkey,
                    clientKeyPair: clientKeyPair,
                    countsAsPending: countsAsPending,
                    lastSentAt: Date(),
                    timeout: timeoutTask(for: requestID, after: timeout)
                )
                publish(requestEvent, for: requestID)
                startRetransmissionIfNeeded()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.settleRequest(requestID, with: .failure(CancellationError()))
            }
        }
    }

    /// Publishes a request, failing it at once if no relay can have taken it
    /// and it is not going to be sent again.
    private func publish(_ requestEvent: NostrEvent, for requestID: String) {
        Task { [weak self, relayPool] in
            let results = await relayPool.publish(requestEvent, until: .firstAcceptance)
            guard !results.mayHaveBeenDelivered else { return }

            // No relay was there to take it: the connections are down, or
            // went down under the event — which is where an app back from the
            // background finds itself. A request that is repeated goes out
            // again once they are up. A relay that took the event and said no
            // is another matter: it would say no to the repeat as well.
            let wasRejected = results.contains(where: \.wasRejectedByRelay)
            if !wasRejected, self?.willBeRepeated(requestID) == true {
                // It reached nobody, so it has not really been sent: it goes
                // out at the first chance — a relay coming back, the next
                // round of repeats — and not a full interval from now.
                self?.pendingRequests[requestID]?.lastSentAt = .distantPast
                return
            }

            // Say why, when a relay gave its reason for refusing.
            let refusal = results.lazy.compactMap(\.message).first.map { ": \($0)" } ?? ""
            self?.settleRequest(requestID, with: .failure(
                NIP46.NIP46Error.connectionFailed("Failed to publish request to any relay\(refusal)")
            ))
        }
    }

    // MARK: - Retransmission
    
    /// Whether the request, if it stays unanswered, is published again.
    private func willBeRepeated(_ requestID: String) -> Bool {
        retransmission.isEnabled && pendingRequests[requestID]?.isRepeatable == true
    }
    
    /// Starts the loop that repeats waiting requests, unless it is running
    /// or there is nothing for it to do.
    private func startRetransmissionIfNeeded() {
        guard retransmission.isEnabled, retransmissionTask == nil,
              pendingRequests.values.contains(where: \.isRepeatable) else { return }
        
        retransmissionTask = Task { [weak self] in
            while let interval = self?.retransmission.interval {
                // Never a busy loop, whatever interval was set.
                try? await Task.sleep(for: .seconds(max(interval, 0.1)))
                guard !Task.isCancelled, let self else { return }
                
                self.retransmitPendingRequests(sentBefore: Date().addingTimeInterval(-interval * 0.9))
                
                guard self.retransmission.isEnabled,
                      self.pendingRequests.values.contains(where: \.isRepeatable) else {
                    self.retransmissionTask = nil
                    return
                }
            }
        }
    }
    
    /// Publishes again every repeatable request that is still waiting and was
    /// last sent before `cutoff`.
    ///
    /// Each goes out as a new event — new id, new timestamp, new encryption —
    /// around the same request, id included: relays pass it on as something
    /// they have not seen, and the signer recognises what it is being asked.
    private func retransmitPendingRequests(sentBefore cutoff: Date) {
        guard retransmission.isEnabled else { return }
        
        for (requestID, pending) in pendingRequests where pending.isRepeatable && pending.lastSentAt <= cutoff {
            guard let requestEvent = try? NIP46.createRequestEvent(
                request: pending.request,
                signerPubkey: pending.signerPubkey,
                clientKeyPair: pending.clientKeyPair
            ) else { continue }
            
            pendingRequests[requestID]?.lastSentAt = Date()
            publish(requestEvent, for: requestID)
        }
    }
    
    private func retransmissionSettingsChanged() {
        retransmissionTask?.cancel()
        retransmissionTask = nil
        startRetransmissionIfNeeded()
    }
    
    /// A task that fails the request with a timeout unless it is cancelled
    /// first, which settling the request does.
    private func timeoutTask(for requestID: String, after timeout: TimeInterval) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            self?.settleRequest(requestID, with: .failure(NIP46.NIP46Error.timeout))
        }
    }
    
    private func scheduleReconnection() {
        guard isAutoReconnectEnabled else { return }
        guard activeConnection != nil else { return }
        guard reconnectionAttempts < Self.maxReconnectionAttempts else {
            nip46Logger.error("Maximum reconnection attempts reached", metadata: LogMetadata([
                "attempts": String(reconnectionAttempts)
            ]))
            connectionState = .failed("Connection failed after \(reconnectionAttempts) attempts")
            return
        }
        
        reconnectionTask?.cancel()
        
        let baseDelay = Self.baseReconnectionDelay * pow(2.0, Double(reconnectionAttempts))
        let jitter = Double.random(in: 0...0.3) * baseDelay
        let delay = min(baseDelay + jitter, Self.maxReconnectionDelay)
        
        nip46Logger.info("Scheduling reconnection", metadata: LogMetadata([
            "attempt": String(reconnectionAttempts + 1),
            "delay_seconds": String(format: "%.1f", delay)
        ]))
        
        reconnectionTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                
                guard !Task.isCancelled else { return }
                guard let self = self else { return }
                
                // The attempt was scheduled when the connection went down.
                // Since then the app may have brought it back itself — with
                // `reconnect()`, `resume()` or `refreshConnections()` — or be
                // at it right now. Reconnecting on top of that would take a
                // working connection down again, and fail whatever is asked
                // of it in the meantime.
                switch self.connectionState {
                case .connected, .authRequired:
                    self.reconnectionAttempts = 0
                    return
                case .connecting, .waitingForSigner:
                    // Somebody is at it. Look again later: if they succeed
                    // there is nothing to do, and if they fail it is still
                    // this task's job to recover.
                    self.scheduleReconnection()
                    return
                case .disconnected, .failed:
                    break
                }
                
                self.reconnectionAttempts += 1
                
                do {
                    // A manager that repeats its requests does not need the
                    // signer to prove it is awake before it carries on.
                    if self.retransmission.isEnabled {
                        try await self.resume()
                    } else {
                        try await self.reconnect()
                    }
                    self.reconnectionAttempts = 0
                    nip46Logger.info("Reconnection successful")
                } catch {
                    nip46Logger.warning("Reconnection attempt failed: \(error.localizedDescription)", metadata: LogMetadata([
                        "attempt": String(self.reconnectionAttempts)
                    ]))
                    self.scheduleReconnection()
                }
            } catch {
                // Task cancelled or sleep failed
            }
        }
    }
    
    // MARK: - Persistence
    
    /// The client key to pair with `signerPubkey`.
    ///
    /// The stored key is kept for the signer it was made for, so that signer
    /// goes on recognising this client. A different signer gets a new one:
    /// with the same key, the two signers — and every relay in between —
    /// could tell that both pairings belong to the same installation.
    ///
    /// A new key is not stored here. That happens once the pairing it is for
    /// has succeeded.
    private func clientKeyPair(forPairingWith signerPubkey: String) async throws -> KeyPair {
        let storedPairing = try? JSONDecoder().decode(
            SignerConnection.self,
            from: await keychain.load(key: connectionKey)
        )
        let belongsToAnotherSigner = storedPairing.map { $0.signerPubkey != signerPubkey } ?? false
        
        if !belongsToAnotherSigner, let existing = try? await loadClientKeyPair() {
            return existing
        }
        return try KeyPair.generate()
    }
    
    private func loadClientKeyPair() async throws -> KeyPair {
        let data = try await keychain.load(key: clientKeyKey)
        guard let privateKey = String(data: data, encoding: .utf8) else {
            throw NIP46.NIP46Error.connectionFailed("Invalid stored keypair")
        }
        return try KeyPair(privateKey: privateKey)
    }
    
    private func saveClientKeyPair() async {
        guard let clientKP = clientKeyPair,
              let data = clientKP.privateKey.data(using: .utf8) else { return }
        
        do {
            try await keychain.store(data, forKey: clientKeyKey)
        } catch {
            nip46Logger.error("Failed to save client keypair", error: error)
        }
    }
    
    private func loadConnection() async {
        let saved: Data?
        do {
            saved = try await keychain.loadIfPresent(key: connectionKey)
        } catch {
            // The Keychain could not be read: the device is locked, say.
            // That is not the same as there being no pairing.
            loadFailure = error
            nip46Logger.warning("The saved pairing could not be read, and will be read again")
            return
        }
        loadFailure = nil
        
        guard let saved else { return }
        guard let connection = try? JSONDecoder().decode(SignerConnection.self, from: saved) else {
            nip46Logger.error("The saved pairing could not be decoded")
            return
        }
        activeConnection = connection
        userPublicKey = connection.userPubkey
        
        // Not over a key that is in use already. An app that makes a link as
        // soon as it has a manager gets there first, and that link — which a
        // signer may have by now — is worth nothing without its key.
        guard clientKeyPair == nil, let stored = try? await loadClientKeyPair(), clientKeyPair == nil else { return }
        clientKeyPair = stored
    }
    
    private func saveConnection() async {
        guard let connection = activeConnection else { return }
        
        do {
            let data = try JSONEncoder().encode(connection)
            try await keychain.store(data, forKey: connectionKey)
        } catch {
            nip46Logger.error("Failed to save connection", error: error)
        }
    }
}

// MARK: - Rate Limiter

/// Simple token bucket rate limiter for NIP-46 requests.
private struct SignerRateLimiter {
    private let maxTokens: Double
    private let refillInterval: TimeInterval
    private var availableTokens: Double
    private var lastRefill: Date
    
    init(maxRequestsPerMinute: Int) {
        self.maxTokens = Double(maxRequestsPerMinute)
        self.refillInterval = 60.0
        self.availableTokens = Double(maxRequestsPerMinute)
        self.lastRefill = Date()
    }
    
    mutating func consume() -> Bool {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastRefill)
        if elapsed > 0 {
            let refill = (elapsed / refillInterval) * maxTokens
            availableTokens = min(maxTokens, availableTokens + refill)
            lastRefill = now
        }
        
        if availableTokens >= 1 {
            availableTokens -= 1
            return true
        }
        return false
    }
}

// MARK: - NostrSigner

/// A remote signer is a signer: anything that takes `any NostrSigner` works
/// with a ``RemoteSignerManager`` as it does with a key held locally.
///
/// Every call is a request to the signer, and returns when the signer has
/// answered — which, with a signer that asks its user, can take as long as
/// ``RemoteSignerManager/requestTimeouts`` allows.
extension RemoteSignerManager: NostrSigner {
    /// The user's public key: the one the pairing was made for, without a
    /// request when it is known.
    public func publicKey() async throws -> PublicKey {
        if let userPublicKey { return userPublicKey }
        return try await getPublicKey()
    }
    
    public func sign(_ template: UnsignedEvent) async throws -> NostrEvent {
        try await signEvent(template)
    }
    
    public func nip44Encrypt(_ plaintext: String, to peer: PublicKey) async throws -> String {
        try await nip44Encrypt(plaintext: plaintext, recipientPubkey: peer)
    }
    
    public func nip44Decrypt(_ payload: String, from peer: PublicKey) async throws -> String {
        try await nip44Decrypt(ciphertext: payload, senderPubkey: peer)
    }
    
    public func nip04Encrypt(_ plaintext: String, to peer: PublicKey) async throws -> String {
        try await nip04Encrypt(plaintext: plaintext, recipientPubkey: peer)
    }
    
    public func nip04Decrypt(_ ciphertext: String, from peer: PublicKey) async throws -> String {
        try await nip04Decrypt(ciphertext: ciphertext, senderPubkey: peer)
    }
}
