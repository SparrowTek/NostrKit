//
//  WalletConnectManager.swift
//  NostrKit
//
//  Created by Nostr Team on 1/12/25.
//

import Foundation
import CoreNostr
import OSLog

// MARK: - RelayPool Conformance

extension RelayPool: WalletRelayPool {
    var hasConnectedRelay: Bool {
        !connectedRelays.isEmpty
    }

    var connectedRelayURLs: Set<String> {
        Set(connectedRelays.map(\.url))
    }

    func addRelay(url: String) async throws {
        _ = try self.addRelay(url: url, metadata: nil)
    }

    func walletSubscribe(filters: [Filter], id: String?) async throws -> WalletSubscription {
        let poolSubscription = try await subscribe(filters: filters, id: id)
        let stream = await poolSubscription.events
        return WalletSubscription(id: poolSubscription.id, events: stream)
    }

    func storedEvents(matching filters: [Filter], timeout: TimeInterval) async throws -> [NostrEvent] {
        try await fetchEvents(matching: filters, timeout: timeout)
    }
}

// MARK: - KeychainWrapper conformance

extension KeychainWrapper: WalletStorage {
    func store(_ data: Data, forKey key: String) async throws {
        try self.save(data, forKey: key, requiresBiometrics: false)
    }

    func load(key: String) async throws -> Data {
        try self.load(key: key, context: nil)
    }

    func remove(key: String) async throws {
        try self.delete(key: key)
    }
}

// MARK: - Supporting Types

protocol WalletStorage: Actor {
    func store(_ data: Data, forKey key: String) async throws
    func load(key: String) async throws -> Data
    func remove(key: String) async throws
}

extension WalletStorage {
    /// What is stored under `key`, or `nil` if nothing is.
    ///
    /// - Throws: Whatever kept the store from saying. The Keychain cannot be
    ///   read while the device is locked, and that is not the same as its
    ///   holding nothing: what is there must not be taken for gone, or
    ///   written over, on the strength of it.
    func loadIfPresent(key: String) async throws -> Data? {
        do {
            return try await load(key: key)
        } catch KeychainWrapper.KeychainError.noData {
            return nil
        } catch NostrError.notFound {
            return nil
        }
    }
}

protocol WalletRelayPool: Actor {
    var hasConnectedRelay: Bool { get }
    var connectedRelayURLs: Set<String> { get }
    func addRelay(url: String) async throws
    func removeRelay(url: String) async
    func connectAll() async
    func setAuthenticator(_ handler: (@Sendable (AuthChallenge) async throws -> AuthResponse)?) async
    func publish(_ event: NostrEvent, until completion: RelayPool.PublishCompletion) async -> [RelayPool.PublishResult]
    func walletSubscribe(filters: [Filter], id: String?) async throws -> WalletSubscription
    func closeSubscription(id: String) async
    func disconnectAll() async

    /// The connection state of every relay in the pool, now and as it
    /// changes: see ``RelayPool/relayStates()``.
    func relayStates() -> AsyncStream<[String: RelayPool.ConnectionState]>

    /// The events the pool's relays have stored for `filters`: returned as
    /// soon as every relay that was asked has sent what it has, or after
    /// `timeout` seconds with what arrived until then.
    func storedEvents(matching filters: [Filter], timeout: TimeInterval) async throws -> [NostrEvent]
}

