//
//  NIP46BunkerSignerTests.swift
//  NostrKitTests
//
//  Protocol-level tests of the NIP-46 signer ("bunker") side. A hand-rolled
//  client drives the signer over an in-memory relay bus with real NIP-44/04
//  crypto — no sockets, no mocked cryptography.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("NIP-46 BunkerSigner")
struct NIP46BunkerSignerTests {

    // MARK: - Harness

    struct Harness {
        let bus: NIP46RelayBus
        let signer: BunkerSigner
        let signerKeyPair: KeyPair
        let userKeyPair: KeyPair
        let client: TestNIP46Client

        var signerPubkey: String { signerKeyPair.publicKey }
        var userPubkey: String { userKeyPair.publicKey }
    }

    /// Builds a started signer + client on a shared bus. `sameKey` collapses
    /// signer/user identities (the common production setup); the default
    /// keeps them distinct so tests catch key-role mixups.
    func makeHarness(
        configuration: BunkerConfiguration? = nil,
        sameKey: Bool = false
    ) async throws -> Harness {
        let bus = NIP46RelayBus()
        let signerKeyPair = try KeyPair.generate()
        let userKeyPair = sameKey ? signerKeyPair : (try KeyPair.generate())

        let signer = BunkerSigner(
            configuration: configuration ?? BunkerConfiguration(relays: ["wss://bus.test"]),
            signerKeys: KeyPairKeyProvider(keyPair: signerKeyPair),
            userKeys: KeyPairKeyProvider(keyPair: userKeyPair),
            sessionStore: nil,
            relayPool: bus
        )
        try await signer.start()

        // The consume loop subscribes asynchronously; wait until it's live so
        // nothing a test sends can race past it.
        #expect(await eventually { await bus.subscriptionCount >= 1 })

        let client = try TestNIP46Client(bus: bus, signerPubkey: signerKeyPair.publicKey)
        return Harness(bus: bus, signer: signer, signerKeyPair: signerKeyPair, userKeyPair: userKeyPair, client: client)
    }

    /// Extracts the secret from a bunker:// URI.
    private func secret(fromBunkerURI uri: String) throws -> String {
        let parsed = try #require(NIP46.BunkerURI(from: uri))
        return try #require(parsed.secret)
    }

    /// Connects the harness client using a freshly issued bunker URI secret.
    @discardableResult
    private func connectClient(_ harness: Harness) async throws -> NIP46.Response {
        let uri = try await harness.signer.makeBunkerURI()
        let secret = try secret(fromBunkerURI: uri)
        let response = try await harness.client.request(
            NIP46.connectRequest(signerPubkey: harness.signerPubkey, secret: secret)
        )
        return try #require(response)
    }

    // MARK: - Bunker URI + connect secrets

    @Test("makeBunkerURI produces a parseable URI with relays and secret")
    func bunkerURIRoundTrip() async throws {
        let harness = try await makeHarness()
        let uri = try await harness.signer.makeBunkerURI()

        let parsed = try #require(NIP46.BunkerURI(from: uri))
        #expect(parsed.signerPubkey == harness.signerPubkey)
        #expect(parsed.relays == ["wss://bus.test"])
        #expect(parsed.secret?.isEmpty == false)
    }

    @Test("connect with a valid secret is acked and creates a session")
    func connectWithValidSecret() async throws {
        let harness = try await makeHarness()
        let response = try await connectClient(harness)

        #expect(response.result == "ack")
        #expect(response.error == nil)

        let sessions = await harness.signer.activeSessions()
        #expect(sessions.count == 1)
        #expect(sessions.first?.clientPubkey == harness.client.keyPair.publicKey)
        // Requested permissions are recorded but never self-granted.
        #expect(sessions.first?.grantedPermissions.isEmpty == true)
    }

    @Test("a connect secret is single-use: reuse is ignored entirely")
    func connectSecretSingleUse() async throws {
        let harness = try await makeHarness()
        let uri = try await harness.signer.makeBunkerURI()
        let secret = try secret(fromBunkerURI: uri)

        let first = try await harness.client.request(
            NIP46.connectRequest(signerPubkey: harness.signerPubkey, secret: secret)
        )
        #expect(first?.result == "ack")

        // A different client replaying the consumed secret gets NO response
        // (spec: ignore attempts with an old secret) and no session.
        let attacker = try TestNIP46Client(bus: harness.bus, signerPubkey: harness.signerPubkey)
        let replay = try await attacker.request(
            NIP46.connectRequest(signerPubkey: harness.signerPubkey, secret: secret),
            timeout: 0.75
        )
        #expect(replay == nil)
        #expect(await harness.signer.activeSessions().count == 1)
    }

    @Test("a known client re-sending its consumed secret is acked as a reconnect")
    func knownClientReconnectsWithConsumedSecret() async throws {
        let harness = try await makeHarness()
        let uri = try await harness.signer.makeBunkerURI()
        let secret = try secret(fromBunkerURI: uri)

        let first = try await harness.client.request(
            NIP46.connectRequest(signerPubkey: harness.signerPubkey, secret: secret)
        )
        #expect(first?.result == "ack")

        // nostr-tools and rust-nostr clients send `connect` with the stored
        // bunker secret on every launch. Same client, same secret: a reconnect,
        // not a replay — it must be answered or the pairing is stranded.
        let again = try await harness.client.request(
            NIP46.connectRequest(signerPubkey: harness.signerPubkey, secret: secret)
        )
        #expect(again?.result == "ack")
        #expect(again?.error == nil)
        #expect(await harness.signer.activeSessions().count == 1)
    }

    @Test("connect without a secret from an unknown client is unauthorized")
    func connectUnknownClientRejected() async throws {
        let harness = try await makeHarness()
        let response = try await harness.client.request(
            NIP46.connectRequest(signerPubkey: harness.signerPubkey)
        )
        #expect(response?.error == "unauthorized")
        #expect(await harness.signer.activeSessions().isEmpty)
    }

