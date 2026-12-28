//
//  NIP46BunkerHousekeepingTests.swift
//  NostrKitTests
//
//  What a bunker signer keeps and lets go of: the secrets of the URIs it
//  issued (how long they last, whether they outlive the process), the relays
//  it listens on for its clients, and a pool it does not own alone.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("NIP-46 BunkerSigner: secrets, relays and a shared pool")
struct NIP46BunkerHousekeepingTests {

    // MARK: - Harness

    /// A session store of the kind apps wrote before issued secrets could be
    /// kept: it has the two session methods and nothing else.
    private actor SessionsOnlyStore: BunkerSessionStore {
        private var sessions: [BunkerClientSession] = []

        func loadSessions() async throws -> [BunkerClientSession] { sessions }
        func saveSessions(_ sessions: [BunkerClientSession]) async throws { self.sessions = sessions }
    }

    /// A session store that can be made to take its time over a save, while
    /// it writes what comes in meanwhile at once.
    private actor SlowStore: BunkerSessionStore {
        private var sessions: [BunkerClientSession]
        private var holdsNextSave = false
        private var held: CheckedContinuation<Void, Never>?

        init(sessions: [BunkerClientSession]) {
            self.sessions = sessions
        }

        var isHoldingASave: Bool { held != nil }

        func holdNextSave() {
            holdsNextSave = true
        }

        func finishHeldSave() {
            held?.resume()
            held = nil
        }

        func loadSessions() async throws -> [BunkerClientSession] { sessions }

        func saveSessions(_ sessions: [BunkerClientSession]) async throws {
            if holdsNextSave {
                holdsNextSave = false
                await withCheckedContinuation { held = $0 }
            }
            self.sessions = sessions
        }
    }

    private struct Bunker {
        let bus: NIP46RelayBus
        let signer: BunkerSigner
        let keyPair: KeyPair

        func client() throws -> TestNIP46Client {
            try TestNIP46Client(bus: bus, signerPubkey: keyPair.publicKey)
        }

        /// Sends `connect` with `secret` as a client the signer has not seen.
        func connectNewClient(secret: String, timeout: TimeInterval = 5) async throws -> NIP46.Response? {
            try await client().request(
                NIP46.connectRequest(signerPubkey: keyPair.publicKey, secret: secret),
                timeout: timeout
            )
        }
    }

    /// A started signer on a bus of its own.
    private func makeBunker(
        configuration: BunkerConfiguration = BunkerConfiguration(relays: ["wss://bus.test"]),
        keyPair: KeyPair? = nil,
        store: (any BunkerSessionStore)? = nil,
        bus: NIP46RelayBus = NIP46RelayBus()
    ) async throws -> Bunker {
        let keyPair = try keyPair ?? KeyPair.generate()
        let signer = BunkerSigner(
            configuration: configuration,
            signerKeys: KeyPairKeyProvider(keyPair: keyPair),
            sessionStore: store,
            relayPool: bus
        )
        try await signer.start()
        #expect(await eventually { await bus.subscriptionCount >= 1 })
        return Bunker(bus: bus, signer: signer, keyPair: keyPair)
    }

    private func secret(in uri: String) throws -> String {
        try #require(NIP46.BunkerURI(from: uri)?.secret)
    }

    private func nostrConnectURI(relays: [String]) throws -> String {
        NIP46.NostrConnectURI(
            clientPubkey: try KeyPair.generate().publicKey,
            relays: relays,
            secret: "s3cr3t"
        ).toString()
    }

    // MARK: - One save at a time

