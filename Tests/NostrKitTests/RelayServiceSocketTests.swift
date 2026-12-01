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

    // MARK: - Helpers

    private func signedEvent(content: String, keyPair: KeyPair) throws -> NostrEvent {
        try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            kind: EventKind.remoteSigningRequest.rawValue,
            content: content
        ))
    }

    /// A relay's `["EVENT", <subscription>, <event>]` frame.
    private func eventFrame(_ event: NostrEvent, subscription: String) throws -> String {
        let json = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        return #"["EVENT","\#(subscription)",\#(json)]"#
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