    @Test("a known client may reconnect without a secret under the default policy")
    func knownClientReconnects() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        let reconnect = try await harness.client.request(
            NIP46.connectRequest(signerPubkey: harness.signerPubkey)
        )
        #expect(reconnect?.result == "ack")
        #expect(await harness.signer.activeSessions().count == 1)
    }

    @Test("secretOnly policy refuses even known clients without a secret")
    func secretOnlyPolicy() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], connectPolicy: .secretOnly)
        )
        try await connectClient(harness)

        let reconnect = try await harness.client.request(
            NIP46.connectRequest(signerPubkey: harness.signerPubkey)
        )
        #expect(reconnect?.error == "unauthorized")
    }

    // MARK: - Auto-answered methods

    @Test("ping is answered with pong")
    func ping() async throws {
        let harness = try await makeHarness()
        let response = try await harness.client.request(NIP46.pingRequest())
        #expect(response?.result == "pong")
    }

    @Test("get_public_key requires a session and returns the USER pubkey, not the signer's")
    func getPublicKey() async throws {
        let harness = try await makeHarness()

        let before = try await harness.client.request(NIP46.getPublicKeyRequest())
        #expect(before?.error == "unauthorized")

        try await connectClient(harness)
        let after = try await harness.client.request(NIP46.getPublicKeyRequest())
        #expect(after?.result == harness.userPubkey)
        #expect(after?.result != harness.signerPubkey)
    }

    @Test("unknown methods get an error response")
    func unknownMethod() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        let response = try await harness.client.request(
            NIP46.Request(methodString: "create_account", params: [])
        )
        #expect(response?.error?.contains("unsupported method") == true)
    }

    // MARK: - sign_event

    @Test("sign_event with a granted permission auto-approves and returns a verifiable event")
    func signEventAutoApproved() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)
        await harness.signer.setGrantedPermissions(["sign_event:1"], forClient: harness.client.keyPair.publicKey)

        let unsigned = NIP46.UnsignedEvent(kind: 1, content: "Hello from the bunker", tags: [["t", "test"]])
        let response = try await harness.client.request(try NIP46.signEventRequest(event: unsigned))

        let json = try #require(response?.result)
        let signed = try JSONDecoder().decode(NostrEvent.self, from: Data(json.utf8))

        #expect(signed.pubkey == harness.userPubkey)
        #expect(signed.kind == 1)
        #expect(signed.content == "Hello from the bunker")
        #expect(signed.tags == [["t", "test"]])
        #expect(try CoreNostr.verifyEvent(signed))
    }

    @Test("kind-scoped permission does not cover other kinds")
    func kindScopedPermission() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], approvalTimeout: 0.5)
        )
        try await connectClient(harness)
        await harness.signer.setGrantedPermissions(["sign_event:1"], forClient: harness.client.keyPair.publicKey)

        // Kind 30023 isn't covered → lands in approval, times out → error.
        let unsigned = NIP46.UnsignedEvent(kind: 30023, content: "article", tags: [])
        let response = try await harness.client.request(try NIP46.signEventRequest(event: unsigned))
        #expect(response?.error == "request timed out")
    }

    @Test("sign_event without permission surfaces an approval request; approve completes it")
    func signEventApprovalFlow() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        let events = harness.signer.events
        let unsigned = NIP46.UnsignedEvent(kind: 1, content: "needs approval", tags: [])

        async let responseTask = harness.client.request(try NIP46.signEventRequest(event: unsigned))

        let event = await firstBunkerEvent(from: events) {
            if case .approvalRequired = $0 { return true }
            return false
        }
        guard case .approvalRequired(let approval) = try #require(event) else {
            Issue.record("Expected approvalRequired")
            return
        }

        #expect(approval.method == .signEvent)
        #expect(approval.unsignedEvent?.kind == 1)
        #expect(approval.unsignedEvent?.content == "needs approval")

        try await harness.signer.approve(requestID: approval.id)

        let response = try await responseTask
        let json = try #require(response?.result)
        let signed = try JSONDecoder().decode(NostrEvent.self, from: Data(json.utf8))
        #expect(try CoreNostr.verifyEvent(signed))
    }

    @Test("deny sends the client a rejection error")
    func denyRequest() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        let events = harness.signer.events
        let unsigned = NIP46.UnsignedEvent(kind: 1, content: "to be denied", tags: [])
        async let responseTask = harness.client.request(try NIP46.signEventRequest(event: unsigned))

        let event = await firstBunkerEvent(from: events) {
            if case .approvalRequired = $0 { return true }
            return false
        }
        guard case .approvalRequired(let approval) = try #require(event) else {
            Issue.record("Expected approvalRequired")
            return
        }

        await harness.signer.deny(requestID: approval.id)
        let response = try await responseTask
        #expect(response?.error == "user rejected the request")

        // The id is spent: approving after deny throws unknownRequest.
        await #expect(throws: BunkerSignerError.unknownRequest(approval.id)) {
            try await harness.signer.approve(requestID: approval.id)
        }
    }

    @Test("unanswered approvals time out with an error response")
    func approvalTimeout() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], approvalTimeout: 0.4)
        )
        try await connectClient(harness)

        let unsigned = NIP46.UnsignedEvent(kind: 1, content: "nobody home", tags: [])
        let response = try await harness.client.request(try NIP46.signEventRequest(event: unsigned))
        #expect(response?.error == "request timed out")
    }

    @Test("malformed sign_event params are rejected, not defaulted")
    func strictSignEventDecoding() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        // Missing `kind` — a lenient signer would default it and sign
        // something the user never saw.
        let request = NIP46.Request(
            method: .signEvent,
            params: [#"{"content":"sneaky","tags":[],"created_at":1700000000}"#]
        )
        let response = try await harness.client.request(request)
        #expect(response?.error?.contains("invalid sign_event params") == true)
    }

    @Test("operations without a session are unauthorized")
    func operationWithoutSession() async throws {
        let harness = try await makeHarness()
        let unsigned = NIP46.UnsignedEvent(kind: 1, content: "no session", tags: [])
        let response = try await harness.client.request(try NIP46.signEventRequest(event: unsigned))
        #expect(response?.error == "unauthorized")
    }

    // MARK: - Encryption operations

    @Test("nip44_encrypt result decrypts with the user key at the third party")
    func nip44EncryptRoundTrip() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)
        await harness.signer.setGrantedPermissions(
            ["nip44_encrypt", "nip44_decrypt"],
            forClient: harness.client.keyPair.publicKey
        )

        let thirdParty = try KeyPair.generate()
        let encryptResponse = try await harness.client.request(
            NIP46.nip44EncryptRequest(thirdPartyPubkey: thirdParty.publicKey, plaintext: "secret payload")
        )
        let ciphertext = try #require(encryptResponse?.result)

        // The third party can read it — proving it was encrypted user→peer.
        let decrypted = try thirdParty.decryptNIP44(payload: ciphertext, from: harness.userPubkey)
        #expect(decrypted == "secret payload")

        // And the signer decrypts the third party's reply.
        let reply = try thirdParty.encryptNIP44(message: "reply payload", to: harness.userPubkey)
        let decryptResponse = try await harness.client.request(
            NIP46.nip44DecryptRequest(thirdPartyPubkey: thirdParty.publicKey, ciphertext: reply)
        )
        #expect(decryptResponse?.result == "reply payload")
    }

    @Test("invalid third-party pubkey params are rejected")
    func invalidEncryptionParams() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        let response = try await harness.client.request(
            NIP46.nip44EncryptRequest(thirdPartyPubkey: "not-a-pubkey", plaintext: "x")
        )
        #expect(response?.error?.contains("invalid params") == true)
    }

    // MARK: - Legacy NIP-04

    @Test("a NIP-04 request gets a NIP-04 response the legacy client can decrypt")
    func nip04SchemeMatching() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        let ping = NIP46.Request(method: .ping)
        let envelope = try harness.client.makeNIP04RequestEvent(ping)
        let response = try await harness.client.send(rawEvent: envelope, awaitingResponseTo: ping.id)

        #expect(response?.result == "pong")

        // The envelope on the wire must be NIP-04 (the harness decrypts both
        // schemes, so verify the raw ciphertext shape too).
        let published = await harness.bus.published
        let responseEvent = try #require(published.last(where: { event in
            event.tags.contains(["p", harness.client.keyPair.publicKey])
        }))
        #expect(responseEvent.content.contains("?iv="))
    }

    @Test("NIP-04 requests are dropped when legacy support is disabled")
    func nip04Disabled() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], allowNIP04Requests: false)
        )
        try await connectClient(harness)

        let ping = NIP46.Request(method: .ping)
        let envelope = try harness.client.makeNIP04RequestEvent(ping)
        let response = try await harness.client.send(rawEvent: envelope, awaitingResponseTo: ping.id, timeout: 0.75)
        #expect(response == nil)
    }

    // MARK: - Validation pipeline

    @Test("duplicate deliveries produce exactly one response")
    func duplicateDelivery() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        let publishedBefore = await harness.bus.published.count

        let ping = NIP46.pingRequest()
        let envelope = try NIP46.createRequestEvent(
            request: ping,
            signerPubkey: harness.signerPubkey,
            clientKeyPair: harness.client.keyPair
        )

        await harness.client.send(rawEvent: envelope)
        await harness.client.send(rawEvent: envelope)
        await harness.client.send(rawEvent: envelope)

        #expect(await eventually { await harness.bus.published.count == publishedBefore + 1 })
        // Give any (wrong) extra responses a moment to appear.
        try await Task.sleep(for: .milliseconds(300))
        #expect(await harness.bus.published.count == publishedBefore + 1)
    }

    @Test("independent clients may reuse the same request id")
    func requestIDsAreScopedPerClient() async throws {
        let harness = try await makeHarness()
        let other = try TestNIP46Client(bus: harness.bus, signerPubkey: harness.signerPubkey)

        // Short, colliding ids are common in the wild (`Math.random().toString(36)`).
        let first = try await harness.client.request(NIP46.Request(id: "1", method: .ping))
        let second = try await other.request(NIP46.Request(id: "1", method: .ping))

        #expect(first?.result == "pong")
        #expect(second?.result == "pong")

        // The same client replaying its own id is still suppressed.
        let replay = try await harness.client.request(NIP46.Request(id: "1", method: .ping), timeout: 0.75)
        #expect(replay == nil)
    }

    @Test("stale events are dropped")
    func staleEventDropped() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        let ping = NIP46.Request(method: .ping)
        let data = try JSONEncoder().encode(ping)
        let json = try #require(String(data: data, encoding: .utf8))
        let ciphertext = try harness.client.keyPair.encryptNIP44(message: json, to: harness.signerPubkey)
        let old = NostrEvent(
            pubkey: harness.client.keyPair.publicKey,
            createdAt: Date().addingTimeInterval(-3600),
            kind: EventKind.remoteSigningRequest.rawValue,
            tags: [["p", harness.signerPubkey]],
            content: ciphertext
        )
        let signed = try harness.client.keyPair.signEvent(old)

        let response = try await harness.client.send(rawEvent: signed, awaitingResponseTo: ping.id, timeout: 0.75)
        #expect(response == nil)
    }

    @Test("forged envelopes (bad signature) are dropped")
    func forgedEnvelopeDropped() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        let ping = NIP46.Request(method: .ping)
        let valid = try NIP46.createRequestEvent(
            request: ping,
            signerPubkey: harness.signerPubkey,
            clientKeyPair: harness.client.keyPair
        )
        let forged = try NostrEvent(
            id: valid.id,
            pubkey: valid.pubkey,
            createdAt: valid.createdAt,
            kind: valid.kind,
            tags: valid.tags,
            content: valid.content,
            sig: String(repeating: "0", count: 128)
        )

        let response = try await harness.client.send(rawEvent: forged, awaitingResponseTo: ping.id, timeout: 0.75)
        #expect(response == nil)
    }

    // MARK: - nostrconnect flow

    @Test("connect(toClient:) answers with the URI secret and grants the requested permissions")
    func nostrconnectFlow() async throws {
        let harness = try await makeHarness()

        let clientKeyPair = try KeyPair.generate()
        let uri = NIP46.NostrConnectURI(
            clientPubkey: clientKeyPair.publicKey,
            relays: ["wss://bus.test"],
            secret: "s3cr3t-string",
            permissions: "sign_event:1,nip44_encrypt",
            name: "TestClient"
        )

        let subscription = try await harness.bus.walletSubscribe(
            filters: [Filter(kinds: [EventKind.remoteSigningRequest.rawValue], p: [clientKeyPair.publicKey])],
            id: nil
        )

        let session = try await harness.signer.connect(toClient: uri.toString())
        #expect(session.name == "TestClient")
        #expect(Set(session.grantedPermissions) == Set(["sign_event:1", "nip44_encrypt"]))

        // The client receives a connect response echoing the secret.
        let response: NIP46.Response? = await withTaskGroup(of: NIP46.Response?.self) { group in
            group.addTask {
                for await event in subscription.events {
                    if let parsed = try? NIP46.parseResponseEvent(
                        event: event,
                        clientSecret: clientKeyPair.privateKey,
                        signerPubkey: harness.signerPubkey
                    ) {
                        return parsed
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        #expect(response?.result == "s3cr3t-string")

        // The granted permission is live: sign_event:1 auto-approves.
        let client = TestNIP46Client(existing: clientKeyPair, bus: harness.bus, signerPubkey: harness.signerPubkey)
        let unsigned = NIP46.UnsignedEvent(kind: 1, content: "post-nostrconnect", tags: [])
        let signResponse = try await client.request(try NIP46.signEventRequest(event: unsigned))
        #expect(signResponse?.result != nil)
    }

    @Test("a client linked without being granted anything is asked about, and what it wanted is kept")
    func nostrconnectWithoutGranting() async throws {
        let harness = try await makeHarness()
        let clientKeyPair = try KeyPair.generate()
        let uri = NIP46.NostrConnectURI(
            clientPubkey: clientKeyPair.publicKey,
            relays: ["wss://bus.test"],
            secret: "s3cr3t",
            permissions: "sign_event:1,nip44_encrypt"
        )

        let session = try await harness.signer.connect(toClient: uri.toString(), grantingRequestedPermissions: false)
        #expect(session.grantedPermissions.isEmpty)
        #expect(session.requestedPermissions == ["sign_event:1", "nip44_encrypt"])

        // Nothing is signed unasked.
        let client = TestNIP46Client(existing: clientKeyPair, bus: harness.bus, signerPubkey: harness.signerPubkey)
        let request = try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: 1, content: "ask first", tags: []))
        #expect(try await client.request(request, timeout: 0.75) == nil)
        #expect(await harness.signer.pendingApprovalRequests().count == 1)

        // Granted later, from what was kept.
        await harness.signer.setGrantedPermissions(session.requestedPermissions, forClient: session.clientPubkey)
        let next = try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: 1, content: "no need to ask", tags: []))
        #expect(try await client.request(next)?.result != nil)
    }

    @Test("linking a client again without granting takes back what it had been granted")
    func nostrconnectWithoutGrantingTakesBack() async throws {
        let harness = try await makeHarness()
        let clientPubkey = try KeyPair.generate().publicKey
        let first = NIP46.NostrConnectURI(clientPubkey: clientPubkey, relays: ["wss://bus.test"], secret: "one", permissions: "sign_event:1")
        try await harness.signer.connect(toClient: first.toString())

        let second = NIP46.NostrConnectURI(clientPubkey: clientPubkey, relays: ["wss://bus.test"], secret: "two", permissions: "nip44_encrypt")
        try await harness.signer.connect(toClient: second.toString(), grantingRequestedPermissions: false)

        let session = try #require(await harness.signer.activeSessions().first)
        #expect(session.grantedPermissions.isEmpty)
        #expect(session.requestedPermissions == ["nip44_encrypt"])
    }

    @Test("connect(toClient:) rejects malformed URIs")
    func nostrconnectRejectsMalformed() async throws {
        let harness = try await makeHarness()
        await #expect(throws: BunkerSignerError.invalidNostrConnectURI) {
            try await harness.signer.connect(toClient: "nostrconnect://not-a-valid-uri")
        }
    }

    // MARK: - Response publish failure

    @Test("publish failure is surfaced as responsePublishFailed")
    func publishFailureSurfaced() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], responsePublishAttempts: 1)
        )
        try await connectClient(harness)

        let events = harness.signer.events
        await harness.bus.setPublishShouldFail(true)

        try await harness.client.send(NIP46.pingRequest())

        let event = await firstBunkerEvent(from: events) {
            if case .responsePublishFailed = $0 { return true }
            return false
        }
        #expect(event != nil)
    }

    // MARK: - Session persistence

    @Test("sessions round-trip through the store and survive a restart")
    func sessionPersistence() async throws {
        let bus = NIP46RelayBus()
        let signerKeyPair = try KeyPair.generate()
        let store = InMemoryBunkerSessionStore()
        let configuration = BunkerConfiguration(relays: ["wss://bus.test"])
        let provider = KeyPairKeyProvider(keyPair: signerKeyPair)

        let first = BunkerSigner(
            configuration: configuration,
            signerKeys: provider,
            sessionStore: store,
            relayPool: bus
        )
        try await first.start()
        #expect(await eventually { await bus.subscriptionCount >= 1 })

        let client = try TestNIP46Client(bus: bus, signerPubkey: signerKeyPair.publicKey)
        let uri = try await first.makeBunkerURI()
        let parsedSecret = try #require(NIP46.BunkerURI(from: uri)?.secret)
        _ = try await client.request(NIP46.connectRequest(signerPubkey: signerKeyPair.publicKey, secret: parsedSecret))
        await first.stop()

        let second = BunkerSigner(
            configuration: configuration,
            signerKeys: provider,
            sessionStore: store,
            relayPool: bus
        )
        try await second.start()
        #expect(await eventually { await bus.subscriptionCount >= 1 })

        // The reconnecting known client is recognized without a secret.
        let reconnect = try await client.request(NIP46.connectRequest(signerPubkey: signerKeyPair.publicKey))
        #expect(reconnect?.result == "ack")
        await second.stop()
    }

    @Test("a nostrconnect client's relays are kept with its session and listened on after a restart")
    func nostrconnectRelaysSurviveRestart() async throws {
        let signerKeyPair = try KeyPair.generate()
        let store = InMemoryBunkerSessionStore()
        let configuration = BunkerConfiguration(relays: ["wss://bus.test"])
        let provider = KeyPairKeyProvider(keyPair: signerKeyPair)

        let firstBus = NIP46RelayBus()
        let first = BunkerSigner(configuration: configuration, signerKeys: provider, sessionStore: store, relayPool: firstBus)
        try await first.start()

        let uri = NIP46.NostrConnectURI(
            clientPubkey: try KeyPair.generate().publicKey,
            relays: ["wss://client-relay.test", "wss://client-relay-2.test", "wss://client-relay.test"],
            secret: "s3cr3t"
        )
        let session = try await first.connect(toClient: uri.toString())
        #expect(session.relays == ["wss://client-relay.test", "wss://client-relay-2.test"])
        await first.stop()

        // The client publishes its requests where its URI said it listens,
        // and nowhere else. A signer that comes back up listening only on its
        // own relays never hears from it again.
        let secondBus = NIP46RelayBus()
        let second = BunkerSigner(configuration: configuration, signerKeys: provider, sessionStore: store, relayPool: secondBus)
        try await second.start()

        #expect(await secondBus.relayURLs == ["wss://bus.test", "wss://client-relay.test", "wss://client-relay-2.test"])
        #expect(await second.activeSessions().first?.relays == ["wss://client-relay.test", "wss://client-relay-2.test"])
        await second.stop()
    }

    @Test("a session stored before sessions recorded their relays still loads")
    func sessionDecodingWithoutRelays() throws {
        let stored = Data("""
        {
            "clientPubkey": "83f3b2ae6aa368e8275397b9c26cf550101d63ebaab900d19dd4a4429f5ad8f5",
            "grantedPermissions": ["sign_event:1"],
            "requestedPermissions": [],
            "connectedAt": 0,
            "lastActivityAt": 0,
            "preferredScheme": "nip44"
        }
        """.utf8)

        let session = try JSONDecoder().decode(BunkerClientSession.self, from: stored)
        #expect(session.relays.isEmpty)
        #expect(session.grantedPermissions == ["sign_event:1"])

        var withRelays = session
        withRelays.relays = ["wss://client-relay.test"]
        let roundTripped = try JSONDecoder().decode(BunkerClientSession.self, from: JSONEncoder().encode(withRelays))
        #expect(roundTripped == withRelays)
    }

    // MARK: - Approvals across clients

    @Test("two clients using the same request id get separate approvals, each deciding its own request")
    func approvalsAreNotKeyedByTheClientsRequestID() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)
        let other = try TestNIP46Client(bus: harness.bus, signerPubkey: harness.signerPubkey)
        try await connect(other, to: harness)

        let events = harness.signer.events
        let recorder = StreamRecorder<BunkerSignerEvent>()
        let recording = Task { await recorder.record(events) }
        defer { recording.cancel() }

        // Short ids from a counter are common, so this collision is not exotic.
        let fromFirst = NIP46.Request(
            id: "1",
            method: .signEvent,
            params: [try NIP46.UnsignedEvent(kind: 1, content: "from the first client", tags: []).toJSON()]
        )
        let fromSecond = NIP46.Request(
            id: "1",
            method: .signEvent,
            params: [try NIP46.UnsignedEvent(kind: 0, content: "from the second client", tags: []).toJSON()]
        )

        async let firstResponse = harness.client.request(fromFirst)
        #expect(await eventually { await recorder.elements.approvalRequests.count == 1 })
        async let secondResponse = other.request(fromSecond)
        #expect(await eventually { await recorder.elements.approvalRequests.count == 2 })

        let approvals = await recorder.elements.approvalRequests
        #expect(approvals.map(\.clientRequestID) == ["1", "1"])
        #expect(Set(approvals.map(\.id)).count == 2)

        let firstApproval = try #require(approvals.first { $0.clientPubkey == harness.client.keyPair.publicKey })
        let secondApproval = try #require(approvals.first { $0.clientPubkey == other.keyPair.publicKey })
        #expect(firstApproval.unsignedEvent?.content == "from the first client")
        #expect(await harness.signer.pendingApprovalRequests().map(\.id) == [firstApproval.id, secondApproval.id])

        // Approving the prompt the user was shown signs what that prompt showed…
        try await harness.signer.approve(requestID: firstApproval.id)
        let signedJSON = try #require(try await firstResponse?.result)
        let signed = try JSONDecoder().decode(NostrEvent.self, from: Data(signedJSON.utf8))
        #expect(signed.kind == 1)
        #expect(signed.content == "from the first client")
        #expect(await eventually {
            await recorder.elements.contains { event in
                if case .requestCompleted(firstApproval.id, harness.client.keyPair.publicKey, .signEvent) = event { true } else { false }
            }
        })

        // …and leaves the other client's request waiting for its own decision.
        #expect(await harness.signer.pendingApprovalRequests().map(\.id) == [secondApproval.id])
        await harness.signer.deny(requestID: secondApproval.id)
        #expect(try await secondResponse?.error == "user rejected the request")
        #expect(await harness.signer.pendingApprovalRequests().isEmpty)
    }

    // MARK: - Event streams

    @Test("events raised before anyone is listening reach the first consumer")
    func eventsRaisedBeforeTheFirstConsumer() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        let event = await firstBunkerEvent(from: harness.signer.events, timeout: 2) {
            if case .clientConnected = $0 { true } else { false }
        }
        #expect(event != nil)
    }

    @Test("a consumer going away does not end the events for the next one")
    func eventsOutliveACancelledConsumer() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        // The first consumer reads for a while, then its task is cancelled —
        // a screen torn down, say.
        let firstConsumer = Task { [events = harness.signer.events] in
            for await _ in events {}
        }
        firstConsumer.cancel()
        await firstConsumer.value

        // What happens afterwards still has to reach whoever reads next.
        async let response = harness.client.request(
            try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: 1, content: "after the first consumer", tags: []))
        )
        let event = await firstBunkerEvent(from: harness.signer.events) {
            if case .approvalRequired = $0 { true } else { false }
        }
        guard case .approvalRequired(let approval) = try #require(event) else {
            Issue.record("Expected approvalRequired")
            return
        }

        try await harness.signer.approve(requestID: approval.id)
        #expect(try await response?.result != nil)
    }

    @Test("every consumer receives every event")
    func eventsReachEveryConsumer() async throws {
        let harness = try await makeHarness()

        let recorders = [StreamRecorder<BunkerSignerEvent>(), StreamRecorder<BunkerSignerEvent>()]
        let recordings = recorders.map { recorder in
            Task { [events = harness.signer.events] in await recorder.record(events) }
        }
        defer { recordings.forEach { $0.cancel() } }

        try await connectClient(harness)

        for recorder in recorders {
            #expect(await eventually {
                await recorder.elements.contains { if case .clientConnected = $0 { true } else { false } }
            })
        }
    }

    @Test("a prompt whose consumer went away can still be found and answered")
    func pendingApprovalsCanBeRecovered() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        async let response = harness.client.request(
            try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: 1, content: "still waiting", tags: []))
        )

        // The prompt is delivered to a consumer that then stops reading.
        let delivered = await firstBunkerEvent(from: harness.signer.events) {
            if case .approvalRequired = $0 { true } else { false }
        }
        #expect(delivered != nil)

        // A new consumer is not told again, but it can ask.
        let pending = await harness.signer.pendingApprovalRequests()
        let approval = try #require(pending.first)
        #expect(pending.count == 1)
        #expect(approval.unsignedEvent?.content == "still waiting")

        try await harness.signer.approve(requestID: approval.id)
        #expect(try await response?.result != nil)
    }

    // MARK: - Startup and slow relays

    @Test("the signer answers on its connected relays while another is still being dialed")
    func listensBeforeEveryRelayHasConnected() async throws {
        let bus = NIP46RelayBus()
        let signerKeyPair = try KeyPair.generate()
        let signer = BunkerSigner(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"]),
            signerKeys: KeyPairKeyProvider(keyPair: signerKeyPair),
            relayPool: bus
        )

        // `connectAll()` returns only once every dial has resolved, and a
        // relay that is down takes its whole timeout to do that. Another is
        // up in the meantime.
        await bus.holdConnections(oneRelayUp: true)
        let starting = Task { try await signer.start() }

        #expect(await eventually { await bus.subscriptionCount == 1 })
        let client = try TestNIP46Client(bus: bus, signerPubkey: signerKeyPair.publicKey)
        let pong = try await client.request(NIP46.pingRequest(), timeout: 2)
        #expect(pong?.result == "pong")

        await bus.releaseConnections()
        try await starting.value
        await signer.stop()
    }

    @Test("starting twice at once starts one listener")
    func concurrentStartsShareOneListener() async throws {
        let bus = NIP46RelayBus()
        let signer = BunkerSigner(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"]),
            signerKeys: KeyPairKeyProvider(keyPair: try KeyPair.generate()),
            relayPool: bus
        )

        async let first: Void = signer.start()
        async let second: Void = signer.start()
        _ = try await (first, second)

        #expect(await eventually { await bus.subscribeCallCount >= 1 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(await bus.subscribeCallCount == 1)
        await signer.stop()
    }

    @Test("a response that is slow to publish does not hold up the next client")
    func slowPublishDoesNotBlockOtherClients() async throws {
        let harness = try await makeHarness()
        let other = try TestNIP46Client(bus: harness.bus, signerPubkey: harness.signerPubkey)

        // The relay sits on the answer to the first client's request…
        await harness.bus.holdPublishes(taggedTo: harness.client.keyPair.publicKey)
        try await harness.client.send(NIP46.pingRequest())
        #expect(await eventually { await harness.bus.heldPublishCount == 1 })

        // …and the second client is answered anyway.
        let pong = try await other.request(NIP46.pingRequest(), timeout: 2)
        #expect(pong?.result == "pong")

        await harness.bus.releasePublishes()
    }

    // MARK: - Sessions: relays, logout, what clients say about themselves

    @Test("switch_relays is answered with the signer's own relays, for clients with a session")
    func switchRelays() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test", "wss://second.test"])
        )

        let stranger = try await harness.client.request(NIP46.switchRelaysRequest())
        #expect(stranger?.error == "unauthorized")

        try await connectClient(harness)
        let response = try await harness.client.request(NIP46.switchRelaysRequest())
        #expect(response?.error == nil)
        #expect(NIP46.relays(fromSwitchRelaysResult: response?.result) == ["wss://bus.test", "wss://second.test"])
    }

    @Test("logout is acknowledged, ends the session, and withdraws what the client was waiting on")
    func logout() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        let events = harness.signer.events
        let recorder = StreamRecorder<BunkerSignerEvent>()
        let recording = Task { await recorder.record(events) }
        defer { recording.cancel() }

        // A request is still waiting for the user when the client logs out.
        try await harness.client.send(
            try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: 1, content: "never decided", tags: []))
        )
        #expect(await eventually { await harness.signer.pendingApprovalRequests().count == 1 })
        let abandoned = try #require(await harness.signer.pendingApprovalRequests().first)

        let response = try await harness.client.request(NIP46.logoutRequest())
        #expect(response?.result == "ack")

        #expect(await eventually { await harness.signer.activeSessions().isEmpty })
        #expect(await harness.signer.pendingApprovalRequests().isEmpty)
        #expect(await eventually {
            await recorder.elements.contains { event in
                if case .clientLoggedOut(let session) = event {
                    session.clientPubkey == harness.client.keyPair.publicKey
                } else {
                    false
                }
            }
        })
        // The prompt it left behind can no longer be approved.
        await #expect(throws: BunkerSignerError.unknownRequest(abandoned.id)) {
            try await harness.signer.approve(requestID: abandoned.id)
        }

        // And the client is a stranger again.
        let after = try await harness.client.request(NIP46.getPublicKeyRequest())
        #expect(after?.error == "unauthorized")
        let again = try await harness.client.request(NIP46.logoutRequest())
        #expect(again?.error == "unauthorized")
    }

    @Test("revoking a session refuses the requests that client still had waiting")
    func revokingWithdrawsPendingApprovals() async throws {
        let harness = try await makeHarness()
        try await connectClient(harness)

        async let response = harness.client.request(
            try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: 1, content: "revoked before decided", tags: []))
        )
        #expect(await eventually { await harness.signer.pendingApprovalRequests().count == 1 })

        await harness.signer.revokeSession(clientPubkey: harness.client.keyPair.publicKey)

        #expect(try await response?.error == "unauthorized")
        #expect(await harness.signer.pendingApprovalRequests().isEmpty)
    }

    @Test("connect takes the client's description of itself as a label for the session")
    func connectWithClientMetadata() async throws {
        let harness = try await makeHarness()
        let secret = try secret(fromBunkerURI: try await harness.signer.makeBunkerURI())

        let response = try await harness.client.request(NIP46.connectRequest(
            signerPubkey: harness.signerPubkey,
            secret: secret,
            metadata: NIP46.ClientMetadata(
                name: "  My Client  ",
                url: "https://client.example.com",
                image: "https://client.example.com/icon.png"
            )
        ))
        #expect(response?.result == "ack")

        let session = try #require(await harness.signer.activeSessions().first)
        #expect(session.name == "My Client")
        #expect(session.url == "https://client.example.com")
        #expect(session.image == "https://client.example.com/icon.png")
        // A label, and nothing more.
        #expect(session.grantedPermissions.isEmpty)
        #expect(session.requestedPermissions.isEmpty)

        // A reconnect that says nothing about the client keeps the label.
        let reconnect = try await harness.client.request(NIP46.connectRequest(signerPubkey: harness.signerPubkey))
        #expect(reconnect?.result == "ack")
        #expect(await harness.signer.activeSessions().first?.name == "My Client")
    }

    @Test("client metadata that is not fit to show is left out", arguments: [
        "not json",
        #"["My Client"]"#,
        #"{"name":""}"#,
        #"{"name":42}"#
    ])
    func connectWithUnusableClientMetadata(metadata: String) async throws {
        let harness = try await makeHarness()
        let secret = try secret(fromBunkerURI: try await harness.signer.makeBunkerURI())

        let response = try await harness.client.request(NIP46.Request(
            method: .connect,
            params: [harness.signerPubkey, secret, "", metadata]
        ))
        #expect(response?.result == "ack")
        #expect(await harness.signer.activeSessions().first?.name == nil)
    }

    @Test("an absurdly long client name is not shown")
    func connectWithOversizedClientName() async throws {
        let harness = try await makeHarness()
        let secret = try secret(fromBunkerURI: try await harness.signer.makeBunkerURI())

        _ = try await harness.client.request(NIP46.connectRequest(
            signerPubkey: harness.signerPubkey,
            secret: secret,
            metadata: NIP46.ClientMetadata(name: String(repeating: "A", count: 5_000), url: "https://client.example.com")
        ))

        let session = try #require(await harness.signer.activeSessions().first)
        #expect(session.name == nil)
        #expect(session.url == "https://client.example.com")
    }

    // MARK: - Limits

    @Test("a client can only have so many requests waiting for the user at once")
    func pendingApprovalsAreCappedPerClient() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], maxPendingApprovalsPerClient: 2)
        )
        try await connectClient(harness)

        for index in 1...2 {
            try await harness.client.send(
                try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: 1, content: "prompt \(index)", tags: []))
            )
        }
        #expect(await eventually { await harness.signer.pendingApprovalRequests().count == 2 })

        // The third is turned away at once instead of becoming a third prompt.
        let third = try await harness.client.request(
            try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: 1, content: "prompt 3", tags: []))
        )
        #expect(third?.error == "too many requests awaiting approval")
        #expect(await harness.signer.pendingApprovalRequests().count == 2)

        // Another client's requests are not held up by it.
        let other = try TestNIP46Client(bus: harness.bus, signerPubkey: harness.signerPubkey)
        try await connect(other, to: harness)
        try await other.send(
            try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: 1, content: "someone else", tags: []))
        )
        #expect(await eventually { await harness.signer.pendingApprovalRequests().count == 3 })
    }

    @Test("clients without a session are answered only up to a rate")
    func unknownClientsAreAnsweredSparingly() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], maxUnknownClientResponsesPerMinute: 2)
        )
        let stranger = try TestNIP46Client(bus: harness.bus, signerPubkey: harness.signerPubkey)

        #expect(try await stranger.request(NIP46.pingRequest())?.result == "pong")
        #expect(try await stranger.request(NIP46.getPublicKeyRequest())?.error == "unauthorized")
        // The allowance is spent; from here on a stranger learns nothing.
        #expect(try await stranger.request(NIP46.pingRequest(), timeout: 0.5) == nil)

        // A client that connects is no longer a stranger.
        try await connectClient(harness)
        for _ in 1...5 {
            #expect(try await harness.client.request(NIP46.pingRequest())?.result == "pong")
        }
    }

    // MARK: - Clients that cannot be reached

    @Test("connect(toClient:) fails, and leaves no session, when none of the client's relays can be reached")
    func nostrconnectWithUnreachableRelays() async throws {
        let harness = try await makeHarness()
        await harness.bus.makeUnreachable("wss://client-only.test")

        let uri = NIP46.NostrConnectURI(
            clientPubkey: try KeyPair.generate().publicKey,
            relays: ["wss://client-only.test"],
            secret: "s3cr3t"
        )

        await #expect(throws: BunkerSignerError.clientUnreachable) {
            try await harness.signer.connect(toClient: uri.toString())
        }
        #expect(await harness.signer.activeSessions().isEmpty)
    }

    @Test("connect(toClient:) fails, and leaves no session, when its answer cannot be delivered")
    func nostrconnectWithUndeliverableAnswer() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], responsePublishAttempts: 1)
        )
        await harness.bus.setPublishShouldFail(true)

        let uri = NIP46.NostrConnectURI(
            clientPubkey: try KeyPair.generate().publicKey,
            relays: ["wss://bus.test"],
            secret: "s3cr3t",
            permissions: "sign_event:1"
        )

        await #expect(throws: BunkerSignerError.publishFailed) {
            try await harness.signer.connect(toClient: uri.toString())
        }
        // No session for a client that never heard it was connected.
        #expect(await harness.signer.activeSessions().isEmpty)
    }

    @Test("a failed re-pairing leaves the session the client already had")
    func failedNostrconnectKeepsTheExistingSession() async throws {
        let harness = try await makeHarness(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], responsePublishAttempts: 1)
        )
        let clientPubkey = try KeyPair.generate().publicKey
        let first = NIP46.NostrConnectURI(clientPubkey: clientPubkey, relays: ["wss://bus.test"], secret: "one", permissions: "sign_event:1")
        try await harness.signer.connect(toClient: first.toString())

        await harness.bus.setPublishShouldFail(true)
        let second = NIP46.NostrConnectURI(clientPubkey: clientPubkey, relays: ["wss://bus.test"], secret: "two", permissions: "nip44_encrypt")
        await #expect(throws: BunkerSignerError.publishFailed) {
            try await harness.signer.connect(toClient: second.toString())
        }

        let session = try #require(await harness.signer.activeSessions().first)
        #expect(session.grantedPermissions == ["sign_event:1"])
    }

    @Test("a nostrconnect client's image is kept with its session")
    func nostrconnectImage() async throws {
        let harness = try await makeHarness()
        let uri = NIP46.NostrConnectURI(
            clientPubkey: try KeyPair.generate().publicKey,
            relays: ["wss://bus.test"],
            secret: "s3cr3t",
            name: "Pictured",
            image: "https://client.example.com/icon.png"
        )

        let session = try await harness.signer.connect(toClient: uri.toString())
        #expect(session.name == "Pictured")
        #expect(session.image == "https://client.example.com/icon.png")
    }

    // MARK: - Helpers

    /// Connects `client` to the harness signer with a freshly issued secret.
    private func connect(_ client: TestNIP46Client, to harness: Harness) async throws {
        let secret = try secret(fromBunkerURI: try await harness.signer.makeBunkerURI())
        let response = try await client.request(
            NIP46.connectRequest(signerPubkey: harness.signerPubkey, secret: secret)
        )
        #expect(response?.result == "ack")
    }
}

