import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@MainActor
@Suite("NIP-47 WalletConnectManager Integration (mocked relays)")
struct NIP47IntegrationTests {
    
    actor InMemoryWalletStorage: WalletStorage {
        private var store: [String: Data] = [:]
        
        func store(_ data: Data, forKey key: String) async throws {
            self.store[key] = data
        }
        
        func load(key: String) async throws -> Data {
            guard let data = store[key] else {
                throw NostrError.notFound(resource: key)
            }
            return data
        }
        
        func remove(key: String) async throws {
            store.removeValue(forKey: key)
        }
    }
    
    private func makeConnections(
        walletPubkey: String,
        clientSecret: String,
        relays: [String] = ["wss://relay.test"]
    ) -> WalletConnectManager.WalletConnection {
        let uri = NWCConnectionURI(
            walletPubkey: walletPubkey,
            relays: relays,
            secret: clientSecret
        )
        
        var connection = WalletConnectManager.WalletConnection(
            uri: uri,
            alias: "Test Wallet"
        )
        
        connection.capabilities = NWCInfo(
            methods: [.payInvoice, .multiPayInvoice, .makeInvoice, .getBalance, .listTransactions],
            notifications: [.paymentReceived],
            encryptionSchemes: [.nip44]
        )
        return connection
    }
    
    @Test("Happy path payInvoice handles response and decrypts payload")
    func testPayInvoiceHappyPath() async throws {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()
        
        let mockPool = MockRelayPool()
        let storage = InMemoryWalletStorage()
        
        await mockPool.setResponseFactory { request in
            // Only respond to NWC requests
            guard request.kind == EventKind.nwcRequest.rawValue else { return nil }
            return try? NostrEvent.nwcResponse(
                requestId: request.id,
                resultType: "pay_invoice",
                result: [
                    "preimage": AnyCodable("deadbeef"),
                    "fees_paid": AnyCodable(Int64(123))
                ],
                clientPubkey: clientKeyPair.publicKey,
                walletSecret: walletKeyPair.privateKey,
                encryption: .nip44
            )
        }
        
        let connection = makeConnections(walletPubkey: walletKeyPair.publicKey, clientSecret: clientKeyPair.privateKey)
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: storage,
            seedConnections: [connection],
            activeConnectionId: connection.id,
            maxRequestsPerMinute: 10
        )
        
        try await manager.reconnect()
        
        let result = try await manager.payInvoice("lnbc10u1p0placeholder")
        #expect(result.preimage == "deadbeef")
        #expect(result.feesPaid == 123)
        #expect(manager.balance == nil) // payInvoice does not update balance by itself

