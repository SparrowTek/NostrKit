//
//  NIP46LocalTransportTests.swift
//  NostrKitTests
//
//  Remote signing without relays: what `BunkerResponder` answers and what it leaves alone,
//  and how `RemoteSignerManager` uses a `NIP46LocalTransport` in front of its relays.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

/// A way to a signer that is whatever the test makes of it. Remembers what it was asked.
private actor StubTransport: NIP46LocalTransport {
    private let respond: @Sendable (NostrEvent) -> NostrEvent?
    private(set) var requests: [NostrEvent] = []

    init(_ respond: @escaping @Sendable (NostrEvent) -> NostrEvent?) {
        self.respond = respond
    }

    func answer(to request: NostrEvent) async -> NostrEvent? {
        requests.append(request)
        return respond(request)
    }
}

/// A way to a signer that takes its time, and then has nothing to say.
private actor SlowTransport: NIP46LocalTransport {
    private var asked: CheckedContinuation<Void, Never>?

    var isAsked: Bool { asked != nil }

    func answer(to request: NostrEvent) async -> NostrEvent? {
        await withCheckedContinuation { asked = $0 }
        return nil
    }

    func giveUp() {
        asked?.resume()
        asked = nil
    }
}

/// A client's side of one exchange with a responder.
private struct Client {
    let keyPair: KeyPair
    let signerPubkey: String

    init(signerPubkey: String) throws {
        self.keyPair = try KeyPair.generate()
        self.signerPubkey = signerPubkey
    }

    func session(granting permissions: [String] = []) -> BunkerClientSession {
        BunkerClientSession(clientPubkey: keyPair.publicKey, grantedPermissions: permissions)
    }

    func event(for request: NIP46.Request) throws -> NostrEvent {
        try NIP46.createRequestEvent(request: request, signerPubkey: signerPubkey, clientKeyPair: keyPair)
    }

    func response(in event: NostrEvent?) throws -> NIP46.Response {
        let event = try #require(event)
        #expect(event.pubkey == signerPubkey)
        #expect(event.kind == 24133)
        #expect(event.tags == [["p", keyPair.publicKey]])
        #expect(try KeyPair.verifyEvent(event))
        return try NIP46.parseResponseEvent(event: event, clientSecret: keyPair.privateKey, signerPubkey: signerPubkey)
    }
}

// MARK: - The signer's side

@Suite("BunkerResponder")
struct BunkerResponderTests {
    private let signerKeyPair: KeyPair
    private let userKeyPair: KeyPair
    private let client: Client

    init() throws {
        signerKeyPair = try KeyPair.generate()
        userKeyPair = try KeyPair.generate()
        client = try Client(signerPubkey: signerKeyPair.publicKey)
    }

    private func responder(granting permissions: [String]) -> BunkerResponder {
        BunkerResponder(
            signerKeyPair: signerKeyPair,
            userKeyPair: userKeyPair,
            sessions: [client.session(granting: permissions)]
        )
    }

    private func signRequest(kind: Int) throws -> NIP46.Request {
        try NIP46.signEventRequest(event: NIP46.UnsignedEvent(
            kind: kind, content: "hello", tags: [["t", "nostr"]], createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        ))
    }

