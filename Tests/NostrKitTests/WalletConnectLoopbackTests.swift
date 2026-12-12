import Testing
import Foundation
import CoreNostr
@testable import NostrKit

/// The wallet manager and a wallet service, each on a relay pool of its own,
/// talking through a relay on the loopback interface: real sockets, real
/// subscriptions, and connections that really drop.
@MainActor
@Suite("WalletConnectManager over real WebSockets")
struct WalletConnectLoopbackTests {

    private struct Harness: Sendable {
        let relay: BrokerRelay
        let url: String
        let wallet: TestWalletService
        let manager: WalletConnectManager

        var pairingCode: String {
            wallet.pairingCode(relays: [url])
        }

        func stop() async {
            await manager.disconnect()
            await wallet.stop()
            relay.stop()
        }
    }

    private func makeHarness() async throws -> Harness {
        // The relay keeps what is not ephemeral, as relays do: the wallet's
        // info event, and none of the requests, answers and notifications.
        let relay = try BrokerRelay(storesEvents: true)
        let url = try await relay.start()

        let walletPool = NostrKit.RelayPool()
        try await walletPool.addRelay(url: url)
        await walletPool.connectAll()
        let wallet = try TestWalletService(pool: walletPool)
        try await wallet.start()
        relay.store([try wallet.infoEvent()])
        #expect(await eventually(timeout: 5) { relay.openSubscriptionCount == 1 })

        let manager = WalletConnectManager(relayPool: NostrKit.RelayPool(), keychain: TestWalletStorage())
        manager.refreshTimeout = 1
        manager.catchUpRetryPause = 0.3
        return Harness(relay: relay, url: url, wallet: wallet, manager: manager)
    }

    private func isConnected(_ manager: WalletConnectManager) -> Bool {
        if case .connected = manager.connectionState { true } else { false }
    }

    @Test("pairing, paying, a notification and a dropped connection, end to end")
    func endToEnd() async throws {
        let harness = try await makeHarness()
        let manager = harness.manager

        // Pairing reads what the wallet can do from the relay.
        try await manager.connect(uri: harness.pairingCode)
        #expect(isConnected(manager))
        #expect(manager.activeConnection?.capabilities?.methods.contains(.getBudget) == true)
        #expect(manager.supportsNotifications)
        #expect(await eventually { await manager.connectedRelays.count == 1 })

        #expect(try await manager.getBalance() == 21_000)
        let payment = try await manager.payInvoice(WalletConnectRequestTests.coffeeInvoice)
        #expect(payment.preimage == TestWalletService.preimage)
        #expect(payment.paymentHash == WalletConnectRequestTests.coffeePaymentHash)

        // A notification brings the state up to date before it is handed on.
        await harness.wallet.setBalance(22_000)
        let events = manager.events
        async let received = firstElement(of: events, within: .seconds(5))
        try await harness.wallet.notify("payment_received", #"{"type":"incoming","amount":1000000}"#)
        guard case .paymentReceived(let incoming) = await received else {
            Issue.record("Expected a received payment")
            await harness.stop()
            return
        }
        #expect(incoming.amount == 1_000_000)
        #expect(manager.balance == 22_000)

        // Every connection drops: the manager's and the wallet's. Both are
        // dialed again without anyone asking, and what the app shows is
        // read again once the wallet is back to answer.
        await harness.wallet.setBalance(30_000)
        harness.relay.dropConnections()

        #expect(await eventually(timeout: 20) { await manager.balance == 30_000 })
        #expect(isConnected(manager), "The session was never over")
        #expect(manager.hasRelayConnection)

        // Requests and notifications go on as before.
        #expect(try await manager.getBalance() == 30_000)
        let later = manager.events
        async let again = firstElement(of: later, within: .seconds(5))
        try await harness.wallet.notify("payment_sent", #"{"type":"outgoing","amount":500}"#)
        guard case .paymentSent = await again else {
            Issue.record("Expected a sent payment after the connections came back")
            await harness.stop()
            return
        }

        await harness.stop()
    }

    @Test("an answer the relay never passes on is a wallet that said nothing")
    func lostAnswer() async throws {
        let harness = try await makeHarness()
        let manager = harness.manager
        try await manager.connect(uri: harness.pairingCode)
        manager.requestTimeout = 1

        // The relay takes the wallet's answers and gives them to nobody.
        harness.relay.withholdEvents(taggedFor: harness.wallet.client.publicKey)
        await #expect(throws: WalletConnectManager.RequestFailure.timedOut) {
            try await manager.payInvoice(WalletConnectRequestTests.coffeeInvoice)
        }
        #expect(await harness.wallet.count(of: .payInvoice) == 1, "The wallet did get the request")

        harness.relay.deliverEventsAgain()
        #expect(try await manager.getBalance() == 21_000)

        await harness.stop()
    }

    @Test("a relay that turns the request down leaves nothing done")
    func refusedRequest() async throws {
        let harness = try await makeHarness()
        let manager = harness.manager
        try await manager.connect(uri: harness.pairingCode)

        harness.relay.refuseEvents(because: "blocked: not on the list")
        await #expect(throws: WalletConnectManager.RequestFailure.notSent) {
            try await manager.payInvoice(WalletConnectRequestTests.coffeeInvoice)
        }
        #expect(await harness.wallet.requests.isEmpty)

        harness.relay.refuseEvents(because: nil)
        #expect(try await manager.getBalance() == 21_000)

        await harness.stop()
    }

    @Test("refreshing the connections opens a new socket, and the wallet is heard on it")
    func refreshConnections() async throws {
        let harness = try await makeHarness()
        let manager = harness.manager
        try await manager.connect(uri: harness.pairingCode)
        #expect(try await manager.getBalance() == 21_000)
        let socketsBefore = harness.relay.acceptedConnectionCount

        await harness.wallet.setBalance(25_000)
        await manager.refreshConnections()

        #expect(harness.relay.acceptedConnectionCount == socketsBefore + 1)
        #expect(isConnected(manager))
        #expect(await eventually(timeout: 10) { await manager.balance == 25_000 })

        let events = manager.events
        async let received = firstElement(of: events, within: .seconds(5))
        try await harness.wallet.notify("payment_received")
        #expect(await received != nil)

        await harness.stop()
    }

    @Test("disconnecting closes the sockets and what was listened for on them")
    func disconnect() async throws {
        let harness = try await makeHarness()
        let manager = harness.manager
        try await manager.connect(uri: harness.pairingCode)
        #expect(await eventually(timeout: 5) { harness.relay.openSubscriptionCount == 2 })

        await manager.disconnect()

        #expect(await eventually(timeout: 5) { harness.relay.openSubscriptionCount == 1 }, "Only the wallet's own")
        #expect(await eventually { await manager.connectedRelays.isEmpty })
        #expect(manager.activeConnection == nil)

        // The connection is still saved, and can be taken up again.
        let saved = try #require(manager.connections.first)
        try await manager.switchConnection(to: saved)
        #expect(try await manager.getBalance() == 21_000)

        await harness.stop()
    }
}
