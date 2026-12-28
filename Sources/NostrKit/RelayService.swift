import Foundation
import CoreNostr
import Synchronization

/// An asynchronous stream of WebSocket messages.
///
/// This type alias simplifies working with WebSocket message streams
/// by providing a convenient way to iterate over incoming messages.
public typealias WebSocketStream = AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>

/// An async sequence wrapper for WebSocket connections.
///
/// SocketStream provides an AsyncSequence interface for WebSocket connections,
/// allowing you to use async/await patterns to handle incoming messages.
/// It automatically manages the WebSocket task lifecycle and message reception.
///
/// All stored properties are immutable after `init`, or kept behind a
/// `Mutex`, so the type is genuinely thread-safe without any `@unchecked
/// Sendable` escape hatch — the receive loop runs on URLSession's delegate
/// queue and only touches `Sendable` state (`continuation` and `task`).
final class SocketStream: AsyncSequence, Sendable {
    typealias AsyncIterator = WebSocketStream.Iterator
    typealias Element = URLSessionWebSocketTask.Message
    typealias PongHandler = @Sendable ((any Error)?) -> Void

    /// The pings that have not been answered yet.
    private struct Pings {
        var handlers: [UUID: PongHandler] = [:]
        /// Whether the socket is closed, and answers no ping any more.
        var isClosed = false
    }

    private let stream: WebSocketStream
    private let continuation: WebSocketStream.Continuation
    private let task: URLSessionWebSocketTask
    private let pings = Mutex(Pings())

    init(task: URLSessionWebSocketTask) {
        let (stream, continuation) = WebSocketStream.makeStream()
        self.stream = stream
        self.continuation = continuation
        self.task = task
        task.resume()
        receiveNext()
    }

    deinit {
        continuation.finish()
        giveUpOnPings()
    }

    func makeAsyncIterator() -> AsyncIterator {
        return stream.makeAsyncIterator()
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try await task.send(message)
    }

    /// Sends a WebSocket ping frame. The handler receives `nil` once the pong
    /// arrives, or the underlying error if the socket is dead or the handshake
    /// never completed.
    ///
    /// The handler fires exactly once, which is what makes ping usable both
    /// as a connect confirmation and a keepalive. URLSession alone does not
    /// see to that: of a task that is cancelled in the middle of its
    /// handshake, nothing more is heard. ``cancel()`` speaks for it.
    func ping(_ handler: @escaping PongHandler) {
        let ping = UUID()
        let isClosed = pings.withLock { pings in
            if !pings.isClosed {
                pings.handlers[ping] = handler
            }
            return pings.isClosed
        }
        guard !isClosed else {
            handler(URLError(.cancelled))
            return
        }

        task.sendPing { [weak self] error in
            self?.pings.withLock { $0.handlers.removeValue(forKey: ping) }?(error)
        }
    }

    func cancel() async throws {
        task.cancel(with: .goingAway, reason: nil)
        continuation.finish()
        giveUpOnPings()
    }

    /// Tells whoever is waiting for a pong that none is coming, now or later.
    private func giveUpOnPings() {
        let handlers = pings.withLock { pings in
            defer { pings = Pings(isClosed: true) }
            return pings.handlers.values
        }
        for handler in handlers {
            handler(URLError(.cancelled))
        }
    }

    private func receiveNext() {
        guard task.closeCode == .invalid else {
            continuation.finish()
            return
        }

        task.receive { [weak self] result in
            guard let self else { return }
            do {
                let message = try result.get()
                self.continuation.yield(message)
                self.receiveNext()
            } catch {
                self.continuation.finish(throwing: error)
            }
        }
    }
}

/// Errors that can occur when using RelayService.
public enum RelayServiceError: Error, Sendable {
    /// The provided URL is invalid
    case invalidURL(String)
    /// Connection failed
    case connectionFailed(Error)
    /// Message encoding failed
    case encodingFailed(Error)
    /// Message decoding failed
    case decodingFailed(Error)
    /// Authentication required but no authenticator provided
    case authenticationRequired
    /// Not connected to relay
    case notConnected
}

