//
//  NIP46BunkerLifecycleTests.swift
//  NostrKitTests
//
//  A bunker signer that is changed while it starts, stops, or is busy with
//  something else. What its user takes back from a client has to stay taken
//  back, whatever was under way at that moment.
//

import Testing
import Foundation
import Synchronization
import CoreNostr
@testable import NostrKit

@Suite("NIP-46 BunkerSigner: changed while it starts and stops")
struct NIP46BunkerLifecycleTests {

    // MARK: - Harness

    /// A session store that keeps whoever uses it waiting, when it is told
    /// to.
    private actor SlowStore: BunkerSessionStore {
        enum Access {
            case load
            case save
            case saveSecrets
        }

        private(set) var storedSessions: [BunkerClientSession]
        private(set) var saveCount = 0
        private var accessesToHold: Set<Access> = []
        private var held: [Access: CheckedContinuation<Void, Never>] = [:]

        init(sessions: [BunkerClientSession] = []) {
            storedSessions = sessions
        }

        func holdNext(_ access: Access) {
            accessesToHold.insert(access)
        }

        func isHolding(_ access: Access) -> Bool {
            held[access] != nil
        }

        func release(_ access: Access) {
            held.removeValue(forKey: access)?.resume()
        }

        private func wait(for access: Access) async {
            guard accessesToHold.remove(access) != nil else { return }
            await withCheckedContinuation { held[access] = $0 }
        }

        func loadSessions() async throws -> [BunkerClientSession] {
            // What is read is what is there when the reading begins, however
            // long it takes.
            let sessions = storedSessions
            await wait(for: .load)
            return sessions
        }

        func saveSessions(_ sessions: [BunkerClientSession]) async throws {
            await wait(for: .save)
            storedSessions = sessions
            saveCount += 1
        }

        func loadIssuedSecrets() async throws -> [BunkerIssuedSecret] { [] }

        func saveIssuedSecrets(_ secrets: [BunkerIssuedSecret]) async throws {
            await wait(for: .saveSecrets)
        }
    }

    private let bus = NIP46RelayBus()
    private let keyPair: KeyPair
    private let client: TestNIP46Client

    init() throws {
        keyPair = try KeyPair.generate()
        client = try TestNIP46Client(bus: bus, signerPubkey: keyPair.publicKey)
    }

    private func makeSigner(
        store: SlowStore,
        configuration: BunkerConfiguration = BunkerConfiguration(relays: ["wss://bus.test"])
    ) -> BunkerSigner {
        BunkerSigner(
            configuration: configuration,
            signerKeys: KeyPairKeyProvider(keyPair: keyPair),
            sessionStore: store,
            relayPool: bus
        )
    }

    /// A signer that is up and listening.
    private func makeStartedSigner(
        store: SlowStore,
        configuration: BunkerConfiguration = BunkerConfiguration(relays: ["wss://bus.test"])
    ) async throws -> BunkerSigner {
        let signer = makeSigner(store: store, configuration: configuration)
        try await signer.start()
        #expect(await eventually { await bus.subscriptionCount == 1 })
        return signer
    }

    /// The session of `client`, allowed `permissions`.
    private func session(granting permissions: [String]) -> BunkerClientSession {
        BunkerClientSession(clientPubkey: client.keyPair.publicKey, grantedPermissions: permissions)
    }

    private func clientLink(relay: String = "wss://bus.test", permissions: String? = nil) -> String {
        NIP46.NostrConnectURI(
            clientPubkey: client.keyPair.publicKey,
            relays: [relay],
            secret: "s3cr3t",
            permissions: permissions
        ).toString()
    }

    /// Time for something that should not happen to happen, if it were going
    /// to.
    private func aMoment() async throws {
        try await Task.sleep(for: .milliseconds(150))
    }

    // MARK: - Starting