    @Test("a permission taken back stays taken back, however long the store was busy granting it")
    func savesDoNotOvertakeEachOther() async throws {
        let client = try KeyPair.generate().publicKey
        let store = SlowStore(sessions: [BunkerClientSession(clientPubkey: client)])
        let bunker = try await makeBunker(store: store)

        await store.holdNextSave()
        let granting = Task { await bunker.signer.setGrantedPermissions(["sign_event"], forClient: client) }
        #expect(await eventually { await store.isHoldingASave })

        // Taken back while that save is still under way. Time enough for
        // the second save to get ahead of the first, if it could.
        let revoking = Task { await bunker.signer.setGrantedPermissions([], forClient: client) }
        try await Task.sleep(for: .milliseconds(200))
        await store.finishHeldSave()
        await granting.value
        await revoking.value

        #expect(await bunker.signer.activeSessions().first?.grantedPermissions == [])
        #expect(try await store.loadSessions().first?.grantedPermissions == [])
        await bunker.signer.stop()
    }

    // MARK: - Issued secrets across restarts

    @Test("a URI issued by one run lets a client in on the next, when the store keeps secrets")
    func secretSurvivesRestart() async throws {
        let store = InMemoryBunkerSessionStore()
        let keyPair = try KeyPair.generate()

        let first = try await makeBunker(keyPair: keyPair, store: store)
        let secret = try secret(in: try await first.signer.makeBunkerURI())
        #expect(try await store.loadIssuedSecrets().map(\.secret) == [secret])
        await first.signer.stop()

        // The process ended and the signer app was started again.
        let second = try await makeBunker(keyPair: keyPair, store: store)
        #expect(await second.signer.outstandingBunkerURICount() == 1)
        let response = try await second.connectNewClient(secret: secret)
        #expect(response?.result == "ack")

        // Used, and gone from the store with it: a third run does not know it.
        #expect(try await store.loadIssuedSecrets().isEmpty)
        await second.signer.stop()

        let third = try await makeBunker(keyPair: keyPair, store: store)
        let replay = try await third.connectNewClient(secret: secret, timeout: 1)
        #expect(replay?.result != "ack")
        #expect(await third.signer.activeSessions().count == 1)
        await third.signer.stop()
    }

    @Test("with a store that keeps no secrets, a URI is good for the run that issued it")
    func secretDoesNotSurviveWithoutAStoreForIt() async throws {
        let store = SessionsOnlyStore()
        let keyPair = try KeyPair.generate()

        let first = try await makeBunker(keyPair: keyPair, store: store)
        let secret = try secret(in: try await first.signer.makeBunkerURI())
        await first.signer.stop()

        let second = try await makeBunker(keyPair: keyPair, store: store)
        #expect(await second.signer.outstandingBunkerURICount() == 0)
        let response = try await second.connectNewClient(secret: secret)
        #expect(response?.error == "unauthorized")
        #expect(await second.signer.activeSessions().isEmpty)
        await second.signer.stop()
    }

    @Test("a URI issued before the signer was started is still good afterwards")
    func secretIssuedBeforeStart() async throws {
        let bus = NIP46RelayBus()
        let keyPair = try KeyPair.generate()
        let store = InMemoryBunkerSessionStore()
        // Something is in the store already; loading it must not replace
        // what was issued since.
        try await store.saveIssuedSecrets([BunkerIssuedSecret(secret: "from-the-last-run", expiresAt: nil)])
        let signer = BunkerSigner(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"]),
            signerKeys: KeyPairKeyProvider(keyPair: keyPair),
            sessionStore: store,
            relayPool: bus
        )

        let early = try secret(in: try await signer.makeBunkerURI())
        try await signer.start()
        #expect(await eventually { await bus.subscriptionCount >= 1 })
        #expect(await signer.outstandingBunkerURICount() == 2)

        let bunker = Bunker(bus: bus, signer: signer, keyPair: keyPair)
        #expect(try await bunker.connectNewClient(secret: early)?.result == "ack")
        #expect(try await bunker.connectNewClient(secret: "from-the-last-run")?.result == "ack")
        await signer.stop()
    }

    // MARK: - How long a secret lasts

