//
//  RelayServiceSocketTests.swift
//  NostrKitTests
//
//  The real `RelayService` and `RelayPool` against a loopback WebSocket
//  relay. These cover what scripted connections cannot: what the transport
//  does when an actual socket dies, and what it actually puts on the wire.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("Relay transport over a real socket")
struct RelayServiceSocketTests {

    // MARK: - Reconnecting

    @Test("messages resume on a new stream after the socket drops and the service reconnects")
    func messagesResumeAfterSocketDrop() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = RelayService(url: url, pingInterval: 0)
        try await service.connect()
        #expect(await eventually { server.acceptedConnectionCount == 1 })

        let firstStream = await service.messages
        let firstConnection = StreamRecorder<RelayMessage>()
        let firstRecording = Task { await firstConnection.record(firstStream) }
        defer { firstRecording.cancel() }

        server.send(#"["NOTICE","before the drop"]"#)
        #expect(await eventually { await firstConnection.elements.compactMap(\.noticeText) == ["before the drop"] })

        // The socket dies underneath the service and nobody calls
        // `disconnect()` — a relay restart or a network change, as the
        // service sees it.
        server.dropConnections()

        // Whoever was reading the old stream learns the connection is gone…
        #expect(await eventually(timeout: 5) { await firstConnection.isFinished })
        #expect(await service.isConnected == false)

        // …and a reconnect delivers on a new one.
        try await service.connect()
        #expect(await eventually { server.acceptedConnectionCount == 2 })

        let secondStream = await service.messages
        let secondConnection = StreamRecorder<RelayMessage>()
        let secondRecording = Task { await secondConnection.record(secondStream) }
        defer { secondRecording.cancel() }

        server.send(#"["NOTICE","after the reconnect"]"#)
        #expect(await eventually(timeout: 5) {
            await secondConnection.elements.compactMap(\.noticeText) == ["after the reconnect"]
        })