    @Test("a start that does not wait for the relays returns with the signer listening")
    func startingWithoutWaitingForRelays() async throws {
        let signer = makeSigner(store: SlowStore(sessions: [session(granting: [])]))
        await bus.holdConnections(oneRelayUp: true)

        // One relay is still being dialed when this returns.
        try await signer.start(waitingForRelays: false)

        #expect(await signer.activeSessions().count == 1)
        #expect(await eventually { await bus.subscriptionCount == 1 })
        #expect(await eventually { await bus.hasConnectedRelay })
        #expect(try await client.request(NIP46.pingRequest(), timeout: 2)?.result == "pong")

        await bus.releaseConnections()
        await signer.stop()
    }

    @Test("relays that come up after the signer was stopped are let go of again", arguments: [true, false])
    func stoppingWhileRelaysAreDialed(waitingForRelays: Bool) async throws {
        let signer = makeSigner(store: SlowStore())
        await bus.holdConnections()
        let starting = Task { try await signer.start(waitingForRelays: waitingForRelays) }
        #expect(await eventually { await bus.heldConnectionCount == 1 })

        await signer.stop()
        await bus.releaseConnections()
        try await starting.value

        #expect(await eventually { await !bus.hasConnectedRelay })
        #expect(await bus.subscriptionCount == 0)
    }

    @Test("a signer is stopped at once, whatever its relays are up to")
    func stoppingDoesNotWaitForARelay() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.holdHandshakes()
        let signer = BunkerSigner(
            configuration: BunkerConfiguration(relays: [url]),
            signerKeys: KeyPairKeyProvider(keyPair: keyPair)
        )
        let starting = Task { try await signer.start() }
        #expect(await eventually { server.heldHandshakeCount > 0 })