extension WalletRelayPool {
    /// Dials every relay in the pool and returns as soon as one of them is
    /// connected — or when none could be, or `patience` has run out.
    ///
    /// `connectAll()` returns only when every dial has resolved, and a relay
    /// that is down without saying so takes its whole timeout to do that. By
    /// then another has long been ready, which is all that request and
    /// response traffic needs. The dials still under way carry on.
    ///
    /// - Parameter relayURLs: The relays one of which it takes, or `nil` if
    ///   any will do.
    /// - Returns: Whether such a relay is connected.
    @discardableResult
    func connectToAnyRelay(of relayURLs: [String]? = nil, patience: Duration = .seconds(10)) async -> Bool {
        if isConnected(toAnyOf: relayURLs) { return true }

        // Started, not waited for: it returns when the slowest dial has.
        let everyDialResolved = OSAllocatedUnfairLock(initialState: false)
        Task {
            await connectAll()
            everyDialResolved.withLock { $0 = true }
        }

        let clock = ContinuousClock()
        let deadline = clock.now + patience
        while !isConnected(toAnyOf: relayURLs), clock.now < deadline, !Task.isCancelled {
            // Nothing more is going to connect on account of this call.
            if everyDialResolved.withLock({ $0 }) { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return isConnected(toAnyOf: relayURLs)
    }

    private func isConnected(toAnyOf relayURLs: [String]?) -> Bool {
        relayURLs.map { !connectedRelayURLs.isDisjoint(with: $0) } ?? hasConnectedRelay
    }
}

/// Minimal subscription wrapper to decouple WalletConnectManager from the underlying relay pool implementation.
public struct WalletSubscription: Sendable {
    public let id: String
    public let events: AsyncStream<NostrEvent>
}

/// Payment details delivered with a NIP-47 wallet notification.
///
/// Mirrors the notification payload fields defined by NIP-47. Every field the
/// wallet omitted is `nil` — wallets vary in how much they report.
public struct NWCPaymentNotification: Sendable, Equatable {
    /// Whether the payment was incoming or outgoing.
    public let type: NWCTransactionType

    /// The payment state (usually `.settled` for notifications), if reported.
    public let state: NWCTransactionState?

    /// The BOLT11 invoice, if reported.
    public let invoice: String?

    /// The invoice description, if reported.
    public let description: String?

    /// The payment preimage, if reported.
    public let preimage: String?

    /// The payment hash identifying this payment, if reported.
    public let paymentHash: String?

    /// The amount in millisatoshis, if reported.
    public let amount: Int64?

    /// Fees paid in millisatoshis, if reported.
    public let feesPaid: Int64?

    /// When the invoice/payment was created, if reported.
    public let createdAt: Date?

    /// When the payment settled, if reported.
    public let settledAt: Date?

    /// The hash of the invoice's description, if reported.
    public let descriptionHash: String?

    /// When the invoice expires, if reported.
    public let expiresAt: Date?

    /// What the wallet recorded alongside the payment, if reported: a
    /// comment, the payer's details, the zap request of a zap.
    public let metadata: [String: AnyCodable]?

    public init(
        type: NWCTransactionType,
        state: NWCTransactionState? = nil,
        invoice: String? = nil,
        description: String? = nil,
        preimage: String? = nil,
        paymentHash: String? = nil,
        amount: Int64? = nil,
        feesPaid: Int64? = nil,
        createdAt: Date? = nil,
        settledAt: Date? = nil,
        descriptionHash: String? = nil,
        expiresAt: Date? = nil,
        metadata: [String: AnyCodable]? = nil
    ) {
        self.type = type
        self.state = state
        self.invoice = invoice
        self.description = description
        self.preimage = preimage
        self.paymentHash = paymentHash
        self.amount = amount
        self.feesPaid = feesPaid
        self.createdAt = createdAt
        self.settledAt = settledAt
        self.descriptionHash = descriptionHash
        self.expiresAt = expiresAt
        self.metadata = metadata
    }
}

/// A real-time event observed from the active wallet connection.
///
/// Emitted by ``WalletConnectManager/events`` when the wallet sends a NIP-47 notification.
/// This is the public-API counterpart to the on-the-wire ``NWCNotification`` payload —
/// pattern-match on the case and read the attached ``NWCPaymentNotification``
/// rather than fishing through a JSON dictionary.
public enum NWCEvent: Sendable, Equatable {
    /// A payment was received by the wallet.
    case paymentReceived(NWCPaymentNotification)

    /// A payment was sent from the wallet.
    case paymentSent(NWCPaymentNotification)

    /// The payment details attached to the event.
    public var payment: NWCPaymentNotification {
        switch self {
        case .paymentReceived(let payment), .paymentSent(let payment):
            return payment
        }
    }
}

/// Simple token bucket rate limiter used to throttle NWC requests per wallet.
private struct NWCRateLimiter {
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

private extension AnyCodable {
    /// The value as a whole number an `Int64` holds exactly, if it is one.
    ///
    /// JSON numbers decode as `Int`, `UInt64` or `Double` depending on how
    /// they were written and how large they are. The value comes from the
    /// wallet, so every conversion is checked: a number that is not exactly
    /// an `Int64` — a fraction, a magnitude out of range, a NaN — is not an
    /// amount or a timestamp, and reads as missing. Converting one unchecked
    /// traps.
    var int64Value: Int64? {
        switch value {
        case let value as Int64:
            value
        case let value as Int:
            Int64(value)
        case let value as UInt64:
            Int64(exactly: value)
        case let value as UInt:
            Int64(exactly: value)
        case let value as Double:
            Int64(exactly: value)
        default:
            nil
        }
    }

    var stringValue: String? {
        value as? String
    }

    /// The value as a moment given in seconds since 1970, if it is one.
    var dateValue: Date? {
        int64Value.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    /// The strings in the value, if it is a list: what is not a string is
    /// passed over.
    var stringsValue: [String] {
        (value as? [Any])?.compactMap { $0 as? String } ?? []
    }

    /// The value as an object, if it is one.
    var objectValue: [String: AnyCodable]? {
        (value as? [String: Any])?.mapValues { AnyCodable($0) }
    }
}

/// Manages Lightning wallet connections using the Nostr Wallet Connect protocol (NIP-47).
///
/// `WalletConnectManager` provides a complete interface for integrating Lightning payments
/// into your Nostr application. It handles connection management, payment operations,
/// and real-time notifications from wallet services.
///
/// ## Overview
///
/// The manager talks to NWC-compatible wallet services through Nostr relays. Connections
/// are stored in the Keychain; ``resume()`` reads them at launch and takes up the one that
/// was in use. A request made before that — or after an attempt to connect has failed —
/// sets the session up itself, so there is no state to check before asking the wallet for
/// something. When the app returns to the foreground, ``refreshConnections()`` replaces
/// the sockets the system let die while it was away.
///
/// ### Key Features
/// - Multiple wallet connection management
/// - Secure connection storage in Keychain
/// - Real-time payment notifications
/// - Relays that drop are dialed again, and what was missed meanwhile is caught up on
/// - Support for both NIP-04 and NIP-44 encryption
///
/// ## Example Usage
///
/// ```swift
/// // One for the app: `@State` of the app or of its root view
/// let walletManager = WalletConnectManager()
///
/// // At launch: take up the wallet that was in use, if there was one
/// try await walletManager.resume()
///
/// // Connect to a wallet
/// try await walletManager.connect(
///     uri: "nostr+walletconnect://pubkey?relay=wss://relay.com&secret=..."
/// )
///
/// // Pay an invoice
/// let result = try await walletManager.payInvoice("lnbc1000n1...")
/// print("Payment completed with preimage: \(result.preimage)")
///
/// // Check balance
/// let balance = try await walletManager.getBalance()
/// print("Balance: \(balance) millisats")
/// ```
///
/// ## When no answer comes
///
/// A wallet that refuses or fails a request says so, and the call throws its ``NWCError``.
/// A wallet that says nothing is another matter: the call throws a ``RequestFailure``, and
/// unless that is ``RequestFailure/notSent`` the wallet may have done what was asked all the
/// same. For a payment, look it up with ``lookupInvoice(paymentHash:)`` before paying again.
///
/// ## Topics
///
/// ### Essentials
/// - ``resume()``
/// - ``connect(uri:alias:)``
/// - ``disconnect()``
/// - ``payInvoice(_:amount:metadata:)``
/// - ``getBalance()``
///
/// ### Connection Management
/// - ``connections``
/// - ``activeConnection``
/// - ``connectionState``
/// - ``connectedRelays``
/// - ``hasRelayConnection``
/// - ``refreshConnections()``
/// - ``switchConnection(to:)``
/// - ``removeConnection(_:)``
/// - ``reconnect()``
///
/// ### Payment Operations
/// - ``makeInvoice(amount:description:expiry:)``
/// - ``createInvoice(amount:description:descriptionHash:expiry:metadata:)``
/// - ``listTransactions(from:until:limit:offset:unpaid:type:)``
/// - ``lookupInvoice(paymentHash:)``
/// - ``getBudget()``
/// - ``requestTimeout``
/// - ``RequestFailure``
///
/// ### State Observation
/// - ``balance``
/// - ``recentTransactions``
/// - ``isLoading``
/// - ``lastError``
/// - ``events``
///
/// ### Utility Methods
/// - ``supportsMethod(_:)``
/// - ``supportsNotifications``
/// - ``preferredEncryption``
@MainActor
@Observable
public class WalletConnectManager {

    // MARK: - Types

    /// Represents a persistent wallet connection with its metadata and capabilities.
    ///
    /// Each connection stores the NWC URI components and tracks usage statistics.
    /// Connections are automatically persisted to the Keychain for secure storage.
    public struct WalletConnection: Codable, Identifiable, Sendable {
        /// Unique identifier for this connection.
        public let id: String

        /// The parsed NWC connection URI containing wallet pubkey, relays, and secret.
        ///
        /// Updated in place when the user re-pairs with the same wallet service
        /// using a rotated secret or different relays.
        public fileprivate(set) var uri: NWCConnectionURI

        /// Optional human-readable alias for this wallet connection.
        public let alias: String?

        /// Timestamp when this connection was first established.
        public let createdAt: Date

        /// Timestamp of the most recent successful operation with this wallet.
        public var lastUsedAt: Date?

        /// Wallet capabilities including supported methods and encryption schemes.
        ///
        /// This is populated by querying the wallet's info event (kind 13194) after connection.
        public var capabilities: NWCInfo?

        /// Creates a new wallet connection.
        ///
        /// - Parameters:
        ///   - uri: The parsed NWC connection URI
        ///   - alias: Optional human-readable name for this connection
        public init(uri: NWCConnectionURI, alias: String? = nil) {
            self.id = UUID().uuidString
            self.uri = uri
            self.alias = alias
            self.createdAt = Date()
        }
    }

    /// The result of a successful Lightning payment.
    ///
    /// Contains the payment proof (preimage) and optional fee information.
    public struct PaymentResult: Sendable {
        /// The payment preimage serving as proof of payment.
        ///
        /// This 32-byte value is the cryptographic proof that the payment was completed.
        public let preimage: String

        /// The amount of fees paid in millisatoshis, if reported by the wallet.
        public let feesPaid: Int64?

        /// The payment hash: as the wallet gave it, or else as the invoice
        /// that was paid states it.
        public let paymentHash: String?
    }

    /// Represents the current state of the wallet connection.
    ///
    /// Use this to update your UI based on connection status.
    ///
    /// The state is that of the session with the wallet — whether one has
    /// been set up and requests can be made — not of a socket. Relays drop
    /// and are dialed again underneath a session that stays `.connected`;
    /// ``WalletConnectManager/connectedRelays`` says how that stands.
    public enum ConnectionState {
        /// No wallet is in use.
        case disconnected

        /// A wallet is being connected: its relays dialed, what it can do read.
        case connecting

        /// A wallet is in use and requests can be made of it.
        case connected

        /// Connection attempt failed with an error.
        case failed(Error)
    }

    /// Why a request to the wallet got no answer.
    ///
    /// A wallet that answers with a refusal or a failure is a different
    /// matter: that arrives as an ``NWCError`` and says what happened. These
    /// are the cases in which the wallet said nothing — and, in all of them
    /// but ``notSent``, may have done what was asked all the same.
    public enum RequestFailure: Error, LocalizedError, Sendable, Hashable {
        /// No relay took the request. The wallet has not seen it, nothing
        /// has happened, and it is safe to ask again.
        case notSent

        /// The wallet did not answer within
        /// ``WalletConnectManager/requestTimeout``.
        case timedOut

        /// The connection to the wallet's relays was lost while the answer
        /// was awaited — or the wallet was disconnected — and the answer may
        /// have passed in the meantime: relays do not keep answers for later.
        case connectionLost

        /// Whether the wallet may have carried the request out although no
        /// answer arrived.
        ///
        /// For a payment that means: look it up, with
        /// ``WalletConnectManager/lookupInvoice(paymentHash:)``, before
        /// paying again.
        public var isOutcomeUnknown: Bool {
            self != .notSent
        }

        public var errorDescription: String? {
            switch self {
            case .notSent:
                "The request could not be sent: none of the wallet's relays is reachable."
            case .timedOut:
                "The wallet did not answer in time."
            case .connectionLost:
                "The connection to the wallet was lost before it answered."
            }
        }
    }

    // MARK: - Published Properties

    /// All wallet connections stored in the Keychain.
    ///
    /// They are read when the manager is made, which takes a moment:
    /// ``resume()`` returns when they are in.
    public private(set) var connections: [WalletConnection] = []

    /// The wallet connection requests go to.
    ///
    /// Changed by ``connect(uri:alias:)``, ``switchConnection(to:)``,
    /// ``disconnect()`` and ``removeConnection(_:)``. At launch it is the
    /// connection that was last in use — once ``resume()`` has read it.
    public private(set) var activeConnection: WalletConnection?

    /// The current connection state of the active wallet.
    ///
    /// Observe this property to update your UI based on connection status.
    /// It describes the session, not the sockets: see ``ConnectionState``.
    public private(set) var connectionState: ConnectionState = .disconnected

    /// The wallet's relays that are connected at this moment.
    ///
    /// A relay that drops is dialed again by itself, and the wallet's
    /// notifications are subscribed to again on it when it is back, so there
    /// is nothing to do about a relay missing here — but it is what to show
    /// when the wallet is not answering.
    public private(set) var connectedRelays: Set<String> = []

    /// Whether any of the wallet's relays is connected at this moment.
    public var hasRelayConnection: Bool {
        !connectedRelays.isEmpty
    }

    /// The last known wallet balance in millisatoshis.
    ///
    /// This value is updated when calling ``getBalance()`` or when receiving payment notifications.
    /// - Note: 1000 millisats = 1 satoshi
    public private(set) var balance: Int64?

    /// Recent transactions fetched from the wallet.
    ///
    /// Updated by calling ``listTransactions(from:until:limit:offset:unpaid:type:)`` or via notifications.
    public private(set) var recentTransactions: [NWCTransaction] = []

    /// Indicates whether an operation the app asked for is in progress.
    ///
    /// Use this to show loading indicators in your UI. What the manager does
    /// of its own accord — reading the balance again after a notification —
    /// does not count.
    public private(set) var isLoading = false

    /// The most recent error that occurred, if any.
    ///
    /// This is set when operations fail and can be used for error reporting.
    public private(set) var lastError: Error?

    /// How long a request waits for the wallet's answer, in seconds.
    ///
    /// Requests carry the same time as their expiration, so that a wallet
    /// does not act on one the app has given up waiting for. A value that is
    /// not a positive number counts as 60.
    public var requestTimeout: TimeInterval = 60

    // MARK: - Private Properties

    private let keychain: any WalletStorage
    private let relayPool: any WalletRelayPool
    private var subscriptions: [String: String] = [:] // requestId -> subscriptionId
    private var notificationSubscription: String?
    private var processedNotifications: [String: Date] = [:]
    private var rateLimiter: NWCRateLimiter
    private var eventContinuations: [UUID: AsyncStream<NWCEvent>.Continuation] = [:]

    // Tasks the manager owns. Not observed, and so within reach of `deinit`.
    @ObservationIgnored private var initialLoad: Task<Void, Never>?
    @ObservationIgnored private var relayStateTask: Task<Void, Never>?
    @ObservationIgnored private var notificationTask: Task<Void, Never>?
    @ObservationIgnored private var stateRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var catchUpRetryTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectionTask: Task<Void, Never>?

    /// How many operations the app asked for are in progress.
    @ObservationIgnored private var operationsInProgress = 0 {
        didSet {
            let isBusy = operationsInProgress > 0
            if isBusy != isLoading {
                isLoading = isBusy
            }
        }
    }

    /// The relays this manager has put into the pool: those of the wallet
    /// connection in use. See ``useRelays(_:as:)``.
    private var poolRelays: Set<String> = []

    /// Whether what the Keychain holds has been read. Until it has, saving
    /// would replace it with whatever happens to be in memory.
    private var hasLoadedConnections = false

    /// Why the Keychain could not be read, if the last attempt failed.
    private var loadFailure: (any Error)?

    /// Counts the changes of wallet session: connecting, reconnecting,
    /// switching, disconnecting. Each takes time, and one that is overtaken
    /// by the next stops where it is rather than finish over it.
    private var sessionChange = 0

    /// How many times a session in use has found itself with no relay
    /// connected. A request compares the count before and after its wait.
    private var outageCount = 0

    /// What the app asked ``listTransactions(from:until:limit:offset:unpaid:type:)``
    /// for.
    private struct TransactionQuery {
        var from: Date?
        var until: Date?
        var limit: Int?
        var offset: Int?
        var unpaid: Bool?
        var type: NWCTransactionType?

        /// What a refresh asks for when the app has not listed transactions
        /// itself.
        static let mostRecent = TransactionQuery(limit: 10)

        /// The query as the parameters of a `list_transactions` request.
        var parameters: [String: AnyCodable] {
            var parameters: [String: AnyCodable] = [:]
            // A date that is not a whole number of seconds an `Int64` holds
            // is no bound at all.
            if let seconds = from.flatMap({ Int64(exactly: $0.timeIntervalSince1970.rounded(.down)) }) {
                parameters["from"] = AnyCodable(seconds)
            }
            if let seconds = until.flatMap({ Int64(exactly: $0.timeIntervalSince1970.rounded(.down)) }) {
                parameters["until"] = AnyCodable(seconds)
            }
            if let limit {
                parameters["limit"] = AnyCodable(limit)
            }
            if let offset {
                parameters["offset"] = AnyCodable(offset)
            }
            if let unpaid {
                parameters["unpaid"] = AnyCodable(unpaid)
            }
            if let type {
                parameters["type"] = AnyCodable(type.rawValue)
            }
            return parameters
        }
    }

    /// The query ``recentTransactions`` currently answers. A refresh repeats
    /// it, so the list the app loaded comes back up to date rather than
    /// replaced by a shorter one.
    private var transactionQuery = TransactionQuery.mostRecent

    /// Whether the app has listed transactions, and so shows a list that a
    /// gap in the notifications leaves out of date.
    private var hasListedTransactions = false

    /// Events from the wallet that have yet to go out on ``events``: each is
    /// handed on when the state it is about has been read again.
    private var undeliveredEvents: [NWCEvent] = []

    /// Whether ``balance`` and ``recentTransactions`` may have fallen behind
    /// with no event to say so: notifications passed while no relay was
    /// connected.
    private var stateIsStale = false

    /// How long the wallet's relays are given to connect: when a session is
    /// set up, and when a request finds none of them connected. Internal so
    /// tests can shorten it.
    var dialPatience: TimeInterval = 10

    /// How long a refresh the manager makes of its own accord waits for the
    /// wallet. Internal so tests can shorten it.
    var refreshTimeout: TimeInterval = 15

    /// How many times in a row the wallet has said nothing when asked for
    /// its state after an outage.
    private var unansweredCatchUps = 0

    /// How long after an unanswered catch-up the next is made, the first
    /// time; twice as long each time after. Internal so tests can shorten it.
    var catchUpRetryPause: TimeInterval = 2

    /// How many times an unanswered catch-up is made again.
    private static let catchUpRetryLimit = 3

    // Reconnection state
    private var reconnectionAttempts: Int = 0
    private var isAutoReconnectEnabled: Bool = true

    /// Maximum age for processed notification IDs before cleanup (1 hour)
    private static let processedIdMaxAge: TimeInterval = 3600

    /// Cache size that triggers pruning of processed notification IDs
    private static let processedIdPruneThreshold = 256

    /// Records an event ID as processed, pruning the cache so it stays bounded
    /// over a long-lived connection.
    private func markProcessed(_ id: String, in cache: inout [String: Date]) {
        let now = Date()
        if cache.count >= Self.processedIdPruneThreshold {
            cache = cache.filter { now.timeIntervalSince($0.value) < Self.processedIdMaxAge }
            if cache.count >= Self.processedIdPruneThreshold {
                // Everything is still fresh — drop the oldest half to bound memory.
                let sorted = cache.sorted { $0.value < $1.value }
                cache = Dictionary(uniqueKeysWithValues: sorted.suffix(sorted.count / 2))
            }
        }
        cache[id] = now
    }

    /// Maximum reconnection attempts before giving up
    private static let maxReconnectionAttempts: Int = 10

    /// Base delay for exponential backoff (1 second)
    private static let baseReconnectionDelay: TimeInterval = 1.0

    /// Maximum delay between reconnection attempts (5 minutes)
    private static let maxReconnectionDelay: TimeInterval = 300.0

    // MARK: - Constants

    private static let keychainService = "com.nostrkit.nwc"
    private static let connectionsKey = "wallet_connections"
    private static let activeConnectionKey = "active_connection"

    /// How long the wallet's relays are given to say what the wallet can do.
    private static let infoTimeout: TimeInterval = 5

    /// How often a request that is waiting for a change of session to be
    /// over looks whether it is.
    private static let sessionPollInterval: Duration = .milliseconds(50)

    /// The longest metadata a wallet keeps, in characters of JSON. Longer
    /// metadata is to be dropped, by the specification's own rule.
    private static let metadataLimit = 4096

    // MARK: - Initialization

    /// Creates a new wallet connect manager instance.
    ///
    /// The saved connections are read from the Keychain straight away, in
    /// the background. Call ``resume()`` to wait for them and to take up the
    /// wallet that was in use.
    ///
    /// - Note: The manager must be used on the main actor for SwiftUI compatibility.
    public init(maxRequestsPerMinute: Int = 30) {
        self.keychain = KeychainWrapper(service: Self.keychainService)
        self.relayPool = RelayPool()
        self.rateLimiter = NWCRateLimiter(maxRequestsPerMinute: maxRequestsPerMinute)

        initialLoad = Task { [weak self] in
            await self?.loadConnections()
        }
        followRelayStates()
    }

    // Internal initializer for testing/custom injection
    init(
        relayPool: any WalletRelayPool,
        keychain: any WalletStorage,
        seedConnections: [WalletConnection]? = nil,
        activeConnectionId: String? = nil,
        maxRequestsPerMinute: Int = 30
    ) {
        self.keychain = keychain
        self.relayPool = relayPool
        self.rateLimiter = NWCRateLimiter(maxRequestsPerMinute: maxRequestsPerMinute)

        if let seedConnections {
            self.connections = seedConnections
            if let activeId = activeConnectionId {
                self.activeConnection = seedConnections.first(where: { $0.id == activeId })
            } else {
                self.activeConnection = seedConnections.first
            }
            // What is seeded is what there is.
            self.hasLoadedConnections = true
        } else {
            initialLoad = Task { [weak self] in
                await self?.loadConnections()
            }
        }
        followRelayStates()
    }

    deinit {
        initialLoad?.cancel()
        relayStateTask?.cancel()
        notificationTask?.cancel()
        stateRefreshTask?.cancel()
        catchUpRetryTask?.cancel()
        reconnectionTask?.cancel()
    }

    // MARK: - Connection Management

    /// Establishes a connection to a Lightning wallet using a NWC URI.
    ///
    /// This method connects to the specified wallet service through the provided relays,
    /// fetches the wallet's capabilities, and stores the connection securely in the Keychain.
    /// The wallet becomes the one in use.
    ///
    /// - Parameters:
    ///   - uri: A NWC connection URI in the format `nostr+walletconnect://pubkey?relay=...&secret=...`
    ///   - alias: An optional human-readable name for this wallet connection
    ///
    /// - Throws:
    ///   - ``NWCError`` with code `.other` if the URI is invalid or none of
    ///     the wallet's relays can be reached
    ///   - `CancellationError` if another change of wallet overtook this one
    ///   - Other network-related errors
    ///
    /// If connecting fails while another wallet is in use, that wallet stays
    /// in use and reachable.
    ///
    /// - Important: The connection URI contains sensitive information and should be obtained
    ///   securely from the user's wallet provider.
    ///
    /// ## Example
    ///
    /// ```swift
    /// do {
    ///     try await walletManager.connect(
    ///         uri: "nostr+walletconnect://abc123...?relay=wss://relay.getalby.com/v1&secret=...",
    ///         alias: "My Alby Wallet"
    ///     )
    ///     print("Connected to wallet!")
    /// } catch {
    ///     print("Connection failed: \(error)")
    /// }
    /// ```
    ///
    /// - Note: The connection process includes:
    ///   1. Parsing and validating the URI
    ///   2. Connecting to specified relays
    ///   3. Fetching wallet capabilities
    ///   4. Storing connection securely
    ///   5. Subscribing to payment notifications
    public func connect(uri: String, alias: String? = nil) async throws {
        guard let nwcURI = NWCConnectionURI(from: uri) else {
            throw NWCError(code: .other, message: "Invalid NWC URI")
        }
        await loadSavedConnections()

        // A wallet service may reuse its pubkey across pairings while rotating
        // the secret (or relays). Adopt the URI from the freshly scanned code —
        // the stored secret may have been revoked on the wallet side.
        if let index = connections.firstIndex(where: { $0.uri.walletPubkey == nwcURI.walletPubkey }) {
            let stored = connections[index]
            let uriChanged = stored.uri.secret != nwcURI.secret
                || stored.uri.relays != nwcURI.relays
                || stored.uri.lud16 != nwcURI.lud16
            if uriChanged {
                connections[index].uri = nwcURI
                if activeConnection?.id == stored.id {
                    activeConnection?.uri = nwcURI
                }
                await saveConnections()
            } else if activeConnection?.id == stored.id, case .connected = connectionState {
                // Already the wallet in use, and connected: nothing to do.
                return
            }
        }

        let change = beginSessionChange()
        // Another wallet that is in use stays in use if this one cannot be
        // connected.
        let servesAnotherWallet = if let active = activeConnection, case .connected = connectionState {
            active.uri.walletPubkey != nwcURI.walletPubkey
        } else {
            false
        }
        connectionState = .connecting

        do {
            try await whileLoading {
                try await openRelays(for: nwcURI, as: change)

                // What the wallet can do is read afresh: what is stored for
                // it may be out of date.
                let capabilities = await fetchWalletInfo(walletPubkey: nwcURI.walletPubkey)
                try ensureCurrent(change)

                var connection = connections.first { $0.uri.walletPubkey == nwcURI.walletPubkey }
                    ?? WalletConnection(uri: nwcURI, alias: alias)
                if let capabilities {
                    connection.capabilities = capabilities
                }
                if let index = connections.firstIndex(where: { $0.id == connection.id }) {
                    connections[index] = connection
                } else {
                    connections.append(connection)
                }

                let replacesAnotherWallet = activeConnection.map { $0.id != connection.id } ?? false
                activate(connection)
                connectionState = .connected
                reconnectionAttempts = 0
                if replacesAnotherWallet {
                    // What was asked of the other wallet went to relays
                    // that are no longer in the pool.
                    await abandonWaitingRequests()
                }
            }
        } catch {
            // Overtaken: whatever came after has the say over the state.
            guard isCurrent(change) else { throw error }

            lastError = error
            if servesAnotherWallet {
                // Nothing has failed for the wallet in use. Its relays are
                // put back, and it carries on.
                await restoreActiveConnectionRelays()
                if isCurrent(change) {
                    connectionState = .connected
                }
            } else {
                connectionState = .failed(error)
                await restoreActiveConnectionRelays()
            }
            throw error
        }

        await saveConnections()
        await saveActiveConnection()
        if isCurrent(change) {
            await subscribeToNotifications()
        }
    }

    /// Reads the saved connections and takes up the one that was in use.
    ///
    /// Call it at launch. The manager starts reading the Keychain when it is
    /// made, and nothing about ``connections`` or ``activeConnection`` is
    /// known until that is done: this returns when it is, with the wallet
    /// connected if there is one. Calling it again while the wallet is
    /// connected changes nothing.
    ///
    /// Requests do not depend on it: one made before this has returned, or
    /// after it has thrown, takes the wallet up itself. What this gives the
    /// app is the state to show — ``connections``, ``activeConnection``,
    /// ``connectionState`` — before anything is asked of the wallet.
    ///
    /// - Returns: `false` if no wallet was in use.
    /// - Throws: The error that kept the Keychain from being read — it is
    ///   not available while the device is locked, and that says nothing
    ///   about whether a wallet is saved — or the error ``reconnect()`` ended
    ///   with. Either way it is worth calling again later.
    @discardableResult
    public func resume() async throws -> Bool {
        await loadSavedConnections()
        if !hasLoadedConnections, let loadFailure {
            throw loadFailure
        }
        guard activeConnection != nil else { return false }

        switch connectionState {
        case .connected, .connecting:
            return true
        case .disconnected, .failed:
            cancelReconnection()
            try await establishSession()
            return true
        }
    }

    /// Closes the connections to the wallet's relays and opens them again.
    ///
    /// Call it when the app comes back to the front. Sockets do not survive
    /// a suspension, and the system does not always say so: one that looks
    /// open can swallow a request without a word. Opening them anew is quick
    /// and leaves no doubt. The wallet's notifications are subscribed to
    /// again on the new connections, and ``balance`` and
    /// ``recentTransactions`` are read again if there is anything in them
    /// to bring up to date, since notifications sent in the meantime are
    /// gone.
    ///
    /// If the wallet was never reached — ``resume()`` failed, there was no
    /// network — this tries again, and ``connectionState`` shows how it went.
    public func refreshConnections() async {
        await loadSavedConnections()
        guard activeConnection != nil else { return }

        switch connectionState {
        case .connecting:
            return
        case .disconnected, .failed:
            cancelReconnection()
            try? await establishSession()
        case .connected:
            await relayPool.disconnectAll()
            await relayPool.connectToAnyRelay()
        }
    }

    // MARK: Session changes

    /// Starts a change of wallet session, overtaking any that is under way.
    private func beginSessionChange() -> Int {
        sessionChange += 1
        return sessionChange
    }

    private func isCurrent(_ change: Int) -> Bool {
        change == sessionChange
    }

    /// Stops a change of session that another has overtaken.
    private func ensureCurrent(_ change: Int) throws {
        guard isCurrent(change) else { throw CancellationError() }
    }

    /// Makes `connection` the one in use. What is known about another
    /// wallet — its balance, its transactions — is not known about this one.
    private func activate(_ connection: WalletConnection) {
        if activeConnection?.id != connection.id {
            forgetWalletState()
        }
        activeConnection = connection
    }

    /// Clears what was read from the wallet in use, and stops what was
    /// under way to keep it current.
    private func forgetWalletState() {
        balance = nil
        recentTransactions = []
        transactionQuery = .mostRecent
        hasListedTransactions = false
        processedNotifications.removeAll()
        undeliveredEvents.removeAll()
        stateIsStale = false
        stateRefreshTask?.cancel()
        stateRefreshTask = nil
        catchUpRetryTask?.cancel()
        catchUpRetryTask = nil
        unansweredCatchUps = 0
    }

    /// Runs `operation` as something the app asked for and is waiting on.
    private func whileLoading<T>(_ operation: () async throws -> T) async rethrows -> T {
        operationsInProgress += 1
        defer { operationsInProgress -= 1 }
        return try await operation()
    }

    /// Has the pool answer relays' NIP-42 challenges as the client of
    /// `uri`. Some wallet relays only serve authenticated clients.
    private func installAuthenticator(for uri: NWCConnectionURI) async {
        guard let clientKeyPair = try? KeyPair(privateKey: uri.secret) else { return }
        await relayPool.setAuthenticator { challenge in
            try CoreNostr.authenticate(challenge: challenge, keyPair: clientKeyPair)
        }
    }

    /// Makes the pool hold `relays`, and none the manager added for another
    /// wallet connection.
    ///
    /// Relays belong to a connection. Left in the pool after a switch, the
    /// previous wallet's relays would be dialed again and sent the new
    /// wallet's requests, and one of them being up would pass for being
    /// connected while nothing the new wallet listens on can be reached.
    ///
    /// - Parameter change: The change of session this is part of, if it is
    ///   one that can be overtaken: it then stops rather than mix its relays
    ///   into its successor's.
    private func useRelays(_ relays: [String], as change: Int? = nil) async throws {
        for stale in poolRelays.subtracting(relays) {
            await relayPool.removeRelay(url: stale)
            poolRelays.remove(stale)
            if let change { try ensureCurrent(change) }
        }

        for relay in relays {
            try await relayPool.addRelay(url: relay)
            poolRelays.insert(relay)
            if let change { try ensureCurrent(change) }
        }
    }

    /// Puts the pool on `uri`'s relays and waits for one of them.
    private func openRelays(for uri: NWCConnectionURI, as change: Int) async throws {
        await installAuthenticator(for: uri)
        try ensureCurrent(change)
        try await useRelays(uri.relays, as: change)
        try await establishRelayConnections(as: change)
    }

    /// Puts the pool back on the active connection's relays, after an attempt
    /// to connect another wallet has failed partway and left it on that
    /// wallet's. The connection that was in use stays the one in use, and
    /// has to stay reachable.
    private func restoreActiveConnectionRelays() async {
        guard let uri = activeConnection?.uri else { return }
        await installAuthenticator(for: uri)
        try? await useRelays(uri.relays)
        dialRelays()
    }

    /// Dials the pool's relays and waits until at least one is connected.
    ///
    /// A dial that loses the race against a cold network stack (common in the
    /// first moments after app launch) leaves the pool empty even though the
    /// relay is reachable moments later. Poll for a connection over a
    /// deadline, nudging failed relays back into a dial every couple of
    /// seconds — `connect(to:)` is idempotent for connected and in-flight
    /// relays, so the nudge never disturbs a socket that is already up or
    /// mid-handshake.
    ///
    /// The dials are started, not waited for. `connectAll()` returns only
    /// once every relay has resolved, and a relay that is down can take the
    /// whole deadline to do that — by which time another has long been ready.
    private func establishRelayConnections(as change: Int) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .wait(seconds: dialPatience))

        dialRelays()
        var lastDial = clock.now

        while true {
            if await relayPool.hasConnectedRelay { return }
            try ensureCurrent(change)
            guard clock.now < deadline else { break }

            if clock.now - lastDial > .seconds(2) {
                dialRelays()
                lastDial = clock.now
            }

            try await Task.sleep(for: .milliseconds(250))
        }

        throw NWCError(code: .other, message: "Unable to reach any wallet relay")
    }

    /// Starts a dial of every relay in the pool without waiting on the outcome.
    private func dialRelays() {
        Task { [relayPool] in
            await relayPool.connectAll()
        }
    }

    /// Disconnects from the currently active wallet.
    ///
    /// This method closes all active subscriptions, disconnects from relays,
    /// and clears the active connection. Requests still waiting for an answer
    /// end with ``RequestFailure/connectionLost``. The connection remains
    /// stored and can be taken up again with ``switchConnection(to:)``.
    ///
    /// - Note: This does not remove the wallet from stored connections.
    ///   Use ``removeConnection(_:)`` to permanently remove a wallet.
    ///
    /// ## Example
    ///
    /// ```swift
    /// await walletManager.disconnect()
    /// // The wallet is now disconnected but still saved
    /// ```
    public func disconnect() async {
        await loadSavedConnections()
        await endSession()
        await saveActiveConnection()
    }

    /// Ends the session with the wallet in use: no wallet is in use
    /// afterwards, nothing is listened for, and the relays are closed.
    private func endSession() async {
        _ = beginSessionChange()
        cancelReconnection()
        connectionState = .disconnected
        activeConnection = nil
        forgetWalletState()

        notificationTask?.cancel()
        notificationTask = nil
        let notifications = notificationSubscription
        notificationSubscription = nil

        await abandonWaitingRequests()
        if let notifications {
            await relayPool.closeSubscription(id: notifications)
        }
        await relayPool.disconnectAll()
    }

    /// Ends the wait of every request that has not been answered: each
    /// fails with ``RequestFailure/connectionLost``.
    private func abandonWaitingRequests() async {
        // Closing a request's subscription ends its wait.
        let waiting = Array(subscriptions.values)
        subscriptions.removeAll()
        for subscription in waiting {
            await relayPool.closeSubscription(id: subscription)
        }
    }

    /// Permanently removes a wallet connection from storage.
    ///
    /// This removes the connection from the Keychain and disconnects if it's currently active.
    ///
    /// - Parameter connection: The wallet connection to remove
    ///
    /// - Note: This action cannot be undone. The user will need to re-enter
    ///   the connection URI to use this wallet again.
    ///
    /// ## Example
    ///
    /// ```swift
    /// if let walletToRemove = walletManager.connections.first {
    ///     await walletManager.removeConnection(walletToRemove)
    /// }
    /// ```
    public func removeConnection(_ connection: WalletConnection) async {
        await loadSavedConnections()
        connections.removeAll { $0.id == connection.id }
        await saveConnections()

        if activeConnection?.id == connection.id {
            await endSession()
            await saveActiveConnection()
        }
    }

    /// Switches the active wallet to a different stored connection.
    ///
    /// This method disconnects from the current wallet (if any) and connects
    /// to the specified wallet connection.
    ///
    /// - Parameter connection: The wallet connection to activate
    ///
    /// - Throws:
    ///   - ``NWCError`` if the connection is not found in stored connections
    ///   - Connection errors if establishing the new connection fails
    ///
    /// ## Example
    ///
    /// ```swift
    /// let current = walletManager.activeConnection?.id
    /// if let other = walletManager.connections.first(where: { $0.id != current }) {
    ///     try await walletManager.switchConnection(to: other)
    /// }
    /// ```
    public func switchConnection(to connection: WalletConnection) async throws {
        await loadSavedConnections()
        // The stored connection, not the caller's copy of it: what the
        // wallet can do may have been learned since the copy was made.
        guard let stored = connections.first(where: { $0.id == connection.id }) else {
            throw NWCError(code: .other, message: "Connection not found")
        }

        await endSession()
        activate(stored)
        await saveActiveConnection()

        try await establishSession()
    }

    /// Reconnects to the currently active wallet.
    ///
    /// Sets the session up again: the wallet's relays, what it can do if
    /// that is not known yet, and its notifications. Relays that are
    /// connected are left as they are — to have every socket opened anew,
    /// as when the app returns from the background, use
    /// ``refreshConnections()``.
    ///
    /// - Throws:
    ///   - ``NWCError`` if no active connection is set, or none of its
    ///     relays can be reached
    ///   - `CancellationError` if another change of wallet overtook this one
    ///
    /// ## Example
    ///
    /// ```swift
    /// // After network recovery
    /// do {
    ///     try await walletManager.reconnect()
    /// } catch {
    ///     print("Reconnection failed: \(error)")
    /// }
    /// ```
    public func reconnect() async throws {
        await loadSavedConnections()
        // Asked for outright, it takes the place of an attempt that was
        // only scheduled.
        cancelReconnection()
        try await establishSession()
    }

    /// Sets up the session with the active wallet.
    private func establishSession() async throws {
        guard let connection = activeConnection else {
            throw NWCError(code: .other, message: "No active connection")
        }

        let change = beginSessionChange()
        connectionState = .connecting

        do {
            try await openRelays(for: connection.uri, as: change)

            // What the wallet can do is read when it is first connected. If
            // that came up empty — its info event had not arrived in the few
            // seconds allowed — everything that depends on it stays off:
            // notifications are never subscribed to, and the encryption is a
            // guess. So a connection that still does not know asks again.
            if connection.capabilities == nil,
               let info = await fetchWalletInfo(walletPubkey: connection.uri.walletPubkey) {
                try ensureCurrent(change)
                adoptCapabilities(info, forConnection: connection.id)
                await saveConnections()
            }

            try ensureCurrent(change)
            connectionState = .connected
            reconnectionAttempts = 0

            await subscribeToNotifications()
        } catch {
            // Overtaken: whatever came after has the say over the state.
            guard isCurrent(change) else { throw error }

            connectionState = .failed(error)
            lastError = error
            throw error
        }
    }

    /// Records what a wallet said it can do, on the stored connection and on
    /// the active one if that is the same connection.
    private func adoptCapabilities(_ capabilities: NWCInfo, forConnection id: String) {
        if let index = connections.firstIndex(where: { $0.id == id }) {
            connections[index].capabilities = capabilities
        }
        if activeConnection?.id == id {
            activeConnection?.capabilities = capabilities
        }
    }

    /// Notes that `connection` has just been used to pay.
    private func noteUse(of connection: WalletConnection) async {
        guard let index = connections.firstIndex(where: { $0.id == connection.id }) else { return }
        let now = Date()
        connections[index].lastUsedAt = now
        if activeConnection?.id == connection.id {
            activeConnection?.lastUsedAt = now
        }
        await saveConnections()
    }

    // MARK: - Payment Operations

    /// Pays a Lightning invoice using the connected wallet.
    ///
    /// This method sends a payment request to the connected wallet service and waits
    /// for confirmation. The wallet must have sufficient balance and the invoice must be valid.
    ///
    /// - Parameters:
    ///   - invoice: A BOLT11 Lightning invoice string (e.g., "lnbc1000n1...")
    ///   - amount: Optional amount override in millisatoshis. Only valid for zero-amount invoices.
    ///   - metadata: What the wallet may keep alongside the payment: a
    ///     comment, the payer's details, the zap request of a zap. Left out
    ///     if it comes to more than 4096 characters of JSON, the most a
    ///     wallet keeps.
    ///
    /// - Returns: A ``PaymentResult`` containing the payment preimage and optional fee information.
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/insufficientBalance``: The wallet doesn't have enough funds
    ///   - ``NWCError`` with ``NWCErrorCode/paymentFailed``: The payment could not be completed
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``NWCError`` with ``NWCErrorCode/rateLimited``: Too many requests in a short time
    ///   - ``RequestFailure``: The wallet did not answer. Unless that is
    ///     ``RequestFailure/notSent``, the payment may have been made: look
    ///     it up before paying again.
    ///   - `CancellationError`: The calling task was cancelled. A request
    ///     that had not gone out by then is not sent; one that had may have
    ///     been carried out all the same.
    ///
    /// - Important: Always check the wallet balance before attempting large payments.
    ///
    /// ## Example
    ///
    /// ```swift
    /// do {
    ///     let invoice = "lnbc1000n1..." // From recipient
    ///     let result = try await walletManager.payInvoice(invoice)
    ///
    ///     print("Payment successful!")
    ///     print("Preimage: \(result.preimage)")
    ///
    ///     if let fees = result.feesPaid {
    ///         print("Fees: \(fees) millisats")
    ///     }
    /// } catch let error as NWCError {
    ///     switch error.code {
    ///     case .insufficientBalance:
    ///         print("Not enough funds")
    ///     case .paymentFailed:
    ///         print("Payment failed: \(error.message)")
    ///     default:
    ///         print("Error: \(error.message)")
    ///     }
    /// } catch let failure as WalletConnectManager.RequestFailure where failure.isOutcomeUnknown {
    ///     print("No answer from the wallet: the payment may have been made")
    /// }
    /// ```
    ///
    /// - Note: The payment process is atomic - either it completes fully or fails completely.
    public func payInvoice(
        _ invoice: String,
        amount: Int64? = nil,
        metadata: [String: AnyCodable]? = nil
    ) async throws -> PaymentResult {
        try await whileLoading {
            let connection = try await authorizedConnection(for: .payInvoice)

            var params: [String: AnyCodable] = ["invoice": AnyCodable(invoice)]
            if let amount {
                params["amount"] = AnyCodable(amount)
            }
            if let metadata = metadataParameter(metadata) {
                params["metadata"] = metadata
            }

            let result = try await request(.payInvoice, params: params, of: connection)

            guard let preimage = result["preimage"]?.stringValue else {
                throw NWCError(code: .other, message: "Invalid response format: missing preimage")
            }

            await noteUse(of: connection)

            return PaymentResult(
                preimage: preimage,
                feesPaid: result["fees_paid"]?.int64Value,
                paymentHash: result["payment_hash"]?.stringValue ?? (try? Bolt11Invoice(invoice))?.paymentHash
            )
        }
    }

    /// Retrieves the current balance from the connected wallet.
    ///
    /// The balance is returned in millisatoshis (1/1000 of a satoshi).
    ///
    /// - Returns: The wallet balance in millisatoshis
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``NWCError`` with ``NWCErrorCode/notImplemented``: Wallet doesn't support balance queries
    ///   - ``RequestFailure``: The wallet did not answer
    ///   - Network or parsing errors
    ///
    /// ## Example
    ///
    /// ```swift
    /// do {
    ///     let balanceMillisats = try await walletManager.getBalance()
    ///     let balanceSats = balanceMillisats / 1000
    ///     print("Balance: \(balanceSats) sats")
    /// } catch {
    ///     print("Failed to get balance: \(error)")
    /// }
    /// ```
    ///
    /// - Note: The balance is also stored in the ``balance`` published property for observation.
    public func getBalance() async throws -> Int64 {
        try await whileLoading {
            let connection = try await authorizedConnection(for: .getBalance)
            return try await fetchBalance(from: connection)
        }
    }

    /// Reads the balance of `connection`'s wallet, and publishes it as
    /// ``balance`` if that wallet is still the one in use.
    private func fetchBalance(from connection: WalletConnection, timeout: TimeInterval? = nil) async throws -> Int64 {
        let result = try await request(.getBalance, of: connection, timeout: timeout)

        guard let balance = result["balance"]?.int64Value else {
            throw NWCError(code: .other, message: "Invalid response format: missing or invalid balance")
        }

        if activeConnection?.id == connection.id {
            self.balance = balance
        }
        return balance
    }

    /// Retrieves what the connection may still spend.
    ///
    /// A wallet can give a connection a budget: so much per day, week,
    /// month or year, or so much in all. This is that allowance and how much
    /// of it is used — not the balance, which the connection may not even be
    /// allowed to see. An allowance that is not used up does not mean the
    /// wallet has the funds.
    ///
    /// - Returns: The budget, or `nil` if the wallet has set none for this
    ///   connection — which is not a budget of zero.
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``NWCError`` with ``NWCErrorCode/notImplemented``: Wallet doesn't support budgets
    ///   - ``RequestFailure``: The wallet did not answer
    ///
    /// ## Example
    ///
    /// ```swift
    /// if walletManager.supportsMethod(.getBudget),
    ///    let budget = try await walletManager.getBudget() {
    ///     print("\(budget.remaining / 1000) of \(budget.total / 1000) sats left")
    /// }
    /// ```
    public func getBudget() async throws -> NWCBudget? {
        try await whileLoading {
            let connection = try await authorizedConnection(for: .getBudget)
            let answer = try await labelledResult(of: .getBudget, from: connection)

            // Absent, or null: no budget. Zero is a budget, of nothing.
            guard let total = answer.result["total_budget"], !(total.value is NSNull) else {
                // An empty result is how a wallet says that no budget is
                // set, and it has nothing in it to show what it is the
                // result of: here the label has to.
                guard answer.isLabelled else {
                    throw NWCError(code: .other, message: "Invalid response format: not a get_budget result")
                }
                return nil
            }
            guard let total = total.int64Value else {
                throw NWCError(code: .other, message: "Invalid response format: invalid budget")
            }

            return NWCBudget(
                used: answer.result["used_budget"]?.int64Value ?? 0,
                total: total,
                renewsAt: answer.result["renews_at"]?.dateValue,
                renewalPeriod: NWCBudget.RenewalPeriod(rawValue: answer.result["renewal_period"]?.stringValue ?? "never")
            )
        }
    }

    /// Creates a Lightning invoice for receiving payments.
    ///
    /// Generates a BOLT11 invoice that others can pay to send funds to your wallet.
    /// To get the invoice's payment hash and expiry along with it, use
    /// ``createInvoice(amount:description:descriptionHash:expiry:metadata:)``.
    ///
    /// - Parameters:
    ///   - amount: The amount to receive in millisatoshis
    ///   - description: Optional description/memo for the invoice
    ///   - expiry: Optional expiry time in seconds (default varies by wallet)
    ///
    /// - Returns: A BOLT11 invoice string that can be paid by others
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``NWCError`` with ``NWCErrorCode/notImplemented``: Wallet doesn't support invoice creation
    ///   - ``RequestFailure``: The wallet did not answer
    ///   - Other wallet-specific errors
    ///
    /// ## Example
    ///
    /// ```swift
    /// do {
    ///     // Create invoice for 1000 sats
    ///     let invoice = try await walletManager.makeInvoice(
    ///         amount: 1_000_000, // 1000 sats in millisats
    ///         description: "Coffee payment",
    ///         expiry: 3600 // 1 hour
    ///     )
    ///
    ///     // Display as QR code or share
    ///     showQRCode(for: invoice)
    /// } catch {
    ///     print("Failed to create invoice: \(error)")
    /// }
    /// ```
    public func makeInvoice(amount: Int64, description: String? = nil, expiry: Int? = nil) async throws -> String {
        let transaction = try await createInvoice(amount: amount, description: description, expiry: expiry)
        guard let invoice = transaction.invoice else {
            throw NWCError(code: .other, message: "Invalid response format")
        }
        return invoice
    }

    /// Creates a Lightning invoice and returns everything the wallet says
    /// about it.
    ///
    /// The transaction has the invoice, its payment hash — what
    /// ``lookupInvoice(paymentHash:)`` takes to see whether it was paid —
    /// and when it expires. What the wallet leaves out of its answer is read
    /// from the invoice itself.
    ///
    /// - Parameters:
    ///   - amount: The amount to receive in millisatoshis
    ///   - description: Optional description/memo for the invoice
    ///   - descriptionHash: The SHA-256 of a description too long for the
    ///     invoice, in hex. Give this or `description`.
    ///   - expiry: Optional expiry time in seconds (default varies by wallet)
    ///   - metadata: What the wallet may keep alongside the invoice. Left
    ///     out if it comes to more than 4096 characters of JSON.
    ///
    /// - Returns: The invoice as a transaction, not yet paid
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``NWCError`` with ``NWCErrorCode/notImplemented``: Wallet doesn't support invoice creation
    ///   - ``RequestFailure``: The wallet did not answer
    ///
    /// ## Example
    ///
    /// ```swift
    /// let created = try await walletManager.createInvoice(amount: 21_000, description: "Tip")
    /// if let invoice = created.invoice {
    ///     showQRCode(for: invoice)
    /// }
    ///
    /// // Later: has it been paid?
    /// if let hash = created.paymentHash {
    ///     let paid = try await walletManager.lookupInvoice(paymentHash: hash).state == .settled
    /// }
    /// ```
    public func createInvoice(
        amount: Int64,
        description: String? = nil,
        descriptionHash: String? = nil,
        expiry: Int? = nil,
        metadata: [String: AnyCodable]? = nil
    ) async throws -> NWCTransaction {
        try await whileLoading {
            let connection = try await authorizedConnection(for: .makeInvoice)

            var params: [String: AnyCodable] = ["amount": AnyCodable(amount)]
            if let description {
                params["description"] = AnyCodable(description)
            }
            if let descriptionHash {
                params["description_hash"] = AnyCodable(descriptionHash)
            }
            if let expiry {
                params["expiry"] = AnyCodable(expiry)
            }
            if let metadata = metadataParameter(metadata) {
                params["metadata"] = metadata
            }

            let result = try await request(.makeInvoice, params: params, of: connection)

            guard let invoice = result["invoice"]?.stringValue else {
                throw NWCError(code: .other, message: "Invalid response format")
            }

            // Wallets differ in how much of the transaction they send back.
            // The invoice says most of it itself.
            let decoded = try? Bolt11Invoice(invoice)
            return NWCTransaction(
                type: result["type"]?.stringValue.flatMap(NWCTransactionType.init(rawValue:)) ?? .incoming,
                state: result["state"]?.stringValue.flatMap(NWCTransactionState.init(rawValue:)),
                invoice: invoice,
                description: result["description"]?.stringValue ?? decoded?.memo ?? description,
                descriptionHash: result["description_hash"]?.stringValue ?? decoded?.descriptionHash ?? descriptionHash,
                preimage: result["preimage"]?.stringValue,
                paymentHash: result["payment_hash"]?.stringValue ?? decoded?.paymentHash,
                amount: result["amount"]?.int64Value ?? decoded?.amountMillisats ?? amount,
                feesPaid: result["fees_paid"]?.int64Value,
                createdAt: result["created_at"]?.dateValue?.timeIntervalSince1970
                    ?? decoded?.createdAt.timeIntervalSince1970
                    ?? Date().timeIntervalSince1970,
                expiresAt: result["expires_at"]?.dateValue?.timeIntervalSince1970
                    ?? decoded?.expiresAt.timeIntervalSince1970,
                settledAt: result["settled_at"]?.dateValue?.timeIntervalSince1970,
                metadata: result["metadata"]?.objectValue
            )
        }
    }

    /// Retrieves transaction history from the connected wallet.
    ///
    /// Fetches a list of recent transactions within the specified time range.
    ///
    /// - Parameters:
    ///   - from: Optional start date for the transaction range
    ///   - until: Optional end date for the transaction range
    ///   - limit: Maximum number of transactions to return
    ///   - offset: Offset of the first transaction to return
    ///   - unpaid: Include unpaid invoices (default false on the wallet side)
    ///   - type: Filter by transaction type (incoming/outgoing), nil returns both
    ///
    /// - Returns: An array of ``NWCTransaction`` objects representing the transaction history
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``NWCError`` with ``NWCErrorCode/notImplemented``: Wallet doesn't support transaction listing
    ///   - ``RequestFailure``: The wallet did not answer
    ///   - Network or parsing errors
    ///
    /// ## Example
    ///
    /// ```swift
    /// do {
    ///     // Get last 7 days of transactions
    ///     let weekAgo = Date().addingTimeInterval(-7 * 24 * 60 * 60)
    ///     let transactions = try await walletManager.listTransactions(
    ///         from: weekAgo,
    ///         limit: 50
    ///     )
    ///
    ///     for tx in transactions {
    ///         print("\(tx.type): \(tx.amount) millisats")
    ///     }
    /// } catch {
    ///     print("Failed to load transactions: \(error)")
    /// }
    /// ```
    ///
    /// - Note: The transactions are also stored in ``recentTransactions`` for observation.
    public func listTransactions(
        from: Date? = nil,
        until: Date? = nil,
        limit: Int? = nil,
        offset: Int? = nil,
        unpaid: Bool? = nil,
        type: NWCTransactionType? = nil
    ) async throws -> [NWCTransaction] {
        try await whileLoading {
            let connection = try await authorizedConnection(for: .listTransactions)

            let query = TransactionQuery(from: from, until: until, limit: limit, offset: offset, unpaid: unpaid, type: type)
            let transactions = try await fetchTransactions(query, from: connection)
            if activeConnection?.id == connection.id {
                transactionQuery = query
                hasListedTransactions = true
            }
            return transactions
        }
    }

    /// Reads the transactions `query` asks for from `connection`'s wallet,
    /// and publishes them as ``recentTransactions`` if that wallet is still
    /// the one in use.
    private func fetchTransactions(
        _ query: TransactionQuery,
        from connection: WalletConnection,
        timeout: TimeInterval? = nil
    ) async throws -> [NWCTransaction] {
        let result = try await request(.listTransactions, params: query.parameters, of: connection, timeout: timeout)

        guard let listed = result["transactions"]?.value as? [Any] else {
            throw NWCError(code: .other, message: "Invalid response format")
        }

        // Parse transactions, skipping any that fail to decode
        let transactions = listed.compactMap { item -> NWCTransaction? in
            guard let data = try? JSONEncoder().encode(AnyCodable(item)) else { return nil }
            return try? JSONDecoder().decode(NWCTransaction.self, from: data)
        }

        if activeConnection?.id == connection.id {
            recentTransactions = transactions
        }
        return transactions
    }

    // MARK: - Keysend Operations

    /// A TLV record for keysend payments.
    ///
    /// TLV (Type-Length-Value) records allow attaching custom data to Lightning payments.
    public struct TLVRecord: Sendable {
        /// The TLV type identifier.
        public let type: UInt64

        /// The hex-encoded value.
        public let value: String

        /// Creates a new TLV record.
        ///
        /// - Parameters:
        ///   - type: The TLV type identifier
        ///   - value: The hex-encoded value
        public init(type: UInt64, value: String) {
            self.type = type
            self.value = value
        }

        /// The record as it is written in a request.
        fileprivate var parameter: [String: Any] {
            ["type": type, "value": value]
        }
    }

    /// Sends a keysend payment directly to a Lightning node.
    ///
    /// Keysend payments don't require an invoice - they are sent directly to a node's
    /// public key. This is useful for spontaneous payments or tips.
    ///
    /// - Parameters:
    ///   - amount: The amount to send in millisatoshis
    ///   - pubkey: The recipient node's public key (33-byte compressed, hex-encoded)
    ///   - preimage: Optional custom preimage (32-byte hex). If not provided, the wallet generates one.
    ///   - tlvRecords: Optional TLV records to attach to the payment
    ///
    /// - Returns: A ``PaymentResult`` containing the payment preimage and optional fee information.
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/insufficientBalance``: The wallet doesn't have enough funds
    ///   - ``NWCError`` with ``NWCErrorCode/paymentFailed``: The payment could not be completed
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``NWCError`` with ``NWCErrorCode/notImplemented``: Wallet doesn't support keysend
    ///   - ``RequestFailure``: The wallet did not answer. Unless that is
    ///     ``RequestFailure/notSent``, the payment may have been made.
    ///
    /// ## Example
    ///
    /// ```swift
    /// do {
    ///     // Send 1000 sats to a node
    ///     let result = try await walletManager.payKeysend(
    ///         amount: 1_000_000,  // 1000 sats in millisats
    ///         pubkey: "03...node_pubkey..."
    ///     )
    ///     print("Keysend successful! Preimage: \(result.preimage)")
    /// } catch {
    ///     print("Keysend failed: \(error)")
    /// }
    /// ```
    public func payKeysend(
        amount: Int64,
        pubkey: String,
        preimage: String? = nil,
        tlvRecords: [TLVRecord]? = nil
    ) async throws -> PaymentResult {
        try await whileLoading {
            let connection = try await authorizedConnection(for: .payKeysend)

            var params: [String: AnyCodable] = [
                "amount": AnyCodable(amount),
                "pubkey": AnyCodable(pubkey)
            ]
            if let preimage {
                params["preimage"] = AnyCodable(preimage)
            }
            if let tlvRecords, !tlvRecords.isEmpty {
                params["tlv_records"] = AnyCodable(tlvRecords.map(\.parameter))
            }

            let result = try await request(.payKeysend, params: params, of: connection)

            guard let resultPreimage = result["preimage"]?.stringValue else {
                throw NWCError(code: .other, message: "Invalid response format: missing preimage")
            }

            await noteUse(of: connection)

            return PaymentResult(
                preimage: resultPreimage,
                feesPaid: result["fees_paid"]?.int64Value,
                paymentHash: result["payment_hash"]?.stringValue
            )
        }
    }

    // MARK: - Invoice Lookup

    /// The result of looking up an invoice.
    public struct InvoiceLookupResult: Sendable {
        /// The transaction type (incoming for invoices, outgoing for payments).
        public let type: NWCTransactionType

        /// The current state of the invoice/payment.
        public let state: NWCTransactionState?

        /// The BOLT11 invoice string.
        public let invoice: String?

        /// Invoice description.
        public let description: String?

        /// Invoice description hash (for large descriptions).
        public let descriptionHash: String?

        /// Payment preimage (available if settled).
        public let preimage: String?

        /// Payment hash identifying this invoice/payment.
        public let paymentHash: String

        /// Amount in millisatoshis.
        public let amount: Int64

        /// Fees paid in millisatoshis (for outgoing payments).
        public let feesPaid: Int64?

        /// When the invoice was created.
        public let createdAt: Date

        /// When the invoice expires.
        public let expiresAt: Date?

        /// When the invoice was settled.
        public let settledAt: Date?

        /// What the wallet recorded alongside the invoice or payment: a
        /// comment, the payer's details, the zap request of a zap.
        public let metadata: [String: AnyCodable]?
    }

    /// Looks up an invoice or payment by its payment hash.
    ///
    /// Use this to check the status of an invoice you created or a payment you made.
    ///
    /// - Parameter paymentHash: The payment hash (hex-encoded)
    ///
    /// - Returns: An ``InvoiceLookupResult`` with the invoice details
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/notFound``: No invoice found with this payment hash
    ///   - ``NWCError`` with ``NWCErrorCode/notImplemented``: Wallet doesn't support invoice lookup
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``RequestFailure``: The wallet did not answer
    ///
    /// ## Example
    ///
    /// ```swift
    /// do {
    ///     let result = try await walletManager.lookupInvoice(
    ///         paymentHash: "abc123..."
    ///     )
    ///
    ///     switch result.state {
    ///     case .settled:
    ///         print("Invoice was paid!")
    ///     case .pending:
    ///         print("Still waiting for payment...")
    ///     case .expired:
    ///         print("Invoice expired")
    ///     default:
    ///         break
    ///     }
    /// } catch let error as NWCError where error.code == .notFound {
    ///     print("Invoice not found")
    /// }
    /// ```
    public func lookupInvoice(paymentHash: String) async throws -> InvoiceLookupResult {
        try await lookupInvoice(parameters: ["payment_hash": AnyCodable(paymentHash)])
    }

    /// Looks up an invoice by its BOLT11 string.
    ///
    /// - Parameter invoice: The BOLT11 invoice string
    ///
    /// - Returns: An ``InvoiceLookupResult`` with the invoice details
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/notFound``: Invoice not found
    ///   - ``NWCError`` with ``NWCErrorCode/notImplemented``: Wallet doesn't support invoice lookup
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``RequestFailure``: The wallet did not answer
    public func lookupInvoice(invoice: String) async throws -> InvoiceLookupResult {
        try await lookupInvoice(parameters: ["invoice": AnyCodable(invoice)])
    }

    private func lookupInvoice(parameters: [String: AnyCodable]) async throws -> InvoiceLookupResult {
        try await whileLoading {
            let connection = try await authorizedConnection(for: .lookupInvoice)
            let result = try await request(.lookupInvoice, params: parameters, of: connection)

            guard let type = result["type"]?.stringValue.flatMap(NWCTransactionType.init(rawValue:)),
                  let paymentHash = result["payment_hash"]?.stringValue,
                  let amount = result["amount"]?.int64Value else {
                throw NWCError(code: .other, message: "Invalid response format: missing required fields")
            }

            return InvoiceLookupResult(
                type: type,
                state: result["state"]?.stringValue.flatMap(NWCTransactionState.init(rawValue:)),
                invoice: result["invoice"]?.stringValue,
                description: result["description"]?.stringValue,
                descriptionHash: result["description_hash"]?.stringValue,
                preimage: result["preimage"]?.stringValue,
                paymentHash: paymentHash,
                amount: amount,
                feesPaid: result["fees_paid"]?.int64Value,
                createdAt: result["created_at"]?.dateValue ?? Date(),
                expiresAt: result["expires_at"]?.dateValue,
                settledAt: result["settled_at"]?.dateValue,
                metadata: result["metadata"]?.objectValue
            )
        }
    }

    // MARK: - Wallet Info

    /// Information about the connected wallet/node.
    public struct WalletInfo: Sendable {
        /// Node alias/name.
        public let alias: String?

        /// Node color (hex string).
        public let color: String?

        /// Node public key.
        public let pubkey: String?

        /// Network the node is running on (mainnet, testnet, signet, regtest).
        public let network: String?

        /// Current block height.
        public let blockHeight: Int?

        /// Current block hash.
        public let blockHash: String?

        /// Supported NWC methods for this connection.
        public let methods: [NWCMethod]

        /// Supported notification types.
        public let notifications: [NWCNotificationType]

        /// The optional NWC extension specifications this connection
        /// supports, by identifier: `"02"` for notifications, and so on.
        public let extensions: [String]
    }

    /// Retrieves information about the connected wallet/node.
    ///
    /// This provides details about the Lightning node including its alias, network,
    /// current block height, and supported capabilities.
    ///
    /// - Returns: A ``WalletInfo`` containing node details
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/notImplemented``: Wallet doesn't support get_info
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``RequestFailure``: The wallet did not answer
    ///
    /// ## Example
    ///
    /// ```swift
    /// do {
    ///     let info = try await walletManager.getInfo()
    ///
    ///     if let alias = info.alias {
    ///         print("Connected to: \(alias)")
    ///     }
    ///
    ///     if let network = info.network {
    ///         print("Network: \(network)")
    ///     }
    ///
    ///     print("Supported methods: \(info.methods.map { $0.rawValue })")
    /// } catch {
    ///     print("Failed to get wallet info: \(error)")
    /// }
    /// ```
    public func getInfo() async throws -> WalletInfo {
        try await whileLoading {
            let connection = try await authorizedConnection(for: .getInfo)
            let result = try await request(.getInfo, of: connection)

            return WalletInfo(
                alias: result["alias"]?.stringValue,
                color: result["color"]?.stringValue,
                pubkey: result["pubkey"]?.stringValue,
                network: result["network"]?.stringValue,
                blockHeight: result["block_height"]?.int64Value.flatMap { Int(exactly: $0) },
                blockHash: result["block_hash"]?.stringValue,
                methods: result["methods"]?.stringsValue.compactMap(NWCMethod.init(rawValue:)) ?? [],
                notifications: result["notifications"]?.stringsValue.compactMap(NWCNotificationType.init(rawValue:)) ?? [],
                extensions: result["extensions"]?.stringsValue ?? []
            )
        }
    }

    // MARK: - Batch Payment Operations

    /// An individual invoice in a multi-pay batch.
    public struct BatchInvoice: Sendable {
        /// Optional identifier for tracking this invoice in responses.
        public let id: String?

        /// The BOLT11 invoice to pay.
        public let invoice: String

        /// Optional amount override in millisatoshis (for zero-amount invoices).
        public let amount: Int64?

        /// Creates a batch invoice entry.
        ///
        /// - Parameters:
        ///   - id: Optional identifier for tracking
        ///   - invoice: BOLT11 invoice string
        ///   - amount: Optional amount override in millisats
        public init(id: String? = nil, invoice: String, amount: Int64? = nil) {
            self.id = id
            self.invoice = invoice
            self.amount = amount
        }
    }

    /// Result of a batch payment operation for a single invoice.
    ///
    /// One of three things is set: ``result`` if the payment was made,
    /// ``error`` if the wallet said it was not, ``failure`` if the wallet
    /// said nothing about it.
    public struct BatchPaymentResult: Sendable {
        /// The identifier the payment went out under: the one given for it,
        /// or else the invoice's payment hash — for a keysend, the
        /// recipient's key.
        public let id: String

        /// The payment result if successful.
        public let result: PaymentResult?

        /// The error if payment failed.
        public let error: NWCError?

        /// Why nothing is known about this payment, if the wallet did not
        /// answer for it.
        public let failure: RequestFailure?

        /// Whether this individual payment succeeded.
        public var isSuccess: Bool { result != nil }

        /// Whether the wallet may have made this payment without saying so.
        public var isOutcomeUnknown: Bool { failure?.isOutcomeUnknown ?? false }
    }

    /// Pays multiple invoices in a single batch operation.
    ///
    /// This sends all invoices to the wallet in one request. The wallet processes
    /// them and returns individual responses for each. This is more efficient than
    /// calling `payInvoice` multiple times.
    ///
    /// - Parameter invoices: Array of invoices to pay
    ///
    /// - Returns: One ``BatchPaymentResult`` for each invoice, in the order
    ///   the invoices were given. An invoice the wallet said nothing about
    ///   by the time ``requestTimeout`` ran out has a result whose
    ///   ``BatchPaymentResult/failure`` says so: it may have been paid.
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/notImplemented``: Wallet doesn't support multi_pay_invoice
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``RequestFailure/notSent``: No relay took the request
    ///   - `CancellationError`: The calling task was cancelled. Payments may
    ///     have been made by then.
    ///
    /// - Note: Individual payments may fail while others succeed. Check each result.
    ///   `multi_pay_invoice` is no longer part of NIP-47, and newer wallets do
    ///   not offer it: see ``supportsMethod(_:)``.
    ///
    /// ## Example
    ///
    /// ```swift
    /// let invoices = [
    ///     WalletConnectManager.BatchInvoice(id: "tip1", invoice: "lnbc1000n1..."),
    ///     WalletConnectManager.BatchInvoice(id: "tip2", invoice: "lnbc2000n1..."),
    ///     WalletConnectManager.BatchInvoice(id: "tip3", invoice: "lnbc3000n1...")
    /// ]
    ///
    /// let results = try await walletManager.multiPayInvoice(invoices)
    ///
    /// for result in results {
    ///     if result.isSuccess {
    ///         print("\(result.id): Paid successfully")
    ///     } else if let error = result.error {
    ///         print("\(result.id): Failed - \(error.message)")
    ///     } else {
    ///         print("\(result.id): No answer - look it up before paying again")
    ///     }
    /// }
    /// ```
    public func multiPayInvoice(_ invoices: [BatchInvoice]) async throws -> [BatchPaymentResult] {
        try await whileLoading {
            let connection = try await connectionInUse(for: .multiPayInvoice)
            guard !invoices.isEmpty else {
                return []
            }
            try enforceRateLimit()

            // Every payment goes out under an identifier, which is what its
            // answer is recognised by.
            let identifiers = invoices.enumerated().map { index, entry in
                entry.id ?? (try? Bolt11Invoice(entry.invoice))?.paymentHash ?? "invoice-\(index)"
            }
            let entries: [[String: Any]] = zip(invoices, identifiers).map { entry, identifier in
                var parameter: [String: Any] = ["id": identifier, "invoice": entry.invoice]
                if let amount = entry.amount {
                    parameter["amount"] = amount
                }
                return parameter
            }

            return try await payBatch(
                .multiPayInvoice,
                params: ["invoices": AnyCodable(entries)],
                identifiers: identifiers,
                through: connection
            )
        }
    }

    /// An individual keysend in a multi-pay batch.
    public struct BatchKeysend: Sendable {
        /// Optional identifier for tracking this keysend in responses.
        public let id: String?

        /// The recipient node's public key.
        public let pubkey: String

        /// Amount to send in millisatoshis.
        public let amount: Int64

        /// Optional custom preimage.
        public let preimage: String?

        /// Optional TLV records.
        public let tlvRecords: [TLVRecord]?

        /// Creates a batch keysend entry.
        public init(
            id: String? = nil,
            pubkey: String,
            amount: Int64,
            preimage: String? = nil,
            tlvRecords: [TLVRecord]? = nil
        ) {
            self.id = id
            self.pubkey = pubkey
            self.amount = amount
            self.preimage = preimage
            self.tlvRecords = tlvRecords
        }
    }

    /// Sends multiple keysend payments in a single batch operation.
    ///
    /// - Parameter keysends: Array of keysend payments to make
    ///
    /// - Returns: One ``BatchPaymentResult`` for each keysend, in the order
    ///   they were given: see ``multiPayInvoice(_:)``.
    ///
    /// - Throws:
    ///   - ``NWCError`` with ``NWCErrorCode/notImplemented``: Wallet doesn't support multi_pay_keysend
    ///   - ``NWCError`` with ``NWCErrorCode/unauthorized``: No active wallet connection
    ///   - ``RequestFailure/notSent``: No relay took the request
    ///   - `CancellationError`: The calling task was cancelled. Payments may
    ///     have been made by then.
    public func multiPayKeysend(_ keysends: [BatchKeysend]) async throws -> [BatchPaymentResult] {
        try await whileLoading {
            let connection = try await connectionInUse(for: .multiPayKeysend)
            guard !keysends.isEmpty else {
                return []
            }
            try enforceRateLimit()

            let identifiers = keysends.map { $0.id ?? $0.pubkey }
            let entries: [[String: Any]] = zip(keysends, identifiers).map { entry, identifier in
                var parameter: [String: Any] = ["id": identifier, "pubkey": entry.pubkey, "amount": entry.amount]
                if let preimage = entry.preimage {
                    parameter["preimage"] = preimage
                }
                if let tlvRecords = entry.tlvRecords, !tlvRecords.isEmpty {
                    parameter["tlv_records"] = tlvRecords.map(\.parameter)
                }
                return parameter
            }

            return try await payBatch(
                .multiPayKeysend,
                params: ["keysends": AnyCodable(entries)],
                identifiers: identifiers,
                through: connection
            )
        }
    }

    /// What a wallet said about one payment of a batch.
    private struct BatchAnswer: Sendable {
        /// The `d` tag of the answer: the identifier the payment went out
        /// under. An answer without one is about the request as a whole.
        let identifier: String?
        let outcome: Result<PaymentResult, NWCError>
    }

    /// What a wallet said about a batch, as far as it said anything.
    private struct BatchAnswers: Sendable {
        /// The payments that were answered for.
        var payments: [BatchAnswer] = []

        /// The wallet's refusal of the request as a whole, if it sent one:
        /// its answer for every payment it had not answered for by then.
        var refusal: NWCError?
    }

    /// Sends a batch of payments and collects the wallet's answer to each.
    ///
    /// - Parameter identifiers: What each payment went out under, in order.
    /// - Returns: One result for each identifier, in the same order.
    private func payBatch(
        _ method: NWCMethod,
        params: [String: AnyCodable],
        identifiers: [String],
        through connection: WalletConnection
    ) async throws -> [BatchPaymentResult] {
        let timeout = effectiveTimeout(nil)
        let walletPubkey = connection.uri.walletPubkey
        let clientSecret = connection.uri.secret
        let request = try NostrEvent.nwcRequest(
            method: method,
            params: params,
            walletPubkey: walletPubkey,
            clientSecret: clientSecret,
            encryption: try encryption(for: connection),
            expiration: Date().addingTimeInterval(timeout)
        )
        let requestID = request.id

        // Each payment is answered with an event of its own, all of them
        // tagged for the one request.
        let subscription = try await relayPool.walletSubscribe(
            filters: [Filter(authors: [walletPubkey], kinds: [EventKind.nwcResponse.rawValue], e: [requestID])],
            id: nil
        )
        subscriptions[requestID] = subscription.id

        let outagesBefore = outageCount
        do {
            try await send(request, to: connection, patience: timeout)
        } catch {
            await stopListening(for: requestID, on: subscription.id)
            throw error
        }

        // The answers are collected until all of them are in, or until the
        // deadline cuts the collecting short.
        let (answers, deadlinePassed) = await withTaskGroup(of: BatchAnswers?.self) { group in
            group.addTask {
                var answers = BatchAnswers()
                var waitingFor = identifiers
                for await event in subscription.events {
                    guard let answer = Self.batchAnswer(in: event, to: requestID, from: walletPubkey, clientSecret: clientSecret) else {
                        continue
                    }
                    guard let identifier = answer.identifier else {
                        // About the request as a whole. A refusal is the
                        // end of it; a payment can only be the one there is.
                        switch answer.outcome {
                        case .failure(let refusal):
                            answers.refusal = refusal
                            return answers
                        case .success where identifiers.count == 1:
                            answers.payments = [BatchAnswer(identifier: identifiers[0], outcome: answer.outcome)]
                            return answers
                        case .success:
                            continue
                        }
                    }
                    guard let index = waitingFor.firstIndex(of: identifier) else { continue }
                    waitingFor.remove(at: index)
                    answers.payments.append(answer)
                    if waitingFor.isEmpty { break }
                }
                return answers
            }
            group.addTask {
                try? await Task.sleep(for: .wait(seconds: timeout))
                return nil
            }

            let first = await group.next() ?? nil
            group.cancelAll()
            if let first {
                return (first, false)
            }
            // The deadline. Cancelled, the collecting hands over what it has.
            let collected = await group.next() ?? nil
            return (collected ?? BatchAnswers(), true)
        }
        await stopListening(for: requestID, on: subscription.id)
        try Task.checkCancellation()

        // Refused outright, before any payment was answered for.
        if let refusal = answers.refusal, answers.payments.isEmpty {
            throw refusal
        }

        // A payment the wallet said nothing about may have been made all
        // the same.
        let silence: RequestFailure = deadlinePassed && outageCount == outagesBefore ? .timedOut : .connectionLost
        var payments = answers.payments
        var results: [BatchPaymentResult] = []
        for identifier in identifiers {
            guard let index = payments.firstIndex(where: { $0.identifier == identifier }) else {
                results.append(BatchPaymentResult(
                    id: identifier,
                    result: nil,
                    error: answers.refusal,
                    failure: answers.refusal == nil ? silence : nil
                ))
                continue
            }
            switch payments.remove(at: index).outcome {
            case .success(let payment):
                results.append(BatchPaymentResult(id: identifier, result: payment, error: nil, failure: nil))
            case .failure(let error):
                results.append(BatchPaymentResult(id: identifier, result: nil, error: error, failure: nil))
            }
        }

        if results.contains(where: \.isSuccess) {
            await noteUse(of: connection)
        }
        return results
    }

    /// The wallet's answer about one payment of a batch, if `event` is one.
    private nonisolated static func batchAnswer(
        in event: NostrEvent,
        to requestID: String,
        from walletPubkey: String,
        clientSecret: String
    ) -> BatchAnswer? {
        guard let response = response(in: event, to: requestID, from: walletPubkey, clientSecret: clientSecret) else {
            return nil
        }
        let identifier = event.tags.first { $0.count >= 2 && $0[0] == "d" }?[1]

        if let error = response.error {
            return BatchAnswer(identifier: identifier, outcome: .failure(error))
        }
        guard let preimage = response.result?["preimage"]?.stringValue else {
            return BatchAnswer(
                identifier: identifier,
                outcome: .failure(NWCError(code: .other, message: "Invalid response format"))
            )
        }
        return BatchAnswer(
            identifier: identifier,
            outcome: .success(PaymentResult(
                preimage: preimage,
                feesPaid: response.result?["fees_paid"]?.int64Value,
                paymentHash: response.result?["payment_hash"]?.stringValue
            ))
        )
    }

    // MARK: - Private Methods

    private func enforceRateLimit() throws {
        guard rateLimiter.consume() else {
            throw NWCError(code: .rateLimited, message: "Too many wallet requests. Please wait.")
        }
    }

    /// What a request needs before it is made: a wallet in use, with a
    /// session, that says it can do `method`.
    private func connectionInUse(for method: NWCMethod) async throws -> WalletConnection {
        await loadSavedConnections()
        try await ensureSession()
        guard let connection = activeConnection else {
            throw NWCError(code: .unauthorized, message: "No active wallet connection")
        }
        guard supportsMethod(method) else {
            throw NWCError(code: .notImplemented, message: "Wallet does not support \(method.rawValue)")
        }
        return connection
    }

    /// The wallet in use, for a request the app makes: one that the wallet
    /// says it can do, and that the rate limit has room for.
    private func authorizedConnection(for method: NWCMethod) async throws -> WalletConnection {
        let connection = try await connectionInUse(for: method)
        try enforceRateLimit()
        return connection
    }

    /// Sees to it that the wallet in use has a session to be asked in.
    ///
    /// A request can be made at any time: before ``resume()`` has been
    /// called, after an attempt to connect has failed, while the wallet is
    /// being changed. So a change of session that is under way is waited
    /// for — until it is over, the relays in the pool may be another
    /// wallet's — and a wallet without a session is given one.
    ///
    /// - Throws: ``RequestFailure/notSent`` if the wallet could not be
    ///   reached to set a session up.
    private func ensureSession() async throws {
        while activeConnection != nil {
            switch connectionState {
            case .connected:
                return
            case .connecting:
                try await Task.sleep(for: Self.sessionPollInterval)
            case .disconnected, .failed:
                do {
                    try await establishSession()
                } catch is CancellationError {
                    // Overtaken by another change of session, which is the
                    // one to wait for now — unless it is this request that
                    // was cancelled.
                    try Task.checkCancellation()
                } catch {
                    throw RequestFailure.notSent
                }
            }
        }
    }

    /// Waits for a change of session that is under way to be over.
    private func sessionChangeSettled() async throws {
        while case .connecting = connectionState {
            try await Task.sleep(for: Self.sessionPollInterval)
        }
    }

    /// The encryption requests to `connection`'s wallet are written in.
    private func encryption(for connection: WalletConnection) throws -> NWCEncryption {
        guard let capabilities = connection.capabilities else {
            return .nip44
        }

        if capabilities.encryptionSchemes.contains(.nip44) {
            return .nip44
        }
        if capabilities.encryptionSchemes.contains(.nip04) {
            return .nip04
        }

        throw NWCError(code: .unsupportedEncryption, message: "Wallet does not support a compatible encryption scheme")
    }

    /// `metadata` as a request carries it, or nothing if it cannot: wallets
    /// drop metadata of more than 4096 characters, so it is left out here
    /// rather than sent to be thrown away.
    private func metadataParameter(_ metadata: [String: AnyCodable]?) -> AnyCodable? {
        guard let metadata, !metadata.isEmpty else { return nil }
        guard let json = try? JSONEncoder().encode(metadata),
              String(decoding: json, as: UTF8.self).count <= Self.metadataLimit else {
            nwcLogger.warning("Metadata left out of a wallet request: it is too long, or not JSON")
            return nil
        }
        return AnyCodable(metadata)
    }

    /// What the wallet says it can do: its info event, the newest there is
    /// if its relays hold more than one.
    ///
    /// The relays are asked for what they have stored, and the answer is in
    /// as soon as they have all said — which, for a wallet that has
    /// published no info event, is soon after asking rather than a whole
    /// timeout later.
    ///
    /// - Returns: `nil` if the relays have none, or could not be asked.
    private func fetchWalletInfo(walletPubkey: String) async -> NWCInfo? {
        let filter = Filter(
            authors: [walletPubkey],
            kinds: [EventKind.nwcInfo.rawValue],
            limit: 1
        )
        guard let events = try? await relayPool.storedEvents(matching: [filter], timeout: Self.infoTimeout) else {
            return nil
        }

        // Only trust a validly signed info event from the wallet service
        // itself. The info event is plaintext, so without this check a
        // malicious relay could forge capabilities — e.g. advertise
        // nip04-only to downgrade encryption.
        //
        // The check is of the signature and nothing more.
        // `CoreNostr.verifyEvent` also turns away events over a year old,
        // and a wallet publishes its info event once and leaves it there.
        //
        // The event is replaceable, and relays can hold different versions
        // of it: the latest is the one that stands.
        let newest = events
            .filter { event in
                event.kind == EventKind.nwcInfo.rawValue
                    && event.pubkey == walletPubkey
                    && (try? KeyPair.verifyEvent(event)) == true
            }
            .max { $0.createdAt < $1.createdAt }

        return newest.flatMap { NWCInfo(content: $0.content, tags: $0.tags) }
    }

    // MARK: Requests

    /// The time a request waits for its answer: the one given, or
    /// ``requestTimeout``, kept to what can be slept for and written into a
    /// request.
    private func effectiveTimeout(_ timeout: TimeInterval?) -> TimeInterval {
        let timeout = timeout ?? requestTimeout
        // The comparison is also false for not-a-number.
        guard timeout > 0 else { return 60 }
        return min(timeout, 86_400)
    }

    /// Asks `connection`'s wallet to do `method`, and returns the `result`
    /// of its answer.
    ///
    /// - Parameter timeout: How long to wait for the answer, if not
    ///   ``requestTimeout``.
    /// - Throws: The wallet's ``NWCError`` if it refused or failed, or a
    ///   ``RequestFailure`` if it did not answer.
    private func request(
        _ method: NWCMethod,
        params: [String: AnyCodable] = [:],
        of connection: WalletConnection,
        timeout: TimeInterval? = nil
    ) async throws -> [String: AnyCodable] {
        try await labelledResult(of: method, params: params, from: connection, timeout: timeout).result
    }

    /// Asks `connection`'s wallet to do `method`.
    ///
    /// The request carries its timeout as its expiration (the NIP-47
    /// `expiration` tag), so that the wallet service ignores one the client
    /// has already given up waiting on — without it, a wallet could make a
    /// payment minutes after the app reported a timeout.
    ///
    /// An answer belongs to its request by the event it is tagged for, and
    /// that has been checked. Its `result_type` is a label on top of that,
    /// and wallets get it wrong or leave it out: a payment that was made is
    /// not reported as failed over a label. So a label that is wrong is
    /// noted, and passed on for the one caller whose result cannot speak for
    /// itself.
    ///
    /// - Returns: The `result` of the wallet's answer, and whether the
    ///   wallet labelled it as the result of `method`.
    private func labelledResult(
        of method: NWCMethod,
        params: [String: AnyCodable] = [:],
        from connection: WalletConnection,
        timeout: TimeInterval? = nil
    ) async throws -> (result: [String: AnyCodable], isLabelled: Bool) {
        let timeout = effectiveTimeout(timeout)
        let event = try NostrEvent.nwcRequest(
            method: method,
            params: params,
            walletPubkey: connection.uri.walletPubkey,
            clientSecret: connection.uri.secret,
            encryption: try encryption(for: connection),
            expiration: Date().addingTimeInterval(timeout)
        )

        let response = try await answer(to: event, from: connection, timeout: timeout)

        if let error = response.error {
            throw error
        }
        guard let result = response.result else {
            throw NWCError(code: .other, message: "Invalid response format: missing result")
        }

        let isLabelled = response.resultType == method.rawValue
        if !isLabelled, !response.resultType.isEmpty {
            nwcLogger.warning("The wallet labelled its answer to \(method.rawValue) as the result of something else")
        }
        return (result, isLabelled)
    }

    /// How a wait for the wallet's answer ended.
    private enum Wait: Sendable {
        case answered(NWCResponse)
        /// The subscription was closed under the wait: the wallet was
        /// disconnected, or the wait was cancelled.
        case closed
        case expired
    }

    /// Sends `request` to `connection`'s wallet and waits for its answer.
    private func answer(
        to request: NostrEvent,
        from connection: WalletConnection,
        timeout: TimeInterval
    ) async throws -> NWCResponse {
        let walletPubkey = connection.uri.walletPubkey
        let clientSecret = connection.uri.secret
        let requestID = request.id

        // Prepare subscription first to avoid missing early responses
        let subscription = try await relayPool.walletSubscribe(
            filters: [Filter(authors: [walletPubkey], kinds: [EventKind.nwcResponse.rawValue], e: [requestID])],
            id: nil
        )
        subscriptions[requestID] = subscription.id

        let outagesBefore = outageCount
        do {
            try await send(request, to: connection, patience: timeout)
        } catch {
            await stopListening(for: requestID, on: subscription.id)
            throw error
        }

        // The answer and the deadline race, and whichever is first ends the
        // other.
        let wait = await withTaskGroup(of: Wait.self) { group in
            group.addTask {
                for await event in subscription.events {
                    if let response = Self.response(in: event, to: requestID, from: walletPubkey, clientSecret: clientSecret) {
                        return .answered(response)
                    }
                }
                return .closed
            }
            group.addTask {
                try? await Task.sleep(for: .wait(seconds: timeout))
                return .expired
            }

            let first = await group.next() ?? .expired
            group.cancelAll()
            return first
        }
        await stopListening(for: requestID, on: subscription.id)

        switch wait {
        case .answered(let response):
            return response
        case .closed:
            try Task.checkCancellation()
            throw RequestFailure.connectionLost
        case .expired:
            try Task.checkCancellation()
            // Answers are not kept by relays. One that passed while no relay
            // was connected is gone, and the silence means less than it does
            // on a connection that held.
            throw outageCount == outagesBefore ? RequestFailure.timedOut : RequestFailure.connectionLost
        }
    }

    /// Publishes `request` to the wallet of `connection`.
    ///
    /// A request made in the moment the sockets are down — the app has just
    /// come back to the front, a relay is being dialed again — is held for
    /// the relay rather than failed on the spot.
    ///
    /// It is given up on only if no relay can have taken it. One that was
    /// sent it and has not acknowledged may well have passed it on, and a
    /// payment reported as failed that the wallet then makes is the worse
    /// mistake. The wait for the answer covers the case where it did not.
    ///
    /// - Throws: ``RequestFailure/notSent`` if no relay can have passed the
    ///   request on; an ``NWCError`` if the wallet is no longer the one in
    ///   use; `CancellationError` if the task was cancelled. In every case
    ///   nothing has been sent.
    private func send(_ request: NostrEvent, to connection: WalletConnection, patience: TimeInterval) async throws {
        // Until a change of wallet that is under way is over, the relays in
        // the pool may be another wallet's.
        try await sessionChangeSettled()
        if !(await relayPool.hasConnectedRelay) {
            await relayPool.connectToAnyRelay(patience: .wait(seconds: min(patience, dialPatience)))
            try await sessionChangeSettled()
        }

        // A request that was called off is not made, and one to a wallet
        // that was disconnected or switched away from in the meantime has
        // nowhere to go.
        try Task.checkCancellation()
        guard activeConnection?.id == connection.id else {
            throw NWCError(code: .unauthorized, message: "No active wallet connection")
        }

        guard await relayPool.publish(request, until: .firstAcceptance).mayHaveBeenDelivered else {
            throw RequestFailure.notSent
        }
    }

    private func stopListening(for requestID: String, on subscriptionID: String) async {
        subscriptions[requestID] = nil
        await relayPool.closeSubscription(id: subscriptionID)
    }

    /// The wallet's answer in `event`, if it is one: from the wallet, tagged
    /// for the request, signed, and readable with the connection's secret.
    ///
    /// Only events that authenticate are accepted. A relay can inject an
    /// event with the wallet's pubkey on it, but it cannot forge the
    /// signature or produce content that decrypts under the shared secret —
    /// junk is passed over, and the wait for the real answer goes on.
    ///
    /// Authenticity is all that is asked of it. The stricter
    /// `CoreNostr.verifyEvent` also applies limits that say nothing about
    /// who sent an event — on its size, on how far its timestamp is from
    /// now — and a wallet whose clock runs ahead would have every answer
    /// refused.
    private nonisolated static func response(
        in event: NostrEvent,
        to requestID: String,
        from walletPubkey: String,
        clientSecret: String
    ) -> NWCResponse? {
        guard event.pubkey == walletPubkey,
              event.kind == EventKind.nwcResponse.rawValue,
              event.tags.contains(where: { $0.count >= 2 && $0[0] == "e" && $0[1] == requestID }),
              (try? KeyPair.verifyEvent(event)) == true,
              let content = try? event.decryptNWCContent(with: clientSecret, peerPubkey: walletPubkey) else {
            return nil
        }
        return try? JSONDecoder().decode(NWCResponse.self, from: Data(content.utf8))
    }

    // MARK: Notifications

    private func subscribeToNotifications() async {
        // Cancel any existing notification task first
        notificationTask?.cancel()
        notificationTask = nil

        // Close any previous notification subscription so repeated
        // reconnects don't leak open subscriptions on the relay.
        if let existingSubscription = notificationSubscription {
            notificationSubscription = nil
            await relayPool.closeSubscription(id: existingSubscription)
        }

        guard let connection = activeConnection else { return }

        // Check if wallet supports notifications
        guard let capabilities = connection.capabilities,
              !capabilities.notifications.isEmpty else {
            return
        }

        guard let clientPubkey = try? KeyPair(privateKey: connection.uri.secret).publicKey else {
            nwcLogger.error("Failed to derive client pubkey for notifications")
            return
        }

        // Per NIP-47, a wallet service that supports both encryption schemes
        // publishes every notification twice: kind 23197 (NIP-44) and kind 23196
        // (NIP-04). Listen to exactly one — matching the negotiated encryption —
        // otherwise each payment event is delivered and processed twice.
        let notificationKind: EventKind = capabilities.encryptionSchemes.contains(.nip44)
            ? .nwcNotification
            : .nwcNotificationLegacy

        let filter = Filter(
            authors: [connection.uri.walletPubkey],
            kinds: [notificationKind.rawValue],
            p: [clientPubkey]
        )

        do {
            let subscription = try await relayPool.walletSubscribe(filters: [filter], id: nil)

            // Making the subscription took a moment. If the wallet in use
            // has changed in it, or someone else has subscribed meanwhile,
            // this one is not wanted.
            guard activeConnection?.id == connection.id, notificationSubscription == nil else {
                await relayPool.closeSubscription(id: subscription.id)
                return
            }
            notificationSubscription = subscription.id

            // Store task reference so we can cancel it on disconnect
            notificationTask = Task { [weak self] in
                for await event in subscription.events {
                    guard !Task.isCancelled else { break }
                    self?.handleNotification(event)
                }
            }
        } catch {
            nwcLogger.error("Failed to subscribe to notifications", error: error)
        }
    }

    /// A notification as it arrives. What it is about is kept as the wallet
    /// wrote it: wallets announce things this library has no name for, and
    /// those are to be passed over, not to fail.
    private struct IncomingNotification: Decodable {
        let type: String
        let fields: [String: AnyCodable]

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            type = try container.decode(String.self, forKey: .type)
            fields = try container.decodeIfPresent([String: AnyCodable].self, forKey: .fields) ?? [:]
        }

        private enum CodingKeys: String, CodingKey {
            case type = "notification_type"
            case fields = "notification"
        }
    }

    /// Takes in a notification from the wallet: reads it, and has the state
    /// it is about read again before it goes out on ``events``.
    private func handleNotification(_ event: NostrEvent) {
        guard let connection = activeConnection,
              processedNotifications[event.id] == nil,
              event.pubkey == connection.uri.walletPubkey,
              event.kind == EventKind.nwcNotification.rawValue || event.kind == EventKind.nwcNotificationLegacy.rawValue,
              (try? KeyPair.verifyEvent(event)) == true else {
            return
        }
        markProcessed(event.id, in: &processedNotifications)

        guard let content = try? event.decryptNWCContent(with: connection.uri.secret, peerPubkey: connection.uri.walletPubkey),
              let notification = try? JSONDecoder().decode(IncomingNotification.self, from: Data(content.utf8)) else {
            nwcLogger.warning("A notification from the wallet could not be read")
            return
        }
        guard let type = NWCNotificationType(rawValue: notification.type) else {
            // A hold invoice accepted, say. Not something gone wrong.
            nwcLogger.debug("Passing over a wallet notification of a type that is not known")
            return
        }

        let payment = makePaymentNotification(of: type, from: notification.fields)
        switch type {
        case .paymentReceived:
            nwcLogger.info("Payment received notification", metadata: LogMetadata(["wallet": connection.uri.walletPubkey]))
            undeliveredEvents.append(.paymentReceived(payment))
        case .paymentSent:
            nwcLogger.info("Payment sent notification", metadata: LogMetadata(["wallet": connection.uri.walletPubkey]))
            undeliveredEvents.append(.paymentSent(payment))
        }
        refreshStateIfNeeded()
    }

    /// Builds the public notification payload from the on-the-wire NIP-47 object.
    private func makePaymentNotification(
        of notificationType: NWCNotificationType,
        from fields: [String: AnyCodable]
    ) -> NWCPaymentNotification {
        // The payload's own type field wins; fall back to the direction implied
        // by the notification type when the wallet omits it.
        let type = fields["type"]?.stringValue.flatMap(NWCTransactionType.init(rawValue:))
            ?? (notificationType == .paymentReceived ? .incoming : .outgoing)

        return NWCPaymentNotification(
            type: type,
            state: fields["state"]?.stringValue.flatMap(NWCTransactionState.init(rawValue:)),
            invoice: fields["invoice"]?.stringValue,
            description: fields["description"]?.stringValue,
            preimage: fields["preimage"]?.stringValue,
            paymentHash: fields["payment_hash"]?.stringValue,
            amount: fields["amount"]?.int64Value,
            feesPaid: fields["fees_paid"]?.int64Value,
            createdAt: fields["created_at"]?.dateValue,
            settledAt: fields["settled_at"]?.dateValue,
            descriptionHash: fields["description_hash"]?.stringValue,
            expiresAt: fields["expires_at"]?.dateValue,
            metadata: fields["metadata"]?.objectValue
        )
    }

    // MARK: Keeping state current

    /// Has ``balance`` and ``recentTransactions`` read again, and the events
    /// that were waiting on that handed out — unless that is under way.
    ///
    /// One refresh runs at a time. Events that arrive while it runs wait for
    /// the next one: the one under way may have read the wallet before their
    /// payment was in it. So a burst of notifications costs two refreshes,
    /// not two requests apiece, and no event waits behind another's.
    private func refreshStateIfNeeded() {
        guard stateRefreshTask == nil else { return }
        stateRefreshTask = Task { [weak self] in
            while let self, self.stateIsStale || !self.undeliveredEvents.isEmpty {
                let events = self.undeliveredEvents
                self.undeliveredEvents.removeAll()
                self.stateIsStale = false

                // Before the events go out, so that observed properties are
                // already up to date when subscribers receive them.
                let wasAnswered = await self.refreshState()

                // Cancelled: the wallet is no longer the one in use, and
                // whoever cancelled has cleared the rest.
                guard !Task.isCancelled else { return }
                for event in events {
                    self.broadcastEvent(event)
                }

                if wasAnswered || !events.isEmpty {
                    self.unansweredCatchUps = 0
                } else {
                    self.retryCatchUpLater()
                }
            }
            self?.stateRefreshTask = nil
        }
    }

    /// Reads the balance and the transactions of the wallet in use again.
    ///
    /// These are the manager's own requests. They bypass the rate limiter,
    /// so that wallet activity cannot starve what the app asks for of
    /// tokens, and they do not show as ``isLoading``.
    ///
    /// - Returns: Whether the wallet answered: `false` if it was asked and
    ///   said nothing at all.
    private func refreshState() async -> Bool {
        guard let connection = activeConnection else { return true }
        async let balance = refreshBalance(of: connection)
        async let transactions = refreshTransactions(of: connection)
        let answers = await [balance, transactions].compactMap { $0 }
        return answers.isEmpty || answers.contains(true)
    }

    /// - Returns: Whether the wallet answered, or `nil` if it was not asked.
    private func refreshBalance(of connection: WalletConnection) async -> Bool? {
        guard supportsMethod(.getBalance) else { return nil }
        return await wasAnswered {
            _ = try await fetchBalance(from: connection, timeout: refreshTimeout)
        }
    }

    /// - Returns: Whether the wallet answered, or `nil` if it was not asked.
    private func refreshTransactions(of connection: WalletConnection) async -> Bool? {
        guard supportsMethod(.listTransactions) else { return nil }
        return await wasAnswered {
            _ = try await fetchTransactions(transactionQuery, from: connection, timeout: refreshTimeout)
        }
    }

    /// Whether the wallet answered `request` — if only to refuse it.
    private func wasAnswered(_ request: () async throws -> Void) async -> Bool {
        do {
            try await request()
            return true
        } catch is RequestFailure {
            return false
        } catch is CancellationError {
            return false
        } catch {
            return true
        }
    }

    /// Has the wallet's state read again in a while, after a catch-up that
    /// nobody answered.
    ///
    /// When it is the relay that was away, the wallet has to find its way
    /// back to it too, and is often the last to. A request that passes
    /// before it has is lost, so the catch-up is made again — a few times,
    /// further apart each time, and then left to the next notification.
    private func retryCatchUpLater() {
        guard unansweredCatchUps < Self.catchUpRetryLimit else { return }
        unansweredCatchUps += 1
        let pause = catchUpRetryPause * pow(2, Double(unansweredCatchUps - 1))

        catchUpRetryTask?.cancel()
        catchUpRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .wait(seconds: pause))
            guard !Task.isCancelled, let self else { return }
            self.stateIsStale = true
            self.refreshStateIfNeeded()
        }
    }

    // MARK: Relay connectivity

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

        guard case .connected = connectionState else { return }
        if connected.isEmpty {
            outageCount += 1
            nwcLogger.warning("No relay of the wallet is connected; they are being dialed again")
        } else if hadNone {
            catchUpAfterOutage()
        }
    }

    /// Reads the wallet's state again after a time with no relay connected.
    ///
    /// Notifications are not kept by relays, so what the wallet announced
    /// meanwhile is gone, and what the app shows is out of date without
    /// anything saying so. An app that has nothing of the wallet's state to
    /// show has nothing to bring up to date.
    private func catchUpAfterOutage() {
        guard balance != nil || hasListedTransactions || !recentTransactions.isEmpty else { return }
        stateIsStale = true
        refreshStateIfNeeded()
    }

    // MARK: - Event Stream

    /// An async stream of high-level wallet events for the active connection.
    ///
    /// Emits an ``NWCEvent`` whenever the wallet sends a NIP-47 notification.
    /// Internal state (balance, recent transactions) is refreshed *before* the
    /// event is delivered, so observed properties are already up to date when
    /// a subscriber receives one.
    ///
    /// - Note: Events are only emitted by wallets that support NIP-47 notifications
    ///   (see ``supportsNotifications``). Callers should fall back to polling for
    ///   wallets that don't. Notifications the wallet sent while none of its
    ///   relays was connected are not made up for as events — but the
    ///   observed state is read again when a relay is back.
    ///
    /// ## Example
    ///
    /// ```swift
    /// for await event in walletManager.events {
    ///     if case .paymentReceived(let payment) = event {
    ///         print("Received \(payment.amount ?? 0) msat")
    ///         await refreshUI()
    ///     }
    /// }
    /// ```
    public var events: AsyncStream<NWCEvent> {
        AsyncStream { continuation in
            let id = UUID()
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.eventContinuations.removeValue(forKey: id)
                }
            }
        }
    }

    private func broadcastEvent(_ event: NWCEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    // MARK: - Rebuilding a session

    /// Sets whether ``handleConnectionLost()`` goes on to set the session up
    /// again by itself.
    ///
    /// This has no bearing on relays that drop: those are dialed again
    /// whatever is set here.
    ///
    /// - Parameter enabled: Whether ``handleConnectionLost()`` schedules
    ///   attempts to reconnect. On by default.
    public func setAutoReconnect(enabled: Bool) {
        isAutoReconnectEnabled = enabled
        if !enabled {
            cancelReconnection()
        }
    }

    /// Calls off the attempts to reconnect that ``handleConnectionLost()``
    /// has scheduled.
    public func cancelReconnection() {
        reconnectionTask?.cancel()
        reconnectionTask = nil
        reconnectionAttempts = 0
    }

    /// Schedules an attempt to set the session up again, later each time
    /// one fails.
    private func scheduleReconnection() {
        guard isAutoReconnectEnabled else { return }
        guard activeConnection != nil else { return }
        guard reconnectionAttempts < Self.maxReconnectionAttempts else {
            nwcLogger.error("Maximum reconnection attempts reached", metadata: LogMetadata([
                "attempts": String(reconnectionAttempts)
            ]))
            connectionState = .failed(NWCError(code: .other, message: "Connection failed after \(reconnectionAttempts) attempts"))
            return
        }

        // Cancel any existing reconnection task
        reconnectionTask?.cancel()

        // Calculate delay with exponential backoff and jitter
        let baseDelay = Self.baseReconnectionDelay * pow(2.0, Double(reconnectionAttempts))
        let jitter = Double.random(in: 0...0.3) * baseDelay
        let delay = min(baseDelay + jitter, Self.maxReconnectionDelay)

        nwcLogger.info("Scheduling reconnection", metadata: LogMetadata([
            "attempt": String(reconnectionAttempts + 1),
            "delay_seconds": String(format: "%.1f", delay)
        ]))

        reconnectionTask = Task { [weak self] in
            try? await Task.sleep(for: .wait(seconds: delay))
            guard !Task.isCancelled, let self else { return }

            switch self.connectionState {
            case .connected:
                // Set up in the meantime, by a request that needed it.
                self.reconnectionAttempts = 0
                return
            case .connecting:
                // Being set up right now. Look again later.
                self.scheduleReconnection()
                return
            case .disconnected, .failed:
                break
            }

            self.reconnectionAttempts += 1

            do {
                try await self.establishSession()
                nwcLogger.info("Reconnection successful")
            } catch is CancellationError {
                // Overtaken by a change of wallet, or called off.
            } catch {
                guard !Task.isCancelled else { return }
                nwcLogger.warning("Reconnection attempt failed: \(error.localizedDescription)", metadata: LogMetadata([
                    "attempt": String(self.reconnectionAttempts)
                ]))
                self.scheduleReconnection()
            }
        }
    }

    /// Gives the session up for lost and sets it up again, trying anew at
    /// growing intervals until it works.
    ///
    /// There is rarely a reason to call this, and the manager never does.
    /// A relay that drops is dialed again by the pool underneath, the
    /// wallet's notifications are subscribed to again on it when it is
    /// back, and ``connectionState`` stays `.connected` throughout:
    /// ``connectedRelays`` is what shows a relay missing. This is for an app
    /// that knows better — that the session has to be built again from the
    /// start — and wants that retried for it. ``connectionState`` is
    /// `.disconnected` until an attempt succeeds, and `.failed` if none of
    /// ten does.
    ///
    /// Does nothing unless the state is `.connected`, and schedules nothing
    /// if ``setAutoReconnect(enabled:)`` turned that off.
    public func handleConnectionLost() {
        guard case .connected = connectionState else { return }

        connectionState = .disconnected
        nwcLogger.warning("Connection lost, attempting to reconnect")

        scheduleReconnection()
    }

    // MARK: - Persistence

    /// Waits until the saved connections have been read — reading them
    /// again, if the attempt made at the start could not.
    private func loadSavedConnections() async {
        await initialLoad?.value
        if !hasLoadedConnections {
            await loadConnections()
        }
    }

    private func loadConnections() async {
        let saved: Data?
        do {
            saved = try await keychain.loadIfPresent(key: Self.connectionsKey)
        } catch {
            // The Keychain could not be read: the device is locked, say.
            // That is not the same as nothing being saved, and what is
            // there must not be written over on the strength of it.
            loadFailure = error
            nwcLogger.warning("The saved wallet connections could not be read, and will be read again")
            return
        }
        hasLoadedConnections = true
        loadFailure = nil

        var stored: [WalletConnection] = []
        if let saved {
            do {
                stored = try JSONDecoder().decode([WalletConnection].self, from: saved)
            } catch {
                // What cannot be decoded cannot be used, and is left to be
                // replaced.
                nwcLogger.error("The saved wallet connections could not be decoded")
            }
        }

        // Connections made while the Keychain could not be read are in
        // memory only. They are kept, and — now that it is known what they
        // join — written down.
        let unsaved = connections.filter { connection in !stored.contains { $0.id == connection.id } }
        let superseded = Set(unsaved.map(\.uri.walletPubkey))
        connections = stored.filter { !superseded.contains($0.uri.walletPubkey) } + unsaved

        // Only load active connection if one isn't already set (connect() might have set it)
        if activeConnection == nil,
           let activeData = try? await keychain.load(key: Self.activeConnectionKey),
           activeConnection == nil {
            let activeId = String(decoding: activeData, as: UTF8.self)
            activeConnection = connections.first { $0.id == activeId }
        }

        if !unsaved.isEmpty {
            await writeConnections()
            await writeActiveConnection()
        }
    }

    private func saveConnections() async {
        // What the Keychain holds has to be known before it is replaced.
        await loadSavedConnections()
        guard hasLoadedConnections else {
            nwcLogger.error("Wallet connections not saved: what is stored could not be read")
            return
        }
        await writeConnections()
    }

    private func writeConnections() async {
        do {
            // No connection, nothing kept. An empty list would lie in the
            // Keychain for as long as the device is in use, beyond the
            // app that wrote it.
            guard !connections.isEmpty else {
                try await keychain.remove(key: Self.connectionsKey)
                return
            }
            let data = try JSONEncoder().encode(connections)
            try await keychain.store(data, forKey: Self.connectionsKey)
        } catch {
            nwcLogger.error("Failed to save connections", error: error)
        }
    }

    private func saveActiveConnection() async {
        guard hasLoadedConnections else { return }
        await writeActiveConnection()
    }

    private func writeActiveConnection() async {
        do {
            if let activeId = activeConnection?.id {
                try await keychain.store(Data(activeId.utf8), forKey: Self.activeConnectionKey)
            } else {
                try await keychain.remove(key: Self.activeConnectionKey)
            }
        } catch {
            nwcLogger.error("Failed to save active connection", error: error)
        }
    }
}