    @Test("signs what is allowed, as the user and exactly as described")
    func signsWhatIsAllowed() throws {
        let request = try signRequest(kind: 1)
        let answer = responder(granting: ["sign_event:1"]).answer(to: try client.event(for: request))

        let response = try client.response(in: answer)
        #expect(response.id == request.id)
        #expect(response.error == nil)

        let signed = try JSONDecoder().decode(NostrEvent.self, from: Data(try #require(response.result).utf8))
        #expect(try KeyPair.verifyEvent(signed))
        #expect(signed.pubkey == userKeyPair.publicKey)
        #expect(signed.kind == 1)
        #expect(signed.content == "hello")
        #expect(signed.tags == [["t", "nostr"]])
        #expect(signed.createdAt == 1_700_000_000)
    }

    @Test("a kind that was not allowed gets no answer, and a permission without a kind covers them all")
    func permissionsAreByKind() throws {
        let event = try client.event(for: try signRequest(kind: 3))
        #expect(responder(granting: ["sign_event:1", "nip44_encrypt"]).answer(to: event) == nil)
        #expect(responder(granting: []).answer(to: event) == nil)
        #expect(responder(granting: ["sign_event:3"]).answer(to: event) != nil)
        #expect(responder(granting: ["sign_event"]).answer(to: event) != nil)
    }

    @Test("what cannot be undone, and what signers and clients speak with, is never signed unasked", arguments: [
        62, 24133
    ])
    func kindsThatAreNeverAllowed(kind: Int) throws {
        let event = try client.event(for: try signRequest(kind: kind))
        #expect(responder(granting: ["sign_event", "sign_event:\(kind)"]).answer(to: event) == nil)
    }

    @Test("encrypts and decrypts with the user's key, each only if allowed", arguments: [
        NIP46.Method.nip44Encrypt, .nip44Decrypt, .nip04Encrypt, .nip04Decrypt
    ])
    func encryption(method: NIP46.Method) throws {
        let friend = try KeyPair.generate()
        let user = userKeyPair.publicKey
        let payload = switch method {
        case .nip44Decrypt: try friend.encryptNIP44(message: "secret", to: user)
        case .nip04Decrypt: try friend.encrypt(message: "secret", to: user)
        default: "secret"
        }
        let request = NIP46.Request(method: method, params: [friend.publicKey, payload])
        let event = try client.event(for: request)

        let others = ["sign_event", "nip44_encrypt", "nip44_decrypt", "nip04_encrypt", "nip04_decrypt"]
            .filter { $0 != method.rawValue }
        #expect(responder(granting: others).answer(to: event) == nil)

        let response = try client.response(in: responder(granting: [method.rawValue]).answer(to: event))
        let result = try #require(response.result)
        let plaintext = switch method {
        case .nip44Encrypt: try friend.decryptNIP44(payload: result, from: user)
        case .nip04Encrypt: try friend.decrypt(message: result, from: user)
        default: result
        }
        #expect(plaintext == "secret")
    }

    @Test("says whose key it signs with, and that it is there, to a client that is paired")
    func identityAndPing() throws {
        let responder = responder(granting: [])
        let key = try client.response(in: responder.answer(to: try client.event(for: NIP46.getPublicKeyRequest())))
        #expect(key.result == userKeyPair.publicKey)
        let pong = try client.response(in: responder.answer(to: try client.event(for: NIP46.pingRequest())))
        #expect(pong.result == "pong")
    }

    @Test("an allowed operation that cannot be done is answered with the failure")
    func failureIsAnswered() throws {
        let friend = try KeyPair.generate()
        let request = NIP46.nip44DecryptRequest(thirdPartyPubkey: friend.publicKey, ciphertext: "not a payload")
        let response = try client.response(
            in: responder(granting: ["nip44_decrypt"]).answer(to: try client.event(for: request))
        )
        #expect(response.id == request.id)
        #expect(response.result == nil)
        #expect(response.error == "operation failed")
    }

    @Test("malformed parameters are refused before the key is touched", arguments: [
        NIP46.Request(method: .signEvent, params: []),
        NIP46.Request(method: .signEvent, params: [#"{"kind":1}"#]),
        NIP46.Request(method: .nip44Decrypt, params: ["not a key", "payload"]),
        NIP46.Request(method: .nip04Encrypt, params: [String(repeating: "a", count: 64)])
    ])
    func malformedParameters(request: NIP46.Request) throws {
        let everything = ["sign_event", "nip44_encrypt", "nip44_decrypt", "nip04_encrypt", "nip04_decrypt"]
        let response = try client.response(
            in: responder(granting: everything).answer(to: try client.event(for: request))
        )
        #expect(response.result == nil)
        #expect(response.error?.hasPrefix("invalid") == true)
    }

    @Test("what changes the connection is left to the signer app", arguments: [
        NIP46.Request(method: .connect, params: [String(repeating: "a", count: 64)]),
        NIP46.switchRelaysRequest(),
        NIP46.logoutRequest(),
        NIP46.Request(methodString: "make_coffee")
    ])
    func connectionIsNotItsToChange(request: NIP46.Request) throws {
        #expect(responder(granting: ["sign_event"]).answer(to: try client.event(for: request)) == nil)
    }

    @Test("a client without a session gets nothing, not even a refusal")
    func unknownClient() throws {
        let stranger = try Client(signerPubkey: signerKeyPair.publicKey)
        #expect(responder(granting: ["sign_event"]).answer(to: try stranger.event(for: NIP46.pingRequest())) == nil)
    }

    @Test("a request in a paired client's name that it did not sign gets nothing")
    func forgedRequest() throws {
        let stranger = try Client(signerPubkey: signerKeyPair.publicKey)
        let theirs = try stranger.event(for: try signRequest(kind: 1))
        let forged = try NostrEvent(
            id: theirs.id, pubkey: client.keyPair.publicKey, createdAt: theirs.createdAt, kind: theirs.kind,
            tags: theirs.tags, content: theirs.content, sig: theirs.sig
        )
        #expect(responder(granting: ["sign_event"]).answer(to: forged) == nil)
    }

    @Test("an old request gets nothing, nor does one from the future")
    func age() throws {
        let responder = responder(granting: ["sign_event"])
        let event = try client.event(for: try signRequest(kind: 1))
        #expect(responder.answer(to: event, at: Date().addingTimeInterval(30)) != nil)
        #expect(responder.answer(to: event, at: Date().addingTimeInterval(90)) == nil)
        #expect(responder.answer(to: event, at: Date().addingTimeInterval(-90)) == nil)
    }

    @Test("a request meant for another signer, or of another kind, gets nothing")
    func notARequestToThisSigner() throws {
        let responder = responder(granting: ["sign_event"])
        let elsewhere = try NIP46.createRequestEvent(
            request: NIP46.pingRequest(), signerPubkey: try KeyPair.generate().publicKey, clientKeyPair: client.keyPair
        )
        #expect(responder.answer(to: elsewhere) == nil)

        let request = try client.event(for: NIP46.pingRequest())
        let note = try client.keyPair.signEvent(NostrEvent(
            pubkey: client.keyPair.publicKey, createdAt: Date(), kind: 1, tags: request.tags, content: request.content
        ))
        #expect(responder.answer(to: note) == nil)
    }
}

// MARK: - The client's side

@MainActor
@Suite("RemoteSignerManager: a local transport before the relays")
struct NIP46LocalTransportTests {
    private let roundTrips = NIP46RoundTripTests()

    /// A paired manager, with everything allowed for kind 1 notes and NIP-44.
    private func makePairedHarness() async throws -> (harness: NIP46RoundTripTests.Harness, sessions: [BunkerClientSession]) {
        let harness = try await roundTrips.makeHarness()
        try await roundTrips.connect(harness)
        let clientPubkey = try #require(await harness.signer.activeSessions().first?.clientPubkey)
        await harness.signer.setGrantedPermissions(["sign_event:1", "nip44_encrypt", "nip44_decrypt"], forClient: clientPubkey)
        // The question about relays, which the manager asks by itself after connecting, is over.
        #expect(await eventually { await harness.bus.published.count >= 6 })
        return (harness, await harness.signer.activeSessions())
    }

    private func responder(for harness: NIP46RoundTripTests.Harness, sessions: [BunkerClientSession]) -> BunkerResponder {
        BunkerResponder(signerKeyPair: harness.signerKeyPair, userKeyPair: harness.userKeyPair, sessions: sessions)
    }

    @Test("what the signer answers locally never reaches a relay, and the signer app need not run")
    func localAnswerSkipsRelays() async throws {
        let (harness, sessions) = try await makePairedHarness()
        await harness.signer.stop()
        let responder = responder(for: harness, sessions: sessions)
        harness.manager.localTransport = StubTransport { responder.answer(to: $0) }
        let published = await harness.bus.published.count

        let note = try await harness.manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "from the couch"))
        #expect(note.pubkey == harness.userKeyPair.publicKey)
        #expect(note.content == "from the couch")
        #expect(try KeyPair.verifyEvent(note))

        let friend = try KeyPair.generate()
        let payload = try await harness.manager.nip44Encrypt(plaintext: "hi", recipientPubkey: friend.publicKey)
        #expect(try friend.decryptNIP44(payload: payload, from: harness.userKeyPair.publicKey) == "hi")
        #expect(try await harness.manager.nip44Decrypt(ciphertext: payload, senderPubkey: friend.publicKey) == "hi")
        #expect(try await harness.manager.ping())
        #expect(try await harness.manager.getPublicKey() == harness.userKeyPair.publicKey)

        #expect(await harness.bus.published.count == published)
        #expect(harness.manager.pendingRequestCount == 0)
        #expect(harness.manager.lastResponseAt != nil)
    }

    @Test("it works with no relay to be reached at all")
    func worksOffline() async throws {
        let (harness, sessions) = try await makePairedHarness()
        await harness.signer.stop()
        await harness.bus.disconnectAll()
        let responder = responder(for: harness, sessions: sessions)
        harness.manager.localTransport = StubTransport { responder.answer(to: $0) }

        #expect(try await harness.manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "in a tunnel")).kind == 1)
    }

    @Test("many requests at once are not held to the relays' rate limit")
    func rateLimitIsForRelays() async throws {
        let (harness, sessions) = try await makePairedHarness()
        let responder = responder(for: harness, sessions: sessions)
        harness.manager.localTransport = StubTransport { responder.answer(to: $0) }

        // The manager's default is 30 a minute.
        for number in 0..<40 {
            _ = try await harness.manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "\(number)"))
        }
    }

