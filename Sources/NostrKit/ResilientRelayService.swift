import Foundation
import CoreNostr
import OSLog

private let logger = Logger(subsystem: "NostrKit", category: "ResilientRelayService")

/// A connection to one relay that is kept up.
///
/// A ``RelayService`` is one socket. When the socket dies its messages end,
/// and somebody has to dial again and ask the relay for everything again.
/// This type is that somebody: from ``connect()`` to ``disconnect()`` it
/// dials again whenever the connection is lost, waiting longer after each
/// failure; it sends the relay the subscriptions it was asked for once more;
/// and it goes on delivering on the same ``messages`` stream throughout.
///
/// It does not try for ever. When ``ResilienceConfiguration/maxAttempts``
/// attempts in a row have not reached the relay, its ``state`` is `.failed`,
/// and it tries again only when it is next asked to connect or to send.
///
/// `RelayPool` does this for many relays at once and removes the duplicates
/// between them. Use a `ResilientRelayService` when one relay is the whole
/// story.
///
/// ```swift
/// let relay = ResilientRelayService(url: "wss://relay.example.com")
/// try await relay.connect()
/// try await relay.subscribe(id: "feed", filters: [Filter(kinds: [1], limit: 20)])
///
/// for await message in await relay.messages {
///     if case .event(_, let event) = message {
///         print(event.content)
///     }
/// }
/// ```
public actor ResilientRelayService: RelayServiceProtocol {

    // MARK: - Properties

    /// The relay's WebSocket address.
    public let url: String

    private let baseService: RelayService
    private let config: ResilienceConfiguration
    private let bufferSize: Int

    private var connectionState: ConnectionState = .disconnected

    /// Whether a connection is wanted: from ``connect()`` until
    /// ``disconnect()``. A connection that is lost while it is wanted is
    /// dialed again.
    private var isWanted = false

    /// Counts the times ``disconnect()`` has run. Work that is started for
    /// one session carries its number and does nothing once the number has
    /// moved on: the actor is reentrant, so a dial, a retry or a message can
    /// come back from a suspension to find that the session it belonged to
    /// is over.
    private var session = 0

    /// The dial in progress, if there is one, so that callers who want a
    /// connection at the same moment share it.
    private var dial: Task<Void, any Error>?

    private var forwardingTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var informationTask: Task<Void, Never>?

    /// How many attempts the present run of retries has made.
    private var retryAttempts = 0

    /// How long a connection has to last before the relay counts as reached.
    ///
    /// A relay that lets a client in only to drop it has not been reached,
    /// whatever its handshake says. Until a connection has lasted this long
    /// the attempts go on being counted, so that the waits between them go
    /// on growing and the limit on them is still met.
    private var provingTime: TimeInterval = 10

    // MARK: Subscriptions

    private struct Subscription {
        let filters: [Filter]
        let recordedAt: Date

        /// Tells this record from one that replaces it under the same id,
        /// and the earlier of two from the later.
        let serial: UInt64

        /// The connection the relay was last asked on: see
        /// ``ResilientRelayService/connection``.
        var askedOn: Int?
    }

    /// What the relay has been asked for and not been told to stop sending:
    /// what it is asked for again after a reconnection.
    private var subscriptions: [String: Subscription] = [:]
    private var lastSerial: UInt64 = 0

    /// Counts the connections that have been set up. A subscription is asked
    /// for once on each. The call that made it and the connection that has
    /// just come up may both be about to ask; whichever gets there first
    /// marks the subscription with this number, and the other leaves it be.
    private var connection = 0

    // MARK: Messages

    private typealias Outlet = (stream: AsyncStream<RelayMessage>, continuation: AsyncStream<RelayMessage>.Continuation)

    /// Where messages are handed to the reader. One per session.
    private var outlet: Outlet

    /// Whether ``outlet`` has been finished by ``disconnect()``, so that the
    /// next ``connect()`` has to make a new one.
    private var isOutletFinished = false

    /// How long a message waits for room in a full buffer before it is given
    /// up on: see ``deliver(_:session:)``.
    private var deliveryPatience: Duration = .seconds(5)

    /// Set when a message ran out of patience: whoever was to read
    /// ``messages`` is not reading. Until one gets through again, no message
    /// is waited for.
    private var isReaderAbsent = false

    /// How many messages are waiting for room right now. While one is,
    /// nothing more is read from the relay, and its silence proves nothing.
    private var messagesInHand = 0

    // MARK: Heartbeat

    /// The subscriptions the service has opened to see whether the relay
    /// answers, and has not heard back about, oldest first. Only the last
    /// few are kept: an answer that is this late is not coming.
    private var pendingHeartbeats: [String] = []
    private static let rememberedHeartbeats = 8

    /// When the relay last sent anything at all.
    private var lastHeardFromRelay: ContinuousClock.Instant?

    // MARK: Statistics

    private var stats = ResilienceStatistics()
    private var connectedSince: Date?
    private var timeSpentReconnecting: TimeInterval = 0

    /// What the relay says about itself (NIP-11), once it has been asked.
    private var relayInfo: RelayInformation?

    // MARK: - Initialization

    /// - Parameters:
    ///   - url: The relay's WebSocket address (`wss://…`)
    ///   - config: How the connection is kept up: retries and their delays,
    ///     heartbeat, what is re-established after a reconnect
    ///   - bufferSize: The most messages kept for a reader that has fallen
    ///     behind. Reading from the relay waits when they are unread.
    ///   - verifiesEvents: Whether events that are not authentic are
    ///     discarded instead of delivered (default: `true`); see
    ///     ``RelayService/verifiesEvents``.
    public init(
        url: String,
        config: ResilienceConfiguration = .default,
        bufferSize: Int = 100,
        verifiesEvents: Bool = true
    ) {
        self.url = url
        self.config = config
        self.bufferSize = bufferSize
        self.baseService = RelayService(url: url, bufferSize: bufferSize, verifiesEvents: verifiesEvents)

        // The first session delivers on this stream, so that `messages` can
        // be read before `connect()` is called.
        self.outlet = Self.makeOutlet(bufferSize: bufferSize)
    }

    deinit {
        // Everything touched here is Sendable, so a nonisolated deinit may
        // read it. None of the tasks keeps the service alive, which is what
        // lets this run for a service that was never disconnected.
        forwardingTask?.cancel()
        retryTask?.cancel()
        heartbeatTask?.cancel()
        informationTask?.cancel()
        outlet.continuation.finish()
    }

    private static func makeOutlet(bufferSize: Int) -> Outlet {
        // The oldest are kept, so that a message there is no room for is
        // handed back by `yield` and can be offered again.
        AsyncStream.makeStream(of: RelayMessage.self, bufferingPolicy: .bufferingOldest(max(bufferSize, 1)))
    }

    // MARK: - Messages

    /// Everything the relay sends, from ``connect()`` until ``disconnect()``.
    ///
    /// The stream does not end when the connection drops: the relay is
    /// dialed again, and what it sends after that arrives here too. It ends
    /// with ``disconnect()``. A later ``connect()`` starts a new stream, so
    /// read this property again after connecting again.
    ///
    /// A reader that is slow loses nothing, because reading from the relay
    /// waits for it. Only a stream that nobody reads for several seconds has
    /// messages dropped, so that the connection can go on being looked after.
    ///
    /// The answers to the service's own heartbeat are not delivered here.
    public var messages: AsyncStream<RelayMessage> {
        outlet.stream
    }

    /// Changes how long a message waits for room in a full buffer. For
    /// tests, which would otherwise wait out the whole of it.
    func setDeliveryPatience(_ patience: Duration) {
        deliveryPatience = patience
    }

    /// Changes how long a connection has to last to count. For tests, which
    /// cannot wait that long for one.
    func setProvingTime(_ time: TimeInterval) {
        provingTime = time
    }

    // MARK: - Connection Management

    /// Connects to the relay, and keeps the connection up from then on.
    ///
    /// Does nothing if the connection is up. If it is being retried, this
    /// makes an attempt now instead of waiting for the next one.
    ///
    /// - Throws: ``RelayServiceError`` if the relay could not be reached now.
    ///   The service goes on trying all the same, as its configuration says,
    ///   until ``disconnect()``.
    public func connect() async throws {
        guard !connectionState.isConnected else { return }

        if !isWanted {
            isWanted = true
            if isOutletFinished {
                outlet = Self.makeOutlet(bufferSize: bufferSize)
                isOutletFinished = false
                isReaderAbsent = false
            }
        }
        let session = session

        // Whoever asks now gets an attempt now, and not when a retry's wait
        // is over.
        retryTask?.cancel()
        retryTask = nil
        retryAttempts = 0
        connectionState = .connecting(attempt: 1)

        do {
            try await establish(session: session)
        } catch {
            if session == self.session, isWanted, !connectionState.isConnected {
                logger.error("Could not connect to \(self.url): \(error)")
                scheduleRetry(session: session)
            }
            throw error
        }
    }

    /// Disconnects from the relay and stops keeping the connection up.
    ///
    /// ``messages`` ends. Subscriptions are remembered for a later
    /// ``connect()`` if the configuration asks for resubscription, and
    /// forgotten otherwise.
    public func disconnect() async {
        isWanted = false
        session += 1

        retryTask?.cancel()
        retryTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        forwardingTask?.cancel()
        forwardingTask = nil
        informationTask?.cancel()
        informationTask = nil
        // A dial in progress cannot be called off, only disowned: it finds
        // the session over when the relay has answered.
        dial = nil

        connectionState = .disconnected
        connectedSince = nil
        retryAttempts = 0
        pendingHeartbeats.removeAll()
        if !config.autoResubscribe {
            subscriptions.removeAll()
        }

        outlet.continuation.finish()
        isOutletFinished = true

        // Last, and the only suspension: everything above is in place before
        // anything else can run.
        await baseService.disconnect()
        logger.info("Disconnected from \(self.url)")
    }

    /// Drops the connection and dials again at once.
    ///
    /// ``messages`` goes on, and subscriptions are sent to the relay again
    /// if the configuration asks for resubscription. On a service that is
    /// not connecting or connected, this is ``connect()``.
    public func reconnect() async {
        guard isWanted else {
            try? await connect()
            return
        }
        let session = session

        retryTask?.cancel()
        retryTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        forwardingTask?.cancel()
        forwardingTask = nil
        retryAttempts = 0
        pendingHeartbeats.removeAll()
        connectedSince = nil
        connectionState = .connecting(attempt: 1)

        await baseService.disconnect()
        guard session == self.session, isWanted else { return }

        do {
            try await establish(session: session)
        } catch {
            guard session == self.session, isWanted, !connectionState.isConnected else { return }
            logger.error("Could not reconnect to \(self.url): \(error)")
            scheduleRetry(session: session)
        }
    }

    /// Brings a connection up, or joins the attempt that is doing so.
    private func establish(session: Int) async throws {
        // Setting a connection up twice would have two tasks read its
        // messages, and the one that gives way ends them for both.
        guard !connectionState.isConnected else { return }

        if let dial {
            try await dial.value
        } else {
            let attempt = Task { try await self.bringUp(session: session) }
            dial = attempt
            defer {
                if dial == attempt { dial = nil }
            }
            try await attempt.value
        }

        // Setting a connection up takes a while, and it can be lost again
        // before that is over. Whoever asked is not told it is there.
        guard session == self.session, connectionState.isConnected else {
            throw RelayServiceError.notConnected
        }
    }

    /// Dials the relay and, once it has answered, sets up everything a
    /// connection has: the reading of its messages, its subscriptions, its
    /// heartbeat.
    private func bringUp(session: Int) async throws {
        try await baseService.connect()
        let incoming = await baseService.messages

        guard session == self.session, isWanted else {
            // `disconnect()` ran while the relay was being dialed. The socket
            // this has produced is closed again, unless a later `connect()`
            // is already waiting for it.
            if !isWanted {
                await baseService.disconnect()
            }
            throw RelayServiceError.notConnected
        }

        connection += 1
        connectionState = .connected(since: Date())
        connectedSince = Date()
        lastHeardFromRelay = .now
        logger.info("Connected to \(self.url)")

        // Reading starts before anything is asked for, so that the answers
        // have somewhere to go.
        startForwarding(incoming, session: session)
        await resubscribe(session: session)
        startHeartbeat(session: session)
        startFetchingRelayInformation()
    }

    // MARK: - Authentication (NIP-42)

    /// Sets how the relay's authentication challenge is answered.
    ///
    /// A relay that wants to know who is asking sends a challenge, on
    /// connecting or when it is asked for something it does not give to
    /// everyone. With a handler set, the challenge is answered by itself, on
    /// this connection and on every one after it. It arrives on ``messages``
    /// either way.
    ///
    /// A subscription the relay has closed for want of authentication is
    /// not asked for again by itself: it arrives as `CLOSED`, and is
    /// subscribed to again by whoever reads that.
    public func setAuthenticator(_ handler: (@Sendable (AuthChallenge) async throws -> AuthResponse)?) async {
        await baseService.setAuthenticator(handler)
    }

    // MARK: - Sending

    /// Publishes an event to the relay, connecting first if nothing has yet.
    ///
    /// - Throws: ``RelayServiceError/notConnected`` if there is no connection
    ///   to send on. An event is not kept for later.
    public func publishEvent(_ event: NostrEvent) async throws {
        guard await ensureConnected() else {
            throw RelayServiceError.notConnected
        }

        try await baseService.publishEvent(event)
    }

    /// Asks the relay for the events that match `filters`, connecting first
    /// if nothing has yet.
    ///
    /// The subscription is remembered, and the relay is asked again after
    /// every reconnection, until ``closeSubscription(id:)`` or until the
    /// relay closes it itself. Subscribing again under an id replaces what
    /// was asked for under it.
    ///
    /// - Throws: ``RelayServiceError`` if the relay could not be asked and is
    ///   not going to be: it is not connected, and either nothing is bringing
    ///   the connection back or the configuration does not ask for
    ///   resubscription. While the connection is being brought back and
    ///   resubscription is on, this returns normally and the relay is asked
    ///   when it is there again.
    public func subscribe(id: String, filters: [Filter]) async throws {
        lastSerial += 1
        let serial = lastSerial
        subscriptions[id] = Subscription(filters: filters, recordedAt: Date(), serial: serial)

        do {
            guard await ensureConnected() else {
                throw RelayServiceError.notConnected
            }
            // A connection that came up for this call has asked already.
            try await ask(for: id, serial: serial)
        } catch {
            guard config.autoResubscribe, isComingBack else {
                // Unless it has been replaced in the meantime.
                if subscriptions[id]?.serial == serial {
                    subscriptions[id] = nil
                }
                throw error
            }
        }
    }

    /// Sends the relay the request for a subscription, unless the
    /// subscription has gone, has been replaced, or has been asked for on
    /// this connection already.
    private func ask(for id: String, serial: UInt64) async throws {
        let connection = connection
        guard let subscription = subscriptions[id], subscription.serial == serial,
              subscription.askedOn != connection else { return }

        // Marked before the request is on its way, so that nobody sends a
        // second one in the meantime.
        subscriptions[id]?.askedOn = connection
        do {
            try await baseService.subscribe(id: id, filters: subscription.filters)
        } catch {
            if subscriptions[id]?.serial == serial, subscriptions[id]?.askedOn == connection {
                subscriptions[id]?.askedOn = nil
            }
            throw error
        }
    }

    /// Tells the relay to stop sending for a subscription, and forgets it.
    ///
    /// On a relay that is not connected there is nothing to close: it forgot
    /// the subscription along with the connection.
    public func closeSubscription(id: String) async throws {
        subscriptions[id] = nil

        guard connectionState.isConnected else { return }
        try await baseService.closeSubscription(id: id)
    }

    /// Forgets subscriptions made longer ago than `age`, so that the relay is
    /// not asked for them again after a reconnection.
    ///
    /// They stay open on the relay for as long as the present connection
    /// lasts. To end one now, use ``closeSubscription(id:)``.
    public func pruneSubscriptions(olderThan age: TimeInterval) async {
        let cutoff = Date().addingTimeInterval(-age)
        subscriptions = subscriptions.filter { $0.value.recordedAt > cutoff }
    }

    /// Whether the connection is on its way back: wanted, and being dialed
    /// or waiting to be.
    private var isComingBack: Bool {
        isWanted && (dial != nil || retryTask != nil)
    }

    /// Whether there is a connection to send on, after dialing if nothing
    /// else is.
    private func ensureConnected() async -> Bool {
        if connectionState.isConnected { return true }

        if let dial {
            // Its outcome is the answer.
            try? await dial.value
        } else if retryTask == nil {
            // Never connected, disconnected, or given up on: try now.
            try? await connect()
        }
        return connectionState.isConnected
    }

    /// Asks the relay again for everything it was asked for before.
    private func resubscribe(session: Int) async {
        guard config.autoResubscribe, !subscriptions.isEmpty else { return }

        let remembered = subscriptions.sorted { $0.value.serial < $1.value.serial }
        logger.info("Asking \(self.url) for its \(remembered.count) subscriptions")

        for (id, subscription) in remembered {
            guard session == self.session, connectionState.isConnected else { return }

            do {
                // Not one that was closed or replaced while the earlier ones
                // were being sent, nor one that has asked for itself.
                try await ask(for: id, serial: subscription.serial)
            } catch {
                logger.error("Could not ask \(self.url) for subscription \(id): \(error)")
            }
        }
    }

    // MARK: - Receiving

    /// Reads one connection's messages until it ends, and then says so,
    /// unless it was ended from here.
    private func startForwarding(_ incoming: AsyncStream<RelayMessage>, session: Int) {
        forwardingTask?.cancel()
        forwardingTask = Task { [weak self] in
            for await message in incoming {
                guard let self else { return }
                await self.received(message, session: session)
            }

            // Whoever ends a connection on purpose cancels this task first.
            guard !Task.isCancelled else { return }
            await self?.connectionEnded(session: session)
        }
    }

    private func received(_ message: RelayMessage, session: Int) async {
        guard session == self.session else { return }

        // Whatever the relay says shows that it is there.
        lastHeardFromRelay = .now

        if let id = message.endedSubscriptionID, let heartbeat = pendingHeartbeats.firstIndex(of: id) {
            // The answer to the service's own question, and nobody else's
            // business. After `EOSE` the subscription is still open.
            pendingHeartbeats.remove(at: heartbeat)
            stats.totalHeartbeatsReceived += 1
            if case .eose = message {
                try? await baseService.closeSubscription(id: id)
            }
            return
        }

        if case .closed(let id, let reason) = message {
            // The relay has ended it. Asking again after a reconnection
            // would only be refused again; the reader is told, and decides.
            logger.warning("\(self.url) closed subscription \(id): \(reason ?? "no reason given")")
            subscriptions[id] = nil
        }

        await deliver(message, session: session)
    }

    /// Hands a message to whoever reads ``messages``, waiting for room if
    /// the buffer between is full.
    ///
    /// While this waits nothing more is read from the connection, so a
    /// reader that is behind holds the relay back instead of losing what it
    /// sent. The wait has an end: a reader that makes no room for
    /// ``deliveryPatience`` is taken not to be reading at all, and from then
    /// on what does not fit is dropped at once, until a message gets through
    /// again. The connection has to go on being looked after even if nobody
    /// reads what arrives on it.
    private func deliver(_ message: RelayMessage, session: Int) async {
        messagesInHand += 1
        defer { messagesInHand -= 1 }

        var undelivered = message
        var pause = Duration.milliseconds(1)
        let deadline = ContinuousClock.now + deliveryPatience

        while session == self.session {
            switch outlet.continuation.yield(undelivered) {
            case .dropped(let returned):
                undelivered = returned
                guard !isReaderAbsent, ContinuousClock.now < deadline, !Task.isCancelled else {
                    if !isReaderAbsent {
                        isReaderAbsent = true
                        logger.warning("Messages from \(self.url) are not being read; dropping them until they are")
                    }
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

    // MARK: - Losing the Connection

    /// The connection's messages have ended without anybody here having
    /// ended them: the relay hung up, the network went away, or the socket's
    /// keepalive went unanswered.
    private func connectionEnded(session: Int) {
        guard session == self.session, isWanted, connectionState.isConnected else { return }

        logger.warning("Connection to \(self.url) lost")
        forwardingTask = nil
        connectionWasLost(session: session)
    }

    /// The relay has not answered the heartbeat: the socket looks open and
    /// nothing comes out of it.
    private func heartbeatTimedOut(session: Int) async {
        guard session == self.session, isWanted, connectionState.isConnected else { return }

        logger.warning("\(self.url) has stopped answering; connecting again")

        // The stream of a socket like this may never end by itself. It is
        // no longer read, and the socket is closed from here, so that the
        // next dial opens a new one.
        forwardingTask?.cancel()
        forwardingTask = nil
        connectionWasLost(session: session)
        await baseService.disconnect()
    }

    /// Records the loss and sets about bringing the connection back.
    private func connectionWasLost(session: Int) {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        pendingHeartbeats.removeAll()

        // A connection that lasted shows that the relay can be reached, and
        // the attempts start from the beginning. One that did not is one
        // more attempt that has come to nothing.
        if let connectedSince, Date().timeIntervalSince(connectedSince) >= provingTime {
            retryAttempts = 0
        }

        stats.lastDisconnection = Date()
        connectionState = .disconnected
        connectedSince = nil

        // The relay has forgotten every subscription. If they are not to be
        // asked for again, so has the service.
        if !config.autoResubscribe {
            subscriptions.removeAll()
        }

        scheduleRetry(session: session)
    }

    // MARK: - Retrying

    /// Dials again, after a wait that grows with every failure, until the
    /// relay answers or the attempts the configuration allows are used up.
    private func scheduleRetry(session: Int) {
        guard retryTask == nil else { return }

        // The task holds the service only while it works, never while it
        // waits: a service nobody keeps is not kept alive by its retries.
        retryTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.beginRetry(session: session) else { return }
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, await self?.retry(session: session) == false else { return }
            }
        }
    }

    /// Announces the next attempt.
    ///
    /// - Returns: How long to wait before it, or `nil` if there is not to be
    ///   one.
    private func beginRetry(session: Int) -> TimeInterval? {
        guard !Task.isCancelled, session == self.session, isWanted, !connectionState.isConnected else { return nil }

        guard retryAttempts < config.maxAttempts else {
            logger.error("Giving up on \(self.url) after \(self.retryAttempts) attempts")
            connectionState = .failed(reason: "The relay could not be reached in \(retryAttempts) attempts")
            retryTask = nil
            return nil
        }

        retryAttempts += 1
        let delay = config.delay(forAttempt: retryAttempts)
        connectionState = .reconnecting(attempt: retryAttempts, nextRetry: Date().addingTimeInterval(delay))
        logger.info("Attempt \(self.retryAttempts) to reach \(self.url) again in \(delay) seconds")
        return delay
    }

    /// Makes one attempt.
    ///
    /// - Returns: Whether retrying is over: the connection is back, or it is
    ///   no longer this task's to bring back.
    private func retry(session: Int) async -> Bool {
        guard !Task.isCancelled, session == self.session, isWanted else { return true }
        guard !connectionState.isConnected else {
            retryTask = nil
            return true
        }

        let started = ContinuousClock.now
        do {
            try await establish(session: session)
        } catch {
            guard session == self.session, isWanted else { return true }
            stats.totalReconnections += 1
            stats.failedReconnections += 1
            logger.error("Attempt \(self.retryAttempts) to reach \(self.url) again failed: \(error)")
            return false
        }

        stats.totalReconnections += 1
        stats.successfulReconnections += 1
        stats.lastReconnection = Date()
        timeSpentReconnecting += (ContinuousClock.now - started) / .seconds(1)
        stats.averageReconnectionTime = timeSpentReconnecting / Double(stats.successfulReconnections)

        // A `connect()` that came in during the attempt has taken the
        // retrying over, and cancelled this task.
        if !Task.isCancelled {
            retryTask = nil
        }
        return true
    }

    // MARK: - Heartbeat

    /// Asks the relay every so often whether it is still there.
    ///
    /// The socket has a keepalive of its own, which catches a connection
    /// that has died. This catches a relay that keeps the socket open and
    /// has stopped answering on it.
    private func startHeartbeat(session: Int) {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        guard config.heartbeatInterval > 0 else { return }

        heartbeatTask = Task { [weak self, interval = config.heartbeatInterval, timeout = config.heartbeatTimeout] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let heartbeat = await self?.sendHeartbeat(session: session) else { return }

                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled, await self?.confirm(heartbeat, session: session) == true else { return }
            }
        }
    }

    /// A question put to the relay to see whether it answers.
    private struct Heartbeat {
        let id: String
        let sentAt: ContinuousClock.Instant
    }

    /// Asks the relay for nothing, which it has to answer.
    ///
    /// - Returns: The question, or `nil` if there is no connection of this
    ///   session to ask on.
    private func sendHeartbeat(session: Int) async -> Heartbeat? {
        guard session == self.session, connectionState.isConnected else { return nil }

        let heartbeat = Heartbeat(id: "heartbeat-" + UUID().uuidString, sentAt: .now)
        pendingHeartbeats.append(heartbeat.id)
        if pendingHeartbeats.count > Self.rememberedHeartbeats {
            pendingHeartbeats.removeFirst()
        }

        do {
            try await baseService.subscribe(id: heartbeat.id, filters: [Filter(limit: 0)])
        } catch {
            // A socket that will not take a frame is no connection.
            await heartbeatTimedOut(session: session)
            return nil
        }

        stats.totalHeartbeatsSent += 1
        return heartbeat
    }

    /// Whether the relay has been heard from since `heartbeat` went out. If
    /// it has not, the connection is taken for lost.
    private func confirm(_ heartbeat: Heartbeat, session: Int) async -> Bool {
        guard session == self.session, connectionState.isConnected else { return false }

        // A message that is waiting for the reader to make room came from
        // the relay, and holds up everything it has sent since: it is this
        // side that has fallen behind, and the relay is not judged by it.
        let wasHeard = lastHeardFromRelay.map { $0 >= heartbeat.sentAt } ?? false
        guard wasHeard || messagesInHand > 0 else {
            await heartbeatTimedOut(session: session)
            return false
        }

        // Alive, going by what else it sent, but silent on the question. In
        // case the relay did open a subscription for it, that is closed, so
        // that the questions do not use up what the relay allows a client.
        if pendingHeartbeats.contains(heartbeat.id) {
            try? await baseService.closeSubscription(id: heartbeat.id)
        }
        return true
    }

    // MARK: - NIP-11 Relay Information

    /// Asks for the relay's information document without making the
    /// connection wait for it: the document comes over HTTP, and a relay
    /// whose socket answers at once may take its time over that.
    private func startFetchingRelayInformation() {
        guard relayInfo == nil else { return }

        informationTask?.cancel()
        informationTask = Task { [weak self] in
            await self?.fetchRelayInformation()
        }
    }

    /// Asks the relay what it says about itself (NIP-11).
    ///
    /// The service does this by itself once it is connected. What it learns
    /// is in ``capabilities``; a relay that has no document, or serves one
    /// that cannot be read, has none.
    public func fetchRelayInformation() async {
        do {
            relayInfo = try await RelayInformation.fetch(fromRelayAt: url)
            logger.info("Fetched relay information for \(self.url)")
        } catch {
            logger.debug("No relay information from \(self.url): \(error)")
        }
    }

    /// What the relay says about itself, or `nil` if it has not said, or
    /// has not been asked yet.
    public var capabilities: RelayInformation? {
        relayInfo
    }

    /// Whether the relay says it supports a NIP. `false` until its
    /// information document has arrived.
    public func supportsNIP(_ nip: Int) -> Bool {
        relayInfo?.supports(nip: nip) ?? false
    }

    // MARK: - State

    /// Current connection state
    public var state: ConnectionState {
        connectionState
    }

    /// What the connection has been through since the service was created.
    public var statistics: ResilienceStatistics {
        var current = stats
        current.currentUptime = connectedSince.map { Date().timeIntervalSince($0) }
        return current
    }
}

// MARK: - RelayServiceProtocol

public protocol RelayServiceProtocol: Actor {
    var url: String { get }
    var messages: AsyncStream<RelayMessage> { get }

    func connect() async throws
    func disconnect() async
    func publishEvent(_ event: NostrEvent) async throws
    func subscribe(id: String, filters: [Filter]) async throws
    func closeSubscription(id: String) async throws
}

// MARK: - Relay Messages

private extension RelayMessage {
    /// The subscription a message is the end of: of its stored events
    /// (`EOSE`), or of all of it (`CLOSED`).
    var endedSubscriptionID: String? {
        switch self {
        case .eose(let id), .closed(let id, _): id
        default: nil
        }
    }
}
