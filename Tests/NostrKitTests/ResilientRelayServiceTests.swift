//
//  ResilientRelayServiceTests.swift
//  NostrKitTests
//
//  `ResilientRelayService` against a loopback WebSocket relay: what it does
//  when a real socket dies, when a relay stops answering, and when it is told
//  to stop.
//

import Testing
import Foundation
import Synchronization
@testable import NostrKit

@Suite("One relay, kept up")
struct ResilientRelayServiceTests {

    // MARK: - Reconnecting

    @Test("a dropped connection is dialed again, asked again, and delivers on the same stream")
    func reconnectsAfterDrop() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick())
        let (messages, recording) = await record(service)
        defer { recording.cancel() }

        try await service.connect()
        try await service.subscribe(id: "feed", filters: [Filter(kinds: [1])])
        #expect(await settles { server.requestedSubscriptionIDs == ["feed"] })

        server.send(#"["NOTICE","before"]"#)
        #expect(await eventually { await messages.elements.compactMap(\.noticeText) == ["before"] })

        // The socket dies underneath the service, and nobody tells it to do
        // anything about that.
        server.dropConnections()

        #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == 2 })
        #expect(await settles(timeout: 5) { server.requestedSubscriptionIDs == ["feed", "feed"] })
        #expect(await eventually { await service.state.isConnected })

        server.send(#"["NOTICE","after"]"#)
        #expect(await eventually(timeout: 5) {
            await messages.elements.compactMap(\.noticeText) == ["before", "after"]
        })
        #expect(await !messages.isFinished)

        // Every figure is still there: none is lost when another changes.
        let statistics = await service.statistics
        #expect(statistics.totalReconnections == 1)
        #expect(statistics.successfulReconnections == 1)
        #expect(statistics.failedReconnections == 0)
        #expect(statistics.lastDisconnection != nil)
        #expect(statistics.lastReconnection != nil)
        #expect(statistics.averageReconnectionTime != nil)
        #expect(statistics.currentUptime != nil)

        await service.disconnect()
        #expect(await service.statistics.currentUptime == nil)
        #expect(await service.statistics.successfulReconnections == 1)
    }

    @Test("without resubscription, a relay that comes back is not asked again")
    func resubscriptionOff() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick(autoResubscribe: false))
        try await service.connect()
        try await service.subscribe(id: "feed", filters: [Filter(kinds: [1])])
        #expect(await settles { server.requestedSubscriptionIDs == ["feed"] })

        server.dropConnections()
        #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == 2 })
        #expect(await eventually { await service.state.isConnected })

        try await Task.sleep(for: .milliseconds(300))
        #expect(server.requestedSubscriptionIDs == ["feed"])

        await service.disconnect()
    }

    @Test("reconnect() dials again without ending the stream")
    func manualReconnect() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick())
        let (messages, recording) = await record(service)
        defer { recording.cancel() }

        try await service.connect()
        try await service.subscribe(id: "feed", filters: [Filter(kinds: [1])])
        #expect(await settles { server.requestedSubscriptionIDs == ["feed"] })

        await service.reconnect()

        #expect(await service.state.isConnected)
        #expect(await eventually { server.acceptedConnectionCount == 2 })
        #expect(await settles { server.requestedSubscriptionIDs == ["feed", "feed"] })

        server.send(#"["NOTICE","after"]"#)
        #expect(await eventually(timeout: 5) { await messages.elements.compactMap(\.noticeText) == ["after"] })
        #expect(await !messages.isFinished)

        // Asked for, not recovered from: it is no loss.
        #expect(await service.statistics.lastDisconnection == nil)

        await service.disconnect()
    }

    // MARK: - Disconnecting

    @Test("disconnect() ends the stream, is not undone by a retry, and a later connect() starts a new stream")
    func disconnectStays() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick())
        let (first, firstRecording) = await record(service)
        defer { firstRecording.cancel() }

        try await service.connect()
        #expect(await eventually { server.acceptedConnectionCount == 1 })

        await service.disconnect()

        #expect(await eventually { await first.isFinished })
        #expect(await !service.state.isConnected)

        // Several retries' worth of time, had there been any.
        try await Task.sleep(for: .milliseconds(600))
        #expect(server.acceptedConnectionCount == 1)
        #expect(await !service.state.isConnected)

        try await service.connect()
        let (second, secondRecording) = await record(service)
        defer { secondRecording.cancel() }
        #expect(await eventually { server.acceptedConnectionCount == 2 })

        server.send(#"["NOTICE","again"]"#)
        #expect(await eventually(timeout: 5) { await second.elements.compactMap(\.noticeText) == ["again"] })
        #expect(await first.elements.isEmpty)

        await service.disconnect()
    }

    @Test("a service nobody holds goes away, connected or retrying")
    func released() async throws {
        // A relay in good health, answering the heartbeat: nothing but the
        // service's own going can end what it has running.
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        server.answerRequests { subscription, _ in
            [LoopbackRelayServer.endOfStoredEventsFrame(subscription: subscription)]
        }

        let connected = try await connectedThenReleased(url: url)
        #expect(await eventually(timeout: 5) { connected.object == nil })

        // And one that is waiting to dial a relay that is gone.
        server.stop()
        let retrying = await unreachableThenReleased(url: url)
        #expect(await eventually(timeout: 15) { retrying.object == nil })
    }

    // MARK: - Subscriptions

    @Test("a subscription the relay closed reaches the reader and is not asked for again")
    func closedByRelay() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick())
        let (messages, recording) = await record(service)
        defer { recording.cancel() }

        try await service.connect()
        try await service.subscribe(id: "feed", filters: [Filter(kinds: [1])])
        try await service.subscribe(id: "other", filters: [Filter(kinds: [7])])
        #expect(await settles { server.requestedSubscriptionIDs == ["feed", "other"] })

        server.send(#"["CLOSED","feed","error: not here"]"#)
        #expect(await eventually { await messages.elements.compactMap(\.closedSubscription) == ["feed"] })

        server.dropConnections()
        #expect(await settles(timeout: 5) { server.requestedSubscriptionIDs == ["feed", "other", "other"] })

        await service.disconnect()
    }

    @Test("closing a subscription closes it on the relay and forgets it")
    func closeForgets() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick())
        try await service.connect()
        try await service.subscribe(id: "feed", filters: [Filter(kinds: [1])])
        try await service.closeSubscription(id: "feed")
        #expect(await eventually { server.closedSubscriptionIDs == ["feed"] })

        server.dropConnections()
        #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == 2 })
        #expect(await eventually { await service.state.isConnected })
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.requestedSubscriptionIDs == ["feed"])

        // With no connection there is nothing to close, and nothing wrong.
        await service.disconnect()
        try await service.closeSubscription(id: "feed")
        #expect(server.closedSubscriptionIDs == ["feed"])
    }

    @Test("subscriptions that are pruned are not asked for again")
    func pruning() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick())
        try await service.connect()
        try await service.subscribe(id: "old", filters: [Filter(kinds: [1])])
        try await Task.sleep(for: .milliseconds(600))
        try await service.subscribe(id: "new", filters: [Filter(kinds: [7])])

        // At once: the younger of the two is not to grow old first.
        await service.pruneSubscriptions(olderThan: 0.3)
        #expect(await settles { server.requestedSubscriptionIDs == ["old", "new"] })

        server.dropConnections()
        #expect(await settles(timeout: 5) { server.requestedSubscriptionIDs == ["old", "new", "new"] })

        await service.disconnect()
    }

    @Test("sending connects first if nothing has")
    func implicitConnect() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.acceptEvents()

        let service = ResilientRelayService(url: url, config: .quick())
        try await service.subscribe(id: "feed", filters: [Filter(kinds: [1])])
        #expect(await service.state.isConnected)
        #expect(await settles { server.requestedSubscriptionIDs == ["feed"] })

        let note = try CoreNostr.createTextNote(keyPair: KeyPair.generate(), content: "sent on a connection of its own making")
        try await service.publishEvent(note)
        #expect(await eventually { server.publishedEvents.map(\.id) == [note.id] })

        await service.disconnect()
    }

    @Test(
        "a subscription made before there is a connection is asked for once",
        arguments: [true, false]
    )
    func askedOnce(resubscribes: Bool) async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        // The subscription is what brings the connection up, and the
        // connection asks for what is remembered when it is up: two that
        // could each send the request.
        let service = ResilientRelayService(url: url, config: .quick(autoResubscribe: resubscribes))
        try await service.subscribe(id: "first", filters: [Filter(kinds: [1])])
        #expect(await settles { server.requestedSubscriptionIDs == ["first"] })

        // And so do a connection and a subscription that set out together.
        await service.disconnect()
        async let connecting: Void = service.connect()
        async let subscribing: Void = service.subscribe(id: "second", filters: [Filter(kinds: [7])])
        _ = try await (connecting, subscribing)

        let expected = resubscribes ? ["first", "first", "second"] : ["first", "second"]
        #expect(await settles { server.requestedSubscriptionIDs.sorted() == expected })

        await service.disconnect()
    }

    @Test("subscribing again under an id asks the relay again, with what is asked for now")
    func replaced() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick())
        try await service.connect()
        try await service.subscribe(id: "feed", filters: [Filter(kinds: [1])])
        try await service.subscribe(id: "feed", filters: [Filter(kinds: [7])])
        #expect(await settles { server.requestCount == 2 })
        #expect(server.receivedFrames.last?.contains(#""kinds":[7]"#) == true)

        // What comes back after a drop is the later of the two, once.
        server.dropConnections()
        #expect(await settles(timeout: 5) { server.requestCount == 3 })
        #expect(server.receivedFrames.last?.contains(#""kinds":[7]"#) == true)

        await service.disconnect()
    }

    // MARK: - Authentication

    @Test("a relay's challenge is answered, on the connection after a drop as well")
    func authenticates() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let keyPair = try KeyPair.generate()
        let service = ResilientRelayService(url: url, config: .quick())
        await service.setAuthenticator { challenge in
            try CoreNostr.authenticate(challenge: challenge, keyPair: keyPair)
        }
        let (messages, recording) = await record(service)
        defer { recording.cancel() }
        try await service.connect()

        server.send(#"["AUTH","first-challenge"]"#)
        #expect(await eventually(timeout: 5) { server.authenticationFrames.count == 1 })
        #expect(server.authenticationFrames.first?.contains("first-challenge") == true)
        #expect(server.authenticationFrames.first?.contains(keyPair.publicKey) == true)

        server.dropConnections()
        #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == 2 })
        #expect(await eventually { await service.state.isConnected })

        server.send(#"["AUTH","second-challenge"]"#)
        #expect(await eventually(timeout: 5) { server.authenticationFrames.count == 2 })
        #expect(server.authenticationFrames.last?.contains("second-challenge") == true)

        // The reader sees the challenges as well.
        #expect(await eventually { await messages.elements.count { $0.isChallenge } == 2 })

        await service.disconnect()
    }

    // MARK: - A Relay That Is Not There

    @Test("a relay that cannot be reached is retried: a subscription waits for it, an event does not")
    func unreachable() async throws {
        let url = try await addressNothingListensOn()
        let service = ResilientRelayService(url: url, config: .quick())

        await #expect(throws: (any Error).self) {
            try await service.connect()
        }
        #expect(await eventually { await service.state.isRetrying })

        // Remembered, and asked for when the relay is there.
        try await service.subscribe(id: "feed", filters: [Filter(kinds: [1])])

        let note = try CoreNostr.createTextNote(keyPair: KeyPair.generate(), content: "not kept for later")
        await #expect(throws: RelayServiceError.self) {
            try await service.publishEvent(note)
        }

        await service.disconnect()
        #expect(await !service.state.isRetrying)
    }

    @Test("retries stop at the limit, and connect() starts them again")
    func givesUp() async throws {
        let url = try await addressNothingListensOn()
        let service = ResilientRelayService(url: url, config: .quick(maxAttempts: 2))

        await #expect(throws: (any Error).self) {
            try await service.connect()
        }
        #expect(await eventually(timeout: 30) { await service.state.hasFailed })

        let statistics = await service.statistics
        #expect(statistics.totalReconnections == 2)
        #expect(statistics.failedReconnections == 2)
        #expect(statistics.successfulReconnections == 0)

        await #expect(throws: (any Error).self) {
            try await service.connect()
        }
        #expect(await eventually(timeout: 30) { await service.statistics.failedReconnections == 4 })

        await service.disconnect()
    }

    @Test("a relay that lets clients in only to drop them is given up on like one that cannot be reached")
    func turnedAway() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick(maxAttempts: 3))
        try await service.connect()

        // Every connection is dropped as soon as it is up.
        let dropping = Task {
            while !Task.isCancelled {
                if await service.state.isConnected { server.dropConnections() }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { dropping.cancel() }

        // None of them lasted, so none of them was the relay being reached.
        #expect(await eventually(timeout: 15) { await service.state.hasFailed })
        #expect(server.acceptedConnectionCount == 4)

        dropping.cancel()
        await service.disconnect()
    }

    @Test("a connection that has lasted starts the attempts from the beginning")
    func lastedLongEnough() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: ResilienceConfiguration(
            initialDelay: 0.4, maxDelay: 5, backoffMultiplier: 2, jitterFactor: 0, maxAttempts: 10, heartbeatInterval: 0
        ))
        await service.setProvingTime(0.4)
        try await service.connect()

        // Dropped at once, twice over: the second wait is the longer one.
        server.dropConnections()
        #expect(await eventually(timeout: 5) { await service.state.retryAttempt == 1 })
        #expect(await eventually(timeout: 5) { await service.state.isConnected })

        server.dropConnections()
        #expect(await eventually(timeout: 5) { await service.state.retryAttempt == 2 })
        #expect(await eventually(timeout: 5) { await service.state.isConnected })

        // This one is left alone for long enough to count.
        try await Task.sleep(for: .milliseconds(700))
        server.dropConnections()
        #expect(await eventually(timeout: 5) { await service.state.retryAttempt == 1 })

        await service.disconnect()
    }

    // MARK: - Heartbeat

    @Test("the relay is asked whether it is there, and its answers stay out of the stream")
    func heartbeat() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.answerRequests { subscription, _ in
            [LoopbackRelayServer.endOfStoredEventsFrame(subscription: subscription)]
        }

        let service = ResilientRelayService(url: url, config: .quick(heartbeatInterval: 0.1, heartbeatTimeout: 0.5))
        let (messages, recording) = await record(service)
        defer { recording.cancel() }

        try await service.connect()
        #expect(await eventually(timeout: 10) { await service.statistics.totalHeartbeatsReceived >= 2 })

        let statistics = await service.statistics
        #expect(statistics.totalHeartbeatsSent >= statistics.totalHeartbeatsReceived)
        #expect(await messages.elements.isEmpty)

        // Never taken for dead, and each question is closed once answered.
        #expect(server.acceptedConnectionCount == 1)
        #expect(await eventually { server.closedSubscriptionIDs.count >= 2 })
        #expect(server.closedSubscriptionIDs.allSatisfy { $0.hasPrefix("heartbeat-") })

        await service.disconnect()
    }

    @Test("a relay that stops answering is dialed again")
    func silentRelay() async throws {
        // Its socket stays open, and it says nothing on it.
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick(heartbeatInterval: 0.1, heartbeatTimeout: 0.2))
        try await service.connect()

        #expect(await eventually(timeout: 10) { server.acceptedConnectionCount >= 2 })
        #expect(await service.statistics.lastDisconnection != nil)

        await service.disconnect()
    }

    @Test("a relay that goes on talking is alive, whatever it does with the heartbeat")
    func talkativeRelay() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick(heartbeatInterval: 0.1, heartbeatTimeout: 0.2))
        let (messages, recording) = await record(service)
        defer { recording.cancel() }
        try await service.connect()

        let chatter = Task {
            while !Task.isCancelled {
                server.send(#"["NOTICE","still here"]"#)
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        defer { chatter.cancel() }

        #expect(await eventually(timeout: 10) { await service.statistics.totalHeartbeatsSent >= 3 })
        #expect(server.acceptedConnectionCount == 1)
        #expect(await service.statistics.totalHeartbeatsReceived == 0)
        #expect(await !messages.elements.isEmpty)

        // The questions it never answered are closed all the same.
        #expect(await eventually { server.closedSubscriptionIDs.count >= 2 })

        await service.disconnect()
    }

    @Test("a relay is not taken for dead because its messages are waiting to be read")
    func slowReader() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        // Room for one message, and nobody reading: the second message
        // waits, and nothing behind it is looked at while it does.
        let service = ResilientRelayService(
            url: url,
            config: .quick(heartbeatInterval: 0.1, heartbeatTimeout: 0.2),
            bufferSize: 1
        )
        await service.setDeliveryPatience(.seconds(3))
        try await service.connect()

        server.send(#"["NOTICE","one"]"#)
        server.send(#"["NOTICE","two"]"#)

        // Several heartbeats' worth of time.
        #expect(await eventually(timeout: 10) { await service.statistics.totalHeartbeatsSent >= 3 })
        #expect(server.acceptedConnectionCount == 1)
        #expect(await service.statistics.lastDisconnection == nil)
        #expect(await service.state.isConnected)

        await service.disconnect()
    }

    // MARK: - Relay Information

    @Test("connecting does not wait for the relay's information document")
    func connectDoesNotWaitForInformation() async throws {
        // The relay's WebSocket answers at once; its web server never does.
        let server = try LoopbackRelayServer(leavingPlainHTTPUnanswered: true)
        let url = try await server.start()
        defer { server.stop() }

        let service = ResilientRelayService(url: url, config: .quick())
        let (messages, recording) = await record(service)
        defer { recording.cancel() }

        let clock = ContinuousClock()
        let started = clock.now
        try await service.connect()

        // The information request gives up after ten seconds.
        #expect(clock.now - started < .seconds(3))

        server.send(#"["NOTICE","meanwhile"]"#)
        #expect(await eventually { await messages.elements.compactMap(\.noticeText) == ["meanwhile"] })
        #expect(await service.capabilities == nil)
        #expect(await !service.supportsNIP(1))

        await service.disconnect()
    }

    // MARK: - Helpers

    private func record(
        _ service: ResilientRelayService
    ) async -> (recorder: StreamRecorder<RelayMessage>, recording: Task<Void, Never>) {
        let recorder = StreamRecorder<RelayMessage>()
        let stream = await service.messages
        return (recorder, Task { await recorder.record(stream) })
    }

    /// Whether `condition` comes true and is still true a moment later.
    ///
    /// What a relay has been sent is a count that only grows, and a count
    /// that was right in passing is not right: one request too many shows
    /// up a moment after the last one that was meant.
    private func settles(timeout: TimeInterval = 2, _ condition: @Sendable () async -> Bool) async -> Bool {
        guard await eventually(timeout: timeout, condition) else { return false }
        try? await Task.sleep(for: .milliseconds(300))
        return await condition()
    }

    /// The address of a relay that was there a moment ago.
    private func addressNothingListensOn() async throws -> String {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        server.stop()
        return url
    }

    private func connectedThenReleased(url: String) async throws -> Weakly<ResilientRelayService> {
        let service = ResilientRelayService(url: url, config: .quick(heartbeatInterval: 0.1))
        try await service.connect()
        try await service.subscribe(id: "feed", filters: [Filter(kinds: [1])])
        return Weakly(service)
    }

    private func unreachableThenReleased(url: String) async -> Weakly<ResilientRelayService> {
        let service = ResilientRelayService(url: url, config: .quick())
        try? await service.connect()
        return Weakly(service)
    }
}

// MARK: - Relay Information Documents

@Suite("Relay information documents (NIP-11)")
struct RelayInformationDocumentTests {

    @Test("the document is asked for at the relay's own address, over HTTP")
    func request() throws {
        let request = try #require(
            RelayInformation.documentRequest(forRelayAt: "wss://relay.example.com/inbox?token=1", timeout: 4)
        )
        #expect(request.url?.absoluteString == "https://relay.example.com/inbox?token=1")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/nostr+json")
        #expect(request.timeoutInterval == 4)

        let local = try #require(RelayInformation.documentRequest(forRelayAt: "ws://127.0.0.1:7777"))
        #expect(local.url?.absoluteString == "http://127.0.0.1:7777")

        let shouted = try #require(RelayInformation.documentRequest(forRelayAt: "WSS://relay.example.com"))
        #expect(shouted.url?.scheme == "https")
    }

    @Test(
        "what is not the address of a relay has no document",
        arguments: ["https://relay.example.com", "relay.example.com", "wss://", "", "not an address"]
    )
    func notARelay(address: String) {
        #expect(RelayInformation.documentRequest(forRelayAt: address) == nil)
    }

    @Test("a document is read for what is usable in it")
    func tolerantReading() throws {
        let document = Data(#"""
        {
          "name": "Odd",
          "supported_nips": [1, "11", {"draft": true}, 42],
          "limitation": {"max_limit": "500", "max_subscriptions": 20.0, "auth_required": true, "max_filters": [10]}
        }
        """#.utf8)

        let information = try RelayInformation(document: document)

        #expect(information.name == "Odd")
        #expect(information.supportedNips == [1, 11, 42])
        #expect(information.supports(nip: 42))
        #expect(information.limitation?.maxLimit == 500)
        #expect(information.limitation?.maxSubscriptions == 20)
        #expect(information.limitation?.maxFilters == nil)
        #expect(information.requiresAuth)
    }

    @Test("what is no JSON object is no document")
    func notADocument() {
        #expect(throws: (any Error).self) {
            try RelayInformation(document: Data("<html><body>A relay</body></html>".utf8))
        }
    }

    @Test("the document is fetched with the header relays look for")
    func fetch() async throws {
        let relay = "wss://\(UUID().uuidString.lowercased()).relay.test/inbox"
        let address = try #require(RelayInformation.documentRequest(forRelayAt: relay)?.url?.absoluteString)
        StubbedDocuments.serve(Data(#"{"name":"Stubbed","supported_nips":[1,11]}"#.utf8), status: 200, at: address)

        let information = try await RelayInformation.fetch(fromRelayAt: relay, session: StubbedDocuments.session)

        #expect(information.name == "Stubbed")
        #expect(information.supportedNips == [1, 11])
        #expect(StubbedDocuments.acceptHeader(of: address) == "application/nostr+json")
    }

    @Test("a relay that answers with anything but the document has none")
    func fetchFailures() async throws {
        let missing = "wss://\(UUID().uuidString.lowercased()).relay.test"
        let address = try #require(RelayInformation.documentRequest(forRelayAt: missing)?.url?.absoluteString)
        StubbedDocuments.serve(Data(#"{"name":"Not found"}"#.utf8), status: 404, at: address)

        await #expect(throws: URLError.self) {
            try await RelayInformation.fetch(fromRelayAt: missing, session: StubbedDocuments.session)
        }
        await #expect(throws: RelayServiceError.self) {
            try await RelayInformation.fetch(fromRelayAt: "https://relay.example.com", session: StubbedDocuments.session)
        }
    }
}

// MARK: - Waiting Before Dialing Again

@Suite("Waiting before dialing again")
struct ReconnectionDelayTests {

    @Test("the wait grows by the multiplier, up to the ceiling")
    func growth() {
        let configuration = ResilienceConfiguration(initialDelay: 1, maxDelay: 60, backoffMultiplier: 2, jitterFactor: 0)

        #expect((1...8).map { configuration.delay(forAttempt: $0) } == [1, 2, 4, 8, 16, 32, 60, 60])
        #expect(configuration.delay(forAttempt: 0) == 1)
        #expect(configuration.delay(forAttempt: 10_000) == 60)
    }

    @Test("jitter moves the wait by no more than its share")
    func jitter() {
        let configuration = ResilienceConfiguration(initialDelay: 8, maxDelay: 60, backoffMultiplier: 2, jitterFactor: 0.5)
        let delays = (0..<500).map { _ in configuration.delay(forAttempt: 1) }

        #expect(delays.allSatisfy { (4.0...12.0).contains($0) })
        #expect(Set(delays).count > 1)
    }

    @Test("no wait is shorter than a tenth of a second")
    func floor() {
        #expect(ResilienceConfiguration(initialDelay: 0, jitterFactor: 0).delay(forAttempt: 1) == 0.1)
        #expect(ResilienceConfiguration(initialDelay: 0.05, jitterFactor: 1).delay(forAttempt: 1) >= 0.1)
    }

    @Test("the manager counts attempts, stops at the limit, and starts over")
    func manager() async {
        let backoff = BackoffManager(config: ResilienceConfiguration(
            initialDelay: 1, maxDelay: 60, backoffMultiplier: 2, jitterFactor: 0, maxAttempts: 3
        ))

        #expect(await backoff.nextDelay() == 1)
        #expect(await backoff.nextDelay() == 2)
        #expect(await backoff.nextDelay() == 4)
        #expect(await backoff.nextDelay() == nil)
        #expect(await backoff.isExhausted)
        #expect(await backoff.attempts == 3)

        await backoff.reset()
        #expect(await backoff.attempts == 0)
        #expect(await backoff.nextDelay() == 1)
    }
}

// MARK: - Support

private extension ResilienceConfiguration {
    /// Retries at once and for as long as a test lasts, and asks no
    /// heartbeat questions unless the test is about them.
    static func quick(
        maxAttempts: Int = 50,
        heartbeatInterval: TimeInterval = 0,
        heartbeatTimeout: TimeInterval = 0.3,
        autoResubscribe: Bool = true
    ) -> ResilienceConfiguration {
        ResilienceConfiguration(
            initialDelay: 0.1,
            maxDelay: 0.2,
            backoffMultiplier: 2,
            jitterFactor: 0,
            maxAttempts: maxAttempts,
            heartbeatInterval: heartbeatInterval,
            heartbeatTimeout: heartbeatTimeout,
            autoResubscribe: autoResubscribe
        )
    }
}

private extension ConnectionState {
    var isRetrying: Bool {
        if case .reconnecting = self { true } else { false }
    }

    /// Which attempt is being waited for, while one is.
    var retryAttempt: Int? {
        if case .reconnecting(let attempt, _) = self { attempt } else { nil }
    }

    var hasFailed: Bool {
        if case .failed = self { true } else { false }
    }
}

private extension LoopbackRelayServer {
    /// The answers clients have given to authentication challenges.
    var authenticationFrames: [String] {
        receivedFrames.filter { $0.hasPrefix(#"["AUTH","#) }
    }
}

private extension RelayMessage {
    var noticeText: String? {
        if case .notice(let message) = self { message } else { nil }
    }

    var isChallenge: Bool {
        if case .auth = self { true } else { false }
    }

    var closedSubscription: String? {
        if case .closed(let id, _) = self { id } else { nil }
    }
}

/// Holds an object without keeping it alive, to see it go.
private final class Weakly<Object: AnyObject & Sendable>: Sendable {
    weak let object: Object?

    init(_ object: Object) {
        self.object = object
    }
}

/// Serves relay information documents to a `URLSession` without a network.
private final class StubbedDocuments: URLProtocol, @unchecked Sendable {
    private struct Document {
        let body: Data
        let status: Int
    }

    private static let documents = Mutex<[String: Document]>([:])
    private static let acceptHeaders = Mutex<[String: String]>([:])

    /// A session whose every request is answered from here.
    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubbedDocuments.self]
        return URLSession(configuration: configuration)
    }

    static func serve(_ body: Data, status: Int, at address: String) {
        documents.withLock { $0[address] = Document(body: body, status: status) }
    }

    /// The `Accept` header of the request that was made for `address`.
    static func acceptHeader(of address: String) -> String? {
        acceptHeaders.withLock { $0[address] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url,
              let document = Self.documents.withLock({ $0[url.absoluteString] }),
              let response = HTTPURLResponse(url: url, statusCode: document.status, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        if let accept = request.value(forHTTPHeaderField: "Accept") {
            Self.acceptHeaders.withLock { $0[url.absoluteString] = accept }
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: document.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