        // The relay would be waited for ten seconds.
        let clock = ContinuousClock()
        let stopped = clock.now
        await signer.stop()
        try await starting.value
        #expect(clock.now - stopped < .seconds(3))
    }

    // MARK: - Changing what is stored

    @Test("a client disconnected while the signer is starting stays disconnected")
    func revokingWhileStarting() async throws {
        let store = SlowStore(sessions: [session(granting: ["sign_event"])])
        let signer = makeSigner(store: store)

        // The signer is reading its sessions, and the user has seen enough
        // of this one.
        await store.holdNext(.load)
        let starting = Task { try await signer.start() }
        #expect(await eventually { await store.isHolding(.load) })
        let revoking = Task { await signer.revokeSession(clientPubkey: client.keyPair.publicKey) }
        try await aMoment()
        await store.release(.load)
        try await starting.value
        await revoking.value

        #expect(await signer.activeSessions().isEmpty)
        #expect(await store.storedSessions.isEmpty)
        await signer.stop()
    }

    @Test("a permission taken back while the signer is starting stays taken back")
    func takingAPermissionBackWhileStarting() async throws {
        let store = SlowStore(sessions: [session(granting: ["sign_event:1", "sign_event:7"])])
        let signer = makeSigner(store: store)

        await store.holdNext(.load)
        let starting = Task { try await signer.start() }
        #expect(await eventually { await store.isHolding(.load) })
        let changing = Task {
            await signer.setGrantedPermissions(["sign_event:7"], forClient: client.keyPair.publicKey)
        }
        try await aMoment()
        await store.release(.load)
        try await starting.value
        await changing.value

        #expect(await signer.activeSessions().map(\.grantedPermissions) == [["sign_event:7"]])
        #expect(await store.storedSessions.map(\.grantedPermissions) == [["sign_event:7"]])
        await signer.stop()
    }

    @Test("a client can be disconnected before the signer was ever started")
    func revokingBeforeTheFirstStart() async throws {
        let store = SlowStore(sessions: [session(granting: ["sign_event"])])
        let signer = makeSigner(store: store)
        #expect(await signer.activeSessions().map(\.clientPubkey) == [client.keyPair.publicKey])

        await signer.revokeSession(clientPubkey: client.keyPair.publicKey)
        #expect(await store.storedSessions.isEmpty)

        try await signer.start()
        #expect(await signer.activeSessions().isEmpty)
        await signer.stop()
    }

    @Test("a start takes up what the store holds by then")
    func startingAgainReadsTheStore() async throws {
        let store = SlowStore(sessions: [session(granting: ["sign_event"])])
        let signer = try await makeStartedSigner(store: store)
        #expect(await signer.activeSessions().count == 1)
        await signer.stop()

        // The app emptied it while the signer was stopped.
        try await store.saveSessions([])

        try await signer.start()
        #expect(await signer.activeSessions().isEmpty)
        await signer.stop()
    }

    // MARK: - Stopping

    @Test("a signer that is stopped while it is starting does not start after all")
    func stoppingWhileStarting() async throws {
        let store = SlowStore()
        let signer = makeSigner(store: store)
        await store.holdNext(.load)
        let starting = Task { try await signer.start() }
        #expect(await eventually { await store.isHolding(.load) })

        await signer.stop()
        await store.release(.load)
        try await starting.value

        try await aMoment()
        #expect(await bus.subscriptionCount == 0)
        #expect(await !bus.hasConnectedRelay)

        // Asked again, it does.
        try await signer.start()
        #expect(try await client.request(NIP46.pingRequest())?.result == "pong")
        await signer.stop()
    }

    @Test("a signer started again while it is still stopping runs, on relays that stay connected")
    func startingWhileStopping() async throws {
        let signer = try await makeStartedSigner(store: SlowStore())

        // An answer that is still on its way out holds the stop up.
        await bus.holdPublishes(taggedTo: client.keyPair.publicKey)
        try await client.send(NIP46.pingRequest())
        #expect(await eventually { await bus.heldPublishCount == 1 })
        let stopping = Task { await signer.stop() }
        try await aMoment()
        let starting = Task { try await signer.start() }
        try await aMoment()
        await bus.releasePublishes()
        await stopping.value
        try await starting.value

        try await aMoment()
        #expect(await bus.hasConnectedRelay)
        #expect(try await client.request(NIP46.pingRequest())?.result == "pong")
        await signer.stop()
    }

    @Test("a signer has stopped only when nothing is being written any more")
    func stoppingWaitsForTheStore() async throws {
        let store = SlowStore(sessions: [session(granting: [])])
        let signer = try await makeStartedSigner(store: store)

        await store.holdNext(.save)
        let changing = Task {
            await signer.setGrantedPermissions(["sign_event:1"], forClient: client.keyPair.publicKey)
        }
        #expect(await eventually { await store.isHolding(.save) })

        let hasStopped = Mutex(false)
        let stopping = Task {
            await signer.stop()
            hasStopped.withLock { $0 = true }
        }
        try await aMoment()
        #expect(hasStopped.withLock { $0 } == false)

        await store.release(.save)
        await stopping.value
        await changing.value
        #expect(await store.storedSessions.map(\.grantedPermissions) == [["sign_event:1"]])
    }

    @Test("a client that comes in as the signer is stopped has been written down by the time it has")
    func connectingWhileStopping() async throws {
        let store = SlowStore()
        let signer = try await makeStartedSigner(store: store)
        let secret = try #require(NIP46.BunkerURI(from: try await signer.makeBunkerURI())?.secret)

        await store.holdNext(.saveSecrets)
        try await client.send(NIP46.connectRequest(signerPubkey: keyPair.publicKey, secret: secret))
        #expect(await eventually { await store.isHolding(.saveSecrets) })
        let stopping = Task { await signer.stop() }
        try await aMoment()
        await store.release(.saveSecrets)
        await stopping.value

        let saveCount = await store.saveCount
        #expect(await store.storedSessions.map(\.clientPubkey) == [client.keyPair.publicKey])
        #expect(await signer.activeSessions().map(\.clientPubkey) == [client.keyPair.publicKey])

        try await aMoment()
        #expect(await store.saveCount == saveCount)
    }

    @Test("a signer with nobody to talk to is stopped at once, whatever it still has to say")
    func stoppingWhileOffline() async throws {
        let signer = try await makeStartedSigner(store: SlowStore(sessions: [session(granting: [])]))
        for kind in 1...4 {
            let event = NIP46.UnsignedEvent(kind: kind, content: "", tags: [])
            try await client.send(NIP46.signEventRequest(event: event))
        }
        #expect(await eventually { await signer.pendingApprovalRequests().count == 4 })

        // Each of these clients is told once, and not three times over.
        await bus.setPublishShouldFail(true)
        let clock = ContinuousClock()
        let stopped = clock.now
        await signer.stop()
        #expect(clock.now - stopped < .seconds(2))
    }

    @Test("what the user has approved is signed and sent, though the signer is being stopped")
    func approvingWhileStopping() async throws {
        let signer = try await makeStartedSigner(store: SlowStore(sessions: [session(granting: [])]))
        let request = try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: 1, content: "yes", tags: []))
        let asking = Task { try await client.request(request, timeout: 5) }
        #expect(await eventually { await signer.pendingApprovalRequests().count == 1 })
        let requestID = try #require(await signer.pendingApprovalRequests().first?.id)

        await bus.holdPublishes(taggedTo: client.keyPair.publicKey)
        let approving = Task { try await signer.approve(requestID: requestID) }
        #expect(await eventually { await bus.heldPublishCount == 1 })
        let stopping = Task { await signer.stop() }
        try await aMoment()
        #expect(await bus.hasConnectedRelay)

        await bus.releasePublishes()
        try await approving.value
        await stopping.value
        #expect(try await asking.value?.result != nil)
        #expect(await !bus.hasConnectedRelay)
    }

    // MARK: - Linking a client

    @Test("linking a client fails if the signer is stopped meanwhile, and leaves nothing behind")
    func stoppingWhileLinkingAClient() async throws {
        let store = SlowStore()
        let signer = try await makeStartedSigner(store: store)

        // The client's relay is being dialed.
        await bus.makeUnreachable("wss://client-relay.test")
        await bus.holdConnections(oneRelayUp: true)
        let linking = Task { try await signer.connect(toClient: clientLink(relay: "wss://client-relay.test")) }
        #expect(await eventually { await bus.heldConnectionCount == 1 })
        await signer.stop()
        await bus.releaseConnections()

        await #expect(throws: BunkerSignerError.notRunning) {
            try await linking.value
        }
        #expect(await signer.activeSessions().isEmpty)
        #expect(await store.storedSessions.isEmpty)
        #expect(await eventually { await bus.relayURLs == ["wss://bus.test"] })
    }

    @Test("a client that is just being told it is linked stays linked, though the signer is stopped")
    func stoppingWhileTellingAClient() async throws {
        let store = SlowStore()
        let signer = try await makeStartedSigner(store: store)

        await bus.holdPublishes(taggedTo: client.keyPair.publicKey)
        let linking = Task { try await signer.connect(toClient: clientLink()) }
        #expect(await eventually { await bus.heldPublishCount == 1 })
        let stopping = Task { await signer.stop() }
        try await aMoment()
        await bus.releasePublishes()

        #expect(try await linking.value.clientPubkey == client.keyPair.publicKey)
        await stopping.value
        #expect(await store.storedSessions.map(\.clientPubkey) == [client.keyPair.publicKey])
    }

    @Test("a client that could not be told before the signer was stopped is not left with a session")
    func stoppingWhileAClientCannotBeTold() async throws {
        let store = SlowStore()
        let signer = try await makeStartedSigner(store: store)

        // The first attempt fails, and the signer is stopped before another.
        await bus.setPublishShouldFail(true)
        let linking = Task { try await signer.connect(toClient: clientLink(permissions: "sign_event")) }
        #expect(await eventually { await store.saveCount == 1 })
        await signer.stop()

        #expect(await store.storedSessions.isEmpty)
        await #expect(throws: BunkerSignerError.publishFailed) {
            try await linking.value
        }
        #expect(await signer.activeSessions().isEmpty)
    }

    @Test("a client is linked as soon as one of its relays is up, however long the others take")
    func linkingDoesNotWaitForEveryRelay() async throws {
        let signer = try await makeStartedSigner(store: SlowStore())
        await bus.makeUnreachable("wss://nobody-home.test")
        await bus.holdConnections(oneRelayUp: true)
        let link = NIP46.NostrConnectURI(
            clientPubkey: client.keyPair.publicKey,
            relays: ["wss://nobody-home.test", "wss://client-relay.test"],
            secret: "s3cr3t"
        )

        // The dial that nobody answers is still under way when this returns.
        let session = try await signer.connect(toClient: link.toString())
        #expect(session.relays == ["wss://nobody-home.test", "wss://client-relay.test"])
        #expect(await bus.published.contains { $0.tags == [["p", client.keyPair.publicKey]] })

        await bus.releaseConnections()
        await signer.stop()
    }

    @Test("a client its user wants to be asked about is asked about, though linking it again failed")
    func failedLinkingWithoutGranting() async throws {
        let store = SlowStore()
        let signer = try await makeStartedSigner(
            store: store,
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], responsePublishAttempts: 1)
        )
        try await signer.connect(toClient: clientLink(permissions: "sign_event:1,nip44_encrypt"))
        #expect(await signer.activeSessions().first?.grantedPermissions.isEmpty == false)

        await bus.setPublishShouldFail(true)
        await #expect(throws: BunkerSignerError.publishFailed) {
            try await signer.connect(
                toClient: clientLink(permissions: "sign_event:1"),
                grantingRequestedPermissions: false
            )
        }

        // It is linked as before, with nothing allowed.
        #expect(await signer.activeSessions().map(\.grantedPermissions) == [[]])
        #expect(await store.storedSessions.map(\.grantedPermissions) == [[]])
        await signer.stop()
    }

    @Test("a client disconnected while it is being linked again is not brought back when that fails")
    func revokingWhileLinkingFails() async throws {
        let store = SlowStore(sessions: [session(granting: ["sign_event"])])
        let signer = try await makeStartedSigner(
            store: store,
            configuration: BunkerConfiguration(relays: ["wss://bus.test"], responsePublishAttempts: 2)
        )

        // The first attempt to answer fails, and a second is made after a
        // pause. The user has changed their mind by then.
        await bus.setPublishShouldFail(true)
        let linking = Task { try await signer.connect(toClient: clientLink(permissions: "sign_event")) }
        #expect(await eventually { await store.saveCount == 1 })
        await signer.revokeSession(clientPubkey: client.keyPair.publicKey)

        await #expect(throws: BunkerSignerError.publishFailed) {
            try await linking.value
        }
        #expect(await signer.activeSessions().isEmpty)
        #expect(await store.storedSessions.isEmpty)
        await signer.stop()
    }

    // MARK: - What is always asked about

    @Test("what cannot be undone, and what the signer itself speaks with, is put to the user every time", arguments: [
        62, 24133
    ])
    func kindsAlwaysAskedAbout(kind: Int) async throws {
        let everything = ["sign_event", "sign_event:\(kind)"]
        let signer = try await makeStartedSigner(store: SlowStore(sessions: [session(granting: everything)]))

        let request = try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: kind, content: "", tags: []))
        #expect(try await client.request(request, timeout: 0.5) == nil)
        #expect(await signer.pendingApprovalRequests().map(\.unsignedEvent?.kind) == [kind])

        // Everything else a client may have signed is signed.
        let note = try NIP46.signEventRequest(event: NIP46.UnsignedEvent(kind: 1, content: "", tags: []))
        #expect(try await client.request(note)?.result != nil)
        await signer.stop()
    }
}
