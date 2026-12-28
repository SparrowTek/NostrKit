//
//  NIP46RoundTripTests.swift
//  NostrKitTests
//
//  Full client ↔ signer round trips: NostrKit's RemoteSignerManager (client
//  side) talking to NostrKit's BunkerSigner (signer side) over an in-memory
//  relay bus, with real NIP-44 encryption in both directions. If these pass,
//  the two halves of the package interoperate by construction.
//

import Testing
import Foundation
import Security
import CoreNostr
@testable import NostrKit

@MainActor
@Suite("NIP-46 Round Trips (client ↔ signer)")
struct NIP46RoundTripTests {

    actor InMemoryWalletStorage: WalletStorage {
        private var store: [String: Data] = [:]
        private var isLocked = false

        /// Makes the storage refuse to be read or written, as the Keychain
        /// does while the device is locked. What it holds stays in it.
        func lock() {
            isLocked = true
        }

        func unlock() {
            isLocked = false
        }

        func store(_ data: Data, forKey key: String) async throws {
            try ensureUnlocked()
            store[key] = data
        }

        func load(key: String) async throws -> Data {
            try ensureUnlocked()
            guard let data = store[key] else {
                throw NostrError.notFound(resource: key)
            }
            return data
        }

        func remove(key: String) async throws {
            try ensureUnlocked()
            store.removeValue(forKey: key)
        }

        /// The keys something is stored under.
        var storedKeys: Set<String> { Set(store.keys) }

        private func ensureUnlocked() throws {
            guard !isLocked else {
                throw KeychainWrapper.KeychainError.unhandledError(status: errSecInteractionNotAllowed)
            }
        }
    }

    struct Harness {
        let bus: NIP46RelayBus
        let signer: BunkerSigner
        let manager: RemoteSignerManager
        let storage: InMemoryWalletStorage
        let userKeyPair: KeyPair
        let signerKeyPair: KeyPair
    }

    /// Builds a started signer and a fresh manager sharing one bus.
    ///
    /// - Parameter substitute: Makes the signer sign something other than
    ///   what it was asked to, for tests of what the client does about that.
    func makeHarness(
        configuration: BunkerConfiguration? = nil,
        substitute: (@Sendable (NostrEvent) -> NostrEvent)? = nil
    ) async throws -> Harness {
        let bus = NIP46RelayBus()
        let signerKeyPair = try KeyPair.generate()
        let userKeyPair = try KeyPair.generate()

        let userKeys: any NIP46KeyProvider = if let substitute {
            SubstitutingKeyProvider(keyPair: userKeyPair, substitute: substitute)
        } else {
            KeyPairKeyProvider(keyPair: userKeyPair)
        }

        let signer = BunkerSigner(
            configuration: configuration ?? BunkerConfiguration(relays: ["wss://bus.test"]),
            signerKeys: KeyPairKeyProvider(keyPair: signerKeyPair),
            userKeys: userKeys,
            sessionStore: nil,
            relayPool: bus
        )
        try await signer.start()
        #expect(await eventually { await bus.subscriptionCount >= 1 })

        let storage = InMemoryWalletStorage()
        let manager = RemoteSignerManager(relayPool: bus, keychain: storage)
        return Harness(
            bus: bus,
            signer: signer,
            manager: manager,
            storage: storage,
            userKeyPair: userKeyPair,
            signerKeyPair: signerKeyPair
        )
    }

    /// Connects the manager to the signer via a freshly issued bunker URI.
    func connect(_ harness: Harness) async throws {
        let uri = try await harness.signer.makeBunkerURI()
        try await harness.manager.connect(bunkerURI: uri, alias: "Round Trip")
    }

    // MARK: - Tests

    @Test("bunker:// connect handshake completes and learns the user pubkey")
    func bunkerConnectFlow() async throws {
        let harness = try await makeHarness()
        try await connect(harness)

        #expect(harness.manager.connectionState == .connected)
        // The manager must report the USER identity, not the signer transport key.
        #expect(harness.manager.userPublicKey == harness.userKeyPair.publicKey)
        #expect(harness.manager.userPublicKey != harness.signerKeyPair.publicKey)

        let signerSessions = await harness.signer.activeSessions()
        #expect(signerSessions.count == 1)
    }

