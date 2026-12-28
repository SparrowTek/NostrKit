//
//  NIP46SleepingSignerTests.swift
//  NostrKitTests
//
//  A remote-signing client and a signer that are not always listening at the same time.
//
//  Everything here runs a real `RemoteSignerManager` and a real `BunkerSigner`, each with a
//  real `RelayPool`, through a relay on the loopback interface that keeps nothing: an event
//  that passes while its recipient is away is gone, as it is on a relay that does not store
//  ephemeral events.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

/// Counts what the user's key is asked to do, to show that nothing is done twice.
private actor CountingKeyProvider: NIP46KeyProvider {
    private let inner: KeyPairKeyProvider
    private(set) var signatures = 0
    private(set) var decryptions = 0

    init(keyPair: KeyPair) {
        inner = KeyPairKeyProvider(keyPair: keyPair)
    }

    func publicKey() async throws -> String {
        try await inner.publicKey()
    }

    func signEvent(_ event: NostrEvent) async throws -> NostrEvent {
        signatures += 1
        return try await inner.signEvent(event)
    }

    func nip04Encrypt(plaintext: String, peerPublicKey: String) async throws -> String {
        try await inner.nip04Encrypt(plaintext: plaintext, peerPublicKey: peerPublicKey)
    }

    func nip04Decrypt(ciphertext: String, peerPublicKey: String) async throws -> String {
        decryptions += 1
        return try await inner.nip04Decrypt(ciphertext: ciphertext, peerPublicKey: peerPublicKey)
    }

    func nip44Encrypt(plaintext: String, peerPublicKey: String) async throws -> String {
        try await inner.nip44Encrypt(plaintext: plaintext, peerPublicKey: peerPublicKey)
    }

    func nip44Decrypt(ciphertext: String, peerPublicKey: String) async throws -> String {
        decryptions += 1
        return try await inner.nip44Decrypt(ciphertext: ciphertext, peerPublicKey: peerPublicKey)
    }
}

@Suite("NIP-46: a signer that is not always there", .serialized)
@MainActor
struct NIP46SleepingSignerTests {

    /// A signer and a client on one loopback relay.
    private struct Harness: Sendable {
        let relay: BrokerRelay
        let url: String
        let signer: BunkerSigner
        let signerKeyPair: KeyPair
        let userKeyPair: KeyPair
        let userKeys: CountingKeyProvider
        let storage: NIP46RoundTripTests.InMemoryWalletStorage
        let manager: RemoteSignerManager

        var signerPubkey: String { signerKeyPair.publicKey }
        var userPubkey: String { userKeyPair.publicKey }

        /// A second manager over the same Keychain: the app, launched again.
        @MainActor
        func relaunchedManager(namespace: String? = nil) -> RemoteSignerManager {
            let manager = RemoteSignerManager(relayPool: NostrKit.RelayPool(), keychain: storage, storageNamespace: namespace)
            manager.requestTimeouts = .init(approval: 20, automatic: 20, authentication: 20)
            return manager
        }

        /// The public key the manager talks to the signer with.
        func clientPubkey() async throws -> String {
            try #require(await signer.activeSessions().first?.clientPubkey)
        }

        func stop() async {
            await manager.disconnect()
            await signer.stop()
            relay.stop()
        }
    }

    /// Starts a relay and a signer on it, and a manager that is not yet connected.
    private func makeHarness(configuration: ((String) -> BunkerConfiguration)? = nil) async throws -> Harness {
        let relay = try BrokerRelay()
        let url = try await relay.start()

        let signerKeyPair = try KeyPair.generate()
        let userKeyPair = try KeyPair.generate()
        let userKeys = CountingKeyProvider(keyPair: userKeyPair)
        let signer = BunkerSigner(
            configuration: configuration?(url) ?? BunkerConfiguration(relays: [url]),
            signerKeys: KeyPairKeyProvider(keyPair: signerKeyPair),
            userKeys: userKeys,
            pool: NostrKit.RelayPool()
        )
        try await signer.start()
        #expect(await eventually(timeout: 5) { relay.requestCount >= 1 })

        let storage = NIP46RoundTripTests.InMemoryWalletStorage()
        let manager = RemoteSignerManager(relayPool: NostrKit.RelayPool(), keychain: storage)
        manager.requestTimeouts = .init(approval: 20, automatic: 20, authentication: 20)

        return Harness(
            relay: relay, url: url, signer: signer, signerKeyPair: signerKeyPair, userKeyPair: userKeyPair,
            userKeys: userKeys, storage: storage, manager: manager
        )
    }