/// One WebSocket connection to one relay.
///
/// `RelayService` dials a relay, sends it events and requests, hands over
/// what it sends back on ``messages``, and answers its authentication
/// challenge (NIP-42). An event whose id or signature is wrong is discarded
/// before anyone sees it.
///
/// It does not dial again when the connection is lost: `RelayPool` does
/// that for many relays, ``ResilientRelayService`` for one. A connection
/// that has gone quiet is found out all the same. A ping goes out every 25
/// seconds, and a relay that does not answer it is hung up on, which ends
/// ``messages``.
///
/// ## Example Usage
/// ```swift
/// let relay = RelayService(url: "wss://relay.damus.io")
///
/// // Answer the relay's challenge, if it sends one
/// await relay.setAuthenticator { challenge in
///     try CoreNostr.authenticate(challenge: challenge, keyPair: keyPair)
/// }
///
/// try await relay.connect()
///
/// // One stream per connection: it ends when the connection does
/// let messages = await relay.messages
///
/// let note = try CoreNostr.createTextNote(keyPair: keyPair, content: "Hello!")
/// try await relay.publishEvent(note)
/// try await relay.subscribe(id: "notes", filters: [Filter(kinds: [1], limit: 20)])
///
/// for await message in messages {
///     switch message {
///     case .event(let subscriptionID, let event):
///         print("\(subscriptionID): \(event.content)")
///     case .ok(let eventID, let accepted, let reason):
///         print("\(eventID) accepted: \(accepted) \(reason ?? "")")
///     default:
///         break
///     }
/// }
/// ```
public actor RelayService {
    
    // MARK: - Properties
    
    /// The relay URL
    public let url: String

    /// Buffer size for the message stream, captured so `connect()` can rebuild
    /// the stream after a prior `disconnect()` with the same policy.
    private let bufferSize: Int

    /// How long `connect()` waits for the WebSocket handshake + first pong
    /// before giving up. Bounded by our own ping race, not URLRequest's
    /// `timeoutInterval` — that timer also governs idle reads and would kill
    /// a quiet relay connection between messages.
    private let connectTimeout: TimeInterval

    /// Interval between keepalive pings. NAT/firewall state and half-dead TCP
    /// connections are invisible to a socket that only ever reads: without
    /// traffic the connection can silently die and `receive` hangs until the
    /// OS-level timeout (minutes). A failed ping tears the connection down so
    /// consumers see the stream finish and can reconnect promptly.
    /// Set `0` to disable.
    private let pingInterval: TimeInterval

    /// How long a single keepalive ping may take before counting as failed.
    private let pingTimeout: TimeInterval = 10

    /// Whether an event the relay sends has to be authentic — carry the id
    /// its contents hash to, and a valid signature by the key it names — to
    /// be delivered on ``messages``.
    ///
    /// A relay can send anything under anyone's name; the signature is the
    /// only thing that ties an event to its author.
    public let verifiesEvents: Bool

    /// The WebSocket stream for this relay
    private var stream: SocketStream?

    /// The socket whose handshake is under way. Concurrent callers of
    /// ``connect()`` coalesce onto it instead of racing a second one, and
    /// ``disconnect()`` ends it.
    private var dialingStream: SocketStream?

    /// Handle to the listener Task, tracked so `disconnect()` can cancel it
    /// instead of letting it leak for the process lifetime.
    private var listenerTask: Task<Void, Never>?

    /// Handle to the keepalive Task for the current connection.
    private var keepaliveTask: Task<Void, Never>?

    /// Current authentication status
    private var authStatus: AuthenticationStatus = .notAuthenticated

    /// Id of the AUTH event most recently sent on this connection, until the
    /// relay's `OK` for it arrives. NIP-42 has relays answer an `AUTH` like
    /// an `EVENT`, and only that answer says whether we are authenticated.
    private var pendingAuthEventID: EventID?

    /// The challenge the relay most recently sent on this connection. It
    /// stays good for as long as the connection does, so it can be answered
    /// again; see ``authenticate()``.
    private var latestAuthChallenge: String?

    /// Authentication handler for NIP-42
    public var authenticator: ((AuthChallenge) async throws -> AuthResponse)?

    /// Sets the NIP-42 authentication handler.
    ///
    /// Actor-isolated stored properties can't be assigned from outside the
    /// actor, so this is the only way callers (including RelayPool) can
    /// install an authenticator.
    public func setAuthenticator(_ handler: (@Sendable (AuthChallenge) async throws -> AuthResponse)?) {
        authenticator = handler
    }

    /// Continuation for the current connection's message stream, or `nil`
    /// once that connection has ended.
    ///
    /// However a connection ends — ``disconnect()``, a socket error, the
    /// relay hanging up, a failed keepalive — the stream is finished (so
    /// consumers see their for-await terminate and can react to the drop)
    /// and this is cleared. `nil` is what tells the next ``connect()`` to
    /// build a new stream; a finished continuation left in place would hand
    /// every later connection a stream that can never deliver.
    private var messageContinuation: AsyncStream<RelayMessage>.Continuation?

    /// Backing storage for the public ``messages`` stream. Reassigned each
    /// time ``connect()`` builds a new stream after a connection ended.
    private var _messages: AsyncStream<RelayMessage>

    /// Stream of incoming relay messages.
    ///
    /// A stream lives exactly as long as one connection: it finishes when the
    /// connection ends, for whatever reason, and the next successful
    /// ``connect()`` starts a new one. Re-read this property after
    /// reconnecting; the prior stream is finished and no new values will
    /// arrive on it.
    ///
    /// Nothing is lost on the way to a reader that is merely slow. The
    /// stream buffers `bufferSize` messages; when those are unread, reading
    /// from the socket waits, which slows the relay down the way a full
    /// socket does. Only if no room is made for several seconds are messages
    /// dropped — the stream is then taken to be one nobody reads, and the
    /// connection is kept alive without it.
    public var messages: AsyncStream<RelayMessage> {
        _messages
    }

    /// Whether the relay is currently connected
    public var isConnected: Bool {
        stream != nil
    }

    /// Statistics for monitoring performance
    private var droppedMessageCount: Int = 0
    private var totalMessagesReceived: Int = 0

    /// How long a message waits for room in a full buffer before it is given
    /// up on — see ``deliver(_:from:)``.
    private var deliveryPatience: Duration = .seconds(5)

    /// Set when a message ran out of patience: whoever was to read
    /// ``messages`` is not reading. Until one gets through again, no message
    /// is waited for.
    private var isReaderAbsent = false

    /// Changes how long a message waits for room in a full buffer. For
    /// tests, which would otherwise wait out the whole of it.
    func setDeliveryPatience(_ patience: Duration) {
        deliveryPatience = patience
    }

    /// How many events this relay has sent that were not authentic, and were
    /// discarded for it. Always zero when ``verifiesEvents`` is off.
    ///
    /// A relay that is merely buggy can produce a few of these. A count that
    /// keeps growing is a relay making things up.
    public private(set) var rejectedEventCount: Int = 0

    /// Returns statistics about the relay connection
    ///
    /// `dropped` counts messages that were decoded and never delivered,
    /// because ``messages`` was not being read: see ``messages``.
    public var statistics: (received: Int, dropped: Int) {
        (totalMessagesReceived, droppedMessageCount)
    }

    // MARK: - Initialization

    /// Creates a new relay service for the specified URL
    /// - Parameters:
    ///   - url: The WebSocket URL of the relay
    ///   - bufferSize: Maximum number of messages to buffer (default: 100)
    ///   - connectTimeout: Seconds to wait for the handshake before `connect()` throws (default: 10)
    ///   - pingInterval: Seconds between keepalive pings; `0` disables keepalive (default: 25)
    ///   - verifiesEvents: Whether events that are not authentic are discarded
    ///     instead of delivered (default: `true`). Turn it off only if every
    ///     event is verified somewhere further on; nothing else stands
    ///     between a relay and what the app shows as someone's words.
    public init(
        url: String,
        bufferSize: Int = 100,
        connectTimeout: TimeInterval = 10,
        pingInterval: TimeInterval = 25,
        verifiesEvents: Bool = true
    ) {
        self.url = url
        self.bufferSize = bufferSize
        self.connectTimeout = connectTimeout
        self.pingInterval = pingInterval
        self.verifiesEvents = verifiesEvents

        // The first connection delivers on this stream, so `messages` can be
        // read before `connect()` is called.
        let (messages, continuation) = Self.makeMessageStream(bufferSize: bufferSize)
        self._messages = messages
        self.messageContinuation = continuation
    }

    /// Builds the stream one connection's relay messages are delivered on.
    private static func makeMessageStream(
        bufferSize: Int
    ) -> (stream: AsyncStream<RelayMessage>, continuation: AsyncStream<RelayMessage>.Continuation) {
        // Oldest first is kept, so that a message there is no room for is
        // handed back by `yield` and can be offered again: see
        // `deliver(_:from:)`.
        AsyncStream.makeStream(of: RelayMessage.self, bufferingPolicy: .bufferingOldest(max(bufferSize, 1)))
    }
    
    // MARK: - Connection Management
    
    /// Connects to the relay and confirms the socket is actually open.
    ///
    /// The WebSocket task is confirmed with a ping round-trip before this
    /// method returns, so a successful `connect()` means a live connection —
    /// not just a dial that may still fail. Concurrent callers coalesce onto
    /// the in-flight handshake.
    ///
    /// - Throws: RelayServiceError if the connection cannot be established
    ///   within the configured `connectTimeout`, or ``disconnect()`` is
    ///   called before it is.
    public func connect() async throws {
        guard !isConnected else { return }

        // Another caller is mid-handshake: wait for that dial to resolve
        // rather than racing a second socket for the same relay.
        if dialingStream != nil {
            try await waitForInFlightConnect()
            return
        }

        guard let wsURL = URL(string: url),
              wsURL.scheme == "ws" || wsURL.scheme == "wss" else {
            throw RelayServiceError.invalidURL(url)
        }

        let task = URLSession.shared.webSocketTask(with: wsURL)
        let socketStream = SocketStream(task: task)
        dialingStream = socketStream

        // Confirm the handshake with a ping round-trip. Without this the
        // socket "connects" optimistically and callers (like RelayPool's
        // health tracking) treat a dead relay as healthy until the first
        // send fails.
        do {
            try await Self.awaitPong(from: socketStream, timeout: connectTimeout)
        } catch {
            if dialingStream === socketStream {
                dialingStream = nil
            }
            try? await socketStream.cancel()
            throw error
        }

        // `disconnect()` can have come just as the relay picked up. The
        // socket is closed then, and another may be mid-handshake already.
        guard dialingStream === socketStream else {
            throw RelayServiceError.notConnected
        }
        dialingStream = nil

        // Every connection delivers on its own stream. The previous one was
        // finished and its continuation cleared when that connection ended
        // (see `endConnection()`), so build a fresh pair here. Only the very
        // first connection finds a live continuation — the one from `init`.
        if messageContinuation == nil {
            let (messages, continuation) = Self.makeMessageStream(bufferSize: bufferSize)
            _messages = messages
            messageContinuation = continuation
        }

        stream = socketStream

        // The listener is bound to this socket rather than to whatever
        // `stream` holds later, so it can tell when it has been superseded.
        // The handle is kept so `disconnect()` can cancel it.
        listenerTask = Task { [weak self] in
            await self?.listen(on: socketStream)
        }

        startKeepalive()
    }

    /// Waits for an in-flight `connect()` on this service to resolve, then
    /// mirrors its outcome: returns if it produced a live connection, throws
    /// otherwise, or once the caller is cancelled. Polling keeps this
    /// reentrancy-safe on the actor.
    private func waitForInFlightConnect() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let deadline = Duration.seconds(connectTimeout + 1)

        while clock.now - start < deadline {
            if isConnected { return }
            if dialingStream == nil {
                throw RelayServiceError.notConnected
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw RelayServiceError.connectionFailed(RelayError.timeout)
    }

    /// Races a ping round-trip against a timeout on the given socket.
    ///
    /// Exactly one outcome wins: the `Mutex` claim guarantees a single
    /// continuation resume even though the pong handler and the timeout can
    /// fire concurrently. On timeout the socket is cancelled, which forces
    /// URLSession to fail the pending ping handler — nothing leaks.
    private static func awaitPong(from socket: SocketStream, timeout: TimeInterval) async throws {
        let claimed = Mutex(false)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let claim: @Sendable () -> Bool = {
                claimed.withLock { alreadyClaimed in
                    if alreadyClaimed { return false }
                    alreadyClaimed = true
                    return true
                }
            }

            socket.ping { error in
                guard claim() else { return }
                if let error {
                    continuation.resume(throwing: RelayServiceError.connectionFailed(error))
                } else {
                    continuation.resume()
                }
            }

            Task {
                try? await Task.sleep(for: .seconds(timeout))
                guard claim() else { return }
                // Claiming before cancelling means the ping handler that fires
                // on cancellation is already a no-op.
                try? await socket.cancel()
                continuation.resume(throwing: RelayServiceError.connectionFailed(RelayError.timeout))
            }
        }
    }

    // MARK: - Keepalive

    private func startKeepalive() {
        keepaliveTask?.cancel()
        guard pingInterval > 0 else { return }

        keepaliveTask = Task { [weak self, pingInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(pingInterval))
                guard !Task.isCancelled, let self else { return }
                guard await self.sendKeepalivePing() else {
                    await self.keepaliveDidFail()
                    return
                }
            }
        }
    }

    /// Sends one keepalive ping. Returns false if the pong doesn't arrive
    /// within `pingTimeout` or the socket reports an error.
    private func sendKeepalivePing() async -> Bool {
        guard let stream else { return false }
        do {
            try await Self.awaitPong(from: stream, timeout: pingTimeout)
            return true
        } catch {
            return false
        }
    }

    /// A keepalive ping failed: the connection is dead even if the OS hasn't
    /// noticed yet. Cancel the socket so the listener loop finishes the
    /// message stream — consumers observe the termination and reconnect.
    ///
    /// A ping also fails when its connection is ended from here, which
    /// cancels the keepalive. The socket there is by now, if there is one,
    /// is then a later connection's.
    private func keepaliveDidFail() async {
        guard !Task.isCancelled, let stream else { return }
        relayLogger.warning("Keepalive ping failed for \(url) — tearing down connection")
        try? await stream.cancel()
    }

    /// Disconnects from the relay.
    ///
    /// The current ``messages`` stream finishes; a later ``connect()``
    /// delivers on a new one. A handshake that is still under way is ended
    /// as well: the relay may take seconds to answer it, and a `connect()`
    /// that follows is to have one of its own.
    public func disconnect() async {
        listenerTask?.cancel()
        listenerTask = nil

        // Reset state before the suspension below. The actor is reentrant, so
        // a `connect()` can run while the socket is closing; it has to find a
        // cleanly disconnected service, not one that is half torn down.
        let sockets = [stream, dialingStream].compactMap(\.self)
        dialingStream = nil
        endConnection()
        for socket in sockets {
            try? await socket.cancel()
        }
    }

    /// Clears everything that belongs to the current connection.
    ///
    /// Finishing the stream is how consumers learn the connection is gone.
    /// Clearing the continuation is what makes the next ``connect()`` build
    /// a new stream instead of reusing this finished one.
    private func endConnection() {
        stream = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        messageContinuation?.finish()
        messageContinuation = nil
        pendingAuthEventID = nil
        latestAuthChallenge = nil
        authStatus = .notAuthenticated
    }

    /// Ends the connection `socket` belonged to after it closed underneath
    /// us: a socket error, the relay hanging up, or a failed keepalive.
    ///
    /// Does nothing if that socket was already torn down or replaced, so a
    /// listener that outlives its connection can never end its successor.
    private func connectionDidEnd(_ socket: SocketStream) {
        guard stream === socket else { return }
        listenerTask = nil
        endConnection()
    }
    
    // MARK: - Message Sending
    
    /// Publishes an event to the relay
    /// - Parameter event: The event to publish
    /// - Throws: RelayServiceError if not connected or encoding fails
    public func publishEvent(_ event: NostrEvent) async throws {
        let message = ClientMessage.event(event)
        try await sendMessage(message)
    }
    
    /// Subscribes to events matching the specified filters
    /// - Parameters:
    ///   - id: The subscription ID
    ///   - filters: Array of filters for the subscription
    /// - Throws: RelayServiceError if not connected or encoding fails
    public func subscribe(id: String, filters: [Filter]) async throws {
        let message = ClientMessage.req(subscriptionId: id, filters: filters)
        try await sendMessage(message)
    }
    
    /// Closes a subscription
    /// - Parameter id: The subscription ID to close
    /// - Throws: RelayServiceError if not connected or encoding fails
    public func closeSubscription(id: String) async throws {
        let message = ClientMessage.close(subscriptionId: id)
        try await sendMessage(message)
    }
    
    /// Sends an authentication response: `["AUTH", <signed-event>]` (NIP-42).
    ///
    /// The relay answers with an `OK` for the event's id, as it would for an
    /// `EVENT`. ``authenticationStatus`` is `.authenticating` until that
    /// answer arrives and only then becomes `.authenticated` or `.failed`.
    ///
    /// - Parameter event: The signed auth event (kind 22242)
    /// - Throws: RelayServiceError if not connected, or if encoding or
    ///   sending fails
    public func sendAuth(_ event: NostrEvent) async throws {
        guard let stream = stream else {
            throw RelayServiceError.notConnected
        }

        let frame: String
        do {
            frame = try event.authFrame()
        } catch {
            throw RelayServiceError.encodingFailed(error)
        }

        pendingAuthEventID = event.id
        authStatus = .authenticating

        do {
            try await stream.send(.string(frame))
        } catch {
            // Leave a newer attempt, or a connection that ended while this
            // send was in flight, alone.
            if pendingAuthEventID == event.id {
                pendingAuthEventID = nil
                authStatus = .failed(reason: error.localizedDescription)
            }
            throw RelayServiceError.connectionFailed(error)
        }
    }
    
    // MARK: - Private Methods
    
    private func sendMessage(_ message: ClientMessage) async throws {
        guard let stream = stream else {
            throw RelayServiceError.notConnected
        }
        
        do {
            let jsonString = try message.encode()
            try await stream.send(.string(jsonString))
        } catch {
            throw RelayServiceError.encodingFailed(error)
        }
    }
    
    /// Reads frames from `socket` until it closes, then ends the connection
    /// that socket belonged to.
    private func listen(on socket: SocketStream) async {
        do {
            for try await message in socket {
                // `disconnect()` or a newer connection has taken over; frames
                // still buffered on this socket belong to no one.
                guard stream === socket else { return }
                await handleWebSocketMessage(message, from: socket)
            }
        } catch {
            relayLogger.warning("WebSocket error on \(url): \(error)")
        }

        connectionDidEnd(socket)
    }

    private func handleWebSocketMessage(_ message: URLSessionWebSocketTask.Message, from socket: SocketStream) async {
        switch message {
        case .string(let text):
            let relayMessage: RelayMessage
            do {
                relayMessage = try RelayMessage.decode(from: text)
            } catch {
                relayLogger.warning("Failed to decode message from \(url): \(error)")
                return
            }
            totalMessagesReceived += 1

            // Nothing a relay says about who wrote an event counts until the
            // signature has been checked, so a forgery goes no further than
            // this.
            if verifiesEvents, case .event(_, let event) = relayMessage,
               (try? KeyPair.verifyEvent(event)) != true {
                rejectedEventCount += 1
                if rejectedEventCount == 1 {
                    relayLogger.warning("\(url) sent an event whose id or signature does not verify; such events are discarded")
                }
                return
            }

            // The relay's verdict on an AUTH event we sent, if this is it.
            if case .ok(let eventId, let accepted, let reason) = relayMessage {
                resolveAuthentication(eventId: eventId, accepted: accepted, reason: reason)
            }

            await deliver(relayMessage, from: socket)

            // Answered last: the authenticator can suspend for a while (it may
            // reach into the user's key store), and nothing after it should
            // act on a connection that might be gone by then.
            if case .auth(let challenge) = relayMessage {
                await handleAuthChallenge(challenge, on: socket)
            }

        case .data(let data):
            relayLogger.debug("Received unexpected binary data from \(url): \(data.count) bytes")

        @unknown default:
            relayLogger.debug("Received unknown message type from \(url)")
        }
    }

    /// Hands a message to whoever reads ``messages``, waiting for room if
    /// the buffer between is full.
    ///
    /// A relay's messages are not things to throw away: an `OK` or an `EOSE`
    /// that went missing leaves a publish or a fetch waiting out its
    /// timeout, and a dropped event is simply not there. So when the reader
    /// is behind, this waits for it. Nothing more is read from the socket in
    /// the meantime, and a relay that sends faster than it is read from is
    /// held back by the socket filling up.
    ///
    /// The wait has an end. A reader that makes no room for
    /// ``deliveryPatience`` is taken not to be reading at all, and from then
    /// on what does not fit is dropped at once, and counted, until a message
    /// gets through again: the connection must not stop answering `AUTH`
    /// challenges because a stream is left unread.
    private func deliver(_ message: RelayMessage, from socket: SocketStream) async {
        var undelivered = message
        var pause = Duration.milliseconds(1)
        let deadline = ContinuousClock.now + deliveryPatience

        while stream === socket, let continuation = messageContinuation {
            switch continuation.yield(undelivered) {
            case .dropped(let returned):
                undelivered = returned
                guard !isReaderAbsent, ContinuousClock.now < deadline, !Task.isCancelled else {
                    if !isReaderAbsent {
                        isReaderAbsent = true
                        relayLogger.warning("Messages from \(url) are not being read; dropping them until they are")
                    }
                    droppedMessageCount += 1
                    return
                }
                try? await Task.sleep(for: pause)
                pause = min(pause * 2, .milliseconds(32))
            default:
                // Taken, or the stream has ended and there is no one to take it.
                isReaderAbsent = false
                return
            }
        }
    }

    /// Answers a NIP-42 challenge the relay sent on `socket`.
    private func handleAuthChallenge(_ challenge: String, on socket: SocketStream) async {
        latestAuthChallenge = challenge
        let authChallenge = AuthChallenge(challenge: challenge, relayURL: url)

        guard let authenticator = authenticator else {
            relayLogger.warning("Received auth challenge from \(url) but no authenticator set")
            authStatus = .authenticationRequired(challenge: authChallenge)
            return
        }

        authStatus = .authenticating

        let authResponse: AuthResponse
        do {
            authResponse = try await authenticator(authChallenge)
        } catch {
            relayLogger.error("Authentication failed for \(url)", error: error)
            if stream === socket {
                authStatus = .failed(reason: error.localizedDescription)
            }
            return
        }

        // A challenge is only good on the connection that issued it.
        guard stream === socket else { return }

        do {
            try await sendAuth(authResponse.event)
        } catch {
            relayLogger.error("Authentication failed for \(url)", error: error)
        }
    }

    /// Applies the relay's `OK` for the AUTH event we sent, if `eventId` is it.
    private func resolveAuthentication(eventId: EventID, accepted: Bool, reason: String?) {
        guard let pendingAuthEventID, pendingAuthEventID == eventId else { return }
        self.pendingAuthEventID = nil

        if accepted {
            authStatus = .authenticated(since: Date())
        } else {
            let reason = reason ?? "The relay rejected the authentication event"
            relayLogger.warning("Authentication rejected by \(url): \(reason)")
            authStatus = .failed(reason: reason)
        }
    }
}