        // The request must carry a NIP-47 expiration tag matching the wait window,
        // so the wallet ignores requests the client already timed out on.
        let published = await mockPool.publishedEvents
        let expirationTag = published.first?.tags.first { $0.count >= 2 && $0[0] == "expiration" }
        #expect(expirationTag != nil, "Requests must carry an expiration tag")
        if let value = expirationTag?[1], let timestamp = TimeInterval(value) {
            let secondsFromNow = timestamp - Date().timeIntervalSince1970
            #expect(secondsFromNow > 30 && secondsFromNow < 120,
                    "Expiration should match the 60s response-wait window")
        }
    }
    
    @Test("listTransactions skips un-decodable transactions gracefully")
    func testListTransactionsSkipsBadEntries() async throws {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()

        let mockPool = MockRelayPool()
        let storage = InMemoryWalletStorage()

        await mockPool.setResponseFactory { request in
            guard request.kind == EventKind.nwcRequest.rawValue else { return nil }

            let validTx: [String: Any] = [
                "type": "incoming",
                "state": "settled",
                "payment_hash": "abc123",
                "amount": 50000,
                "created_at": 1693876973
            ]

            // Malformed: missing required non-optional fields (amount, created_at)
            let malformedTx: [String: Any] = [
                "type": "incoming",
                "payment_hash": "def456"
            ]

            return try? NostrEvent.nwcResponse(
                requestId: request.id,
                resultType: "list_transactions",
                result: [
                    "transactions": AnyCodable([validTx, malformedTx] as [[String: Any]])
                ],
                clientPubkey: clientKeyPair.publicKey,
                walletSecret: walletKeyPair.privateKey,
                encryption: .nip44
            )
        }

        let connection = makeConnections(walletPubkey: walletKeyPair.publicKey, clientSecret: clientKeyPair.privateKey)
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: storage,
            seedConnections: [connection],
            activeConnectionId: connection.id,
            maxRequestsPerMinute: 10
        )

        try await manager.reconnect()

        let transactions = try await manager.listTransactions()
        #expect(transactions.count == 1)
        #expect(transactions[0].paymentHash == "abc123")
        #expect(transactions[0].amount == 50000)
    }

    @Test("Rate limiting prevents rapid repeated requests")
    func testRateLimit() async throws {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()
        
        let mockPool = MockRelayPool()
        let storage = InMemoryWalletStorage()
        await mockPool.setResponseFactory { request in
            try? NostrEvent.nwcResponse(
                requestId: request.id,
                resultType: "pay_invoice",
                result: ["preimage": AnyCodable("p1")],
                clientPubkey: clientKeyPair.publicKey,
                walletSecret: walletKeyPair.privateKey,
                encryption: .nip44
            )
        }
        
        let connection = makeConnections(walletPubkey: walletKeyPair.publicKey, clientSecret: clientKeyPair.privateKey)
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: storage,
            seedConnections: [connection],
            activeConnectionId: connection.id,
            maxRequestsPerMinute: 1
        )
        
        try await manager.reconnect()
        
        _ = try await manager.payInvoice("lnbc10u1p0placeholder")

        await #expect(throws: NWCError.self) {
            _ = try await manager.payInvoice("lnbc10u1p0placeholder")
        }
    }

    @Test("multiPayInvoice returns partial results at the deadline instead of hanging")
    func testMultiPayPartialResponses() async throws {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()

        let mockPool = MockRelayPool()
        let storage = InMemoryWalletStorage()

        // The wallet answers only ONE of the two invoices in the batch.
        await mockPool.setResponseFactory { request in
            guard request.kind == EventKind.nwcRequest.rawValue else { return nil }
            return try? NostrEvent.nwcResponse(
                requestId: request.id,
                resultType: "multi_pay_invoice",
                result: ["preimage": AnyCodable("aaaa")],
                clientPubkey: clientKeyPair.publicKey,
                walletSecret: walletKeyPair.privateKey,
                encryption: .nip44
            )
        }

        let connection = makeConnections(walletPubkey: walletKeyPair.publicKey, clientSecret: clientKeyPair.privateKey)
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: storage,
            seedConnections: [connection],
            activeConnectionId: connection.id,
            maxRequestsPerMinute: 10
        )
        manager.batchResponseTimeoutNanoseconds = 300_000_000 // 0.3s deadline for the test

        try await manager.reconnect()

        let start = Date()
        let results = try await manager.multiPayInvoice([
            WalletConnectManager.BatchInvoice(id: "a", invoice: "lnbc1"),
            WalletConnectManager.BatchInvoice(id: "b", invoice: "lnbc2")
        ])
        let elapsed = Date().timeIntervalSince(start)

        #expect(results.count == 1, "The one response that arrived must be surfaced")
        #expect(results.first?.isSuccess == true)
        #expect(elapsed < 5.0, "Batch collection must end at the deadline, not hang")
    }

    @Test("Notification subscription listens to exactly one kind and doesn't leak on reconnect")
    func testNotificationSubscriptionKindAndNoLeak() async throws {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()

        let mockPool = MockRelayPool()
        let storage = InMemoryWalletStorage()

        let connection = makeConnections(walletPubkey: walletKeyPair.publicKey, clientSecret: clientKeyPair.privateKey)
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: storage,
            seedConnections: [connection],
            activeConnectionId: connection.id,
            maxRequestsPerMinute: 10
        )

        try await manager.reconnect()
        try await manager.reconnect()

        // Stale notification subscriptions must be closed on re-subscribe.
        let count = await mockPool.activeSubscriptionCount()
        #expect(count == 1, "Repeated reconnects must not leak notification subscriptions")

        // A nip44-capable wallet publishes each notification as both kind 23197
        // (nip44) and 23196 (nip04 legacy); listening to both would double-fire.
        let filters = await mockPool.activeSubscriptionFilters().flatMap { $0 }
        let notificationFilter = filters.first { ($0.kinds ?? []).contains(EventKind.nwcNotification.rawValue) }
        #expect(notificationFilter != nil)
        #expect(notificationFilter?.kinds == [EventKind.nwcNotification.rawValue],
                "Must subscribe to the nip44 notification kind only")
    }

    @Test("payInvoice skips junk response events and accepts the authentic one")
    func testPayInvoiceSkipsForgedResponses() async throws {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()

        let mockPool = MockRelayPool()
        let storage = InMemoryWalletStorage()

        // First deliver a forged response: right pubkey/kind/e-tag, but no valid
        // signature and undecryptable content. The real, signed response follows.
        await mockPool.setResponseFactory { request in
            guard request.kind == EventKind.nwcRequest.rawValue else { return nil }

            let real = try? NostrEvent.nwcResponse(
                requestId: request.id,
                resultType: "pay_invoice",
                result: ["preimage": AnyCodable("realpreimage")],
                clientPubkey: clientKeyPair.publicKey,
                walletSecret: walletKeyPair.privateKey,
                encryption: .nip44
            )
            if let real {
                Task {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    await mockPool.yieldToMatchingSubscriptions(real)
                }
            }

            // Unsigned junk that a malicious relay could inject
            return NostrEvent(
                pubkey: walletKeyPair.publicKey,
                createdAt: Date(),
                kind: EventKind.nwcResponse.rawValue,
                tags: [["p", clientKeyPair.publicKey], ["e", request.id]],
                content: "not-a-valid-ciphertext"
            )
        }

        let connection = makeConnections(walletPubkey: walletKeyPair.publicKey, clientSecret: clientKeyPair.privateKey)
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: storage,
            seedConnections: [connection],
            activeConnectionId: connection.id,
            maxRequestsPerMinute: 10
        )

        try await manager.reconnect()

        let result = try await manager.payInvoice("lnbc10u1p0placeholder")
        #expect(result.preimage == "realpreimage", "The forged event must be skipped, not returned or fatal")
    }

    @Test("Notifications carry payment details and refresh state without consuming rate-limit tokens")
    func testNotificationPayloadAndTokenFreeRefresh() async throws {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()

        let mockPool = MockRelayPool()
        let storage = InMemoryWalletStorage()

        // A wallet mock that decrypts each request and answers by method.
        await mockPool.setResponseFactory { request in
            guard request.kind == EventKind.nwcRequest.rawValue,
                  let content = try? request.decryptNWCContent(
                    with: walletKeyPair.privateKey,
                    peerPubkey: clientKeyPair.publicKey
                  ),
                  let decoded = try? JSONDecoder().decode(NWCRequest.self, from: Data(content.utf8)) else {
                return nil
            }

            switch decoded.method {
            case .payInvoice:
                return try? NostrEvent.nwcResponse(
                    requestId: request.id,
                    resultType: "pay_invoice",
                    result: ["preimage": AnyCodable("p1")],
                    clientPubkey: clientKeyPair.publicKey,
                    walletSecret: walletKeyPair.privateKey,
                    encryption: .nip44
                )
            case .getBalance:
                return try? NostrEvent.nwcResponse(
                    requestId: request.id,
                    resultType: "get_balance",
                    result: ["balance": AnyCodable(Int64(42_000))],
                    clientPubkey: clientKeyPair.publicKey,
                    walletSecret: walletKeyPair.privateKey,
                    encryption: .nip44
                )
            case .listTransactions:
                let tx: [String: Any] = [
                    "type": "incoming",
                    "amount": 2_500,
                    "created_at": 1_700_000_000,
                    "payment_hash": "hash-1"
                ]
                return try? NostrEvent.nwcResponse(
                    requestId: request.id,
                    resultType: "list_transactions",
                    result: ["transactions": AnyCodable([tx] as [[String: Any]])],
                    clientPubkey: clientKeyPair.publicKey,
                    walletSecret: walletKeyPair.privateKey,
                    encryption: .nip44
                )
            default:
                return nil
            }
        }

        let connection = makeConnections(walletPubkey: walletKeyPair.publicKey, clientSecret: clientKeyPair.privateKey)
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: storage,
            seedConnections: [connection],
            activeConnectionId: connection.id,
            maxRequestsPerMinute: 1 // a single token for the whole test
        )

        try await manager.reconnect()

        // Consume the only rate-limit token with a user-initiated payment.
        _ = try await manager.payInvoice("lnbc10u1p0placeholder")

        // Subscribe to wallet events before the notification arrives.
        let stream = manager.events
        let eventTask = Task { () -> NWCEvent? in
            for await event in stream { return event }
            return nil
        }

        // Wallet publishes a payment_received notification (kind 23197).
        let notificationEvent = try NostrEvent.nwcNotification(
            type: .paymentReceived,
            notification: [
                "type": AnyCodable("incoming"),
                "amount": AnyCodable(Int64(2_500)),
                "payment_hash": AnyCodable("hash-1"),
                "preimage": AnyCodable("pre-1"),
                "settled_at": AnyCodable(Int64(1_700_000_100))
            ],
            clientPubkey: clientKeyPair.publicKey,
            walletSecret: walletKeyPair.privateKey,
            encryption: .nip44
        )
        await mockPool.yieldToMatchingSubscriptions(notificationEvent)

        // Await the broadcast event, bounded so a regression can't hang the suite.
        let received = await withTaskGroup(of: NWCEvent?.self) { group in
            group.addTask { await eventTask.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        eventTask.cancel()

        guard case .paymentReceived(let payment) = received else {
            Issue.record("Expected a paymentReceived event, got \(String(describing: received))")
            return
        }

        // The event carries the notification payload.
        #expect(payment.type == .incoming)
        #expect(payment.amount == 2_500)
        #expect(payment.paymentHash == "hash-1")
        #expect(payment.preimage == "pre-1")
        #expect(payment.settledAt == Date(timeIntervalSince1970: 1_700_000_100))

        // State was refreshed even though the rate limiter is empty —
        // notification refreshes must not consume user-facing tokens.
        #expect(manager.balance == 42_000)
        #expect(manager.recentTransactions.count == 1)

        // User-initiated calls are still rate limited.
        await #expect(throws: NWCError.self) {
            _ = try await manager.getBalance()
        }
    }

    @Test("connect adopts a re-paired URI with a rotated secret for the same wallet")
    func testConnectAdoptsRotatedSecret() async throws {
        let walletKeyPair = try KeyPair.generate()
        let oldClientKeyPair = try KeyPair.generate()
        let newClientKeyPair = try KeyPair.generate()

        let mockPool = MockRelayPool()
        let storage = InMemoryWalletStorage()

        // Serve a signed info event so capability fetching succeeds quickly.
        let infoEvent = try NostrEvent.nwcInfo(
            methods: [.payInvoice, .getBalance],
            notifications: [],
            encryptionSchemes: [.nip44],
            pubkey: walletKeyPair.publicKey,
            privkey: walletKeyPair.privateKey
        )
        await mockPool.setMockEvents([infoEvent])

        let connection = makeConnections(walletPubkey: walletKeyPair.publicKey, clientSecret: oldClientKeyPair.privateKey)
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: storage,
            seedConnections: [connection],
            activeConnectionId: connection.id,
            maxRequestsPerMinute: 10
        )

        let rotatedURI = "nostr+walletconnect://\(walletKeyPair.publicKey)?relay=wss://relay.test&secret=\(newClientKeyPair.privateKey)"
        try await manager.connect(uri: rotatedURI)

        #expect(manager.connections.count == 1, "Re-pairing must not duplicate the connection")
        #expect(manager.activeConnection?.uri.secret == newClientKeyPair.privateKey,
                "The rotated secret from the fresh URI must replace the stale one")
        #expect(manager.activeConnection?.capabilities?.methods.contains(.getBalance) == true)
    }

    // MARK: - Amounts from the wallet

    /// A wallet's response to `request` with its content given as JSON, for
    /// answers the typed builders cannot express: numbers written a
    /// particular way, a timestamp other than now.
    nonisolated private static func response(
        to request: NostrEvent,
        json: String,
        from wallet: KeyPair,
        clientPubkey: String,
        createdAt: Date = Date()
    ) -> NostrEvent? {
        guard request.kind == EventKind.nwcRequest.rawValue,
              let content = try? wallet.encryptNIP44(message: json, to: clientPubkey) else { return nil }
        return try? wallet.signEvent(NostrEvent(
            pubkey: wallet.publicKey,
            createdAt: createdAt,
            kind: EventKind.nwcResponse.rawValue,
            tags: [["p", clientPubkey], ["e", request.id]],
            content: content
        ))
    }

    /// A connected manager whose wallet answers `get_balance` with the JSON
    /// value `balance`, and the pool it talks to that wallet through.
    private func makeManager(
        answeringBalanceWith balance: String
    ) async throws -> (manager: WalletConnectManager, pool: MockRelayPool) {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()
        let mockPool = MockRelayPool()

        await mockPool.setResponseFactory { request in
            Self.response(
                to: request,
                json: #"{"result_type":"get_balance","result":{"balance":\#(balance)}}"#,
                from: walletKeyPair,
                clientPubkey: clientKeyPair.publicKey
            )
        }

        let connection = makeConnections(walletPubkey: walletKeyPair.publicKey, clientSecret: clientKeyPair.privateKey)
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: InMemoryWalletStorage(),
            seedConnections: [connection],
            activeConnectionId: connection.id
        )
        try await manager.reconnect()
        return (manager, mockPool)
    }

    @Test("a balance that is not a whole number an Int64 can hold is refused, not converted",
          arguments: ["1e30", "-1e30", "9300000000000000000", "1.5", "true", #""21000""#])
    func testBalanceThatIsNotAnAmount(balance: String) async throws {
        let (manager, _) = try await makeManager(answeringBalanceWith: balance)

        await #expect(throws: NWCError.self) {
            _ = try await manager.getBalance()
        }
        #expect(manager.balance == nil)
    }

    @Test("a whole balance is read whichever way the wallet wrote the number")
    func testWholeBalance() async throws {
        for written in ["21000", "21000.0", "2.1e4"] {
            let (manager, _) = try await makeManager(answeringBalanceWith: written)
            #expect(try await manager.getBalance() == 21_000, "balance written as \(written)")
        }
    }

    // MARK: - Events the wallet signed some other time

    @Test("a wallet's info event is trusted however long ago it was published")
    func testOldInfoEventIsAccepted() async throws {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()
        let mockPool = MockRelayPool()

        // Published once, over a year ago, and left on the relay since.
        let infoEvent = try walletKeyPair.signEvent(NostrEvent(
            pubkey: walletKeyPair.publicKey,
            createdAt: Date().addingTimeInterval(-400 * 24 * 60 * 60),
            kind: EventKind.nwcInfo.rawValue,
            tags: [["encryption", "nip44_v2 nip04"], ["notifications", "payment_received"]],
            content: "pay_invoice get_balance"
        ))
        await mockPool.setMockEvents([infoEvent])

        let manager = WalletConnectManager(relayPool: mockPool, keychain: InMemoryWalletStorage())
        try await manager.connect(
            uri: "nostr+walletconnect://\(walletKeyPair.publicKey)?relay=wss://relay.test&secret=\(clientKeyPair.privateKey)"
        )

        let capabilities = try #require(manager.activeConnection?.capabilities)
        #expect(capabilities.methods == [.payInvoice, .getBalance])
        #expect(capabilities.encryptionSchemes == [.nip44, .nip04])
        #expect(capabilities.notifications == [.paymentReceived])
    }

    @Test("a response from a wallet whose clock runs ahead is accepted")
    func testResponseFromTheFuture() async throws {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()
        let mockPool = MockRelayPool()

        await mockPool.setResponseFactory { request in
            Self.response(
                to: request,
                json: #"{"result_type":"get_balance","result":{"balance":21000}}"#,
                from: walletKeyPair,
                clientPubkey: clientKeyPair.publicKey,
                createdAt: Date().addingTimeInterval(20 * 60)
            )
        }

        let connection = makeConnections(walletPubkey: walletKeyPair.publicKey, clientSecret: clientKeyPair.privateKey)
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: InMemoryWalletStorage(),
            seedConnections: [connection],
            activeConnectionId: connection.id
        )
        try await manager.reconnect()

        #expect(try await manager.getBalance() == 21_000)
    }

    // MARK: - Relays

    @Test("a request a relay took without acknowledging is still waited on")
    func testUnacknowledgedPublishIsNotAFailure() async throws {
        let (manager, mockPool) = try await makeManager(answeringBalanceWith: "21000")

        // The relays pass events on, but never say so. Reporting the request
        // as failed would be wrong: the wallet received it.
        await mockPool.setPublishesUnacknowledged(true)

        #expect(try await manager.getBalance() == 21_000)
    }

    @Test("a request every relay refused fails at once")
    func testRefusedPublishFails() async throws {
        let (manager, mockPool) = try await makeManager(answeringBalanceWith: "21000")
        await mockPool.setPublishFailure(true)

        let clock = ContinuousClock()
        let started = clock.now
        await #expect(throws: NWCError.self) {
            _ = try await manager.getBalance()
        }
        #expect(clock.now - started < .seconds(5))
    }

    @Test("connecting does not wait on an unreachable relay once another is up")
    func testConnectingWithOneRelayDown() async throws {
        let bus = NIP46RelayBus()
        // Dialing does not finish — one relay never answers — but another is
        // connected and usable in the meantime.
        await bus.holdConnections(oneRelayUp: true)

        let connection = makeConnections(
            walletPubkey: try KeyPair.generate().publicKey,
            clientSecret: try KeyPair.generate().privateKey,
            relays: ["wss://up.test", "wss://down.test"]
        )
        let manager = WalletConnectManager(
            relayPool: bus,
            keychain: InMemoryWalletStorage(),
            seedConnections: [connection],
            activeConnectionId: connection.id
        )

        let clock = ContinuousClock()
        let started = clock.now
        try await manager.reconnect()

        #expect(clock.now - started < .seconds(3))
        guard case .connected = manager.connectionState else {
            Issue.record("Expected the wallet to be connected, got \(manager.connectionState)")
            return
        }
        await bus.releaseConnections()
    }

    @Test("switching wallets leaves only the new wallet's relays in the pool")
    func testSwitchingWalletsReplacesTheRelays() async throws {
        let bus = NIP46RelayBus()
        let first = makeConnections(
            walletPubkey: try KeyPair.generate().publicKey,
            clientSecret: try KeyPair.generate().privateKey,
            relays: ["wss://first-wallet.test", "wss://shared.test"]
        )
        let second = makeConnections(
            walletPubkey: try KeyPair.generate().publicKey,
            clientSecret: try KeyPair.generate().privateKey,
            relays: ["wss://second-wallet.test", "wss://shared.test"]
        )
        let manager = WalletConnectManager(
            relayPool: bus,
            keychain: InMemoryWalletStorage(),
            seedConnections: [first, second],
            activeConnectionId: first.id
        )

        try await manager.reconnect()
        #expect(await bus.relayURLs == ["wss://first-wallet.test", "wss://shared.test"])

        // The first wallet's relay has no business hearing the second
        // wallet's requests, or standing in for its relays being reachable.
        try await manager.switchConnection(to: second)
        #expect(await bus.relayURLs == ["wss://second-wallet.test", "wss://shared.test"])
    }

    @Test("a failed attempt to connect another wallet leaves the one in use reachable")
    func testFailedConnectKeepsTheActiveWalletReachable() async throws {
        let (manager, mockPool) = try await makeManager(answeringBalanceWith: "21000")
        #expect(try await manager.getBalance() == 21_000)

        // Pairing a second wallet gets as far as swapping the relays, then fails.
        await mockPool.refuseRelay("wss://unusable.test")
        let otherWallet = try KeyPair.generate().publicKey
        let otherSecret = try KeyPair.generate().privateKey
        await #expect(throws: (any Error).self) {
            try await manager.connect(
                uri: "nostr+walletconnect://\(otherWallet)?relay=wss://unusable.test&secret=\(otherSecret)"
            )
        }

        #expect(manager.connections.count == 1)
        #expect(try await manager.getBalance() == 21_000)
    }

    // MARK: - Capabilities

    @Test("reconnecting asks a wallet for its capabilities when the first attempt to read them came up empty")
    func testReconnectFillsInMissingCapabilities() async throws {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()
        let mockPool = MockRelayPool()

        // Stored without capabilities: the info event had not arrived in time.
        let connection = WalletConnectManager.WalletConnection(uri: NWCConnectionURI(
            walletPubkey: walletKeyPair.publicKey,
            relays: ["wss://relay.test"],
            secret: clientKeyPair.privateKey
        ))
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: InMemoryWalletStorage(),
            seedConnections: [connection],
            activeConnectionId: connection.id
        )
        #expect(manager.activeConnection?.capabilities == nil)
        #expect(!manager.supportsExtension("02"))

        // By the next connection it is there.
        await mockPool.setMockEvents([try NostrEvent.nwcInfo(
            methods: [.payInvoice, .getBalance],
            notifications: [.paymentReceived],
            encryptionSchemes: [.nip44],
            extensions: ["02", "05"],
            pubkey: walletKeyPair.publicKey,
            privkey: walletKeyPair.privateKey
        )])
        try await manager.reconnect()

        let capabilities = try #require(manager.activeConnection?.capabilities)
        #expect(capabilities.methods == [.payInvoice, .getBalance])
        #expect(capabilities.notifications == [.paymentReceived])
        #expect(capabilities.extensions == ["02", "05"])
        // The stored connection has them too, not only the active copy.
        #expect(manager.connections.first?.capabilities?.methods == [.payInvoice, .getBalance])

        #expect(manager.supportsExtension("02"))
        #expect(!manager.supportsExtension("03"))
        #expect(manager.supportsMethod(.getBalance))
        #expect(!manager.supportsMethod(.makeInvoice))

        // With the capabilities known, the notifications they announce are listened for.
        let filters = await mockPool.activeSubscriptionFilters().flatMap { $0 }
        #expect(filters.contains { $0.kinds == [EventKind.nwcNotification.rawValue] })
    }

    @Test("reconnecting a wallet whose capabilities are known does not wait to read them again")
    func testReconnectKeepsKnownCapabilities() async throws {
        let (manager, _) = try await makeManager(answeringBalanceWith: "21000")
        let known = try #require(manager.activeConnection?.capabilities)

        // No info event is on the relay; reading one would take its whole timeout.
        let clock = ContinuousClock()
        let started = clock.now
        try await manager.reconnect()

        #expect(clock.now - started < .seconds(2))
        #expect(manager.activeConnection?.capabilities?.methods == known.methods)
    }

    // MARK: - Transactions

    @Test("a payment notification refreshes the list the app loaded, not a shorter one")
    func testNotificationKeepsTheLoadedTransactions() async throws {
        let walletKeyPair = try KeyPair.generate()
        let clientKeyPair = try KeyPair.generate()
        let mockPool = MockRelayPool()

        // A wallet that returns as many transactions as it is asked for.
        await mockPool.setResponseFactory { request in
            guard request.kind == EventKind.nwcRequest.rawValue,
                  let content = try? request.decryptNWCContent(
                      with: walletKeyPair.privateKey,
                      peerPubkey: clientKeyPair.publicKey
                  ),
                  let decoded = try? JSONDecoder().decode(NWCRequest.self, from: Data(content.utf8)) else {
                return nil
            }

            switch decoded.method {
            case .getBalance:
                return try? NostrEvent.nwcResponse(
                    requestId: request.id,
                    resultType: "get_balance",
                    result: ["balance": AnyCodable(Int64(42_000))],
                    clientPubkey: clientKeyPair.publicKey,
                    walletSecret: walletKeyPair.privateKey,
                    encryption: .nip44
                )
            case .listTransactions:
                let limit = decoded.params?["limit"]?.value as? Int ?? 0
                let transactions: [[String: Any]] = (0..<limit).map { index in
                    ["type": "incoming", "amount": 1_000, "created_at": 1_700_000_000 - index, "payment_hash": "hash-\(index)"]
                }
                return try? NostrEvent.nwcResponse(
                    requestId: request.id,
                    resultType: "list_transactions",
                    result: ["transactions": AnyCodable(transactions)],
                    clientPubkey: clientKeyPair.publicKey,
                    walletSecret: walletKeyPair.privateKey,
                    encryption: .nip44
                )
            default:
                return nil
            }
        }

        let connection = makeConnections(walletPubkey: walletKeyPair.publicKey, clientSecret: clientKeyPair.privateKey)
        let manager = WalletConnectManager(
            relayPool: mockPool,
            keychain: InMemoryWalletStorage(),
            seedConnections: [connection],
            activeConnectionId: connection.id
        )
        try await manager.reconnect()

        #expect(try await manager.listTransactions(limit: 40).count == 40)
        #expect(manager.recentTransactions.count == 40)

        let events = manager.events
        let refreshed = Task { () -> NWCEvent? in
            for await event in events { return event }
            return nil
        }

        await mockPool.yieldToMatchingSubscriptions(try NostrEvent.nwcNotification(
            type: .paymentReceived,
            notification: ["type": AnyCodable("incoming"), "amount": AnyCodable(Int64(1_000))],
            clientPubkey: clientKeyPair.publicKey,
            walletSecret: walletKeyPair.privateKey,
            encryption: .nip44
        ))

        // The event is broadcast once the refresh it triggers has finished.
        let received = await withTaskGroup(of: NWCEvent?.self) { group in
            group.addTask { await refreshed.value }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        refreshed.cancel()

        #expect(received != nil)
        #expect(manager.balance == 42_000)
        #expect(manager.recentTransactions.count == 40)
    }
}
