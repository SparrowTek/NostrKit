//
//  BrokerRelay.swift
//  NostrKitTests
//
//  A relay on the loopback interface that passes events on, for tests in which two real
//  relay pools talk to each other over real WebSockets.
//

import Foundation
import Network
import Synchronization
import CoreNostr

/// A relay on the loopback interface: enough of one for a signer and a client — or a
/// publisher and a reader — to talk through over real WebSockets.
///
/// It takes every event, says `OK`, and passes the event on to the subscriptions it
/// matches. By default it stores nothing, which is how a real relay may treat the ephemeral
/// events NIP-46 is made of, and the worst case for anything that has to survive one side
/// not listening. With `storesEvents` it also keeps what it is sent and answers a `REQ`
/// with what it has before `EOSE`.
final class BrokerRelay: Sendable {

    private struct Client {
        let connection: NWConnection
        var subscriptions: [String: [Filter]] = [:]
    }

    private struct State {
        var clients: [ObjectIdentifier: Client] = [:]
        var acceptedCount = 0
        var requestCount = 0
        var received: [NostrEvent] = []
        var stored: [NostrEvent] = []
        /// Events tagged for these public keys are accepted and go nowhere.
        var withheldRecipients: Set<String> = []
        /// When set, every event is turned down with this as the reason.
        var refusal: String?
    }

    private let storesEvents: Bool
    private let state = Mutex(State())
    private let listener: NWListener
    private let queue = DispatchQueue(label: "nostrkit.tests.broker-relay")

    init(storesEvents: Bool = false) throws {
        self.storesEvents = storesEvents

        let webSocket = NWProtocolWebSocket.Options()
        // The relay pool confirms a connection, and keeps it alive, with pings.
        webSocket.autoReplyPing = true

        let parameters = NWParameters.tcp
        // Loopback only: nothing leaves the machine.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)

        listener = try NWListener(using: parameters)
    }

