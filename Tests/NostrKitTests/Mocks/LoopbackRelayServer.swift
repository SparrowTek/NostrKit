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

/// A scriptable relay: it records every text frame clients send and lets a
/// test push frames back or kill the connections on demand.
final class LoopbackRelayServer: Sendable {

    private struct State {
        var connections: [NWConnection] = []
        var receivedFrames: [String] = []
        var acceptedCount = 0
    }

    private let state = Mutex(State())
    private let listener: NWListener
    private let queue = DispatchQueue(label: "nostrkit.tests.loopback-relay")

    init() throws {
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
    }

    // MARK: - Scripting

    /// Sends a text frame to the most recently connected client.
    func send(_ text: String) {
        guard let connection = state.withLock({ $0.connections.last }) else { return }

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
                // request fails at once instead of waiting out its timeout.
                connection.cancel()
            case .cancelled:
                self.state.withLock { state in
                    state.connections.removeAll { $0 === connection }
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }

            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if let content, metadata?.opcode == .text {
                let text = String(decoding: content, as: UTF8.self)
                self.state.withLock { $0.receivedFrames.append(text) }
            }

            if error == nil {
                self.receive(on: connection)
            }
        }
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