        await service.disconnect()
    }

    @Test("a pool subscription keeps receiving after its relay's socket drops")
    func poolSubscriptionSurvivesSocketDrop() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(
            initialReconnectDelay: 0.1,
            maxReconnectDelay: 0.2,
            backoffMultiplier: 1.0
        ))
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)

        let subscription = try await pool.subscribe(
            filters: [Filter(kinds: [EventKind.remoteSigningRequest.rawValue])],
            id: "bunker"
        )
        let events = await subscription.events
        let delivered = StreamRecorder<NostrEvent>()
        let recording = Task { await delivered.record(events) }
        defer { recording.cancel() }

        #expect(await eventually { server.requestCount(forSubscription: "bunker") == 1 })

        let keyPair = try KeyPair.generate()
        let before = try signedEvent(content: "before the drop", keyPair: keyPair)
        server.send(try eventFrame(before, subscription: "bunker"))
        #expect(await eventually { await delivered.elements.map(\.id) == [before.id] })

        server.dropConnections()

        // The pool dials again on its own and re-sends the subscription…
        #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == 2 })
        #expect(await eventually(timeout: 5) { server.requestCount(forSubscription: "bunker") == 2 })

        // …and what the relay sends on the new socket reaches the subscriber.
        let after = try signedEvent(content: "after the drop", keyPair: keyPair)
        server.send(try eventFrame(after, subscription: "bunker"))
        #expect(await eventually(timeout: 5) { await delivered.elements.map(\.id) == [before.id, after.id] })

        // Then it stays put. A reconnect that keeps redialing or re-sending
        // REQ means the pool believes the new connection is dead.
        try await Task.sleep(for: .milliseconds(500))
        #expect(server.acceptedConnectionCount == 2)
        #expect(server.requestCount(forSubscription: "bunker") == 2)
        #expect(await pool.getRelay(url)?.state == .connected)

        await pool.disconnectAll()
    }

    // MARK: - NIP-42 Authentication

    @Test("an AUTH challenge is answered with an AUTH message, and only the relay's OK authenticates")
    func authChallengeIsAnsweredWithAuthMessage() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let keyPair = try KeyPair.generate()
        let service = RelayService(url: url, pingInterval: 0)
        await service.setAuthenticator { challenge in
            try CoreNostr.authenticate(challenge: challenge, keyPair: keyPair)
        }
        try await service.connect()
        #expect(await eventually { server.acceptedConnectionCount == 1 })

        let messages = await service.messages
        let received = StreamRecorder<RelayMessage>()
        let recording = Task { await received.record(messages) }
        defer { recording.cancel() }

        server.send(#"["AUTH","challenge-123"]"#)
        #expect(await eventually(timeout: 5) { !server.receivedFrames.isEmpty })

        // NIP-42: the client answers `["AUTH", <signed kind 22242 event>]`.
        let frame = try #require(server.receivedFrames.first)
        let authEvent = try event(in: frame, verb: "AUTH")
        #expect(authEvent.kind == EventKind.clientAuthentication.rawValue)
        #expect(authEvent.pubkey == keyPair.publicKey)
        #expect(authEvent.tags.contains(["challenge", "challenge-123"]))
        #expect(authEvent.tags.contains(["relay", url]))
        #expect(try KeyPair.verifyEvent(authEvent))

        // Having sent it proves nothing, and neither does an OK for some
        // other event. The NOTICE is a marker: once it has come through, the
        // unrelated OK ahead of it has been handled.
        server.send(#"["OK","\#(String(repeating: "0", count: 64))",true,""]"#)
        server.send(#"["NOTICE","marker"]"#)
        #expect(await eventually(timeout: 5) { await received.elements.contains { $0.noticeText == "marker" } })
        #expect(await service.authenticationStatus.isAuthenticating)

        // The relay accepts the AUTH event.
        server.send(#"["OK","\#(authEvent.id)",true,""]"#)
        #expect(await eventually(timeout: 5) { await service.authenticationStatus.isAuthenticated })

        // Authentication belongs to the connection and ends with it.
        server.dropConnections()
        #expect(await eventually(timeout: 5) { await !service.isConnected })
        #expect(await service.authenticationStatus.isNotAuthenticated)
    }

    @Test("an AUTH the relay rejects is reported as failed")
    func rejectedAuthIsReportedAsFailed() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let keyPair = try KeyPair.generate()
        let service = RelayService(url: url, pingInterval: 0)
        await service.setAuthenticator { challenge in
            try CoreNostr.authenticate(challenge: challenge, keyPair: keyPair)
        }
        try await service.connect()
        #expect(await eventually { server.acceptedConnectionCount == 1 })

        server.send(#"["AUTH","challenge-456"]"#)
        #expect(await eventually(timeout: 5) { !server.receivedFrames.isEmpty })
        let authEvent = try event(in: try #require(server.receivedFrames.first), verb: "AUTH")

        server.send(#"["OK","\#(authEvent.id)",false,"restricted: not on the allow list"]"#)
        #expect(await eventually(timeout: 5) {
            await service.authenticationStatus.failureReason == "restricted: not on the allow list"
        })

        await service.disconnect()
    }

    @Test("a challenge that arrived before there was an authenticator can be answered afterwards")
    func authenticateAnswersTheStandingChallenge() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = RelayService(url: url, pingInterval: 0)
        try await service.connect()
        #expect(await eventually { server.acceptedConnectionCount == 1 })

        // Nothing to answer with, and then nothing to answer.
        await #expect(throws: RelayServiceError.self) {
            try await service.authenticate()
        }
        let keyPair = try KeyPair.generate()
        await service.setAuthenticator { challenge in
            try CoreNostr.authenticate(challenge: challenge, keyPair: keyPair)
        }
        #expect(try await service.authenticate() == false)
        #expect(server.receivedFrames.isEmpty)

        // The relay asks while the service has no authenticator…
        await service.setAuthenticator(nil)
        server.send(#"["AUTH","asked-early"]"#)
        #expect(await eventually(timeout: 5) {
            if case .authenticationRequired = await service.authenticationStatus { true } else { false }
        })
        #expect(server.receivedFrames.isEmpty)

        // …and is answered once it has one. The challenge is good for as
        // long as the connection it came in on.
        await service.setAuthenticator { challenge in
            try CoreNostr.authenticate(challenge: challenge, keyPair: keyPair)
        }
        #expect(try await service.authenticate() == true)
        #expect(await eventually(timeout: 5) { !server.receivedFrames.isEmpty })

        let authEvent = try event(in: try #require(server.receivedFrames.first), verb: "AUTH")
        #expect(authEvent.tags.contains(["challenge", "asked-early"]))
        #expect(authEvent.pubkey == keyPair.publicKey)

        await service.disconnect()
    }

    // MARK: - Who answers a relay's challenge

    /// The AUTH event a client has sent `server`, once it has sent one.
    private func authEvent(receivedBy server: LoopbackRelayServer) async throws -> NostrEvent {
        #expect(await eventually(timeout: 5) { server.receivedFrames.contains { $0.hasPrefix(#"["AUTH","#) } })
        let frame = try #require(server.receivedFrames.first { $0.hasPrefix(#"["AUTH","#) })
        return try event(in: frame, verb: "AUTH")
    }

    @Test("a signer answers a relay's AUTH challenge with its signer key")
    func signerAuthenticatesToRelays() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let signerKeyPair = try KeyPair.generate()
        let signer = BunkerSigner(
            configuration: BunkerConfiguration(relays: [url]),
            signerKeys: KeyPairKeyProvider(keyPair: signerKeyPair)
        )
        try await signer.start()
        #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == 1 })

        server.send(#"["AUTH","who-are-you"]"#)
        let auth = try await authEvent(receivedBy: server)

        #expect(auth.pubkey == signerKeyPair.publicKey)
        #expect(auth.tags.contains(["challenge", "who-are-you"]))
        #expect(try KeyPair.verifyEvent(auth))

        await signer.stop()
    }

    @MainActor
    @Test("a remote-signing client answers a relay's AUTH challenge with its client key")
    func remoteSignerClientAuthenticatesToRelays() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let manager = RemoteSignerManager(
            relayPool: NostrKit.RelayPool(),
            keychain: NIP46RoundTripTests.InMemoryWalletStorage()
        )
        // No signer is there to answer; the request it sends is what shows
        // which key the client is using.
        let signerPubkey = try KeyPair.generate().publicKey
        let connecting = Task {
            try await manager.connect(bunkerURI: "bunker://\(signerPubkey)?relay=\(url)")
        }
        defer { connecting.cancel() }

        #expect(await eventually(timeout: 5) { server.receivedFrames.contains { $0.hasPrefix(#"["EVENT","#) } })
        let requestFrame = try #require(server.receivedFrames.first { $0.hasPrefix(#"["EVENT","#) })
        let request = try event(in: requestFrame, verb: "EVENT")

        server.send(#"["AUTH","who-are-you"]"#)
        let auth = try await authEvent(receivedBy: server)

        #expect(auth.pubkey == request.pubkey)
        #expect(auth.tags.contains(["challenge", "who-are-you"]))
        #expect(try KeyPair.verifyEvent(auth))
    }

    @MainActor
    @Test("a wallet client answers a relay's AUTH challenge with its connection's client key")
    func walletClientAuthenticatesToRelays() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let clientKeyPair = try KeyPair.generate()
        let connection = WalletConnectManager.WalletConnection(uri: NWCConnectionURI(
            walletPubkey: try KeyPair.generate().publicKey,
            relays: [url],
            secret: clientKeyPair.privateKey
        ))
        let manager = WalletConnectManager(
            relayPool: NostrKit.RelayPool(),
            keychain: NIP47IntegrationTests.InMemoryWalletStorage(),
            seedConnections: [connection],
            activeConnectionId: connection.id
        )
        try await manager.reconnect()
        #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == 1 })

        server.send(#"["AUTH","who-are-you"]"#)
        let auth = try await authEvent(receivedBy: server)

        #expect(auth.pubkey == clientKeyPair.publicKey)
        #expect(auth.tags.contains(["challenge", "who-are-you"]))
        #expect(try KeyPair.verifyEvent(auth))

        await manager.disconnect()
    }

    // MARK: - Connecting

    @Test("disconnecting ends a handshake that is under way, and the next connect makes its own")
    func disconnectEndsAHandshake() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.holdHandshakes()

        let service = RelayService(url: url, pingInterval: 0)
        let connecting = Task { try await service.connect() }
        #expect(await eventually { server.heldHandshakeCount == 1 })

        // The handshake would be waited for ten seconds.
        let clock = ContinuousClock()
        let disconnected = clock.now
        await service.disconnect()
        await #expect(throws: (any Error).self) {
            try await connecting.value
        }
        #expect(clock.now - disconnected < .seconds(3))

        // The relay picks up after all, but too late for that one.
        server.releaseHandshakes()
        #expect(await service.isConnected == false)
        try await service.connect()
        #expect(await service.isConnected)
        await service.disconnect()
    }

    @Test("a relay dialed anew while it was still being dialed answers what it is asked")
    func refreshDuringADial() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let note = try note("worth coming back for", by: KeyPair.generate())
        server.store([note])
        server.holdHandshakes()

        let pool = NostrKit.RelayPool()
        try await pool.addRelay(url: url)
        await pool.startConnecting()
        #expect(await eventually { server.heldHandshakeCount > 0 })

        // The app was away, and makes its connections anew.
        await pool.disconnectAll()
        await pool.startConnecting()
        server.releaseHandshakes()

        // The relay answers, and goes on doing so.
        for _ in 1...2 {
            let notes = try await pool.fetchEvents(matching: [Filter(kinds: [1])], timeout: 5)
            #expect(notes.map(\.id) == [note.id])
            try await Task.sleep(for: .milliseconds(200))
        }
        await pool.disconnectAll()
    }

    @Test("connecting does not wait for the relay's information document")
    func connectDoesNotWaitForRelayInformation() async throws {
        // The relay's WebSocket answers at once; its web server never does.
        let server = try LoopbackRelayServer(leavingPlainHTTPUnanswered: true)
        let url = try await server.start()
        defer { server.stop() }

        let pool = NostrKit.RelayPool()
        try await pool.addRelay(url: url)

        let clock = ContinuousClock()
        let started = clock.now
        try await pool.connect(to: url)

        // The information request gives up after ten seconds.
        #expect(clock.now - started < .seconds(3))
        #expect(await pool.getRelay(url)?.state == .connected)

        await pool.disconnectAll()
    }

    @Test(
        "an address that is not a relay's is refused, and the error names it",
        arguments: ["https://relay.example.com", "relay.example.com", "not an address", ""]
    )
    func addressThatIsNoRelay(address: String) async {
        let service = RelayService(url: address)

        let error = await #expect(throws: RelayServiceError.self) {
            try await service.connect()
        }
        guard case .invalidURL(let refused)? = error else {
            Issue.record("Expected invalidURL, got \(String(describing: error))")
            return
        }
        #expect(refused == address)
        #expect(await service.isConnected == false)
    }

    // MARK: - Volume

    @Test("a burst of events reaches the subscriber in full", arguments: [500, 5_000])
    func burstIsDeliveredInFull(count: Int) async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let pool = NostrKit.RelayPool()
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)

        let subscription = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "burst")
        let events = await subscription.events
        let delivered = StreamRecorder<NostrEvent>()
        let recording = Task { await delivered.record(events) }
        defer { recording.cancel() }
        #expect(await eventually { server.requestCount(forSubscription: "burst") == 1 })

        // What a relay sends in answer to a REQ that matches a lot: every
        // stored event, as fast as the socket takes them.
        let keyPair = try KeyPair.generate()
        let frames = try (0..<count).map { index in
            try eventFrame(
                keyPair.signEvent(NostrEvent(pubkey: keyPair.publicKey, kind: 1, content: "note \(index)")),
                subscription: "burst"
            )
        }
        for frame in frames {
            server.send(frame)
        }

        #expect(await eventually(timeout: 20) { await delivered.elements.count == count })
        let received = await delivered.elements.count
        #expect(received == count, "\(count - received) of \(count) events never reached the subscriber")

        await pool.disconnectAll()
    }

    // The time limit turns an acknowledgement that never reaches its publisher
    // into a failure: without it this test would wait for ever.
    @Test("events published at the same moment are each acknowledged", .timeLimit(.minutes(1)))
    func publishedTogether() async throws {
        let author = try KeyPair.generate()
        let notes = try (0..<10).map { index in
            try CoreNostr.createTextNote(keyPair: author, content: "note \(index)")
        }

        try await withStoringRelay { pool, relay in
            let acknowledged = await withTaskGroup(of: Bool.self) { group in
                for note in notes {
                    group.addTask {
                        let results = await pool.publish(note)
                        return results.count == 1 && results.allSatisfy(\.success)
                    }
                }
                return await group.reduce(into: 0) { count, wasAcknowledged in
                    if wasAcknowledged { count += 1 }
                }
            }

            #expect(acknowledged == notes.count)
            #expect(Set(relay.receivedEvents.map(\.id)) == Set(notes.map(\.id)))
        }
    }

    @Test("a reader that is behind loses nothing: the socket waits for it")
    func slowReaderLosesNothing() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        // A buffer far smaller than what is about to arrive.
        let service = RelayService(url: url, bufferSize: 8, pingInterval: 0)
        try await service.connect()
        #expect(await eventually { server.acceptedConnectionCount == 1 })
        let stream = await service.messages

        let count = 300
        for index in 0..<count {
            server.send(#"["NOTICE","notice \#(index)"]"#)
        }
        // Nobody reads yet. The buffer is full after eight, and the rest
        // wait on the socket rather than push the first ones out.
        try await Task.sleep(for: .milliseconds(300))

        let received = StreamRecorder<RelayMessage>()
        let recording = Task { await received.record(stream) }
        defer { recording.cancel() }

        #expect(await eventually(timeout: 10) { await received.elements.count == count })
        #expect(await received.elements.compactMap(\.noticeText) == (0..<count).map { "notice \($0)" })
        #expect(await service.statistics.dropped == 0)

        await service.disconnect()
    }

    @Test("a stream nobody reads does not stop the connection from answering the relay")
    func unreadStreamDoesNotStallTheConnection() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let keyPair = try KeyPair.generate()
        let service = RelayService(url: url, bufferSize: 4, pingInterval: 0)
        await service.setDeliveryPatience(.milliseconds(100))
        await service.setAuthenticator { challenge in
            try CoreNostr.authenticate(challenge: challenge, keyPair: keyPair)
        }
        try await service.connect()
        #expect(await eventually { server.acceptedConnectionCount == 1 })

        // Far more than the buffer holds, to a client that reads none of it,
        // and then a challenge.
        for index in 0..<40 {
            server.send(#"["NOTICE","unread \#(index)"]"#)
        }
        server.send(#"["AUTH","after-the-flood"]"#)

        // The challenge is behind forty messages nobody takes. It is still
        // reached, and answered.
        #expect(await eventually(timeout: 5) { server.receivedFrames.contains { $0.hasPrefix(#"["AUTH""#) } })
        #expect(await service.statistics.dropped > 0)

        // What was read first is what arrived first: the oldest are kept.
        let stream = await service.messages
        let received = StreamRecorder<RelayMessage>()
        let recording = Task { await received.record(stream) }
        defer { recording.cancel() }
        #expect(await eventually { await received.elements.count >= 4 })
        #expect(await received.elements.prefix(4).compactMap(\.noticeText) == (0..<4).map { "unread \($0)" })

        // And once it is read again, messages get through as before.
        server.send(#"["NOTICE","read at last"]"#)
        #expect(await eventually(timeout: 5) { await received.elements.contains { $0.noticeText == "read at last" } })

        await service.disconnect()
    }

    // MARK: - Verifying what relays send

    @Test("an event that is not authentic is discarded, and counted")
    func forgedEventsAreDiscarded() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = RelayService(url: url, pingInterval: 0)
        try await service.connect()
        #expect(await eventually { server.acceptedConnectionCount == 1 })

        let stream = await service.messages
        let received = StreamRecorder<RelayMessage>()
        let recording = Task { await received.record(stream) }
        defer { recording.cancel() }

        let alice = try KeyPair.generate()
        let genuine = try note("what Alice wrote", by: alice)
        let alsoGenuine = try note("and this", by: alice)

        server.send(try eventFrame(genuine, subscription: "feed"))
        // Her event with other words put in it: the id and signature no
        // longer belong to what it says.
        server.send(try eventFrame(tampered(genuine, content: "what Alice never wrote"), subscription: "feed"))
        // An event that names her as its author, signed by someone else.
        server.send(try eventFrame(forged(as: alice.publicKey, content: "nor this"), subscription: "feed"))
        server.send(try eventFrame(alsoGenuine, subscription: "feed"))

        #expect(await eventually(timeout: 5) { await received.elements.count == 2 })
        #expect(await received.elements.compactMap(\.event?.content) == ["what Alice wrote", "and this"])
        #expect(await service.rejectedEventCount == 2)

        await service.disconnect()
    }

    @Test("a subscriber to the pool never sees an event that is not authentic")
    func poolSubscribersOnlySeeAuthenticEvents() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let pool = NostrKit.RelayPool()
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)

        let subscription = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "feed")
        let events = await subscription.events
        let delivered = StreamRecorder<NostrEvent>()
        let recording = Task { await delivered.record(events) }
        defer { recording.cancel() }
        #expect(await eventually { server.requestCount(forSubscription: "feed") == 1 })

        let alice = try KeyPair.generate()
        let genuine = try note("what Alice wrote", by: alice)

        // The altered copy goes first, under the real event's id. Were it
        // remembered as seen, the real one would be dropped as a duplicate
        // of it, and a relay could silence any event by getting in first.
        server.send(try eventFrame(tampered(genuine, content: "what Alice never wrote"), subscription: "feed"))
        server.send(try eventFrame(forged(as: alice.publicKey, content: "nor this"), subscription: "feed"))
        server.send(try eventFrame(genuine, subscription: "feed"))

        #expect(await eventually(timeout: 5) { await delivered.elements.isEmpty == false })
        // Long enough for anything else the relay sent to have arrived too.
        try await Task.sleep(for: .milliseconds(200))
        #expect(await delivered.elements.map(\.content) == ["what Alice wrote"])
        #expect(await delivered.elements.map(\.id) == [genuine.id])

        await pool.disconnectAll()
    }

    @Test("with verification off, the pool delivers what the relay sends as it is")
    func verificationCanBeTurnedOff() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(verifiesEvents: false))
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)

        let subscription = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "feed")
        let events = await subscription.events
        let delivered = StreamRecorder<NostrEvent>()
        let recording = Task { await delivered.record(events) }
        defer { recording.cancel() }
        #expect(await eventually { server.requestCount(forSubscription: "feed") == 1 })

        let alice = try KeyPair.generate()
        server.send(try eventFrame(forged(as: alice.publicKey, content: "unchecked"), subscription: "feed"))

        #expect(await eventually(timeout: 5) { await delivered.elements.map(\.content) == ["unchecked"] })

        await pool.disconnectAll()
    }

    // MARK: - Helpers

    private func note(_ content: String, by keyPair: KeyPair) throws -> NostrEvent {
        try keyPair.signEvent(NostrEvent(pubkey: keyPair.publicKey, kind: 1, content: content))
    }

    /// `event` as a relay might alter it: the same id and signature, around
    /// other words.
    private func tampered(_ event: NostrEvent, content: String) throws -> NostrEvent {
        try NostrEvent(
            id: event.id,
            pubkey: event.pubkey,
            createdAt: event.createdAt,
            kind: event.kind,
            tags: event.tags,
            content: content,
            sig: event.sig
        )
    }

    /// A note that names `author` as its writer and has the id its contents
    /// hash to, under a signature made with someone else's key.
    private func forged(as author: PublicKey, content: String) throws -> NostrEvent {
        let forger = try KeyPair.generate()
        let signature = try note(content, by: forger).sig
        let unsigned = NostrEvent(pubkey: author, kind: 1, content: content)
        return try NostrEvent(
            id: unsigned.calculateId(),
            pubkey: author,
            createdAt: unsigned.createdAt,
            kind: unsigned.kind,
            tags: unsigned.tags,
            content: content,
            sig: signature
        )
    }


    private func signedEvent(content: String, keyPair: KeyPair) throws -> NostrEvent {
        try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            kind: EventKind.remoteSigningRequest.rawValue,
            content: content
        ))
    }

    /// A relay's `["EVENT", <subscription>, <event>]` frame.
    private func eventFrame(_ event: NostrEvent, subscription: String) throws -> String {
        try LoopbackRelayServer.eventFrame(event, subscription: subscription)
    }

    /// Decodes the event out of a client frame shaped `[<verb>, <event>]`.
    private func event(in frame: String, verb: String) throws -> NostrEvent {
        let parts = try #require(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [Any])
        #expect(parts.first as? String == verb, "client sent: \(frame.prefix(48))…")
        let eventObject = try #require(parts.last as? [String: Any])
        return try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: eventObject))
    }
}

// MARK: - Test Conveniences

private extension LoopbackRelayServer {
    /// How many `REQ` frames clients have sent for `subscription`.
    func requestCount(forSubscription subscription: String) -> Int {
        receivedFrames.count { $0.hasPrefix(#"["REQ","\#(subscription)""#) }
    }
}

private extension RelayMessage {
    var noticeText: String? {
        if case .notice(let message) = self { message } else { nil }
    }

    var event: NostrEvent? {
        if case .event(_, let event) = self { event } else { nil }
    }
}

private extension AuthenticationStatus {
    var isNotAuthenticated: Bool {
        if case .notAuthenticated = self { true } else { false }
    }

    var isAuthenticating: Bool {
        if case .authenticating = self { true } else { false }
    }

    var isAuthenticated: Bool {
        if case .authenticated = self { true } else { false }
    }

    var failureReason: String? {
        if case .failed(let reason) = self { reason } else { nil }
    }
}