    /// Starts listening.
    ///
    /// - Returns: The `ws://` address clients connect to.
    func start() async throws -> String {
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        // The listener reports several state changes; only the first that settles the
        // outcome may resume the continuation.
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

    /// Kills every open connection, the way a network drop does: the clients are told
    /// nothing and simply find the socket dead.
    func dropConnections() {
        let open = state.withLock { state in
            defer { state.clients.removeAll() }
            return state.clients.values.map(\.connection)
        }
        for connection in open {
            connection.cancel()
        }
    }

    // MARK: - What a test can see and arrange

    /// How many WebSocket connections have been accepted so far.
    var acceptedConnectionCount: Int {
        state.withLock { $0.acceptedCount }
    }

    /// How many `REQ`s have been received so far.
    var requestCount: Int {
        state.withLock { $0.requestCount }
    }

    /// How many subscriptions clients have open right now.
    var openSubscriptionCount: Int {
        state.withLock { $0.clients.values.reduce(0) { $0 + $1.subscriptions.count } }
    }

    /// Every event clients have published, in the order it arrived.
    var receivedEvents: [NostrEvent] {
        state.withLock { $0.received }
    }

    /// The events published by `pubkey`, in the order they arrived.
    func events(publishedBy pubkey: String) -> [NostrEvent] {
        receivedEvents.filter { $0.pubkey == pubkey }
    }

    /// From now on, events with a `p` tag for `pubkey` are accepted — the publisher gets its
    /// `OK` — and passed on to nobody: what happens to an ephemeral event whose recipient is
    /// not listening when it comes through.
    func withholdEvents(taggedFor pubkey: String) {
        state.withLock { _ = $0.withheldRecipients.insert(pubkey) }
    }

    /// Ends every ``withholdEvents(taggedFor:)``. What was withheld stays lost.
    func deliverEventsAgain() {
        state.withLock { $0.withheldRecipients.removeAll() }
    }

    /// From now on every event is turned down — `OK false` with `reason` — and neither
    /// stored nor passed on. `nil` goes back to accepting.
    func refuseEvents(because reason: String?) {
        state.withLock { $0.refusal = reason }
    }

    /// Puts `events` among the stored ones, as if they had been published earlier.
    func store(_ events: [NostrEvent]) {
        state.withLock { $0.stored.append(contentsOf: events) }
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }

            switch state {
            case .ready:
                // Only now has the WebSocket handshake completed.
                self.state.withLock {
                    $0.clients[id] = Client(connection: connection)
                    $0.acceptedCount += 1
                }
                self.receive(on: connection)
            case .failed:
                // Not a WebSocket client: the relay pool also asks a relay's address for its
                // NIP-11 document over plain HTTP. Hang up, so that the request fails at once.
                connection.cancel()
            case .cancelled:
                self.state.withLock { $0.clients[id] = nil }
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
                self.handle(content, from: connection)
            }

            if error == nil {
                self.receive(on: connection)
            }
        }
    }

    // MARK: - Messages

    private func handle(_ frame: Data, from connection: NWConnection) {
        guard let parts = try? JSONSerialization.jsonObject(with: frame) as? [Any],
              let type = parts.first as? String else { return }

        switch type {
        case "REQ":
            guard parts.count >= 2, let subscription = parts[1] as? String else { return }
            let filters = parts.dropFirst(2).compactMap { part -> Filter? in
                guard let json = try? JSONSerialization.data(withJSONObject: part) else { return nil }
                return try? JSONDecoder().decode(Filter.self, from: json)
            }
            let stored = state.withLock { state -> [NostrEvent] in
                state.clients[ObjectIdentifier(connection)]?.subscriptions[subscription] = filters
                state.requestCount += 1
                return Self.storedEvents(state.stored, matching: filters)
            }
            for event in stored {
                send(event, subscription: subscription, on: connection)
            }
            send(#"["EOSE","\#(subscription)"]"#, on: connection)

        case "CLOSE":
            guard parts.count >= 2, let subscription = parts[1] as? String else { return }
            state.withLock { $0.clients[ObjectIdentifier(connection)]?.subscriptions[subscription] = nil }

        case "EVENT":
            guard parts.count == 2,
                  let json = try? JSONSerialization.data(withJSONObject: parts[1]),
                  let event = try? JSONDecoder().decode(NostrEvent.self, from: json) else { return }
            if let refusal = state.withLock({ $0.refusal }) {
                state.withLock { $0.received.append(event) }
                send(#"["OK","\#(event.id)",false,"\#(refusal)"]"#, on: connection)
                return
            }
            send(#"["OK","\#(event.id)",true,""]"#, on: connection)
            deliver(event)

        default:
            break
        }
    }

    /// What a relay answers a `REQ` with from its store: per filter the newest first, cut
    /// off at the filter's limit; no event twice.
    private static func storedEvents(_ stored: [NostrEvent], matching filters: [Filter]) -> [NostrEvent] {
        var seen = Set<String>()
        var answer: [NostrEvent] = []
        for filter in filters {
            let matching = stored
                .filter { filter.matches($0) }
                .sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
            for event in matching.prefix(filter.limit ?? Int.max) where seen.insert(event.id).inserted {
                answer.append(event)
            }
        }
        return answer
    }

    private func deliver(_ event: NostrEvent) {
        let deliveries = state.withLock { state -> [(NWConnection, String)] in
            state.received.append(event)
            if storesEvents, !event.isEphemeral, !state.stored.contains(where: { $0.id == event.id }) {
                state.stored.append(event)
            }

            let recipients = event.tags.filter { $0.first == "p" }.compactMap { $0.dropFirst().first }
            guard state.withheldRecipients.isDisjoint(with: recipients) else { return [] }

            return state.clients.values.flatMap { client in
                client.subscriptions
                    .filter { $0.value.contains { $0.matches(event) } }
                    .map { (client.connection, $0.key) }
            }
        }
        for (connection, subscription) in deliveries {
            send(event, subscription: subscription, on: connection)
        }
    }

    private func send(_ event: NostrEvent, subscription: String, on connection: NWConnection) {
        guard let json = event.jsonString else { return }
        send(#"["EVENT","\#(subscription)",\#(json)]"#, on: connection)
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
}