    @Test("ping round-trips")
    func pingRoundTrip() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        #expect(try await harness.manager.ping())
    }

    @Test("signEvent round-trips through user approval and verifies")
    func signEventWithApproval() async throws {
        let harness = try await makeHarness()
        let signerEvents = harness.signer.events
        try await connect(harness)

        // Approve the sign request when it surfaces, like the app UI would.
        let signer = harness.signer
        let approver = Task {
            let event = await firstBunkerEvent(from: signerEvents) {
                if case .approvalRequired = $0 { return true }
                return false
            }
            if case .approvalRequired(let approval) = event {
                try? await signer.approve(requestID: approval.id)
            }
        }

        let unsigned = NIP46.UnsignedEvent(kind: 1, content: "signed via round trip", tags: [["t", "roundtrip"]])
        let signed = try await harness.manager.signEvent(unsigned)
        await approver.value

        #expect(signed.pubkey == harness.userKeyPair.publicKey)
        #expect(signed.content == "signed via round trip")
        #expect(signed.kind == 1)
        #expect(try CoreNostr.verifyEvent(signed))
    }

    @Test("signEvent with a pre-granted permission needs no approval")
    func signEventAutoApproved() async throws {
        let harness = try await makeHarness()
        try await connect(harness)

        let clientPubkey = try #require(await harness.signer.activeSessions().first?.clientPubkey)
        await harness.signer.setGrantedPermissions(["sign_event:1"], forClient: clientPubkey)

        let unsigned = NIP46.UnsignedEvent(kind: 1, content: "auto", tags: [])
        let signed = try await harness.manager.signEvent(unsigned)
        #expect(try CoreNostr.verifyEvent(signed))
    }

    @Test("a denied request throws on the client side")
    func denialPropagates() async throws {
        let harness = try await makeHarness()
        let signerEvents = harness.signer.events
        try await connect(harness)

        let signer = harness.signer
        let denier = Task {
            let event = await firstBunkerEvent(from: signerEvents) {
                if case .approvalRequired = $0 { return true }
                return false
            }
            if case .approvalRequired(let approval) = event {
                await signer.deny(requestID: approval.id)
            }
        }

        let unsigned = NIP46.UnsignedEvent(kind: 1, content: "should be denied", tags: [])
        let error = await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await harness.manager.signEvent(unsigned)
        }
        #expect(isDeclined(error))
        await denier.value
    }

    private func isDeclined(_ error: NIP46.NIP46Error?) -> Bool {
        if case .declined? = error { true } else { false }
    }

    private func isTimeout(_ error: NIP46.NIP46Error?) -> Bool {
        if case .timeout? = error { true } else { false }
    }

    private func isUnauthorized(_ error: NIP46.NIP46Error?) -> Bool {
        if case .unauthorized? = error { true } else { false }
    }

    @Test("a prompt nobody answered is not a refusal: the request fails like one the signer never answered, only sooner")
    func undecidedRequestTimesOut() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], approvalTimeout: 0.3)
        )
        try await connect(harness)
        let manager = harness.manager
        let user = harness.userKeyPair

        #expect(isTimeout(await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "nobody is looking", tags: []))
        }))
        #expect(isTimeout(await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await manager.nip44Encrypt(plaintext: "hello", recipientPubkey: user.publicKey)
        }))
        let ciphertext = try user.encryptNIP44(message: "hello", to: user.publicKey)
        #expect(isTimeout(await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await manager.nip44Decrypt(ciphertext: ciphertext, senderPubkey: user.publicKey)
        }))
    }

    @Test("a request the user is not even shown, for all the others in front of them, is not refused either")
    func tooManyRequestsAtOnce() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], maxPendingApprovalsPerClient: 1)
        )
        try await connect(harness)
        let manager = harness.manager

        let first = Task {
            try await manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "in front of the user", tags: []))
        }
        #expect(await eventually { await harness.signer.pendingApprovalRequests().count == 1 })

        let error = await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "one too many", tags: []))
        }
        #expect(isTimeout(error))
        first.cancel()
        _ = try? await first.value
    }

    @Test("a signer that is stopped with a request in front of its user has not refused it")
    func signerStopsBeforeTheUserDecides() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        let manager = harness.manager

        let signing = Task {
            try await manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "undecided", tags: []))
        }
        #expect(await eventually { await harness.signer.pendingApprovalRequests().count == 1 })
        await harness.signer.stop()

        let error = await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await signing.value
        }
        guard case .signerDisconnected? = error else {
            Issue.record("Not a signer that went away: \(String(describing: error))")
            return
        }
    }

    @Test("an app the signer's user has disconnected is told so, whatever it asks for")
    func disconnectedAtTheSigner() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        let manager = harness.manager
        let client = try #require(await harness.signer.activeSessions().first?.clientPubkey)

        // One is in front of the user when they do it.
        let waiting = Task {
            try await manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "under way", tags: []))
        }
        #expect(await eventually { await harness.signer.pendingApprovalRequests().count == 1 })
        await harness.signer.revokeSession(clientPubkey: client)

        #expect(isUnauthorized(await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await waiting.value
        }))
        #expect(isUnauthorized(await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "still here?", tags: []))
        }))
        #expect(isUnauthorized(await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await manager.nip44Decrypt(ciphertext: "anything", senderPubkey: harness.userKeyPair.publicKey)
        }))
    }

    @Test("a link the signer does not take is not mistaken for a signer that is not there")
    func linkThatIsNoGood() async throws {
        let harness = try await makeHarness()
        let link = "bunker://\(harness.signerKeyPair.publicKey)?relay=wss://bus.test&secret=made-up"

        let error = await #expect(throws: NIP46.NIP46Error.self) {
            try await harness.manager.connect(bunkerURI: link)
        }
        #expect(isUnauthorized(error))
        #expect(harness.manager.activeConnection == nil)
    }

    @Test("what a signer says in words of its own reaches the app in those words")
    func refusalInOtherWords() async throws {
        let (manager, signer, _, clientPubkey) = try await makeScriptedConnection()

        let signing = Task {
            try await manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "a note", tags: []))
        }
        let request = try #require(try await signer.nextRequest())
        try await signer.respond(.failure(id: request.request.id, error: "Not on a Sunday"), to: clientPubkey)

        let error = await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await signing.value
        }
        guard case .signingFailed("Not on a Sunday")? = error else {
            Issue.record("The signer's words were lost: \(String(describing: error))")
            return
        }
    }

    @Test("nip44 encryption round-trips: manager encrypts, third party reads")
    func nip44RoundTrip() async throws {
        let harness = try await makeHarness()
        try await connect(harness)

        let clientPubkey = try #require(await harness.signer.activeSessions().first?.clientPubkey)
        await harness.signer.setGrantedPermissions(["nip44_encrypt", "nip44_decrypt"], forClient: clientPubkey)

        let thirdParty = try KeyPair.generate()
        let ciphertext = try await harness.manager.nip44Encrypt(
            plaintext: "round trip payload",
            recipientPubkey: thirdParty.publicKey
        )
        let read = try thirdParty.decryptNIP44(payload: ciphertext, from: harness.userKeyPair.publicKey)
        #expect(read == "round trip payload")

        let reply = try thirdParty.encryptNIP44(message: "the reply", to: harness.userKeyPair.publicKey)
        let plaintext = try await harness.manager.nip44Decrypt(ciphertext: reply, senderPubkey: thirdParty.publicKey)
        #expect(plaintext == "the reply")
    }

    @Test("nostrconnect flow: signer connects to the client's URI and the secret is validated")
    func nostrconnectFlow() async throws {
        let harness = try await makeHarness()

        let uri = try harness.manager.createNostrConnectURI(
            relays: ["wss://bus.test"],
            permissions: [NIP46.Permission(method: .signEvent, kind: 1)],
            name: "RoundTripApp"
        )

        let subscriptionsBefore = await harness.bus.subscriptionCount
        async let waiting: Void = harness.manager.waitForConnection(uri: uri, timeout: 10)

        // Let the manager's connect-response subscription go live before the
        // signer answers.
        #expect(await eventually { await harness.bus.subscriptionCount > subscriptionsBefore })

        let session = try await harness.signer.connect(toClient: uri.toString())
        #expect(session.name == "RoundTripApp")
        #expect(session.grantedPermissions == ["sign_event:1"])

        try await waiting
        #expect(harness.manager.connectionState == .connected)
        #expect(harness.manager.userPublicKey == harness.userKeyPair.publicKey)

        // The granted kind-1 permission is live end-to-end.
        let signed = try await harness.manager.signEvent(
            NIP46.UnsignedEvent(kind: 1, content: "post-nostrconnect", tags: [])
        )
        #expect(try CoreNostr.verifyEvent(signed))
    }

    @Test("nostrconnect hijack fails: an attacker acking without the secret is ignored")
    func nostrconnectHijackRejected() async throws {
        let harness = try await makeHarness()

        let uri = try harness.manager.createNostrConnectURI(
            relays: ["wss://bus.test"],
            name: "HijackTarget"
        )

        let subscriptionsBefore = await harness.bus.subscriptionCount
        let manager = harness.manager
        let waitTask = Task {
            try await manager.waitForConnection(uri: uri, timeout: 1.5)
        }
        #expect(await eventually { await harness.bus.subscriptionCount > subscriptionsBefore })

        // The attacker saw the QR (it's on screen!) but not the secret's
        // required echo — it responds with a bare "ack" hoping to be adopted
        // as the signer.
        let attacker = try KeyPair.generate()
        let ack = NIP46.Response.success(id: UUID().uuidString, result: "ack")
        let payload = try JSONEncoder().encode(ack)
        let json = try #require(String(data: payload, encoding: .utf8))
        let ciphertext = try attacker.encryptNIP44(message: json, to: uri.clientPubkey)
        let event = NostrEvent(
            pubkey: attacker.publicKey,
            createdAt: Date(),
            kind: EventKind.remoteSigningRequest.rawValue,
            tags: [["p", uri.clientPubkey]],
            content: ciphertext
        )
        await harness.bus.injectIncoming(try attacker.signEvent(event))

        await #expect(throws: (any Error).self) {
            try await waitTask.value
        }
        #expect(harness.manager.userPublicKey == nil)
    }

    @Test("when the relays drop the pairing stays up and says so, and carries on by itself when they are back")
    func relayLossIsReportedAndRecoveredFrom() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        #expect(await eventually { await MainActor.run { harness.manager.hasRelayConnection } })
        #expect(harness.manager.connectedRelays == ["wss://bus.test"])

        // The relays go away under the manager. Nothing it holds comes to an
        // end: a pool keeps its subscriptions for when the relays return.
        await harness.bus.disconnectAll()
        #expect(await eventually { await MainActor.run { !harness.manager.hasRelayConnection } })
        #expect(harness.manager.connectedRelays.isEmpty)
        #expect(harness.manager.connectionState == .connected)

        // A request made now has nowhere to go, and says so at once rather
        // than after its timeout.
        let clock = ContinuousClock()
        let asked = clock.now
        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await harness.manager.ping()
        }
        #expect(clock.now - asked < .seconds(5))
        #expect(harness.manager.connectionState == .connected)

        // The relays come back, and so does service. Nobody called reconnect().
        await harness.bus.connectAll()
        #expect(await eventually { await MainActor.run { harness.manager.hasRelayConnection } })
        #expect(try await harness.manager.ping())
        #expect(harness.manager.connectionState == .connected)
    }

    @Test("a request made while the relays were away goes out the moment one is back, long before its next repeat is due")
    func waitingRequestIsSentWhenARelayReturns() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        // Repeats are far apart. What gets the request out below is the
        // relay coming back.
        harness.manager.retransmission = .every(30)

        await harness.bus.disconnectAll()
        #expect(await eventually { await MainActor.run { !harness.manager.hasRelayConnection } })

        let manager = harness.manager
        let asking = Task { try await manager.getPublicKey() }
        #expect(await eventually { await MainActor.run { manager.pendingRequestCount == 1 } })
        // It reached nobody, and is still waiting.
        try await Task.sleep(for: .milliseconds(200))
        #expect(manager.pendingRequestCount == 1)

        let clock = ContinuousClock()
        let reconnected = clock.now
        await harness.bus.connectAll()

        #expect(try await asking.value == harness.userKeyPair.publicKey)
        #expect(clock.now - reconnected < .seconds(5))
    }

    @Test("a request that was delivered is not sent a second time just because a relay came back")
    func deliveredRequestIsNotRepeatedOnReconnect() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        harness.manager.retransmission = .every(30)
        // The signer goes quiet, so the request stays unanswered.
        await harness.signer.stop()
        await harness.bus.connectAll()
        #expect(await eventually { await MainActor.run { harness.manager.hasRelayConnection } })

        let manager = harness.manager
        let asking = Task { try await manager.getPublicKey(timeout: 20) }
        #expect(await eventually { await MainActor.run { manager.pendingRequestCount == 1 } })
        let sent = await harness.bus.published.count

        // A blip, straight after the request went out.
        await harness.bus.disconnectAll()
        await harness.bus.connectAll()
        #expect(await eventually { await MainActor.run { manager.hasRelayConnection } })
        try await Task.sleep(for: .milliseconds(200))
        #expect(await harness.bus.published.count == sent)

        // Well after it went out, a relay coming back is a reason to say it again.
        try await Task.sleep(for: .milliseconds(500))
        await harness.bus.disconnectAll()
        #expect(await eventually { await MainActor.run { !manager.hasRelayConnection } })
        await harness.bus.connectAll()
        #expect(await eventually { await harness.bus.published.count == sent + 1 })

        asking.cancel()
        _ = try? await asking.value
    }

    @Test("handleConnectionLost() fails what is waiting, and reconnect() restores service")
    func reconnectRestoresService() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        #expect(harness.manager.connectionState == .connected)

        // The signer says nothing, so a request stays waiting.
        await harness.signer.stop()
        await harness.bus.connectAll()
        let manager = harness.manager
        let asking = Task { try await manager.getPublicKey(timeout: 20) }
        #expect(await eventually { await MainActor.run { manager.pendingRequestCount == 1 } })

        // The app gives the connection up for lost.
        manager.handleConnectionLost()
        #expect(manager.connectionState == .disconnected)
        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await asking.value
        }
        #expect(manager.pendingRequestCount == 0)

        // Reconnect and verify service is restored end-to-end.
        try await harness.signer.start()
        #expect(await eventually { await harness.bus.subscriptionCount >= 2 })
        try await manager.reconnect()
        #expect(manager.connectionState == .connected)
        #expect(try await manager.ping())
    }

    @Test("a reconnect the app made itself is not followed by the one that was scheduled when the connection dropped")
    func scheduledReconnectStandsDownAfterAnExplicitOne() async throws {
        let harness = try await makeHarness()
        try await connect(harness)

        // Giving the connection up schedules an automatic attempt, about a
        // second out.
        harness.manager.handleConnectionLost()
        #expect(harness.manager.connectionState == .disconnected)

        // The app gets there first.
        try await harness.manager.reconnect()
        #expect(harness.manager.connectionState == .connected)

        // Everything the reconnect sets off — its ping, and the question about
        // relays that follows it — has gone out before counting starts.
        var publishedBefore = await harness.bus.published.count
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(50))
            let now = await harness.bus.published.count
            if now == publishedBefore { break }
            publishedBefore = now
        }

        // Well past the moment the scheduled attempt was due: the connection
        // has stayed up the whole time, and nothing more was asked of the signer.
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(50))
            #expect(harness.manager.connectionState == .connected)
        }
        #expect(await harness.bus.published.count == publishedBefore)

        // And a request made in that window is answered.
        #expect(try await harness.manager.ping())
    }

    // MARK: - Responses and when they arrive

    @Test("a response that arrives before the request's publish has returned is still delivered")
    func responseBeatsThePublish() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        harness.manager.requestTimeouts.automatic = 2

        // The request reaches the signer at once, but its publish is still
        // waiting to hear back — as it is whenever one relay of several is
        // slow to acknowledge.
        await harness.bus.holdAcknowledgements(taggedTo: harness.signerKeyPair.publicKey)

        #expect(try await harness.manager.ping())
        // The ping's publish was still waiting when its answer came. (The
        // question about relays that follows every connect may be too.)
        #expect(await harness.bus.heldAcknowledgementCount >= 1)
        await harness.bus.releaseAcknowledgements()
    }

    @Test("a relay handing the client its own request back does not connect it to anything")
    func reflectedRequestDoesNotConnect() async throws {
        let bus = NIP46RelayBus()
        let manager = RemoteSignerManager(relayPool: bus, keychain: InMemoryWalletStorage())
        manager.requestTimeouts.automatic = 1

        // No signer is listening for this key. The only thing that will come
        // back is what the relay makes up.
        let absentSigner = try KeyPair.generate()
        let uri = "bunker://\(absentSigner.publicKey)?relay=wss://bus.test&secret=abc"

        let hostileRelay = Task {
            guard await eventually({ await !bus.published.isEmpty }),
                  let request = await bus.published.first else { return }
            // The client's own ciphertext, relabelled as coming from the
            // signer. The client can decrypt it: both directions of a
            // conversation share one key.
            let forged: [String: Any] = [
                "id": String(repeating: "ab", count: 32),
                "pubkey": absentSigner.publicKey,
                "created_at": Int(Date().timeIntervalSince1970),
                "kind": EventKind.remoteSigningRequest.rawValue,
                "tags": [["p", request.pubkey]],
                "content": request.content,
                "sig": String(repeating: "0", count: 128)
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: forged),
                  let event = try? JSONDecoder().decode(NostrEvent.self, from: data) else { return }
            await bus.injectIncoming(event)
        }

        await #expect(throws: NIP46.NIP46Error.self) {
            try await manager.connect(bunkerURI: uri)
        }
        await hostileRelay.value

        #expect(manager.connectionState != .connected)
        #expect(manager.activeConnection == nil)
    }

    @Test("a signed event of another kind than the one requested is refused")
    func substitutedKindIsRefused() async throws {
        let harness = try await makeHarness { requested in
            NostrEvent(pubkey: requested.pubkey, kind: 0, tags: requested.tags, content: requested.content)
        }
        try await connect(harness)
        let clientPubkey = try #require(await harness.signer.activeSessions().first?.clientPubkey)
        await harness.signer.setGrantedPermissions(["sign_event"], forClient: clientPubkey)

        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await harness.manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "a note", tags: []))
        }
    }

    @Test("a signed event from a key other than the user's is refused")
    func substitutedAuthorIsRefused() async throws {
        let impostor = try KeyPair.generate()
        let harness = try await makeHarness { requested in
            // Properly signed, by someone else: the provider signs with the
            // user's key, so an event naming another author no longer
            // verifies under either.
            NostrEvent(pubkey: impostor.publicKey, kind: requested.kind, tags: requested.tags, content: requested.content)
        }
        try await connect(harness)
        let clientPubkey = try #require(await harness.signer.activeSessions().first?.clientPubkey)
        await harness.signer.setGrantedPermissions(["sign_event"], forClient: clientPubkey)

        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await harness.manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "a note", tags: []))
        }
    }

    // MARK: - Timeouts and cancellation

    @Test("requests a person may have to approve wait longer than the ones a signer answers itself")
    func timeoutsByMethod() {
        let timeouts = RemoteSignerManager.RequestTimeouts(approval: 90, automatic: 30, authentication: 300)

        for method in ["sign_event", "nip04_encrypt", "nip04_decrypt", "nip44_encrypt", "nip44_decrypt"] {
            #expect(timeouts.timeout(forMethod: method) == 90)
        }
        for method in ["connect", "get_public_key", "ping", "logout", "something_new"] {
            #expect(timeouts.timeout(forMethod: method) == 30)
        }
        // The default has to outlast the minute a signer keeps a prompt up.
        #expect(RemoteSignerManager.RequestTimeouts().approval > BunkerConfiguration(relays: []).approvalTimeout)
    }

    @Test("a request the signer never answers fails with a timeout")
    func unansweredRequestTimesOut() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        harness.manager.requestTimeouts.approval = 0.3

        // No permission and nobody approving: the prompt just sits there.
        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await harness.manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "unanswered", tags: []))
        }
        #expect(harness.manager.connectionState == .connected)
    }

    @Test("cancelling the caller ends the request instead of leaving it to time out")
    func cancellationEndsTheRequest() async throws {
        let harness = try await makeHarness()
        try await connect(harness)

        let manager = harness.manager
        let signing = Task {
            try await manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "cancelled", tags: []))
        }
        #expect(await eventually { await harness.signer.pendingApprovalRequests().count == 1 })

        signing.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await signing.value
        }
    }

    // MARK: - Auth challenges

    /// A manager and a hand-played signer on one bus, with the manager's
    /// `connect` already answered.
    private func makeScriptedConnection(on bus: NIP46RelayBus = NIP46RelayBus()) async throws -> (
        manager: RemoteSignerManager,
        signer: ScriptedSigner,
        userKeyPair: KeyPair,
        clientPubkey: String
    ) {
        let signer = ScriptedSigner(bus: bus, keyPair: try KeyPair.generate())
        try await signer.start()
        let userKeyPair = try KeyPair.generate()
        let manager = RemoteSignerManager(relayPool: bus, keychain: InMemoryWalletStorage())

        async let connecting: Void = manager.connect(
            bunkerURI: "bunker://\(signer.keyPair.publicKey)?relay=wss://bus.test&secret=abc"
        )
        let connect = try #require(try await signer.nextRequest())
        try await signer.respond(.success(id: connect.request.id, result: "ack"), to: connect.clientPubkey)
        let getPublicKey = try #require(try await signer.nextRequest())
        try await signer.respond(
            .success(id: getPublicKey.request.id, result: userKeyPair.publicKey),
            to: getPublicKey.clientPubkey
        )
        try await connecting

        // The question about relays that follows every connect is answered
        // here, so that the next request a test sees is one it sent itself.
        try await signer.declineRelaySwitch()

        return (manager, signer, userKeyPair, connect.clientPubkey)
    }

    @Test("an auth challenge while connecting shows its URL, and the signer's real answer completes the connection")
    func authChallengeWhileConnecting() async throws {
        let bus = NIP46RelayBus()
        let signer = ScriptedSigner(bus: bus, keyPair: try KeyPair.generate())
        try await signer.start()
        let userKeyPair = try KeyPair.generate()
        let manager = RemoteSignerManager(relayPool: bus, keychain: InMemoryWalletStorage())
        let authURL = try #require(URL(string: "https://signer.example.com/auth?session=1"))

        async let connecting: Void = manager.connect(
            bunkerURI: "bunker://\(signer.keyPair.publicKey)?relay=wss://bus.test&secret=abc"
        )

        // The signer wants the user to log in before it answers.
        let connect = try #require(try await signer.nextRequest())
        #expect(connect.request.method == "connect")
        try await signer.respond(
            .authChallenge(id: connect.request.id, url: authURL.absoluteString),
            to: connect.clientPubkey
        )
        #expect(await eventually { await MainActor.run { manager.connectionState == .authRequired(authURL) } })

        // Once they have, it answers the same request for real.
        try await signer.respond(.success(id: connect.request.id, result: "ack"), to: connect.clientPubkey)
        let getPublicKey = try #require(try await signer.nextRequest())
        #expect(getPublicKey.request.method == "get_public_key")
        try await signer.respond(
            .success(id: getPublicKey.request.id, result: userKeyPair.publicKey),
            to: getPublicKey.clientPubkey
        )

        try await connecting
        #expect(manager.connectionState == .connected)
        #expect(manager.userPublicKey == userKeyPair.publicKey)
    }

    @Test("an auth challenge on a later request gives way to the response, and the connection reads as connected again")
    func authChallengeWhileConnected() async throws {
        let (manager, signer, userKeyPair, clientPubkey) = try await makeScriptedConnection()
        let authURL = try #require(URL(string: "https://signer.example.com/auth"))

        async let encrypting = manager.nip44Encrypt(plaintext: "hello", recipientPubkey: userKeyPair.publicKey)
        let request = try #require(try await signer.nextRequest())
        try await signer.respond(.authChallenge(id: request.request.id, url: authURL.absoluteString), to: clientPubkey)
        #expect(await eventually { await MainActor.run { manager.connectionState == .authRequired(authURL) } })

        // Another request is not held up by the one waiting on the user.
        async let pinging = manager.ping()
        let ping = try #require(try await signer.nextRequest())
        try await signer.respond(.success(id: ping.request.id, result: "pong"), to: clientPubkey)
        #expect(try await pinging)

        try await signer.respond(.success(id: request.request.id, result: "ciphertext"), to: clientPubkey)
        #expect(try await encrypting == "ciphertext")
        #expect(manager.connectionState == .connected)
    }

    @Test("a request that times out waiting on an auth challenge leaves the connection as it found it")
    func authChallengeTimesOut() async throws {
        let (manager, signer, userKeyPair, clientPubkey) = try await makeScriptedConnection()
        manager.requestTimeouts.authentication = 0.3

        let encrypting = Task {
            try await manager.nip44Encrypt(plaintext: "hello", recipientPubkey: userKeyPair.publicKey)
        }
        let request = try #require(try await signer.nextRequest())
        try await signer.respond(
            .authChallenge(id: request.request.id, url: "https://signer.example.com/auth"),
            to: clientPubkey
        )

        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await encrypting.value
        }
        #expect(manager.connectionState == .connected)
    }

    @Test("an auth challenge that does not name a web address is not passed on to the app", arguments: [
        "javascript:alert(1)",
        "file:///etc/passwd",
        "tel:+15555550100",
        "not a url"
    ])
    func authChallengeWithUnsafeURL(url: String) async throws {
        let (manager, signer, userKeyPair, clientPubkey) = try await makeScriptedConnection()

        async let encrypting = manager.nip44Encrypt(plaintext: "hello", recipientPubkey: userKeyPair.publicKey)
        let request = try #require(try await signer.nextRequest())
        try await signer.respond(.authChallenge(id: request.request.id, url: url), to: clientPubkey)

        // The request goes on waiting for its answer, as if nothing was said.
        try await Task.sleep(for: .milliseconds(200))
        #expect(manager.connectionState == .connected)

        try await signer.respond(.success(id: request.request.id, result: "ciphertext"), to: clientPubkey)
        #expect(try await encrypting == "ciphertext")
    }

    // MARK: - Disconnecting, reconnecting, logging out

    @Test("disconnect keeps the pairing, and reconnect brings the connection back")
    func disconnectThenReconnect() async throws {
        let harness = try await makeHarness()
        try await connect(harness)

        await harness.manager.disconnect()
        #expect(harness.manager.connectionState == .disconnected)
        #expect(harness.manager.activeConnection == nil)
        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await harness.manager.ping()
        }

        // The bus is shared, so the signer was cut off with it. Let it settle.
        await harness.bus.connectAll()
        #expect(await eventually { await harness.bus.subscriptionCount >= 1 })

        try await harness.manager.reconnect()
        #expect(harness.manager.connectionState == .connected)
        #expect(harness.manager.userPublicKey == harness.userKeyPair.publicKey)
        #expect(try await harness.manager.ping())
    }

    @Test("a new manager resumes the saved pairing with reconnect")
    func reconnectAtLaunch() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        let clientPubkey = try #require(await harness.signer.activeSessions().first?.clientPubkey)

        // The next launch: nothing in memory, the same Keychain.
        let relaunched = RemoteSignerManager(relayPool: harness.bus, keychain: harness.storage)
        try await relaunched.reconnect()

        #expect(relaunched.connectionState == .connected)
        #expect(relaunched.userPublicKey == harness.userKeyPair.publicKey)
        #expect(try await relaunched.ping())
        // Still the same client as far as the signer can tell.
        #expect(await harness.signer.activeSessions().map(\.clientPubkey) == [clientPubkey])
    }

    @Test("logout forgets the pairing: nothing to reconnect to, and the next connection gets a new client key")
    func logoutForgetsThePairing() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        let firstClientPubkey = try #require(await harness.signer.activeSessions().first?.clientPubkey)
        #expect(await !harness.storage.storedKeys.isEmpty)

        try await harness.manager.logout()

        #expect(harness.manager.connectionState == .disconnected)
        #expect(harness.manager.activeConnection == nil)
        #expect(harness.manager.userPublicKey == nil)
        #expect(await harness.storage.storedKeys.isEmpty)
        await #expect(throws: NIP46.NIP46Error.self) {
            try await harness.manager.reconnect()
        }

        // The signer was told, and has let the session go.
        #expect(await eventually { await harness.signer.activeSessions().isEmpty })

        // Pairing again starts from nothing, as the spec requires.
        await harness.bus.connectAll()
        #expect(await eventually { await harness.bus.subscriptionCount >= 1 })
        try await connect(harness)
        let clientPubkeys = await harness.signer.activeSessions().map(\.clientPubkey)
        #expect(clientPubkeys.count == 1)
        #expect(!clientPubkeys.contains(firstClientPubkey))
    }

    @Test("logout from a signer that does not know the client any more says nothing to it, and forgets the pairing all the same")
    func logoutWithoutAGoodbye() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        let clientPubkey = try #require(await harness.signer.activeSessions().first?.clientPubkey)
        await harness.signer.revokeSession(clientPubkey: clientPubkey)
        let refusal = await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await harness.manager.getPublicKey()
        }
        #expect(isUnauthorized(refusal))
        let sent = await harness.bus.published.count { $0.pubkey == clientPubkey }

        try await harness.manager.logout(tellingSigner: false)

        #expect(await harness.bus.published.count { $0.pubkey == clientPubkey } == sent)
        #expect(harness.manager.connectionState == .disconnected)
        #expect(harness.manager.activeConnection == nil)
        #expect(await harness.storage.storedKeys.isEmpty)
    }

    // MARK: - What the client tells the signer, and the relays

    @Test("connect passes the app's requested permissions and description on to the signer")
    func connectSendsPermissionsAndMetadata() async throws {
        let harness = try await makeHarness()
        let uri = try await harness.signer.makeBunkerURI()

        try await harness.manager.connect(
            bunkerURI: uri,
            permissions: [NIP46.Permission(method: .signEvent, kind: 1), NIP46.Permission(method: .nip44Encrypt)],
            metadata: NIP46.ClientMetadata(
                name: "Round Trip App",
                url: "https://app.example.com",
                image: "https://app.example.com/icon.png"
            )
        )

        let session = try #require(await harness.signer.activeSessions().first)
        #expect(session.name == "Round Trip App")
        #expect(session.url == "https://app.example.com")
        #expect(session.image == "https://app.example.com/icon.png")
        #expect(session.requestedPermissions == ["sign_event:1", "nip44_encrypt"])
        // Asked for, not granted: that is the user's to do.
        #expect(session.grantedPermissions.isEmpty)
    }

    @Test("after connecting, the client asks the signer for its relays and moves to them")
    func clientMovesToTheSignersRelays() async throws {
        let bus = NIP46RelayBus()
        let signer = ScriptedSigner(bus: bus, keyPair: try KeyPair.generate())
        await signer.handRelaySwitchesToTheTest()
        try await signer.start()
        let userKeyPair = try KeyPair.generate()
        let manager = RemoteSignerManager(relayPool: bus, keychain: InMemoryWalletStorage())

        async let connecting: Void = manager.connect(
            bunkerURI: "bunker://\(signer.keyPair.publicKey)?relay=wss://old-relay.test&secret=abc"
        )
        let connect = try #require(try await signer.nextRequest())
        try await signer.respond(.success(id: connect.request.id, result: "ack"), to: connect.clientPubkey)
        let getPublicKey = try #require(try await signer.nextRequest())
        try await signer.respond(
            .success(id: getPublicKey.request.id, result: userKeyPair.publicKey),
            to: getPublicKey.clientPubkey
        )
        try await connecting
        #expect(manager.activeConnection?.relays == ["wss://old-relay.test"])

        // Nobody asked the manager to: it puts the question itself.
        let question = try #require(try await signer.nextRequest())
        #expect(question.request.method == "switch_relays")
        #expect(question.request.params.isEmpty)
        try await signer.respond(
            .success(id: question.request.id, result: #"["wss://new-relay.test","wss://second-new-relay.test"]"#),
            to: question.clientPubkey
        )

        #expect(await eventually {
            await MainActor.run { manager.activeConnection?.relays == ["wss://new-relay.test", "wss://second-new-relay.test"] }
        })
        #expect(await bus.relayURLs == ["wss://new-relay.test", "wss://second-new-relay.test"])

        // And the connection goes on working where it now is.
        async let pinging = manager.ping()
        let ping = try #require(try await signer.nextRequest())
        try await signer.respond(.success(id: ping.request.id, result: "pong"), to: ping.clientPubkey)
        #expect(try await pinging)
    }

    @Test("the client stays where it is when the signer has nothing to change", arguments: [
        "null",
        #"["wss://bus.test"]"#,
        "[]",
        "ack"
    ])
    func clientStaysWhenThereIsNothingToChange(answer: String) async throws {
        let (manager, signer, _, clientPubkey) = try await makeScriptedConnection()
        await signer.handRelaySwitchesToTheTest()

        async let switching = manager.switchRelays()
        let question = try #require(try await signer.nextRequest())
        try await signer.respond(.success(id: question.request.id, result: answer), to: clientPubkey)

        #expect(try await switching == false)
        #expect(manager.activeConnection?.relays == ["wss://bus.test"])
    }

    @Test("the client does not move to relays it cannot reach")
    func clientDoesNotMoveToUnreachableRelays() async throws {
        let bus = NIP46RelayBus()
        await bus.makeUnreachable("wss://dead-relay.test")
        let (manager, signer, _, clientPubkey) = try await makeScriptedConnection(on: bus)
        await signer.handRelaySwitchesToTheTest()

        let switching = Task { try await manager.switchRelays() }
        let question = try #require(try await signer.nextRequest())
        try await signer.respond(
            .success(id: question.request.id, result: #"["wss://dead-relay.test"]"#),
            to: clientPubkey
        )

        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await switching.value
        }
        // Still on the relay that works, and still working.
        #expect(manager.activeConnection?.relays == ["wss://bus.test"])
        #expect(await bus.relayURLs == ["wss://bus.test"])
        #expect(manager.connectionState == .connected)
    }

    @Test("a signer that does not know switch_relays leaves the connection as it is")
    func signerWithoutRelaySwitching() async throws {
        let (manager, signer, _, clientPubkey) = try await makeScriptedConnection()
        await signer.handRelaySwitchesToTheTest()

        let switching = Task { try await manager.switchRelays() }
        let question = try #require(try await signer.nextRequest())
        try await signer.respond(
            .failure(id: question.request.id, error: "unsupported method: switch_relays"),
            to: clientPubkey
        )

        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await switching.value
        }
        #expect(manager.activeConnection?.relays == ["wss://bus.test"])
        #expect(manager.connectionState == .connected)
    }

    // MARK: - One client key per signer

    @Test("pairing with a different signer uses a different client key")
    func eachSignerSeesItsOwnClientKey() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        let firstClientPubkey = try #require(await harness.signer.activeSessions().first?.clientPubkey)

        // A second signer, same app, same Keychain.
        let otherSigner = ScriptedSigner(bus: harness.bus, keyPair: try KeyPair.generate())
        try await otherSigner.start()
        let manager = harness.manager
        let pairing = Task {
            try await manager.connect(bunkerURI: "bunker://\(otherSigner.keyPair.publicKey)?relay=wss://bus.test")
        }
        let connectRequest = try #require(try await otherSigner.nextRequest())
        #expect(connectRequest.clientPubkey != firstClientPubkey)
        pairing.cancel()
        _ = try? await pairing.value
    }

    @Test("a failed attempt to pair with another signer leaves the existing pairing usable")
    func failedPairingKeepsTheStoredKey() async throws {
        let harness = try await makeHarness()
        try await connect(harness)
        let clientPubkey = try #require(await harness.signer.activeSessions().first?.clientPubkey)

        // Nobody answers for this key, so the attempt times out.
        harness.manager.requestTimeouts.automatic = 0.3
        let absentSigner = try KeyPair.generate().publicKey
        await #expect(throws: NIP46.NIP46Error.self) {
            try await harness.manager.connect(bunkerURI: "bunker://\(absentSigner)?relay=wss://bus.test")
        }

        // The next launch still finds the first pairing, key and all.
        let relaunched = RemoteSignerManager(relayPool: harness.bus, keychain: harness.storage)
        try await relaunched.reconnect()
        #expect(relaunched.connectionState == .connected)
        #expect(try await relaunched.ping())
        #expect(await harness.signer.activeSessions().map(\.clientPubkey) == [clientPubkey])
    }
}
