//
//  LoopbackRelayServer.swift
//  NostrKitTests
//
//  A WebSocket server on the loopback interface that stands in for a relay,
//  so tests can drive the real `RelayService` — URLSession sockets, pings and
//  all — instead of a double. Scripted connections can only reproduce the
//  socket behavior someone thought to model; this reproduces the rest.
//

import Foundation
import Network
import Synchronization
import CoreNostr

/// A scriptable relay: it records every text frame clients send and lets a
/// test push frames back or kill the connections on demand.
final class LoopbackRelayServer: Sendable {

    private struct State {
        var connections: [NWConnection] = []
        var unanswered: [NWConnection] = []
        var receivedFrames: [String] = []
        var acceptedCount = 0
        var requestResponder: (@Sendable (_ subscriptionID: String, _ request: String) -> [String])?
        var acceptsEvents = false
        /// Connections that wait for their handshake, while handshakes are
        /// held; `nil` when they are not.
        var held: [NWConnection]?
    }

    private let state = Mutex(State())
    private let listener: NWListener
    private let queue = DispatchQueue(label: "nostrkit.tests.loopback-relay")
    private let leavesPlainHTTPUnanswered: Bool

    /// - Parameter leavingPlainHTTPUnanswered: Whether a plain HTTP request —
    ///   the pool's NIP-11 fetch — is left hanging instead of being hung up
    ///   on, as with a relay whose web server is slow or stuck.
    init(leavingPlainHTTPUnanswered: Bool = false) throws {
        leavesPlainHTTPUnanswered = leavingPlainHTTPUnanswered

        let webSocket = NWProtocolWebSocket.Options()
        // `RelayService` confirms a connection, and keeps it alive, with pings.
        webSocket.autoReplyPing = true

        let parameters = NWParameters.tcp
        // Loopback only: nothing leaves the machine and the firewall has
        // nothing to ask about.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)

        listener = try NWListener(using: parameters)
    }

    /// Starts listening.
    ///
    /// - Returns: The `ws://` URL clients connect to.
    func start() async throws -> String {
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        // The listener reports several state changes; only the first that
        // settles the outcome may resume the continuation.
        let resumed = Mutex(false)
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                let outcome: Result<NWEndpoint.Port, any Error>
                switch state {
                case .ready:
                    guard let port = self?.listener.port else { return }
                    outcome = .success(port)
                case .failed(let error):
                    outcome = .failure(error)
                case .cancelled:
                    outcome = .failure(CancellationError())
                default:
                    return
                }

                let isFirst = resumed.withLock { alreadyResumed in
                    defer { alreadyResumed = true }
                    return !alreadyResumed
                }
                if isFirst {
                    continuation.resume(with: outcome)
                }
            }
            listener.start(queue: queue)
        }

        return "ws://127.0.0.1:\(port.rawValue)"
    }

    /// Stops listening and closes every open connection.
    func stop() {
        listener.cancel()
        dropConnections()
        for connection in state.withLock({ $0.unanswered + ($0.held ?? []) }) {
            connection.cancel()
        }
    }

    // MARK: - Scripting

    /// Leaves clients waiting for their handshake until
    /// ``releaseHandshakes()``, the way a relay far away or under load does.
    func holdHandshakes() {
        state.withLock { $0.held = [] }
    }

    /// Goes on with the handshakes that were held, and holds no more.
    func releaseHandshakes() {
        let held = state.withLock { state in
            defer { state.held = nil }
            return state.held ?? []
        }
        for connection in held {
            connection.start(queue: queue)
        }
    }

    /// How many clients are waiting for their handshake.
    var heldHandshakeCount: Int {
        state.withLock { $0.held?.count ?? 0 }
    }

    /// Sends a text frame to the most recently connected client.
    func send(_ text: String) {
        guard let connection = state.withLock({ $0.connections.last }) else { return }
        send(text, on: connection)
    }

    /// Has the relay answer every `REQ` by itself, the way a real one does.
    ///
    /// - Parameter responder: Given the id of the subscription a client
    ///   asked for and the whole `REQ` frame it sent, returns the frames to
    ///   send back to that client, in order: its stored events and then
    ///   `EOSE`, say, or a `CLOSED`.
    func answerRequests(
        _ responder: @escaping @Sendable (_ subscriptionID: String, _ request: String) -> [String]
    ) {
        state.withLock { $0.requestResponder = responder }
    }

    /// Has the relay take every event a client publishes, and say so: an
    /// `OK` for each `EVENT`.
    func acceptEvents() {
        state.withLock { $0.acceptsEvents = true }
    }

    /// The events clients have published, in order.
    var publishedEvents: [NostrEvent] {
        receivedFrames.compactMap(Self.publishedEvent(in:))
    }

    /// Has the relay answer every `REQ` with `events`, whatever was asked
    /// for, and then say that is all it has.
    func store(_ events: [NostrEvent]) {
        answerRequests { subscription, _ in
            events.compactMap { try? Self.eventFrame($0, subscription: subscription) }
                + [Self.endOfStoredEventsFrame(subscription: subscription)]
        }
    }

    private func send(_ text: String, on connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        connection.send(
            content: Data(text.utf8),
            contentContext: context,
            isComplete: true,
            completion: .contentProcessed { _ in }
        )
    }

    /// Kills every open connection, the way a network drop or a relay restart
    /// does: the client is told nothing and simply finds the socket dead.
    func dropConnections() {
        let open = state.withLock { state in
            defer { state.connections.removeAll() }
            return state.connections
        }
        for connection in open {
            connection.cancel()
        }
    }

    // MARK: - Observation

    /// Every text frame received from any client, in arrival order.
    var receivedFrames: [String] {
        state.withLock { $0.receivedFrames }
    }

    /// How many WebSocket connections have been accepted so far.
    var acceptedConnectionCount: Int {
        state.withLock { $0.acceptedCount }
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }

            switch state {
            case .ready:
                // Only now has the WebSocket handshake completed.
                self.state.withLock {
                    $0.connections.append(connection)
                    $0.acceptedCount += 1
                }
                self.receive(on: connection)
            case .failed:
                // Not a WebSocket client — `RelayPool` also sends a plain
                // HTTP NIP-11 request to a relay's address. Hang up so that
                // request fails at once instead of waiting out its timeout,
                // unless the test is about exactly that wait.
                if self.leavesPlainHTTPUnanswered {
                    self.state.withLock { $0.unanswered.append(connection) }
                } else {
                    connection.cancel()
                }
            case .cancelled:
                self.state.withLock { state in
                    state.connections.removeAll { $0 === connection }
                    state.unanswered.removeAll { $0 === connection }
                }
            default:
                break
            }
        }

        let isHeld = state.withLock { state in
            state.held?.append(connection)
            return state.held != nil
        }
        if !isHeld {
            connection.start(queue: queue)
        }
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }

            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if let content, metadata?.opcode == .text {
                let text = String(decoding: content, as: UTF8.self)
                let (responder, acceptsEvents) = self.state.withLock { state in
                    state.receivedFrames.append(text)
                    return (state.requestResponder, state.acceptsEvents)
                }
                if let responder, let subscriptionID = Self.requestedSubscriptionID(in: text) {
                    for frame in responder(subscriptionID, text) {
                        self.send(frame, on: connection)
                    }
                }
                if acceptsEvents, let event = Self.publishedEvent(in: text) {
                    self.send(#"["OK","\#(event.id)",true,""]"#, on: connection)
                }
            }

            if error == nil {
                self.receive(on: connection)
            }
        }
    }
}