// MARK: - NIP-42 AUTH Message

private extension NostrEvent {
    /// This event as a NIP-42 client message: `["AUTH", <signed-event-json>]`.
    ///
    /// CoreNostr's `ClientMessage` covers `EVENT`, `REQ` and `CLOSE`; `AUTH`
    /// is assembled here. An auth event sent as an `EVENT` authenticates
    /// nothing — relays never treat kind 22242 as a publishable event.
    func authFrame() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let eventJSON = String(decoding: try encoder.encode(self), as: UTF8.self)
        return #"["AUTH",\#(eventJSON)]"#
    }
}

// MARK: - RelayConnection

/// The per-relay connection surface RelayPool drives.
///
/// `RelayService` is the production conformance; tests inject scripted
/// connections to exercise the pool's reconnect/resubscribe behavior without
/// sockets. Keep this protocol in lockstep with what the pool actually needs —
/// it is deliberately narrower than `RelayService`'s full API.
protocol RelayConnection: Actor {
    nonisolated var url: String { get }
    var messages: AsyncStream<RelayMessage> { get }
    var isConnected: Bool { get }
    var authenticationStatus: AuthenticationStatus { get }
    func connect() async throws
    func disconnect() async
    func publishEvent(_ event: NostrEvent) async throws
    func subscribe(id: String, filters: [Filter]) async throws
    func closeSubscription(id: String) async throws
    func sendAuth(_ event: NostrEvent) async throws
    func setAuthenticator(_ handler: (@Sendable (AuthChallenge) async throws -> AuthResponse)?)
}