// MARK: - Event Broadcaster

@Suite("Event broadcaster")
struct EventBroadcasterTests {

    @Test("what is sent with no consumer is kept for the next one, oldest dropped first")
    func undeliveredEventsAreBounded() async {
        let broadcaster = EventBroadcaster<Int>(undeliveredLimit: 3)
        for value in 1...5 {
            broadcaster.send(value)
        }

        let recorder = StreamRecorder<Int>()
        let recording = Task { [stream = broadcaster.makeStream()] in await recorder.record(stream) }
        defer { recording.cancel() }

        broadcaster.send(6)
        #expect(await eventually { await recorder.elements == [3, 4, 5, 6] })
    }

    @Test("what one consumer was given is not given again to the next")
    func deliveredEventsAreNotReplayed() async {
        let broadcaster = EventBroadcaster<Int>()

        let first = StreamRecorder<Int>()
        let firstRecording = Task { [stream = broadcaster.makeStream()] in await first.record(stream) }
        broadcaster.send(1)
        #expect(await eventually { await first.elements == [1] })
        firstRecording.cancel()
        await firstRecording.value

        // Sent while nobody is listening, so kept.
        broadcaster.send(2)

        let second = StreamRecorder<Int>()
        let secondRecording = Task { [stream = broadcaster.makeStream()] in await second.record(stream) }
        defer { secondRecording.cancel() }
        broadcaster.send(3)
        #expect(await eventually { await second.elements == [2, 3] })
    }

    @Test("finishing ends every stream, including one made afterwards")
    func finishing() async {
        let broadcaster = EventBroadcaster<Int>()

        let recorder = StreamRecorder<Int>()
        let recording = Task { [stream = broadcaster.makeStream()] in await recorder.record(stream) }
        defer { recording.cancel() }

        broadcaster.send(1)
        broadcaster.finish()
        #expect(await eventually { await recorder.isFinished })
        #expect(await recorder.elements == [1])

        broadcaster.send(2)
        var late: [Int] = []
        for await value in broadcaster.makeStream() {
            late.append(value)
        }
        #expect(late.isEmpty)
    }
}

private extension Sequence where Element == BunkerSignerEvent {
    /// The approval prompts among these events, in order.
    var approvalRequests: [BunkerApprovalRequest] {
        compactMap { event in
            if case .approvalRequired(let request) = event { request } else { nil }
        }
    }
}
