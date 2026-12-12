import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@MainActor
@Suite("WalletConnectManager: sessions, storage and relay connectivity")
struct WalletConnectSessionTests {

    /// A manager that has to read its connections from `storage`, as one
    /// made at launch does, with a wallet for it to talk to.
    private func launch(
        savedIn storage: TestWalletStorage? = nil,
        locked: Bool = false
    ) async throws -> (manager: WalletConnectManager, wallet: TestWalletService, bus: NIP46RelayBus, storage: TestWalletStorage, saved: WalletConnectManager.WalletConnection) {
        let bus = NIP46RelayBus()
        let wallet = try TestWalletService(pool: bus)
        try await wallet.start()

        var saved = WalletConnectManager.WalletConnection(uri: wallet.connectionURI(), alias: "Saved")
        saved.capabilities = NWCInfo(
            methods: Set(TestWalletService.allMethods),
            notifications: [.paymentReceived],
            encryptionSchemes: [.nip44]
        )
        let storage = try storage ?? TestWalletStorage(saved: [saved], active: saved)
        if locked {
            await storage.lock()
        }
        let manager = WalletConnectManager(relayPool: bus, keychain: storage)
        return (manager, wallet, bus, storage, saved)
    }

    private func isConnected(_ manager: WalletConnectManager) -> Bool {
        if case .connected = manager.connectionState { true } else { false }
    }

    // MARK: - Launch

    @Test("resume reads the saved connections and takes up the wallet that was in use")
    func resumeTakesUpTheSavedWallet() async throws {
        let (manager, _, _, _, saved) = try await launch()

        #expect(try await manager.resume())

        #expect(isConnected(manager))
        #expect(manager.connections.map(\.id) == [saved.id])
        #expect(manager.activeConnection?.id == saved.id)
        #expect(await eventually { await manager.hasRelayConnection })
        #expect(try await manager.getBalance() == 21_000)

        // Asked again while the wallet is connected, it changes nothing.
        #expect(try await manager.resume())
        #expect(isConnected(manager))
    }

    @Test("resume says so when no wallet was in use")
    func resumeWithNothingSaved() async throws {
        let (manager, _, _, _, _) = try await launch(savedIn: TestWalletStorage())

        #expect(try await manager.resume() == false)

        #expect(manager.connections.isEmpty)
        #expect(manager.activeConnection == nil)
        guard case .disconnected = manager.connectionState else {
            Issue.record("Expected no session, got \(manager.connectionState)")
            return
        }
    }

    @Test("a saved wallet that was disconnected is listed, and not taken up")
    func resumeAfterDisconnect() async throws {
        let (first, _, bus, storage, saved) = try await launch()
        try await first.resume()
        await first.disconnect()

        let relaunched = WalletConnectManager(relayPool: bus, keychain: storage)
        #expect(try await relaunched.resume() == false)
        #expect(relaunched.connections.map(\.id) == [saved.id])
        #expect(relaunched.activeConnection == nil)
    }

    @Test("storage that cannot be read is not taken for storage that holds nothing")
    func resumeWhileStorageIsLocked() async throws {
        let (manager, _, _, storage, saved) = try await launch(locked: true)

        await #expect(throws: KeychainWrapper.KeychainError.self) {
            try await manager.resume()
        }
        #expect(manager.connections.isEmpty)
        #expect(manager.activeConnection == nil)