// MARK: - Convenience Extensions

extension WalletConnectManager {

    /// Checks if the active wallet supports a specific NWC method.
    ///
    /// Use this to conditionally enable features based on wallet capabilities.
    ///
    /// - Parameter method: The NWC method to check support for
    /// - Returns: `true` if the wallet supports the method, `false` otherwise
    ///
    /// ## Example
    ///
    /// ```swift
    /// if walletManager.supportsMethod(.payInvoice) {
    ///     // Show payment UI
    /// } else {
    ///     // Show "not supported" message
    /// }
    /// ```
    public func supportsMethod(_ method: NWCMethod) -> Bool {
        guard let capabilities = activeConnection?.capabilities else {
            // When capabilities are unknown (info event wasn't received), optimistically
            // assume the wallet supports the method. The wallet will return an appropriate
            // error if it doesn't, which is better than silently blocking all operations.
            return true
        }
        return capabilities.methods.contains(method)
    }

    /// Checks whether the active wallet says it supports an optional NWC
    /// extension.
    ///
    /// Extensions are the specifications kept alongside NIP-47 — notifications,
    /// hold invoices, transaction history and so on — and a wallet lists the
    /// ones it implements in its info event.
    ///
    /// - Parameter identifier: The extension's identifier, e.g. `"02"`
    /// - Returns: `true` if the wallet lists the extension. `false` if it does
    ///   not, or if what the wallet supports is not known: unlike a method,
    ///   an extension is not something to try and see.
    public func supportsExtension(_ identifier: String) -> Bool {
        activeConnection?.capabilities?.extensions.contains(identifier) ?? false
    }

