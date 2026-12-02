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
/// let uri = signerManager.createNostrConnectURI(
///     relays: ["wss://relay.example.com"],
///     name: "My App",
///     permissions: [.init(method: .signEvent)]
/// )
/// // Display URI as QR code
/// try await signerManager.waitForConnection(uri: uri)
/// ```
///
/// ## Example Usage
///
/// ```swift
/// @StateObject private var signerManager = RemoteSignerManager()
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
        /// `switch_relays`. See ``RemoteSignerManager/switchRelays()``.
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
    
    /// The current state of the signer connection.
    public enum ConnectionState: Equatable {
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
        /// and that should arrive before this gives up waiting for it.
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
    
    // MARK: - Private Properties
    
    private let relayPool: any WalletRelayPool
    private let keychain: any WalletStorage
    
    /// Client keypair used for encryption with the signer.
    private var clientKeyPair: KeyPair?

    /// The standing response subscription id. One subscription serves every
    /// request; responses are routed to their waiters by request id.
    private var responseSubscription: String?

    /// Task draining the standing subscription and routing responses.
    private var responseListenerTask: Task<Void, Never>?

    /// A request whose response has not arrived yet.
    private struct PendingRequest {
        let continuation: CheckedContinuation<NIP46.Response, Error>
        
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
    private var relaySwitchTask: Task<Void, Never>?
    
    /// Reconnection state.
    private var reconnectionTask: Task<Void, Never>?
    private var reconnectionAttempts: Int = 0
    private var isAutoReconnectEnabled: Bool = true
    
    // MARK: - Constants
    
    private static let keychainService = "com.nostrkit.nip46"
    private static let connectionKey = "signer_connection"
    private static let clientKeyKey = "client_keypair"
    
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
    /// The manager automatically loads any previously saved connection from the Keychain.
    public init(maxRequestsPerMinute: Int = 30) {
        self.relayPool = RelayPool()
        self.keychain = KeychainWrapper(service: Self.keychainService)
        self.rateLimiter = SignerRateLimiter(maxRequestsPerMinute: maxRequestsPerMinute)
        
        Task {
            await loadConnection()
        }
    }
    
    /// Internal initializer for testing.
    init(
        relayPool: any WalletRelayPool,
        keychain: any WalletStorage,
        maxRequestsPerMinute: Int = 30
    ) {
        self.relayPool = relayPool
        self.keychain = keychain
        self.rateLimiter = SignerRateLimiter(maxRequestsPerMinute: maxRequestsPerMinute)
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
    /// - Throws: `NIP46.NIP46Error` if connection fails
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
        
        connectionState = .connecting
        isLoading = true
        defer { isLoading = false }
        
        do {
            // Generate or load client keypair
            let clientKP = try await clientKeyPair(forPairingWith: bunkerURI.signerPubkey)
            self.clientKeyPair = clientKP
            await installAuthenticator(clientKeyPair: clientKP)
            
            // Add relays
            for relay in bunkerURI.relays {
                try await relayPool.addRelay(url: relay)
            }
            await relayPool.connectAll()
            
            // Subscribe to responses before sending connect request
            try await subscribeToResponses(signerPubkey: bunkerURI.signerPubkey)
            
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
                throw NIP46.NIP46Error.connectionFailed(response.error ?? "The signer did not accept the connection")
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
    /// - Throws: `NIP46.NIP46Error.timeout` if no connection is established
    ///
    /// ## Example
    ///
    /// ```swift
    /// let uri = try signerManager.createNostrConnectURI(...)
    /// // Display QR code to user
    /// try await signerManager.waitForConnection(uri: uri, timeout: 120)
    /// // User has connected their signer
    /// ```
    public func waitForConnection(
        uri: NIP46.NostrConnectURI,
        timeout: TimeInterval = 300,
        alias: String? = nil
    ) async throws {
        guard let clientKP = clientKeyPair else {
            throw NIP46.NIP46Error.connectionFailed("Client keypair not initialized")
        }
        
        connectionState = .waitingForSigner
        isLoading = true
        defer { isLoading = false }
        
        do {
            await installAuthenticator(clientKeyPair: clientKP)
            
            // Add relays
            for relay in uri.relays {
                try await relayPool.addRelay(url: relay)
            }
            await relayPool.connectAll()
            
            // Subscribe for incoming connect responses
            let filter = Filter(
                kinds: [EventKind.remoteSigningRequest.rawValue],
                p: [clientKP.publicKey]
            )
            
            let subscription = try await relayPool.walletSubscribe(filters: [filter], id: nil)
            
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
            try await subscribeToResponses(signerPubkey: connectEvent.pubkey)
            
            // Get the user's public key
            let userPubkey = try await requestUserPublicKey(
                signerPubkey: connectEvent.pubkey,
                clientKeyPair: clientKP
            )
            connection.userPubkey = userPubkey
            self.userPublicKey = userPubkey
            
            activeConnection = connection
            await saveConnection()
            await saveClientKeyPair()
            
            connectionState = .connected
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
        connectionState = .disconnected

        // A reconnection attempt waiting out its backoff must not undo this.
        cancelReconnection()
        relaySwitchTask?.cancel()
        relaySwitchTask = nil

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
    /// - Throws: An error from the Keychain if the stored pairing could not
    ///   be deleted. The connection is closed and forgotten in memory either
    ///   way.
    public func logout() async throws {
        if let (connection, clientKP) = try? ensureConnected() {
            _ = try? await sendRequest(
                NIP46.logoutRequest(),
                signerPubkey: connection.signerPubkey,
                clientKeyPair: clientKP,
                timeout: Self.logoutAcknowledgementTimeout
            )
        }

        await disconnect()
        clientKeyPair = nil

        // Both are attempted before either failure is reported.
        var failure: (any Error)?
        for key in [Self.connectionKey, Self.clientKeyKey] {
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
    
    /// Reconnects to the previously connected signer.
    ///
    /// Use this to re-establish a connection after network issues, after
    /// ``disconnect()``, or at launch to resume the saved pairing.
    ///
    /// - Throws: `NIP46.NIP46Error` if no previous connection exists or reconnection fails
    public func reconnect() async throws {
        // After `disconnect()`, and at launch until the saved pairing has
        // been read, there is no connection in memory. It is in the Keychain.
        if activeConnection == nil {
            await loadConnection()
        }
        guard let connection = activeConnection else {
            throw NIP46.NIP46Error.signerDisconnected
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
            
            // Reconnect to relays
            for relay in connection.relays {
                try await relayPool.addRelay(url: relay)
            }
            await relayPool.connectAll()
            
            // Re-subscribe to responses
            try await subscribeToResponses(signerPubkey: connection.signerPubkey)
            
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
    /// - Returns: Whether the connection moved to a different set of relays.
    /// - Throws: `NIP46.NIP46Error` if the signer could not be asked, does
    ///   not know the method, or named relays none of which can be reached.
    @discardableResult
    public func switchRelays() async throws -> Bool {
        let (connection, clientKP) = try ensureConnected()
        
        let response = try await sendRequest(
            NIP46.switchRelaysRequest(),
            signerPubkey: connection.signerPubkey,
            clientKeyPair: clientKP
        )
        if let error = response.error {
            throw NIP46.NIP46Error.methodNotSupported(error)
        }
        
        guard let relays = NIP46.relays(fromSwitchRelaysResult: response.result),
              Set(relays) != Set(connection.relays) else {
            return false
        }
        
        // The new relays come up before the old ones go, so there is no
        // moment with nowhere to send a request.
        let added = Set(relays).subtracting(connection.relays)
        for relay in added {
            try? await relayPool.addRelay(url: relay)
        }
        await relayPool.connectAll()
        
        guard await !relayPool.connectedRelayURLs.isDisjoint(with: relays) else {
            for relay in added {
                await relayPool.removeRelay(url: relay)
            }
            throw NIP46.NIP46Error.connectionFailed("None of the relays the signer named could be reached")
        }
        
        // The connection may have been closed, or replaced, while the relays
        // were being dialed. It is not this one's to change any more then.
        guard activeConnection?.id == connection.id else { return false }
        
        for relay in Set(connection.relays).subtracting(relays) {
            await relayPool.removeRelay(url: relay)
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
        relaySwitchTask?.cancel()
        relaySwitchTask = Task { [weak self] in
            _ = try? await self?.switchRelays()
        }
    }
    
    /// Has the pool answer relays' NIP-42 challenges as this client. Some
    /// relays only carry remote-signing traffic for authenticated clients.
    private func installAuthenticator(clientKeyPair: KeyPair) async {
        await relayPool.setAuthenticator { challenge in
            try CoreNostr.authenticate(challenge: challenge, keyPair: clientKeyPair)
        }
    }
    
    // MARK: - Signing Operations
    
    /// Signs an event using the remote signer.
    ///
    /// The signer will add the `id`, `pubkey`, and `sig` fields to the event.
    ///
    /// - Parameter event: The unsigned event to sign
    ///
    /// - Returns: The fully signed `NostrEvent`
    ///
    /// - Throws: `NIP46.NIP46Error.signingFailed` if signing fails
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
    public func signEvent(_ event: NIP46.UnsignedEvent) async throws -> NostrEvent {
        let (connection, clientKP) = try ensureConnected()
        try enforceRateLimit()
        
        isLoading = true
        defer { isLoading = false }
        
        let request = try NIP46.signEventRequest(event: event)
        let response = try await sendRequest(
            request,
            signerPubkey: connection.signerPubkey,
            clientKeyPair: clientKP
        )
        
        if let error = response.error {
            throw NIP46.NIP46Error.signingFailed(error)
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
              connection.userPubkey.map({ $0 == signedEvent.pubkey }) ?? true else {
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
    public func getPublicKey() async throws -> String {
        let (connection, clientKP) = try ensureConnected()
        try enforceRateLimit()
        
        isLoading = true
        defer { isLoading = false }
        
        let request = NIP46.getPublicKeyRequest()
        let response = try await sendRequest(
            request,
            signerPubkey: connection.signerPubkey,
            clientKeyPair: clientKP
        )
        
        if let error = response.error {
            throw NIP46.NIP46Error.connectionFailed(error)
        }
        
        guard let pubkey = response.result, Validation.isValidPublicKey(pubkey) else {
            throw NIP46.NIP46Error.invalidResponse
        }
        
        self.userPublicKey = pubkey
        
        return pubkey
    }
    
    /// Pings the remote signer to check connectivity.
    ///
    /// - Returns: `true` if the signer responds with "pong"
    ///
    /// - Throws: `NIP46.NIP46Error` if the ping fails
    public func ping() async throws -> Bool {
        let (connection, clientKP) = try ensureConnected()
        try enforceRateLimit()
        
        let request = NIP46.pingRequest()
        let response = try await sendRequest(
            request,
            signerPubkey: connection.signerPubkey,
            clientKeyPair: clientKP
        )
        
        return response.result == "pong"
    }
    
    // MARK: - Encryption Operations
    
    /// Encrypts plaintext using NIP-04 via the remote signer.
    ///
    /// - Parameters:
    ///   - plaintext: The text to encrypt
    ///   - recipientPubkey: The recipient's public key
    ///
    /// - Returns: The encrypted ciphertext
    ///
    /// - Throws: `NIP46.NIP46Error.encryptionFailed` if encryption fails
    public func nip04Encrypt(plaintext: String, recipientPubkey: String) async throws -> String {
        let (connection, clientKP) = try ensureConnected()
        try enforceRateLimit()
        
        isLoading = true
        defer { isLoading = false }
        
        let request = NIP46.nip04EncryptRequest(thirdPartyPubkey: recipientPubkey, plaintext: plaintext)
        let response = try await sendRequest(
            request,
            signerPubkey: connection.signerPubkey,
            clientKeyPair: clientKP
        )
        
        if let error = response.error {
            throw NIP46.NIP46Error.encryptionFailed(error)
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
    ///
    /// - Returns: The decrypted plaintext
    ///
    /// - Throws: `NIP46.NIP46Error.decryptionFailed` if decryption fails
    public func nip04Decrypt(ciphertext: String, senderPubkey: String) async throws -> String {
        let (connection, clientKP) = try ensureConnected()
        try enforceRateLimit()
        
        isLoading = true
        defer { isLoading = false }
        
        let request = NIP46.nip04DecryptRequest(thirdPartyPubkey: senderPubkey, ciphertext: ciphertext)
        let response = try await sendRequest(
            request,
            signerPubkey: connection.signerPubkey,
            clientKeyPair: clientKP
        )
        
        if let error = response.error {
            throw NIP46.NIP46Error.decryptionFailed(error)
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
    ///
    /// - Returns: The encrypted ciphertext
    ///
    /// - Throws: `NIP46.NIP46Error.encryptionFailed` if encryption fails
    public func nip44Encrypt(plaintext: String, recipientPubkey: String) async throws -> String {
        let (connection, clientKP) = try ensureConnected()
        try enforceRateLimit()
        
        isLoading = true
        defer { isLoading = false }
        
        let request = NIP46.nip44EncryptRequest(thirdPartyPubkey: recipientPubkey, plaintext: plaintext)
        let response = try await sendRequest(
            request,
            signerPubkey: connection.signerPubkey,
            clientKeyPair: clientKP
        )
        
        if let error = response.error {
            throw NIP46.NIP46Error.encryptionFailed(error)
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
    ///
    /// - Returns: The decrypted plaintext
    ///
    /// - Throws: `NIP46.NIP46Error.decryptionFailed` if decryption fails
    public func nip44Decrypt(ciphertext: String, senderPubkey: String) async throws -> String {
        let (connection, clientKP) = try ensureConnected()
        try enforceRateLimit()
        
        isLoading = true
        defer { isLoading = false }
        
        let request = NIP46.nip44DecryptRequest(thirdPartyPubkey: senderPubkey, ciphertext: ciphertext)
        let response = try await sendRequest(
            request,
            signerPubkey: connection.signerPubkey,
            clientKeyPair: clientKP
        )
        
        if let error = response.error {
            throw NIP46.NIP46Error.decryptionFailed(error)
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
    
    /// Called when connection is lost to trigger automatic reconnection.
    ///
    /// Also invoked internally when the standing response subscription's
    /// stream terminates, so reconnection is automatic — apps don't need to
    /// detect drops themselves.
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
            throw NIP46.NIP46Error.connectionFailed(
                response.error ?? "The signer did not say whose key it signs with"
            )
        }
        return pubkey
    }
    
    private func enforceRateLimit() throws {
        guard rateLimiter.consume() else {
            throw NIP46.NIP46Error.connectionFailed("Too many requests. Please wait.")
        }
    }
    
    /// Establishes the standing response subscription and its router.
    ///
    /// One subscription serves every request for the connection's lifetime.
    /// Responses are matched to waiting requests by id — no per-request
    /// subscription churn against the relays.
    private func subscribeToResponses(signerPubkey: String) async throws {
        guard let clientKP = clientKeyPair else { return }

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
            p: [clientKP.publicKey]
        )

        let subscription = try await relayPool.walletSubscribe(filters: [filter], id: nil)
        responseSubscription = subscription.id

        let clientSecret = clientKP.privateKey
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
        // From the signer, and provably so. The subscription asks for this
        // author alone, but a relay sends what it pleases, and being able to
        // decrypt an event proves nothing about who wrote it: requests and
        // responses are encrypted under the same key, so a relay can hand the
        // client its own request back.
        guard event.pubkey == signerPubkey,
              event.kind == EventKind.remoteSigningRequest.rawValue,
              (try? KeyPair.verifyEvent(event)) == true else { return }

        guard let response = try? NIP46.parseResponseEvent(
            event: event,
            clientSecret: clientSecret,
            signerPubkey: signerPubkey
        ) else { return }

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
        timeout: TimeInterval? = nil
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
            try await subscribeToResponses(signerPubkey: signerPubkey)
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
                    timeout: timeoutTask(for: requestID, after: timeout)
                )
                publish(requestEvent, for: requestID)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.settleRequest(requestID, with: .failure(CancellationError()))
            }
        }
    }

    /// Publishes a request, failing it at once if no relay can have taken it.
    private func publish(_ requestEvent: NostrEvent, for requestID: String) {
        Task { [weak self, relayPool] in
            let results = await relayPool.publish(requestEvent, until: .firstAcceptance)
            guard !results.mayHaveBeenDelivered else { return }

            // Say why, when a relay gave its reason for refusing.
            let refusal = results.lazy.compactMap(\.message).first.map { ": \($0)" } ?? ""
            self?.settleRequest(requestID, with: .failure(
                NIP46.NIP46Error.connectionFailed("Failed to publish request to any relay\(refusal)")
            ))
        }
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
                
                self.reconnectionAttempts += 1
                
                do {
                    try await self.reconnect()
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
            from: await keychain.load(key: Self.connectionKey)
        )
        let belongsToAnotherSigner = storedPairing.map { $0.signerPubkey != signerPubkey } ?? false
        
        if !belongsToAnotherSigner, let existing = try? await loadClientKeyPair() {
            return existing
        }
        return try KeyPair.generate()
    }
    
    private func loadClientKeyPair() async throws -> KeyPair {
        let data = try await keychain.load(key: Self.clientKeyKey)
        guard let privateKey = String(data: data, encoding: .utf8) else {
            throw NIP46.NIP46Error.connectionFailed("Invalid stored keypair")
        }
        return try KeyPair(privateKey: privateKey)
    }
    
    private func saveClientKeyPair() async {
        guard let clientKP = clientKeyPair,
              let data = clientKP.privateKey.data(using: .utf8) else { return }
        
        do {
            try await keychain.store(data, forKey: Self.clientKeyKey)
        } catch {
            nip46Logger.error("Failed to save client keypair", error: error)
        }
    }
    
    private func loadConnection() async {
        do {
            let data = try await keychain.load(key: Self.connectionKey)
            let connection = try JSONDecoder().decode(SignerConnection.self, from: data)
            activeConnection = connection
            userPublicKey = connection.userPubkey
            
            // Try to load client keypair
            if let clientKP = try? await loadClientKeyPair() {
                self.clientKeyPair = clientKP
            }
        } catch {
            // No saved connection
        }
    }
    
    private func saveConnection() async {
        guard let connection = activeConnection else { return }
        
        do {
            let data = try JSONEncoder().encode(connection)
            try await keychain.store(data, forKey: Self.connectionKey)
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