extension RelayService: RelayConnection {}

// MARK: - NIP-42 Authentication Support

extension RelayService {
    
    /// Creates an authenticator closure for use with RelayService
    /// - Parameter keyPair: The key pair to use for authentication
    /// - Returns: An authenticator closure
    public static func authenticator(using keyPair: KeyPair) -> (AuthChallenge) async throws -> AuthResponse {
        return { challenge in
            try CoreNostr.authenticate(challenge: challenge, keyPair: keyPair)
        }
    }
    
    /// Current authentication status
    public var authenticationStatus: AuthenticationStatus {
        authStatus
    }
    
    /// Answers the relay's most recent NIP-42 challenge again.
    ///
    /// With an authenticator set, challenges are answered as they arrive, so
    /// this is for when that did not happen or did not work: the
    /// authenticator was installed after the relay had already asked, or an
    /// earlier answer failed. A challenge stays valid for as long as the
    /// connection it arrived on, which is what makes answering it again
    /// legitimate. A relay that has not sent one on this connection has
    /// given nothing to answer; some only ask once a request needs it.
    ///
    /// - Returns: Whether there was a challenge to answer. What came of
    ///   answering it is reported by ``authenticationStatus``.
    /// - Throws: `RelayServiceError.authenticationRequired` if no
    ///   authenticator is set, `RelayServiceError.notConnected` if there is
    ///   no connection.
    @discardableResult
    public func authenticate() async throws -> Bool {
        guard authenticator != nil else {
            throw RelayServiceError.authenticationRequired
        }
        guard let stream else {
            throw RelayServiceError.notConnected
        }
        guard let challenge = latestAuthChallenge else {
            return false
        }

        await handleAuthChallenge(challenge, on: stream)
        return true
    }
}