    @Test("a secret is refused once its time is up")
    func secretExpires() async throws {
        let bunker = try await makeBunker(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], issuedSecretLifetime: 0.2)
        )
        let stale = try secret(in: try await bunker.signer.makeBunkerURI())
        try await Task.sleep(for: .milliseconds(400))

        #expect(await bunker.signer.outstandingBunkerURICount() == 0)
        #expect(try await bunker.connectNewClient(secret: stale)?.error == "unauthorized")
        #expect(await bunker.signer.activeSessions().isEmpty)

        // One issued now is as good as any.
        let fresh = try secret(in: try await bunker.signer.makeBunkerURI())
        #expect(try await bunker.connectNewClient(secret: fresh)?.result == "ack")
        await bunker.signer.stop()
    }

    @Test("an expired secret that was stored is not brought back by a restart")
    func expiredSecretIsNotRestored() async throws {
        let store = InMemoryBunkerSessionStore()
        try await store.saveIssuedSecrets([
            BunkerIssuedSecret(secret: "long-gone", issuedAt: .distantPast, expiresAt: Date().addingTimeInterval(-60)),
            BunkerIssuedSecret(secret: "still-good", expiresAt: Date().addingTimeInterval(600))
        ])

        let bunker = try await makeBunker(store: store)
        #expect(await bunker.signer.outstandingBunkerURICount() == 1)
        #expect(try await bunker.connectNewClient(secret: "long-gone")?.error == "unauthorized")
        #expect(try await bunker.connectNewClient(secret: "still-good")?.result == "ack")
        await bunker.signer.stop()
    }

    @Test("by default a secret lasts an hour; with a lifetime of zero it does not run out")
    func secretLifetimes() async throws {
        let store = InMemoryBunkerSessionStore()
        let bunker = try await makeBunker(store: store)
        _ = try await bunker.signer.makeBunkerURI()
        let issued = try #require(try await store.loadIssuedSecrets().first)
        let expiry = try #require(issued.expiresAt)
        #expect(abs(expiry.timeIntervalSince(issued.issuedAt) - 3600) < 1)
        #expect(!issued.isExpired())
        #expect(issued.isExpired(at: expiry))
        await bunker.signer.stop()

        let unlimitedStore = InMemoryBunkerSessionStore()
        let unlimited = try await makeBunker(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], issuedSecretLifetime: 0),
            store: unlimitedStore
        )
        _ = try await unlimited.signer.makeBunkerURI()
        let kept = try #require(try await unlimitedStore.loadIssuedSecrets().first)
        #expect(kept.expiresAt == nil)
        #expect(!kept.isExpired(at: .distantFuture))
        await unlimited.signer.stop()
    }

    @Test("revoking the issued secrets takes them out of the store as well")
    func revokingEmptiesTheStore() async throws {
        let store = InMemoryBunkerSessionStore()
        let bunker = try await makeBunker(store: store)
        let secret = try secret(in: try await bunker.signer.makeBunkerURI())
        _ = try await bunker.signer.makeBunkerURI()
        #expect(try await store.loadIssuedSecrets().count == 2)

        await bunker.signer.revokeIssuedSecrets()

        #expect(try await store.loadIssuedSecrets().isEmpty)
        #expect(await bunker.signer.outstandingBunkerURICount() == 0)
        #expect(try await bunker.connectNewClient(secret: secret)?.error == "unauthorized")
        await bunker.signer.stop()
    }

    @Test("only so many URIs wait at once, and the oldest make room")
    func outstandingSecretsAreBounded() async throws {
        let bunker = try await makeBunker()
        var secrets: [String] = []
        for _ in 0..<70 {
            secrets.append(try secret(in: try await bunker.signer.makeBunkerURI()))
        }

        #expect(await bunker.signer.outstandingBunkerURICount() == 64)
        let oldest = try #require(secrets.first)
        let newest = try #require(secrets.last)
        #expect(try await bunker.connectNewClient(secret: oldest)?.error == "unauthorized")
        #expect(try await bunker.connectNewClient(secret: newest)?.result == "ack")
        await bunker.signer.stop()
    }

    @Test("a secret does not show in a description")
    func secretIsNotPrinted() {
        let secret = BunkerIssuedSecret(secret: "0123456789abcdef0123456789abcdef", expiresAt: nil)

        #expect(!"\(secret)".contains("0123456789abcdef"))
        #expect(!String(reflecting: secret).contains("0123456789abcdef"))
        #expect(!"\([secret])".contains("0123456789abcdef"))
    }

    // MARK: - A pool that is shared

    @Test("the signer disconnects its own pool when it stops, and leaves a shared one connected")
    func stoppingAndTheSharedPool() async throws {
        let own = try await makeBunker()
        #expect(await own.bus.hasConnectedRelay)
        await own.signer.stop()
        #expect(await !own.bus.hasConnectedRelay)

        let shared = try await makeBunker(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], sharesRelayPool: true)
        )
        await shared.signer.stop()
        #expect(await shared.bus.hasConnectedRelay)
        // Its own subscription is closed all the same: it no longer listens.
        #expect(await shared.bus.subscriptionCount == 0)
    }

    // MARK: - Relays of sessions that ended

    @Test("the relays only a revoked session needed are let go of")
    func revokedSessionReleasesItsRelays() async throws {
        let bunker = try await makeBunker()
        let alone = try await bunker.signer.connect(toClient: try nostrConnectURI(
            relays: ["wss://only-this-client.test", "wss://two-clients.test", "wss://bus.test"]
        ))
        let other = try await bunker.signer.connect(toClient: try nostrConnectURI(relays: ["wss://two-clients.test"]))
        #expect(await bunker.bus.relayURLs == ["wss://bus.test", "wss://only-this-client.test", "wss://two-clients.test"])

        await bunker.signer.revokeSession(clientPubkey: alone.clientPubkey)

        // The relay of its own goes. The one another client names stays, and
        // so does the signer's own.
        #expect(await eventually { await bunker.bus.relayURLs == ["wss://bus.test", "wss://two-clients.test"] })

        await bunker.signer.revokeSession(clientPubkey: other.clientPubkey)
        #expect(await eventually { await bunker.bus.relayURLs == ["wss://bus.test"] })
        await bunker.signer.stop()
    }

    @Test("a client that logs out gets its acknowledgement, and then its relays are let go of")
    func logoutReleasesRelays() async throws {
        let bunker = try await makeBunker()
        let clientKeyPair = try KeyPair.generate()
        let uri = NIP46.NostrConnectURI(
            clientPubkey: clientKeyPair.publicKey,
            relays: ["wss://client-relay.test"],
            secret: "s3cr3t"
        )
        try await bunker.signer.connect(toClient: uri.toString())
        #expect(await bunker.bus.relayURLs.contains("wss://client-relay.test"))

        let client = TestNIP46Client(existing: clientKeyPair, bus: bunker.bus, signerPubkey: bunker.keyPair.publicKey)
        let response = try await client.request(NIP46.logoutRequest())

        #expect(response?.result == "ack")
        #expect(await eventually { await bunker.bus.relayURLs == ["wss://bus.test"] })
        await bunker.signer.stop()
    }

    @Test("relays added for a client that could not be reached are not kept")
    func unreachableClientLeavesNoRelays() async throws {
        let bunker = try await makeBunker()
        await bunker.bus.makeUnreachable("wss://nobody-home.test")

        await #expect(throws: BunkerSignerError.clientUnreachable) {
            try await bunker.signer.connect(toClient: try nostrConnectURI(relays: ["wss://nobody-home.test"]))
        }

        #expect(await eventually { await bunker.bus.relayURLs == ["wss://bus.test"] })
        await bunker.signer.stop()
    }

    @Test("in a shared pool the signer removes nothing")
    func sharedPoolKeepsItsRelays() async throws {
        let bunker = try await makeBunker(
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], sharesRelayPool: true)
        )
        let session = try await bunker.signer.connect(toClient: try nostrConnectURI(relays: ["wss://client-relay.test"]))

        await bunker.signer.revokeSession(clientPubkey: session.clientPubkey)
        // Give a removal the time it would take, were one on its way.
        try await Task.sleep(for: .milliseconds(200))

        #expect(await bunker.bus.relayURLs == ["wss://bus.test", "wss://client-relay.test"])
        await bunker.signer.stop()
    }
}