extension LoopbackRelayServer {
    /// The subscription id of a client's `["REQ", <id>, <filter>…]` frame, or
    /// `nil` if `frame` is something else.
    fileprivate static func requestedSubscriptionID(in frame: String) -> String? {
        guard let parts = try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [Any],
              parts.count >= 2, parts[0] as? String == "REQ" else { return nil }
        return parts[1] as? String
    }

    /// The event in a client's `["EVENT", <event>]` frame, or `nil` if
    /// `frame` is something else.
    fileprivate static func publishedEvent(in frame: String) -> NostrEvent? {
        guard let parts = try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [Any],
              parts.count == 2, parts[0] as? String == "EVENT",
              let json = try? JSONSerialization.data(withJSONObject: parts[1]) else { return nil }
        return try? JSONDecoder().decode(NostrEvent.self, from: json)
    }

    /// How many `REQ` frames clients have sent, for any subscription.
    var requestCount: Int {
        receivedFrames.count { Self.requestedSubscriptionID(in: $0) != nil }
    }

    /// The ids of the subscriptions clients have closed, in order.
    var closedSubscriptionIDs: [String] {
        receivedFrames.compactMap { frame in
            guard let parts = try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [Any],
                  parts.count == 2, parts[0] as? String == "CLOSE" else { return nil }
            return parts[1] as? String
        }
    }

    /// The ids of the subscriptions clients have asked for, in order.
    var requestedSubscriptionIDs: [String] {
        receivedFrames.compactMap(Self.requestedSubscriptionID(in:))
    }

    /// A relay's `["EVENT", <subscription>, <event>]` frame.
    static func eventFrame(_ event: NostrEvent, subscription: String) throws -> String {
        let json = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        return #"["EVENT","\#(subscription)",\#(json)]"#
    }

    /// A relay's `["EOSE", <subscription>]` frame.
    static func endOfStoredEventsFrame(subscription: String) -> String {
        #"["EOSE","\#(subscription)"]"#
    }
}

// MARK: - Stream Recording

/// Collects everything an `AsyncStream` delivers, so a test can poll for an
/// element instead of holding an iterator.
///
/// Reading a stream directly and racing it against a timeout is a trap:
/// cancelling the reading task finishes the stream for every later reader.
///
/// ```swift
/// let recorder = StreamRecorder<RelayMessage>()
/// let recording = Task { await recorder.record(stream) }
/// defer { recording.cancel() }
/// #expect(await eventually { await recorder.elements.count == 1 })
/// ```
actor StreamRecorder<Element: Sendable> {
    /// Everything delivered so far, in order.
    private(set) var elements: [Element] = []

    /// Whether the stream has finished.
    private(set) var isFinished = false

    /// Records `stream` until it finishes. The actor stays free to answer
    /// while this is suspended waiting for the next element.
    func record(_ stream: AsyncStream<Element>) async {
        for await element in stream {
            elements.append(element)
        }
        // A cancelled recording stopped listening; the stream did not end.
        isFinished = !Task.isCancelled
    }
}
