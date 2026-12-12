//
//  NWCTestSupport.swift
//  NostrKitTests
//
//  Shared infrastructure for NIP-47 tests: a wallet service that answers the
//  way a test scripts it to, storage that can be locked the way the Keychain
//  is, and a harness that pairs a manager with both.
//

import Foundation
import Security
import Testing
import CoreNostr
@testable import NostrKit

/// A wallet service for tests.
///
/// It rides on any `WalletRelayPool`: the in-memory bus a test's manager is
/// on, or a real pool connected to a loopback relay. Requests are decrypted
/// and recorded, and each is answered by its method — with an answer that
/// suits most tests, or with whatever a test arranges. Everything it sends
/// is signed and encrypted for real.
actor TestWalletService {

    /// One response event: its content, and the payment of a batch it is
    /// about, if it is about one.
    struct Reply: Sendable {
        var content: String
        var identifier: String?

        /// A result of `method`, labelled as one. `result` is the JSON of
        /// the result object.
        static func result(_ method: NWCMethod, _ result: String, identifier: String? = nil) -> Reply {
            Reply(content: #"{"result_type":"\#(method.rawValue)","result":\#(result)}"#, identifier: identifier)
        }

        /// A refusal of `method`, with one of NIP-47's error codes.
        static func error(_ method: NWCMethod, code: String, message: String = "refused", identifier: String? = nil) -> Reply {
            Reply(
                content: #"{"result_type":"\#(method.rawValue)","error":{"code":"\#(code)","message":"\#(message)"}}"#,
                identifier: identifier
            )
        }

        /// Content written out in full, for answers out of the ordinary.
        static func raw(_ content: String, identifier: String? = nil) -> Reply {
            Reply(content: content, identifier: identifier)
        }
    }

    /// The preimage the service reports for every payment it makes.
    static let preimage = String(repeating: "ab", count: 32)

    /// Every method a test may ask of the wallet.
    static let allMethods: [NWCMethod] = [
        .payInvoice, .payKeysend, .makeInvoice, .lookupInvoice, .listTransactions,
        .getBalance, .getBudget, .getInfo, .multiPayInvoice, .multiPayKeysend
    ]

    /// The wallet's key.
    nonisolated let keyPair: KeyPair

    /// The key of the connection: what a pairing code carries as its secret.
    nonisolated let client: KeyPair

    private let pool: any WalletRelayPool

    /// The requests received so far, in the order they arrived.
    private(set) var requests: [NWCRequest] = []

    /// The request events received so far, as they were signed.
    private(set) var requestEvents: [NostrEvent] = []

    private var balance: Int64 = 21_000
    private var silent: Set<NWCMethod> = []
    private var scripted: [NWCMethod: @Sendable (NWCRequest) -> [Reply]] = [:]
    private var delay: Duration = .zero
    private var listening: Task<Void, Never>?
    private var subscriptionID: String?

    init(pool: any WalletRelayPool) throws {
        self.pool = pool
        self.keyPair = try KeyPair.generate()
        self.client = try KeyPair.generate()
    }

    nonisolated var walletPubkey: String { keyPair.publicKey }

    /// The connection a pairing code for this wallet describes.
    nonisolated func connectionURI(relays: [String] = ["wss://wallet.test"]) -> NWCConnectionURI {
        NWCConnectionURI(walletPubkey: keyPair.publicKey, relays: relays, secret: client.privateKey)
    }

    /// The pairing code itself.
    nonisolated func pairingCode(relays: [String] = ["wss://wallet.test"]) -> String {
        let relayItems = relays.map { "relay=\($0)" }.joined(separator: "&")
        return "nostr+walletconnect://\(keyPair.publicKey)?\(relayItems)&secret=\(client.privateKey)"
    }

    /// The wallet's info event: what it says it can do.
    nonisolated func infoEvent(
        methods: [NWCMethod] = TestWalletService.allMethods,
        notifications: [String] = ["payment_received", "payment_sent"],
        createdAt: Date = Date()
    ) throws -> NostrEvent {
        var tags = [["encryption", "nip44_v2"]]
        if !notifications.isEmpty {
            tags.append(["notifications", notifications.joined(separator: " ")])
        }
        return try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            createdAt: createdAt,
            kind: EventKind.nwcInfo.rawValue,
            tags: tags,
            content: methods.map(\.rawValue).joined(separator: " ")
        ))
    }

    // MARK: - Running

    /// Starts listening for requests. The service runs until `stop()`,
    /// whether or not a test holds on to it.
    func start() async throws {
        let subscription = try await pool.walletSubscribe(
            filters: [Filter(kinds: [EventKind.nwcRequest.rawValue], p: [keyPair.publicKey])],
            id: nil
        )
        subscriptionID = subscription.id
        listening = Task {
            for await event in subscription.events {
                self.receive(event)
            }
        }
    }

    func stop() async {
        listening?.cancel()
        listening = nil
        if let subscriptionID {
            await pool.closeSubscription(id: subscriptionID)
        }
        subscriptionID = nil
    }

    // MARK: - Scripting

    func setBalance(_ balance: Int64) {
        self.balance = balance
    }

    /// Makes the wallet say nothing in answer to `methods`.
    func silence(_ methods: NWCMethod...) {
        silent.formUnion(methods)
    }

    /// Has the wallet answer `methods` again.
    func answerAgain(_ methods: NWCMethod...) {
        silent.subtract(methods)
    }

    /// Has the wallet answer `method` with what `replies` returns: as many
    /// response events as it likes, or none.
    func answer(_ method: NWCMethod, with replies: @escaping @Sendable (NWCRequest) -> [Reply]) {
        scripted[method] = replies
    }

    /// Makes the wallet take `delay` over each answer.
    func delayAnswers(by delay: Duration) {
        self.delay = delay
    }

    /// How many requests for `method` have arrived.
    func count(of method: NWCMethod) -> Int {
        requests.count { $0.method == method }
    }

    /// The parameters of the latest request for `method`.
    func latestParameters(of method: NWCMethod) -> [String: AnyCodable]? {
        requests.last { $0.method == method }?.params
    }

    // MARK: - Notifications

    /// Publishes a notification to the connection's client. `notification`
    /// is the JSON of the notification object.
    func notify(_ type: String, _ notification: String = #"{"type":"incoming","amount":1000}"#) async throws {
        let content = try keyPair.encryptNIP44(
            message: #"{"notification_type":"\#(type)","notification":\#(notification)}"#,
            to: client.publicKey
        )
        let event = try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            createdAt: Date(),
            kind: EventKind.nwcNotification.rawValue,
            tags: [["p", client.publicKey]],
            content: content
        ))
        _ = await pool.publish(event, until: .firstAcceptance)
    }

    // MARK: - Answering

    private func receive(_ event: NostrEvent) {
        guard event.kind == EventKind.nwcRequest.rawValue,
              let content = try? event.decryptNWCContent(with: keyPair.privateKey, peerPubkey: event.pubkey),
              let request = try? JSONDecoder().decode(NWCRequest.self, from: Data(content.utf8)) else {
            return
        }
        requests.append(request)
        requestEvents.append(event)

        guard !silent.contains(request.method) else { return }
        let replies = scripted[request.method]?(request) ?? defaultReplies(to: request)
        let delay = delay

        // Answered apart from the listening, so that a wallet that takes
        // its time over one answer still hears the next request.
        Task {
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            for reply in replies {
                await self.publish(reply, to: event)
            }
        }
    }

    private func defaultReplies(to request: NWCRequest) -> [Reply] {
        switch request.method {
        case .getBalance:
            return [.result(.getBalance, #"{"balance":\#(balance)}"#)]
        case .payInvoice:
            return [.result(.payInvoice, #"{"preimage":"\#(Self.preimage)","fees_paid":21}"#)]
        case .payKeysend:
            return [.result(.payKeysend, #"{"preimage":"\#(Self.preimage)"}"#)]
        case .listTransactions:
            let limit = request.params?["limit"]?.value as? Int ?? 10
            let transactions = (0..<limit).map { index in
                #"{"type":"incoming","amount":1000,"created_at":\#(1_700_000_000 - index),"payment_hash":"hash-\#(index)"}"#
            }
            return [.result(.listTransactions, #"{"transactions":[\#(transactions.joined(separator: ","))]}"#)]
        case .getBudget:
            return [.result(.getBudget, "{}")]
        case .getInfo:
            return [.result(.getInfo, #"{"alias":"Test Wallet","network":"mainnet","methods":["pay_invoice","get_balance"]}"#)]
        default:
            return [.error(request.method, code: "NOT_IMPLEMENTED")]
        }
    }

    private func publish(_ reply: Reply, to request: NostrEvent) async {
        var tags = [["p", request.pubkey], ["e", request.id]]
        if let identifier = reply.identifier {
            tags.append(["d", identifier])
        }
        guard let content = try? keyPair.encryptNIP44(message: reply.content, to: request.pubkey),
              let event = try? keyPair.signEvent(NostrEvent(
                  pubkey: keyPair.publicKey,
                  createdAt: Date(),
                  kind: EventKind.nwcResponse.rawValue,
                  tags: tags,
                  content: content
              )) else {
            return
        }
        _ = await pool.publish(event, until: .firstAcceptance)
    }
}

/// Storage in memory that can be locked, the way the Keychain is while the
/// device is: nothing can be read from it or written to it, and that says
/// nothing about what it holds.
actor TestWalletStorage: WalletStorage {
    /// The keys `WalletConnectManager` keeps its connections under.
    static let connectionsKey = "wallet_connections"
    static let activeConnectionKey = "active_connection"

    private var items: [String: Data]
    private var isLocked = false

    init() {
        items = [:]
    }

    /// Storage that already holds `connections`, with `active` as the one
    /// in use.
    init(saved connections: [WalletConnectManager.WalletConnection], active: WalletConnectManager.WalletConnection? = nil) throws {
        var items = [Self.connectionsKey: try JSONEncoder().encode(connections)]
        if let active {
            items[Self.activeConnectionKey] = Data(active.id.utf8)
        }
        self.items = items
    }

    func lock() {
        isLocked = true
    }

    func unlock() {
        isLocked = false
    }

    /// The connections that are saved, whether or not the storage is locked.
    func savedConnections() throws -> [WalletConnectManager.WalletConnection] {
        guard let data = items[Self.connectionsKey] else { return [] }
        return try JSONDecoder().decode([WalletConnectManager.WalletConnection].self, from: data)
    }

    /// The identifier saved as that of the connection in use.
    func savedActiveConnectionID() -> String? {
        items[Self.activeConnectionKey].map { String(decoding: $0, as: UTF8.self) }
    }

    /// Whether nothing at all is kept.
    var isEmpty: Bool {
        items.isEmpty
    }

    func store(_ data: Data, forKey key: String) async throws {
        try ensureUnlocked()
        items[key] = data
    }

    func load(key: String) async throws -> Data {
        try ensureUnlocked()
        guard let data = items[key] else {
            throw KeychainWrapper.KeychainError.noData
        }
        return data
    }

    func remove(key: String) async throws {
        try ensureUnlocked()
        items[key] = nil
    }

    private func ensureUnlocked() throws {
        guard !isLocked else {
            throw KeychainWrapper.KeychainError.unhandledError(status: errSecInteractionNotAllowed)
        }
    }
}

/// A wallet service and a manager on one in-memory relay.
@MainActor
struct WalletHarness {
    let bus: NIP46RelayBus
    let wallet: TestWalletService
    let storage: TestWalletStorage
    let manager: WalletConnectManager

    /// The connection the manager was made with.
    let connection: WalletConnectManager.WalletConnection

    /// A manager that has `wallet`'s connection saved as the one in use,
    /// and has not been asked for anything yet.
    ///
    /// - Parameters:
    ///   - methods: What the wallet says it can do; `nil` for a connection
    ///     whose capabilities were never read.
    ///   - notifications: What the wallet says it announces.
    init(
        methods: Set<NWCMethod>? = Set(TestWalletService.allMethods),
        notifications: Set<NWCNotificationType> = [.paymentReceived, .paymentSent],
        maxRequestsPerMinute: Int = 120
    ) async throws {
        let bus = NIP46RelayBus()
        let wallet = try TestWalletService(pool: bus)
        try await wallet.start()

        var connection = WalletConnectManager.WalletConnection(uri: wallet.connectionURI(), alias: "Test Wallet")
        if let methods {
            connection.capabilities = NWCInfo(methods: methods, notifications: notifications, encryptionSchemes: [.nip44])
        }

        let storage = TestWalletStorage()
        self.bus = bus
        self.wallet = wallet
        self.storage = storage
        self.connection = connection
        self.manager = WalletConnectManager(
            relayPool: bus,
            keychain: storage,
            seedConnections: [connection],
            activeConnectionId: connection.id,
            maxRequestsPerMinute: maxRequestsPerMinute
        )
    }

    /// The same, with the session already set up.
    static func connected(
        methods: Set<NWCMethod>? = Set(TestWalletService.allMethods),
        notifications: Set<NWCNotificationType> = [.paymentReceived, .paymentSent]
    ) async throws -> WalletHarness {
        let harness = try await WalletHarness(methods: methods, notifications: notifications)
        try await harness.manager.reconnect()
        return harness
    }

    /// Takes the relay away, and waits until the manager has noticed.
    func loseRelay() async {
        await bus.disconnectAll()
        #expect(await eventually { await manager.connectedRelays.isEmpty })
    }

    /// Brings the relay back, and waits until the manager has noticed.
    func regainRelay() async {
        await bus.connectAll()
        #expect(await eventually { await manager.hasRelayConnection })
    }

    /// Whether the manager's session is up.
    var isConnected: Bool {
        if case .connected = manager.connectionState { true } else { false }
    }
}

/// Collects what `stream` delivers until there are `count` elements, and
/// for a moment longer in case more than that is on its way.
///
/// A fixed time to listen for is too short on a machine that is busy —
/// what a wallet announces goes out only once its state has been read
/// again, which is two requests — and too long on one that is not. This
/// takes as long as it takes, up to `timeout`.
@MainActor
func collect<Element: Sendable>(
    _ stream: AsyncStream<Element>,
    expecting count: Int,
    timeout: TimeInterval = 10,
    lingering: Duration = .milliseconds(300)
) async -> [Element] {
    let recorder = StreamRecorder<Element>()
    let recording = Task { await recorder.record(stream) }
    defer { recording.cancel() }

    _ = await eventually(timeout: timeout) { await recorder.elements.count >= count }
    try? await Task.sleep(for: lingering)
    return await recorder.elements
}

/// The first thing `stream` delivers, or `nil` if nothing comes within
/// `timeout`.
func firstElement<Element: Sendable>(
    of stream: AsyncStream<Element>,
    within timeout: Duration
) async -> Element? {
    await withTaskGroup(of: Element?.self) { group in
        group.addTask {
            for await element in stream {
                return element
            }
            return nil
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}