    /// A harness whose manager is paired, with everything it will ask for granted.
    private func makePairedHarness(configuration: ((String) -> BunkerConfiguration)? = nil) async throws -> Harness {
        let harness = try await makeHarness(configuration: configuration)
        try await harness.manager.connect(bunkerURI: try await harness.signer.makeBunkerURI())
        let clientPubkey = try await harness.clientPubkey()
        await harness.signer.setGrantedPermissions(["sign_event:1", "nip44_encrypt", "nip44_decrypt"], forClient: clientPubkey)

        // Connecting is three exchanges — connect, the user's key, and the question about
        // relays the manager asks on its own. A test starts counting when all three are over.
        #expect(await eventually(timeout: 5) {
            harness.relay.events(publishedBy: clientPubkey).count >= 3
                && harness.relay.events(publishedBy: harness.signerPubkey).count >= 3
        })
        return harness
    }

    private func note(_ content: String = "hello") -> NIP46.UnsignedEvent {
        NIP46.UnsignedEvent(kind: 1, content: content, tags: [])
    }

    /// Waits until `count` has stopped changing for a second, and returns where it stopped.
    private func settledCount(_ count: @Sendable () -> Int) async -> Int {
        var last = count()
        var unchangedSince = ContinuousClock.now
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline, ContinuousClock.now - unchangedSince < .seconds(1) {
            try? await Task.sleep(for: .milliseconds(50))
            let current = count()
            if current != last {
                last = current
                unchangedSince = ContinuousClock.now
            }
        }
        return last
    }

    /// How many request events the client has sent to the signer through the relay.
    private nonisolated func requestsSent(by clientPubkey: String, in harness: Harness) -> Int {
        harness.relay.events(publishedBy: clientPubkey).count
    }

    // MARK: - resume()

    @Test("With nothing saved there is nothing to resume")
    func resumeWithoutAPairing() async throws {
        let harness = try await makeHarness()
        #expect(try await harness.manager.resume() == false)
        #expect(harness.manager.connectionState == .disconnected)
        await harness.stop()
    }

    @Test("A saved pairing is resumed while the signer is away, without a word to the signer")
    func resumeWithTheSignerStopped() async throws {
        let harness = try await makePairedHarness()
        let clientPubkey = try await harness.clientPubkey()
        await harness.manager.disconnect()
        await harness.signer.stop()

        let relaunched = harness.relaunchedManager()
        let sentBefore = requestsSent(by: clientPubkey, in: harness)

        #expect(try await relaunched.resume())

        #expect(relaunched.connectionState == .connected)
        #expect(relaunched.userPublicKey == harness.userPubkey)
        #expect(relaunched.activeConnection?.signerPubkey == harness.signerPubkey)
        #expect(relaunched.pendingRequestCount == 0)
        #expect(relaunched.lastResponseAt == nil)
        // Nothing was asked: not a ping, not the question about relays.
        #expect(await eventually(timeout: 0.5) { requestsSent(by: clientPubkey, in: harness) > sentBefore } == false)

        await relaunched.disconnect()
        await harness.stop()
    }

    @Test("Resuming a pairing that is already up changes nothing")
    func resumeWhileConnected() async throws {
        let harness = try await makePairedHarness()
        let requestsBefore = harness.relay.requestCount

        #expect(try await harness.manager.resume())

        #expect(harness.manager.connectionState == .connected)
        #expect(harness.relay.requestCount == requestsBefore)
        await harness.stop()
    }

    @Test("The saved pairing can be relied on once resume has returned, however soon after init it is called")
    func resumeAwaitsTheSavedPairing() async throws {
        let harness = try await makePairedHarness()
        await harness.manager.disconnect()

        // No pause between creating the manager and resuming it.
        let relaunched = harness.relaunchedManager()
        #expect(try await relaunched.resume())
        #expect(relaunched.userPublicKey == harness.userPubkey)

        await relaunched.disconnect()
        await harness.stop()
    }

    @Test("A Keychain that cannot be read is not a pairing that is gone, and the pairing is taken up once it can be read")
    func resumeWhileTheKeychainIsLocked() async throws {
        let harness = try await makePairedHarness()
        await harness.manager.disconnect()

        // The app is launched while the device is locked.
        await harness.storage.lock()
        let relaunched = harness.relaunchedManager()
        await #expect(throws: KeychainWrapper.KeychainError.self) {
            try await relaunched.resume()
        }
        #expect(relaunched.connectionState == .disconnected)
        #expect(relaunched.activeConnection == nil)
        await #expect(throws: KeychainWrapper.KeychainError.self) {
            try await relaunched.reconnect()
        }

        // Unlocked, and brought to the front.
        await harness.storage.unlock()
        await relaunched.refreshConnections()

        #expect(relaunched.connectionState == .connected)
        #expect(relaunched.userPublicKey == harness.userPubkey)
        #expect(try await relaunched.ping())

        await relaunched.disconnect()
        await harness.stop()
    }

    @Test("A Keychain that could not be read and turns out to hold nothing leaves nothing to resume")
    func resumeWhileAnEmptyKeychainIsLocked() async throws {
        let harness = try await makeHarness()
        await harness.storage.lock()
        await #expect(throws: KeychainWrapper.KeychainError.self) {
            try await harness.manager.resume()
        }

        await harness.storage.unlock()
        await harness.manager.refreshConnections()

        #expect(harness.manager.connectionState == .disconnected)
        #expect(try await harness.manager.resume() == false)
        await harness.stop()
    }

    @Test("A pairing that is disconnected after its Keychain could not be read is not brought back by a refresh")
    func disconnectSettlesAnOwedResume() async throws {
        let harness = try await makePairedHarness()
        await harness.manager.disconnect()

        await harness.storage.lock()
        let relaunched = harness.relaunchedManager()
        await #expect(throws: KeychainWrapper.KeychainError.self) {
            try await relaunched.resume()
        }
        await relaunched.disconnect()

        await harness.storage.unlock()
        await relaunched.refreshConnections()

        #expect(relaunched.connectionState == .disconnected)
        #expect(relaunched.activeConnection == nil)
        await harness.stop()
    }

    // MARK: - Requests that outlast the signer's absence

    @Test("A signature asked for while the signer is away arrives once the signer is back")
    func requestSurvivesTheSignersAbsence() async throws {
        let harness = try await makePairedHarness()
        let clientPubkey = try await harness.clientPubkey()
        harness.manager.retransmission = .every(0.2)
        await harness.signer.stop()
        let sentBefore = requestsSent(by: clientPubkey, in: harness)

        let template = note("signed late")
        let signing = Task { try await harness.manager.signEvent(template) }

        // The request goes out, and again, and nobody is there.
        #expect(await eventually(timeout: 5) { requestsSent(by: clientPubkey, in: harness) >= sentBefore + 3 })
        #expect(harness.manager.pendingRequestCount == 1)

        try await harness.signer.start()
        let signed = try await signing.value

        #expect(signed.pubkey == harness.userPubkey)
        #expect(signed.content == "signed late")
        #expect(try KeyPair.verifyEvent(signed))
        #expect(harness.manager.pendingRequestCount == 0)
        #expect(await harness.userKeys.signatures == 1)
        await harness.stop()
    }

    @Test("A request made right after resuming is answered when the signer wakes")
    func requestAfterResumeIsAnsweredOnWake() async throws {
        let harness = try await makePairedHarness()
        await harness.manager.disconnect()
        await harness.signer.stop()

        let relaunched = harness.relaunchedManager()
        relaunched.retransmission = .every(0.2)
        #expect(try await relaunched.resume())

        let signing = Task { try await relaunched.signEvent(note("after launch")) }
        #expect(await eventually(timeout: 5) { await relaunched.pendingRequestCount == 1 })

        try await harness.signer.start()
        let signed = try await signing.value

        #expect(signed.content == "after launch")
        #expect(relaunched.lastResponseAt != nil)
        await relaunched.disconnect()
        await harness.stop()
    }

    @Test("Without retransmission a request is sent once")
    func noRepeatsByDefault() async throws {
        let harness = try await makePairedHarness()
        let clientPubkey = try await harness.clientPubkey()
        #expect(harness.manager.retransmission.isEnabled == false)
        await harness.signer.stop()
        let sentBefore = requestsSent(by: clientPubkey, in: harness)

        let signing = Task { try await harness.manager.signEvent(note()) }
        #expect(await eventually(timeout: 5) { requestsSent(by: clientPubkey, in: harness) == sentBefore + 1 })
        #expect(await eventually(timeout: 0.7) { requestsSent(by: clientPubkey, in: harness) > sentBefore + 1 } == false)

        signing.cancel()
        _ = try? await signing.value
        await harness.stop()
    }

    @Test("A connect request is never repeated: its secret can be spent once")
    func connectIsNotRepeated() async throws {
        let relay = try BrokerRelay()
        let url = try await relay.start()
        let manager = RemoteSignerManager(relayPool: NostrKit.RelayPool(), keychain: NIP46RoundTripTests.InMemoryWalletStorage())
        manager.retransmission = .every(0.1)

        // Nobody answers at this key.
        let absentSigner = try KeyPair.generate().publicKey
        let connecting = Task {
            try await manager.connect(bunkerURI: "bunker://\(absentSigner)?relay=\(url)&secret=only-once")
        }

        #expect(await eventually(timeout: 5) { relay.receivedEvents.count == 1 })
        #expect(await eventually(timeout: 0.7) { relay.receivedEvents.count > 1 } == false)

        connecting.cancel()
        _ = try? await connecting.value
        await manager.disconnect()
        relay.stop()
    }

    @Test("The pending count rises with a request and falls with its answer, and the last response time moves")
    func pendingCountAndLastResponse() async throws {
        let harness = try await makePairedHarness()
        harness.manager.retransmission = .every(0.2)
        let connectedAt = try #require(harness.manager.lastResponseAt)
        #expect(harness.manager.pendingRequestCount == 0)

        await harness.signer.stop()
        let signing = Task { try await harness.manager.signEvent(note()) }
        #expect(await eventually(timeout: 5) { await harness.manager.pendingRequestCount == 1 })

        try await harness.signer.start()
        _ = try await signing.value

        #expect(harness.manager.pendingRequestCount == 0)
        #expect(try #require(harness.manager.lastResponseAt) > connectedAt)
        await harness.stop()
    }

    @Test("A request can be given less time than the manager gives requests in general")
    func perCallTimeout() async throws {
        let harness = try await makePairedHarness()
        await harness.signer.stop()

        let started = ContinuousClock.now
        await #expect(throws: NIP46.NIP46Error.self) {
            try await harness.manager.signEvent(note(), timeout: 0.3)
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(harness.manager.pendingRequestCount == 0)
        await harness.stop()
    }

    @Test("The request limit is reported as what it is, not as a lost connection")
    func rateLimitIsDistinguishable() async throws {
        let relay = try BrokerRelay()
        let url = try await relay.start()
        let signerKeyPair = try KeyPair.generate()
        let signer = BunkerSigner(
            configuration: BunkerConfiguration(relays: [url]),
            signerKeys: KeyPairKeyProvider(keyPair: signerKeyPair),
            pool: NostrKit.RelayPool()
        )
        try await signer.start()

        let manager = RemoteSignerManager(
            relayPool: NostrKit.RelayPool(),
            keychain: NIP46RoundTripTests.InMemoryWalletStorage(),
            maxRequestsPerMinute: 1
        )
        try await manager.connect(bunkerURI: try await signer.makeBunkerURI())

        #expect(try await manager.ping())
        await #expect(throws: RemoteSignerManager.RateLimitExceeded(maxRequestsPerMinute: 1)) {
            try await manager.ping()
        }
        #expect(manager.connectionState == .connected)

        await manager.disconnect()
        await signer.stop()
        relay.stop()
    }

    // MARK: - refreshConnections()

    @Test("After the sockets died, refreshing reconnects, subscribes again and lets a waiting request finish")
    func refreshAfterTheSocketsDied() async throws {
        let harness = try await makePairedHarness()
        harness.manager.retransmission = .every(0.2)
        await harness.signer.stop()

        let signing = Task { try await harness.manager.signEvent(note("after the background")) }
        #expect(await eventually(timeout: 5) { await harness.manager.pendingRequestCount == 1 })

        harness.relay.dropConnections()
        let requestsBefore = harness.relay.requestCount
        try await harness.signer.start()
        await harness.manager.refreshConnections()

        // Both sides asked the relay for their events again on new connections.
        #expect(await eventually(timeout: 5) { harness.relay.requestCount >= requestsBefore + 2 })

        let signed = try await signing.value
        #expect(signed.content == "after the background")
        #expect(harness.manager.connectionState == .connected)
        await harness.stop()
    }

    @Test("Refreshing leaves a manager that was disconnected on purpose as it is")
    func refreshAfterDisconnect() async throws {
        let harness = try await makePairedHarness()
        await harness.manager.disconnect()

        await harness.manager.refreshConnections()

        #expect(harness.manager.connectionState == .disconnected)
        await harness.stop()
    }

    @Test("A pairing waited for with a nostrconnect link completes after the client's sockets were replaced")
    func refreshWhileWaitingForTheSigner() async throws {
        let harness = try await makeHarness()
        let uri = try harness.manager.createNostrConnectURI(relays: [harness.url], name: "Test Client")

        let waiting = Task { try await harness.manager.waitForConnection(uri: uri, timeout: 20) }
        #expect(await eventually(timeout: 5) { await harness.manager.connectionState == .waitingForSigner })
        #expect(await eventually(timeout: 5) { harness.relay.requestCount >= 2 })

        // The user went to the signer app; the client's connection did not survive.
        harness.relay.dropConnections()
        await harness.manager.refreshConnections()

        try await harness.signer.connect(toClient: uri.toString())
        try await waiting.value

        #expect(harness.manager.connectionState == .connected)
        #expect(harness.manager.userPublicKey == harness.userPubkey)
        await harness.stop()
    }

    // MARK: - A new pairing while an old one is still saved

    @Test("A link made before the saved pairing has been read keeps its key, and the pairing it leads to is the one that is saved")
    func newPairingOverASavedOne() async throws {
        let harness = try await makePairedHarness()
        let earlierClient = try await harness.clientPubkey()
        await harness.manager.disconnect()

        // The app was deleted and installed again. What it kept in the Keychain is still
        // there, and the first thing the user does is sign in: the link is made without a
        // pause after the manager is.
        let reinstalled = harness.relaunchedManager()
        let uri = try reinstalled.createNostrConnectURI(relays: [harness.url], name: "Test Client")
        #expect(uri.clientPubkey != earlierClient)

        let waiting = Task { try await reinstalled.waitForConnection(uri: uri, timeout: 8) }
        #expect(await eventually(timeout: 5) { await reinstalled.connectionState == .waitingForSigner })
        try await harness.signer.connect(toClient: uri.toString())
        try await waiting.value

        #expect(reinstalled.connectionState == .connected)
        #expect(reinstalled.userPublicKey == harness.userPubkey)
        await harness.signer.setGrantedPermissions(["sign_event:1"], forClient: uri.clientPubkey)
        #expect(try await reinstalled.signEvent(note()).pubkey == harness.userPubkey)
        await reinstalled.disconnect()

        // The next launch picks up the new pairing, with the key that belongs to it.
        let relaunched = harness.relaunchedManager()
        #expect(try await relaunched.resume())
        #expect(try await relaunched.signEvent(note("again")).pubkey == harness.userPubkey)
        await relaunched.disconnect()
        await harness.stop()
    }

    @Test("A link this manager did not make is not waited for")
    func linkWithAnotherKey() async throws {
        let harness = try await makeHarness()
        let stranger = harness.relaunchedManager()
        let uri = try stranger.createNostrConnectURI(relays: [harness.url])
        _ = try harness.manager.createNostrConnectURI(relays: [harness.url])

        // The signer would answer a key this manager does not have.
        await #expect(throws: NIP46.NIP46Error.self) {
            try await harness.manager.waitForConnection(uri: uri, timeout: 2)
        }
        #expect(harness.manager.connectionState == .disconnected)
        await harness.stop()
    }

    // MARK: - Relays that drop

    @Test("When the relay hangs up, the pairing stays up, says the relay is gone, and is back on it without being asked")
    func relayLossAndReturn() async throws {
        let harness = try await makePairedHarness()
        #expect(await eventually(timeout: 5) { await harness.manager.hasRelayConnection })
        #expect(harness.manager.connectedRelays == [harness.url])

        let connectionsBefore = harness.relay.acceptedConnectionCount
        harness.relay.dropConnections()

        // The manager sees it, and the pairing is no less a pairing for it.
        #expect(await eventually(timeout: 5) { await !harness.manager.hasRelayConnection })
        #expect(harness.manager.connectionState == .connected)

        // Both pools dial again by themselves: the client's and the signer's.
        #expect(await eventually(timeout: 15) { await harness.manager.hasRelayConnection })
        #expect(await eventually(timeout: 15) { harness.relay.acceptedConnectionCount >= connectionsBefore + 2 })
        #expect(harness.manager.connectionState == .connected)

        // And what is asked now is answered, without reconnect() or refreshConnections().
        let signed = try await harness.manager.signEvent(note("after the relay came back"))
        #expect(signed.content == "after the relay came back")
        await harness.stop()
    }

    @Test("A request waiting when the relay hangs up is sent again as soon as the relay is back, long before its next repeat is due")
    func waitingRequestIsSentWhenTheRelayReturns() async throws {
        let harness = try await makePairedHarness()
        // Repeats are half a minute apart. What sends the request again below is the relay
        // coming back.
        harness.manager.retransmission = .every(30)
        await harness.signer.stop()

        let signing = Task { try await harness.manager.signEvent(note("asked before the drop")) }
        #expect(await eventually(timeout: 5) { await harness.manager.pendingRequestCount == 1 })

        harness.relay.dropConnections()
        try await harness.signer.start()

        let clock = ContinuousClock()
        let dropped = clock.now
        let signed = try await signing.value
        #expect(signed.content == "asked before the drop")
        #expect(clock.now - dropped < .seconds(15))
        #expect(await harness.userKeys.signatures == 1)
        await harness.stop()
    }

    // MARK: - The signer says it again

    @Test("A connect response the client did not hear is sent again until the client is heard from")
    func connectAcknowledgementIsRepeated() async throws {
        let harness = try await makeHarness()
        let uri = try harness.manager.createNostrConnectURI(relays: [harness.url], name: "Test Client")

        let waiting = Task { try await harness.manager.waitForConnection(uri: uri, timeout: 20) }
        #expect(await eventually(timeout: 5) { await harness.manager.connectionState == .waitingForSigner })

        // The signer's answer passes through the relay while the client is not listening.
        harness.relay.withholdEvents(taggedFor: uri.clientPubkey)
        try await harness.signer.connect(toClient: uri.toString())
        #expect(harness.relay.events(publishedBy: harness.signerPubkey).count == 1)
        #expect(harness.manager.connectionState == .waitingForSigner)

        // The client is back. It can ask nothing; the signer says it again.
        harness.relay.deliverEventsAgain()
        try await waiting.value

        #expect(harness.manager.connectionState == .connected)
        #expect(harness.manager.userPublicKey == harness.userPubkey)

        // Once the client has been heard from, the response is not sent any more: when the
        // answers to the client's own first questions are out, the signer falls silent.
        let sentBySigner = await settledCount { harness.relay.events(publishedBy: harness.signerPubkey).count }
        #expect(await eventually(timeout: 3.5) {
            harness.relay.events(publishedBy: harness.signerPubkey).count > sentBySigner
        } == false)
        await harness.stop()
    }

    @Test("An answer the client did not hear is given again, and nothing is signed twice")
    func lostAnswerIsRepeated() async throws {
        let harness = try await makePairedHarness()
        let clientPubkey = try await harness.clientPubkey()
        harness.manager.retransmission = .every(0.2)

        // The signer's answers pass through the relay while the client is not listening.
        harness.relay.withholdEvents(taggedFor: clientPubkey)
        let signing = Task { try await harness.manager.signEvent(note("signed once")) }
        #expect(await eventually(timeout: 5) { await harness.userKeys.signatures == 1 })
        #expect(harness.manager.pendingRequestCount == 1)

        harness.relay.deliverEventsAgain()
        let signed = try await signing.value

        #expect(signed.content == "signed once")
        #expect(try KeyPair.verifyEvent(signed))
        #expect(await harness.userKeys.signatures == 1)
        await harness.stop()
    }

    @Test("A decryption the client did not hear the result of is not carried out again")
    func lostDecryptionIsRepeatedFromMemory() async throws {
        let harness = try await makePairedHarness()
        let clientPubkey = try await harness.clientPubkey()
        harness.manager.retransmission = .every(0.2)
        let peer = try KeyPair.generate()
        let payload = try peer.encryptNIP44(message: "for the user", to: harness.userPubkey)

        harness.relay.withholdEvents(taggedFor: clientPubkey)
        let decrypting = Task { try await harness.manager.nip44Decrypt(ciphertext: payload, senderPubkey: peer.publicKey) }
        #expect(await eventually(timeout: 5) { await harness.userKeys.decryptions == 1 })

        harness.relay.deliverEventsAgain()

        #expect(try await decrypting.value == "for the user")
        #expect(await harness.userKeys.decryptions == 1)
        await harness.stop()
    }

    @Test("A request waiting for the user's decision is not answered by being asked again")
    func repeatedRequestAwaitingApproval() async throws {
        let harness = try await makeHarness()
        try await harness.manager.connect(bunkerURI: try await harness.signer.makeBunkerURI())
        harness.manager.retransmission = .every(0.2)
        let clientPubkey = try await harness.clientPubkey()
        let events = harness.signer.events

        // Nothing is granted, so the signer has to ask its user.
        let signing = Task { try await harness.manager.signEvent(note("needs a yes")) }
        let prompt = await firstBunkerEvent(from: events) { event in
            if case .approvalRequired = event { return true }
            return false
        }
        guard case .approvalRequired(let approval) = prompt else {
            Issue.record("the signer did not ask for approval")
            await harness.stop()
            return
        }

        // The client asks again, several times, while the prompt is up.
        let sentWhenPrompted = requestsSent(by: clientPubkey, in: harness)
        #expect(await eventually(timeout: 5) { requestsSent(by: clientPubkey, in: harness) >= sentWhenPrompted + 3 })
        #expect(await harness.signer.pendingApprovalRequests().count == 1)
        #expect(await harness.userKeys.signatures == 0)

        try await harness.signer.approve(requestID: approval.id)
        let signed = try await signing.value

        #expect(signed.content == "needs a yes")
        #expect(await harness.userKeys.signatures == 1)
        await harness.stop()
    }

    @Test("With answers not kept, a repeated request is ignored as before")
    func answersNotKept() async throws {
        let harness = try await makePairedHarness { url in
            BunkerConfiguration(relays: [url], answerRetention: 0)
        }
        let clientPubkey = try await harness.clientPubkey()
        harness.manager.retransmission = .every(0.2)

        harness.relay.withholdEvents(taggedFor: clientPubkey)
        let signing = Task { try await harness.manager.signEvent(note(), timeout: 4) }
        #expect(await eventually(timeout: 5) { await harness.userKeys.signatures == 1 })
        harness.relay.deliverEventsAgain()

        await #expect(throws: NIP46.NIP46Error.self) {
            try await signing.value
        }
        #expect(await harness.userKeys.signatures == 1)
        await harness.stop()
    }

    @Test("An answer is not given again to a client whose session was revoked")
    func revokedClientGetsNoRepeat() async throws {
        let harness = try await makePairedHarness()
        let clientPubkey = try await harness.clientPubkey()
        harness.manager.retransmission = .every(0.2)

        harness.relay.withholdEvents(taggedFor: clientPubkey)
        let signing = Task { try await harness.manager.signEvent(note(), timeout: 4) }
        #expect(await eventually(timeout: 5) { await harness.userKeys.signatures == 1 })

        await harness.signer.revokeSession(clientPubkey: clientPubkey)
        harness.relay.deliverEventsAgain()

        await #expect(throws: NIP46.NIP46Error.self) {
            try await signing.value
        }
        await harness.stop()
    }

    // MARK: - Several pairings

    @Test("Managers with different namespaces keep different pairings in the same Keychain")
    func namespacesKeepPairingsApart() async throws {
        let first = try await makeHarness()
        let second = try await makeHarness()
        let storage = NIP46RoundTripTests.InMemoryWalletStorage()

        let one = RemoteSignerManager(relayPool: NostrKit.RelayPool(), keychain: storage, storageNamespace: "one")
        let two = RemoteSignerManager(relayPool: NostrKit.RelayPool(), keychain: storage, storageNamespace: "two")
        try await one.connect(bunkerURI: try await first.signer.makeBunkerURI())
        try await two.connect(bunkerURI: try await second.signer.makeBunkerURI())
        await one.disconnect()
        await two.disconnect()

        let oneAgain = RemoteSignerManager(relayPool: NostrKit.RelayPool(), keychain: storage, storageNamespace: "one")
        let twoAgain = RemoteSignerManager(relayPool: NostrKit.RelayPool(), keychain: storage, storageNamespace: "two")
        let unnamed = RemoteSignerManager(relayPool: NostrKit.RelayPool(), keychain: storage)

        #expect(try await oneAgain.resume())
        #expect(try await twoAgain.resume())
        #expect(try await unnamed.resume() == false)
        #expect(oneAgain.userPublicKey == first.userPubkey)
        #expect(twoAgain.userPublicKey == second.userPubkey)
        #expect(oneAgain.activeConnection?.signerPubkey == first.signerPubkey)
        #expect(twoAgain.activeConnection?.signerPubkey == second.signerPubkey)

        // Logging out of one leaves the other.
        try await oneAgain.logout()
        let twoOnceMore = RemoteSignerManager(relayPool: NostrKit.RelayPool(), keychain: storage, storageNamespace: "two")
        let oneOnceMore = RemoteSignerManager(relayPool: NostrKit.RelayPool(), keychain: storage, storageNamespace: "one")
        #expect(try await twoOnceMore.resume())
        #expect(try await oneOnceMore.resume() == false)

        await twoAgain.disconnect()
        await twoOnceMore.disconnect()
        await first.stop()
        await second.stop()
    }

    // MARK: - As a NostrSigner

    @Test("A remote signer manager signs and encrypts as any NostrSigner does")
    func managerIsANostrSigner() async throws {
        let harness = try await makePairedHarness()
        let signer: any NostrSigner = harness.manager

        #expect(try await signer.publicKey() == harness.userPubkey)

        let built = try await EventBuilder.text("through the protocol").build(with: signer)
        #expect(built.pubkey == harness.userPubkey)
        #expect(try KeyPair.verifyEvent(built))

        let peer = try KeyPair.generate()
        let payload = try await signer.nip44Encrypt("to a peer", to: peer.publicKey)
        #expect(try peer.decryptNIP44(payload: payload, from: harness.userPubkey) == "to a peer")
        #expect(try await signer.nip44Decrypt(try peer.encryptNIP44(message: "from a peer", to: harness.userPubkey), from: peer.publicKey) == "from a peer")
        await harness.stop()
    }

    @Test("A private message is sealed and wrapped through a remote signer and read by its recipient")
    func directMessageThroughARemoteSigner() async throws {
        let harness = try await makePairedHarness()
        await harness.signer.setGrantedPermissions(
            ["sign_event:13", "nip44_encrypt", "nip44_decrypt"],
            forClient: try await harness.clientPubkey()
        )
        let recipient = try KeyPair.generate()

        let wraps = try await NIP17.createDirectMessage(
            content: "sealed far away",
            signer: harness.manager,
            recipientPublicKeys: [recipient.publicKey]
        )

        #expect(wraps.count == 2)
        let (message, sender) = try NIP17.receiveDirectMessage(try #require(wraps.first), recipientKeyPair: recipient)
        #expect(message.content == "sealed far away")
        #expect(sender == harness.userPubkey)

        // And the sender's own copy is read back through the signer.
        let (own, _) = try await NIP17.receiveDirectMessage(try #require(wraps.last), signer: harness.manager)
        #expect(own.content == "sealed far away")
        await harness.stop()
    }

    @Test("A long follow list is signed, though it does not fit into the 64 KB a request used to be limited to")
    func longFollowListThroughARemoteSigner() async throws {
        let harness = try await makePairedHarness()
        await harness.signer.setGrantedPermissions(["sign_event:3"], forClient: try await harness.clientPubkey())
        let follows = (1...3_000).map { ["p", String(format: "%064x", $0)] }

        let signed = try await harness.manager.signEvent(NIP46.UnsignedEvent(kind: 3, content: "", tags: follows))

        #expect(signed.tags == follows)
        #expect(signed.pubkey == harness.userPubkey)
        #expect(try KeyPair.verifyEvent(signed))
        await harness.stop()
    }
}