    @Test("what is not allowed goes to the signer app over the relays, for its user to decide")
    func notAllowedFallsBackToRelays() async throws {
        let (harness, sessions) = try await makePairedHarness()
        let responder = responder(for: harness, sessions: sessions)
        let transport = StubTransport { responder.answer(to: $0) }
        harness.manager.localTransport = transport

        let signer = harness.signer
        let user = Task { () async throws -> Int? in
            for await event in signer.events {
                if case .approvalRequired(let request) = event {
                    try await signer.approve(requestID: request.id)
                    return request.unsignedEvent?.kind
                }
            }
            return nil
        }
        let contacts = try await harness.manager.signEvent(NIP46.UnsignedEvent(kind: 3, content: ""))
        #expect(contacts.kind == 3)
        #expect(try await user.value == 3)
        #expect(await transport.requests.count == 1)
    }

    @Test("a failure the signer reports locally is the answer")
    func localFailureIsFinal() async throws {
        let (harness, sessions) = try await makePairedHarness()
        let responder = responder(for: harness, sessions: sessions)
        harness.manager.localTransport = StubTransport { responder.answer(to: $0) }
        let published = await harness.bus.published.count

        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await harness.manager.nip44Decrypt(
                ciphertext: "broken", senderPubkey: try KeyPair.generate().publicKey
            )
        }
        #expect(await harness.bus.published.count == published)
    }

    /// What somebody other than the signer could bring as an answer.
    enum Imposture: CaseIterable, Sendable {
        case nothing, theRequestItself, signedByAnotherKey, inTheSignersName, toAnotherRequest, ofAnotherKind, askingToAuthenticate
    }

    @Test("an answer that is not the signer's is no answer", arguments: Imposture.allCases)
    func impostures(imposture: Imposture) async throws {
        let (harness, _) = try await makePairedHarness()
        let signer = harness.signerKeyPair
        let stranger = try KeyPair.generate()

        harness.manager.localTransport = StubTransport { request in
            func answer(
                _ response: NIP46.Response = .success(id: "another", result: "pong"),
                by author: KeyPair,
                kind: Int = 24133
            ) -> NostrEvent? {
                guard let data = try? JSONEncoder().encode(response),
                      let content = try? author.encryptNIP44(message: String(decoding: data, as: UTF8.self), to: request.pubkey)
                else { return nil }
                return try? author.signEvent(NostrEvent(
                    pubkey: author.publicKey, createdAt: Date(), kind: kind, tags: [["p", request.pubkey]], content: content
                ))
            }
            func requestID() -> String {
                let plaintext = try? signer.decryptNIP44(payload: request.content, from: request.pubkey)
                let decoded = try? JSONDecoder().decode(NIP46.Request.self, from: Data((plaintext ?? "").utf8))
                return decoded?.id ?? ""
            }

            switch imposture {
            case .nothing:
                return nil
            case .theRequestItself:
                return request
            case .signedByAnotherKey:
                return answer(.success(id: requestID(), result: "not pong"), by: stranger)
            case .inTheSignersName:
                guard let event = answer(.success(id: requestID(), result: "not pong"), by: stranger) else { return nil }
                return try? NostrEvent(
                    id: event.id, pubkey: signer.publicKey, createdAt: event.createdAt, kind: event.kind,
                    tags: event.tags, content: event.content, sig: event.sig
                )
            case .toAnotherRequest:
                return answer(.success(id: "another", result: "not pong"), by: signer)
            case .ofAnotherKind:
                return answer(.success(id: requestID(), result: "not pong"), by: signer, kind: 1)
            case .askingToAuthenticate:
                return answer(.authChallenge(id: requestID(), url: "https://example.com"), by: signer)
            }
        }

        // The signer is running, so the relays bring the true answer.
        let published = await harness.bus.published.count
        #expect(try await harness.manager.ping())
        #expect(await harness.bus.published.count == published + 2, "the request and the answer to it")
    }

    @Test("whether the paired signer is on this device can be found out without the relays hearing of it")
    func reachability() async throws {
        let (harness, sessions) = try await makePairedHarness()
        let published = await harness.bus.published.count
        #expect(await !harness.manager.isReachableLocally(), "there is no local transport")

        // A signer app is here, but another one: it does not know this client.
        let stranger = BunkerResponder(signerKeyPair: try KeyPair.generate(), sessions: sessions)
        harness.manager.localTransport = StubTransport { stranger.answer(to: $0) }
        #expect(await !harness.manager.isReachableLocally())

        let responder = responder(for: harness, sessions: sessions)
        harness.manager.localTransport = StubTransport { responder.answer(to: $0) }
        #expect(await harness.manager.isReachableLocally())

        #expect(await harness.bus.published.count == published)
    }

    @Test("a request made of one signer does not go to another that was paired while the first was asked")
    func pairingReplacedMeanwhile() async throws {
        let (harness, _) = try await makePairedHarness()
        let transport = SlowTransport()
        harness.manager.localTransport = transport
        let signing = Task {
            try await harness.manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "written as somebody else"))
        }
        #expect(await eventually { await transport.isAsked })

        // Signed out, and in again with another signer.
        await harness.manager.disconnect()
        harness.manager.localTransport = nil
        let otherSigner = BunkerSigner(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], approvalTimeout: 0.5),
            signerKeys: KeyPairKeyProvider(keyPair: try KeyPair.generate()),
            relayPool: harness.bus
        )
        let reported = StreamRecorder<BunkerSignerEvent>()
        let recording = Task { await reported.record(otherSigner.events) }
        defer { recording.cancel() }
        try await otherSigner.start()
        try await harness.manager.connect(bunkerURI: try await otherSigner.makeBunkerURI(), alias: "Another")
        await transport.giveUp()

        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await signing.value
        }
        let requests = await reported.elements.compactMap { event in
            if case .approvalRequired(let request) = event { request.unsignedEvent?.content } else { nil }
        }
        #expect(requests.isEmpty)
        await otherSigner.stop()
        await harness.signer.stop()
    }

    @Test("a request that is given up while the signer is asked locally does not go out over the relays")
    func requestCancelledMeanwhile() async throws {
        let (harness, _) = try await makePairedHarness()
        let transport = SlowTransport()
        harness.manager.localTransport = transport
        let published = await harness.bus.published.count
        let signing = Task {
            try await harness.manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: "on second thought"))
        }
        #expect(await eventually { await transport.isAsked })

        signing.cancel()
        await transport.giveUp()

        await #expect(throws: CancellationError.self) {
            _ = try await signing.value
        }
        #expect(await harness.bus.published.count == published)
        #expect(await harness.signer.pendingApprovalRequests().isEmpty)
        await harness.signer.stop()
    }

    @Test("without a pairing there is nobody to ask")
    func noPairing() async throws {
        let harness = try await roundTrips.makeHarness()
        let transport = StubTransport { _ in nil }
        harness.manager.localTransport = transport
        await #expect(throws: NIP46.NIP46Error.self) {
            _ = try await harness.manager.signEvent(NIP46.UnsignedEvent(kind: 1, content: ""))
        }
        #expect(await !harness.manager.isReachableLocally())
        #expect(await transport.requests.isEmpty)
    }
}