    /// Indicates whether the active wallet supports real-time notifications.
    ///
    /// When `true`, the wallet will send notifications for incoming and outgoing payments.
    public var supportsNotifications: Bool {
        guard let capabilities = activeConnection?.capabilities else {
            return false
        }
        return !capabilities.notifications.isEmpty
    }

    /// The preferred encryption scheme for the active wallet connection.
    ///
    /// Returns NIP-44 if supported (the secure default), otherwise falls back to NIP-04
    /// for legacy wallet compatibility.
    ///
    /// - Note: NIP-44 is the recommended encryption scheme. NIP-04 is deprecated and
    ///   should only be used for backwards compatibility with older wallets.
    public var preferredEncryption: NWCEncryption {
        guard let capabilities = activeConnection?.capabilities else {
            // Default to NIP-44 (secure) when capabilities are unknown
            // The wallet will respond with an error if it doesn't support NIP-44
            return .nip44
        }

        // Prefer NIP-44 if supported, fall back to NIP-04 only if explicitly needed
        if capabilities.encryptionSchemes.contains(.nip44) {
            return .nip44
        } else if capabilities.encryptionSchemes.contains(.nip04) {
            return .nip04
        } else {
            // No encryption schemes specified, assume NIP-44 support
            return .nip44
        }
    }
}