        // Once it can be read, the wallet is there: nothing was written
        // over it by a manager that took itself to have no connections.
        await storage.unlock()
        #expect(try await manager.resume())
        #expect(manager.activeConnection?.id == saved.id)
        #expect(isConnected(manager))
        #expect(try await storage.savedConnections().map(\.id) == [saved.id])
        #expect(await storage.savedActiveConnectionID() == saved.id)
    }

    @Test("a wallet connected while storage could not be read is kept, and saved once it can be")
    func connectingWhileStorageIsLocked() async throws {
        let (manager, _, bus, storage, saved) = try await launch(locked: true)

        let other = try TestWalletService(pool: bus)
        try await other.start()
        try await manager.connect(uri: other.pairingCode(relays: ["wss://other.test"]))

        let made = try #require(manager.activeConnection)
        #expect(made.uri.walletPubkey == other.walletPubkey)
        #expect(manager.connections.map(\.id) == [made.id])
        #expect(try await storage.savedConnections().map(\.id) == [saved.id])

        await storage.unlock()
        await manager.refreshConnections()

        #expect(Set(manager.connections.map(\.id)) == [saved.id, made.id])
        #expect(manager.activeConnection?.id == made.id)
        #expect(Set(try await storage.savedConnections().map(\.id)) == [saved.id, made.id])
        #expect(await storage.savedActiveConnectionID() == made.id)
    }

    @Test("removing a wallet leaves the others alone, and removing the last one leaves nothing in storage")
    func removingConnections() async throws {
        let (manager, _, bus, storage, saved) = try await launch()
        try await manager.resume()

        let other = try TestWalletService(pool: bus)
        try await other.start()
        try await manager.connect(uri: other.pairingCode(relays: ["wss://other.test"]))
        let made = try #require(manager.activeConnection)
        #expect(Set(try await storage.savedConnections().map(\.id)) == [saved.id, made.id])

        // One that is not in use goes, and the session with the other goes on.
        await manager.removeConnection(saved)
        #expect(manager.connections.map(\.id) == [made.id])
        #expect(manager.activeConnection?.id == made.id)
        #expect(isConnected(manager))
        #expect(try await storage.savedConnections().map(\.id) == [made.id])
        #expect(await storage.savedActiveConnectionID() == made.id)

        // The one in use goes, and its session with it. Nothing is kept: not which
        // wallet was in use, and not an empty list either.
        await manager.removeConnection(made)
        #expect(manager.connections.isEmpty)
        #expect(manager.activeConnection == nil)
        #expect(!isConnected(manager))
        #expect(await storage.isEmpty)

        // The next launch finds no wallet.
        let relaunched = WalletConnectManager(relayPool: bus, keychain: storage)
        #expect(try await relaunched.resume() == false)
        #expect(relaunched.connections.isEmpty)
    }

    // MARK: - Sessions

    @Test("a request made before anything was resumed sets the session up itself")
    func requestBeforeResume() async throws {
        let harness = try await WalletHarness()
        #expect(!harness.isConnected)

        #expect(try await harness.manager.getBalance() == 21_000)

        #expect(harness.isConnected)
        #expect(await harness.bus.hasAuthenticator)
    }

    @Test("a request made while the session is being set up waits for it")
    func requestDuringASessionChange() async throws {
        let harness = try await WalletHarness()
        let manager = harness.manager
        await harness.bus.holdConnections()

        let reconnecting = Task { try await manager.reconnect() }
        #expect(await eventually { await MainActor.run { if case .connecting = manager.connectionState { true } else { false } } })

        let asking = Task { try await manager.getBalance() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await harness.wallet.count(of: .getBalance) == 0)
        #expect(manager.isLoading)

        await harness.bus.releaseConnections()
        try await reconnecting.value
        #expect(try await asking.value == 21_000)
        #expect(await harness.wallet.count(of: .getBalance) == 1)
        #expect(!manager.isLoading)
    }

    @Test("a wallet that cannot be reached leaves a request unsent, and says so")
    func requestWithNoRelayToSetASessionUpOn() async throws {
        let harness = try await WalletHarness()
        harness.manager.dialPatience = 0.2
        await harness.bus.holdConnections()

        await #expect(throws: WalletConnectManager.RequestFailure.notSent) {
            try await harness.manager.payInvoice("lnbc10u1p0placeholder")
        }

        #expect(await harness.wallet.requests.isEmpty)
        guard case .failed = harness.manager.connectionState else {
            Issue.record("Expected the session to have failed, got \(harness.manager.connectionState)")
            return
        }
        #expect(harness.manager.lastError != nil)
        await harness.bus.releaseConnections()
    }

    @Test("disconnecting while a wallet is being connected calls the connecting off")
    func disconnectDuringAConnect() async throws {
        let (manager, wallet, bus, _, _) = try await launch(savedIn: TestWalletStorage())
        await bus.holdConnections()

        let connecting = Task { try await manager.connect(uri: wallet.pairingCode()) }
        #expect(await eventually { await MainActor.run { if case .connecting = manager.connectionState { true } else { false } } })

        await manager.disconnect()
        await bus.releaseConnections()

        await #expect(throws: CancellationError.self) {
            try await connecting.value
        }
        guard case .disconnected = manager.connectionState else {
            Issue.record("Expected no session, got \(manager.connectionState)")
            return
        }
        #expect(manager.activeConnection == nil)
        #expect(manager.connections.isEmpty)
        #expect(!manager.isLoading)
    }

    @Test("disconnecting ends the requests still waiting for an answer")
    func disconnectDuringARequest() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        await harness.wallet.silence(.payInvoice)

        let paying = Task { try await manager.payInvoice("lnbc10u1p0placeholder") }
        #expect(await eventually { await harness.wallet.count(of: .payInvoice) == 1 })

        await manager.disconnect()

        await #expect(throws: WalletConnectManager.RequestFailure.connectionLost) {
            try await paying.value
        }
        #expect(manager.activeConnection == nil)
        #expect(manager.connections.map(\.id) == [harness.connection.id])
        #expect(await harness.bus.subscriptionCount == 1, "Only the wallet's own subscription is left")
    }

    @Test("pairing again with a rotated secret updates the connection everywhere it is kept")
    func rotatedSecret() async throws {
        let harness = try await WalletHarness.connected()
        let rotated = try KeyPair.generate()

        try await harness.manager.connect(
            uri: "nostr+walletconnect://\(harness.wallet.walletPubkey)?relay=wss://wallet.test&secret=\(rotated.privateKey)"
        )

        #expect(harness.manager.connections.count == 1)
        #expect(harness.manager.connections.first?.uri.secret == rotated.privateKey)
        #expect(harness.manager.activeConnection?.uri.secret == rotated.privateKey)
        #expect(try await harness.storage.savedConnections().first?.uri.secret == rotated.privateKey)

        // Requests are made with the new secret, and notifications are
        // listened for under the key that goes with it.
        #expect(try await harness.manager.getBalance() == 21_000)
        #expect(await harness.wallet.requestEvents.last?.pubkey == rotated.publicKey)
    }

    @Test("connecting another wallet shows nothing of the one before, and ends what was asked of it")
    func connectingAnotherWallet() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        #expect(try await manager.getBalance() == 21_000)
        #expect(try await manager.listTransactions(limit: 3).count == 3)

        await harness.wallet.silence(.payInvoice)
        let paying = Task { try await manager.payInvoice("lnbc10u1p0placeholder") }
        #expect(await eventually { await harness.wallet.count(of: .payInvoice) == 1 })

        let other = try TestWalletService(pool: harness.bus)
        try await other.start()
        await other.setBalance(7)
        try await manager.connect(uri: other.pairingCode(relays: ["wss://other.test"]))

        await #expect(throws: WalletConnectManager.RequestFailure.connectionLost) {
            try await paying.value
        }
        #expect(manager.activeConnection?.uri.walletPubkey == other.walletPubkey)
        #expect(manager.connections.count == 2)
        #expect(manager.balance == nil)
        #expect(manager.recentTransactions.isEmpty)
        #expect(await harness.bus.relayURLs == ["wss://other.test"])

        #expect(try await manager.getBalance() == 7)
        #expect(await harness.wallet.count(of: .getBalance) == 1, "The first wallet is not asked again")
    }

    @Test("switching takes the stored connection, with what has been learned about it since")
    func switchingUsesTheStoredConnection() async throws {
        let harness = try await WalletHarness(methods: nil)
        let stale = harness.connection
        await harness.bus.store(try harness.wallet.infoEvent(methods: [.getBalance]))

        // Connecting reads what the wallet can do. The caller's copy of the
        // connection knows nothing of it.
        try await harness.manager.reconnect()
        #expect(stale.capabilities == nil)

        try await harness.manager.switchConnection(to: stale)

        #expect(harness.manager.activeConnection?.capabilities?.methods == [.getBalance])
        #expect(harness.isConnected)
    }

    // MARK: - Relays coming and going

    @Test("the session outlasts its relays, and what the app had loaded is read again when they return")
    func relayLossAndReturn() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        #expect(try await manager.getBalance() == 21_000)
        #expect(await eventually { await manager.connectedRelays == ["wss://wallet.test"] })

        // A payment arrives while nothing is connected: its notification is
        // lost.
        await harness.loseRelay()
        #expect(harness.isConnected, "Relays dropping is not the session ending")
        #expect(!manager.hasRelayConnection)
        await harness.wallet.setBalance(50_000)

        await harness.regainRelay()

        #expect(await eventually { await manager.balance == 50_000 })
        #expect(await harness.wallet.count(of: .getBalance) == 2)
        #expect(await eventually { await manager.recentTransactions.count == 10 }, "The transactions are brought up to date with it")
    }

    @Test("nothing is read again for an app that had loaded nothing")
    func nothingToCatchUpOn() async throws {
        let harness = try await WalletHarness.connected()

        await harness.loseRelay()
        await harness.regainRelay()
        try await Task.sleep(for: .milliseconds(300))

        #expect(await harness.wallet.requests.isEmpty)
    }

    @Test("a catch-up the wallet does not answer is made again")
    func catchUpIsRepeated() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        manager.refreshTimeout = 0.2
        manager.catchUpRetryPause = 0.1
        #expect(try await manager.getBalance() == 21_000)

        // The relay is back before the wallet has found its way back to it.
        await harness.wallet.silence(.getBalance, .listTransactions)
        await harness.wallet.setBalance(50_000)
        await harness.loseRelay()
        await harness.regainRelay()
        #expect(await eventually { await harness.wallet.count(of: .getBalance) == 2 })
        #expect(manager.balance == 21_000)

        await harness.wallet.answerAgain(.getBalance, .listTransactions)

        #expect(await eventually(timeout: 5) { await manager.balance == 50_000 })
    }

    @Test("a wallet that stays silent is not asked forever")
    func catchUpGivesUp() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        manager.refreshTimeout = 0.1
        manager.catchUpRetryPause = 0.05
        #expect(try await manager.getBalance() == 21_000)

        await harness.wallet.silence(.getBalance, .listTransactions)
        await harness.loseRelay()
        await harness.regainRelay()

        // The catch-up, and three more attempts at it.
        #expect(await eventually(timeout: 5) { await harness.wallet.count(of: .getBalance) == 5 })
        try await Task.sleep(for: .milliseconds(700))
        #expect(await harness.wallet.count(of: .getBalance) == 5)
        #expect(!manager.isLoading)
    }

    @Test("refreshing the connections opens the relays anew and catches up")
    func refreshConnections() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        #expect(try await manager.getBalance() == 21_000)
        await harness.wallet.setBalance(50_000)

        await manager.refreshConnections()

        #expect(harness.isConnected)
        #expect(await eventually { await manager.hasRelayConnection })
        #expect(await eventually { await manager.balance == 50_000 })

        // Notifications are still heard on the new connections.
        let events = manager.events
        let listening = Task { await collect(events, expecting: 1) }
        try await harness.wallet.notify("payment_received")
        #expect(await listening.value.count == 1)
    }

    @Test("refreshing the connections sets up a session that had failed")
    func refreshConnectionsAfterAFailure() async throws {
        let harness = try await WalletHarness()
        let manager = harness.manager
        manager.dialPatience = 0.2
        await harness.bus.holdConnections()

        await #expect(throws: NWCError.self) {
            try await manager.reconnect()
        }
        #expect(!harness.isConnected)

        await harness.bus.releaseConnections()
        await manager.refreshConnections()

        #expect(harness.isConnected)
        #expect(try await manager.getBalance() == 21_000)
    }

    // MARK: - Rebuilding a session

    @Test("a session given up for lost is set up again")
    func handleConnectionLost() async throws {
        let harness = try await WalletHarness.connected()

        harness.manager.handleConnectionLost()
        #expect(!harness.isConnected)

        #expect(await eventually(timeout: 5) { await harness.isConnected })
    }

    @Test("a reconnection that was scheduled stands down when a request has set the session up")
    func scheduledReconnectionStandsDown() async throws {
        let harness = try await WalletHarness.connected()

        harness.manager.handleConnectionLost()
        #expect(try await harness.manager.getBalance() == 21_000)
        #expect(harness.isConnected)
        let subscribed = await harness.bus.subscribeCallCount

        // The attempt was scheduled for a second or so from the loss.
        try await Task.sleep(for: .milliseconds(1_700))
        #expect(await harness.bus.subscribeCallCount == subscribed, "The session is not set up a second time")
        #expect(harness.isConnected)
    }

    @Test("turning automatic reconnection off calls off what was scheduled")
    func autoReconnectOff() async throws {
        let harness = try await WalletHarness.connected()
        harness.manager.setAutoReconnect(enabled: false)

        harness.manager.handleConnectionLost()
        try await Task.sleep(for: .milliseconds(1_700))

        #expect(!harness.isConnected)
    }
}
