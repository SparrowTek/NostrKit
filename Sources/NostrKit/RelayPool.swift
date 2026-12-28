import Foundation
import CoreNostr

/// Errors that can occur in relay operations
public enum RelayError: Error, LocalizedError {
    case timeout
    case eventRejected(reason: String?)
    case connectionFailed(Error)
    case notConnected
    
    public var errorDescription: String? {
        switch self {
        case .timeout:
            return "Operation timed out"
        case .eventRejected(let reason):
            return "Event rejected: \(reason ?? "No reason provided")"
        case .connectionFailed(let error):
            return "Connection failed: \(error.localizedDescription)"
        case .notConnected:
            return "Not connected to relay"
        }
    }
}

/// A pool of relay connections that manages multiple relays with load balancing, health monitoring, and automatic failover.
///
/// The RelayPool provides high-level functionality for:
/// - Managing connections to multiple relays
/// - Automatic reconnection with exponential backoff
/// - Health monitoring and relay scoring
/// - Load balancing across healthy relays
/// - Broadcasting events to multiple relays
/// - Aggregating responses from multiple relays
///
/// ## Example
/// ```swift
/// let pool = RelayPool()
/// 
/// // Add relays
/// try await pool.addRelay(url: "wss://relay.damus.io")
/// try await pool.addRelay(url: "wss://relay.nostr.band")
/// 
/// // Connect to all relays
/// try await pool.connectAll()
/// 
/// // Publish an event to all connected relays
/// let event = try CoreNostr.createTextNote(keyPair: keyPair, content: "Hello, Nostr!")
/// let results = await pool.publish(event)
/// 
/// // Subscribe across all relays
/// let subscription = try await pool.subscribe(filters: [Filter(kinds: [1], limit: 50)])
/// for await event in await subscription.events {
///     print("Received event: \(event.content)")
/// }
/// ```
public actor RelayPool {
    
    // MARK: - Types
    
    /// Represents a relay in the pool with its connection and metadata
    public struct Relay: Sendable {
        /// The connection driving this relay. `RelayService` in production;
        /// tests inject scripted conformances to exercise pool behavior.
        let connection: any RelayConnection

        /// The production relay service backing this relay.
        ///
        /// `nil` only when a test injected a non-`RelayService` connection.
        public var service: RelayService? { connection as? RelayService }

        /// The relay URL
        public let url: String
        
        /// Current connection state
        public var state: ConnectionState = .disconnected
        
        /// Health score (0.0 to 1.0, where 1.0 is perfectly healthy)
        public var healthScore: Double = 1.0
        
        /// Number of consecutive connection failures
        public var failureCount: Int = 0
        
        /// Last successful connection time
        public var lastConnectedAt: Date?
        
        /// Last error encountered
        public var lastError: Error?
        
        /// Relay information from NIP-11
        public var info: RelayInformation?
        
        /// Custom relay metadata (e.g., read/write preferences from NIP-65)
        public var metadata: RelayMetadata?
        
        /// Statistics for this relay
        public var stats: RelayStatistics = RelayStatistics()

        /// Whether the relay is being dialed and can be counted on to be up
        /// in a moment. One that could not be reached the last time either
        /// cannot.
        var isExpected: Bool { state == .connecting && failureCount == 0 }
    }
    
    /// Relay connection states
    public enum ConnectionState: String, Sendable {
        case disconnected
        case connecting
        case connected
        case reconnecting
        case failed
    }
    
    /// Relay metadata for NIP-65 support
    public struct RelayMetadata: Sendable {
        public let read: Bool
        public let write: Bool
        public let isPrimary: Bool
        
        public init(read: Bool = true, write: Bool = true, isPrimary: Bool = false) {
            self.read = read
            self.write = write
            self.isPrimary = isPrimary
        }
    }
    
    /// Statistics for relay performance monitoring
    public struct RelayStatistics: Sendable {
        public var eventsReceived: Int = 0
        public var eventsSent: Int = 0
        public var subscriptionCount: Int = 0
        public var averageResponseTime: TimeInterval = 0
        public var uptime: TimeInterval = 0
        public var lastActivity: Date?
    }
    
    /// Result of publishing an event to multiple relays
    public struct PublishResult: Sendable {
        public let relay: String
        public let success: Bool
        public let message: String?
        public let error: Error?
    }

    /// The point at which ``publish(_:until:)`` returns to its caller.
    ///
    /// Either way the event is sent to every connected relay that accepts
    /// writes. The choice is only about how long the caller waits to hear
    /// back.
    public enum PublishCompletion: Sendable {
        /// Every relay has answered, or run out of time to.
        ///
        /// The results cover all of them, which is what a caller reporting
        /// per-relay outcomes wants, at the price of waiting for the slowest.
        case everyRelayAnswered

        /// One relay has accepted the event.
        ///
        /// For request/response traffic, where the reply can only travel
        /// through a relay that took the request, and a relay that is slow
        /// to acknowledge would otherwise hold up every exchange. The other
        /// relays still receive the event and are still scored on their
        /// answers; the results cover those that had answered by then. If no
        /// relay accepts, this returns once all of them have answered.
        case firstAcceptance
    }

    /// Options for relay pool behavior
    public struct Configuration: Sendable {
        /// Maximum number of relays to connect to simultaneously
        public let maxConnections: Int
        
        /// Initial reconnection delay in seconds
        public let initialReconnectDelay: TimeInterval
        
        /// Maximum reconnection delay in seconds
        public let maxReconnectDelay: TimeInterval
        
        /// Backoff multiplier for exponential backoff
        public let backoffMultiplier: Double
        
        /// Time to wait for relay responses before considering it unhealthy
        public let healthCheckTimeout: TimeInterval
        
        /// Minimum health score before relay is considered unhealthy
        public let minHealthScore: Double
        
        /// Whether to automatically reconnect on disconnection
        public let autoReconnect: Bool
        
        /// Whether to automatically discover relays from NIP-65
        public let autoDiscoverRelays: Bool
        
        /// Whether events relays send are checked — the id against the
        /// contents, the signature against the author — and discarded when
        /// they fail.
        ///
        /// On by default, and the reason everything built on the pool can
        /// take an event's author at its word. Turn it off only if every
        /// event is verified somewhere further on.
        public let verifiesEvents: Bool
        
        public init(
            maxConnections: Int = 10,
            initialReconnectDelay: TimeInterval = 1.0,
            maxReconnectDelay: TimeInterval = 300.0,
            backoffMultiplier: Double = 2.0,
            healthCheckTimeout: TimeInterval = 5.0,
            minHealthScore: Double = 0.5,
            autoReconnect: Bool = true,
            autoDiscoverRelays: Bool = true,
            verifiesEvents: Bool = true
        ) {
            self.maxConnections = maxConnections
            self.initialReconnectDelay = initialReconnectDelay
            self.maxReconnectDelay = maxReconnectDelay
            self.backoffMultiplier = backoffMultiplier
            self.healthCheckTimeout = healthCheckTimeout
            self.minHealthScore = minHealthScore
            self.autoReconnect = autoReconnect
            self.autoDiscoverRelays = autoDiscoverRelays
            self.verifiesEvents = verifiesEvents
        }
    }
    
    // MARK: - Properties
    
    /// All relays in the pool
    private var relays: [String: Relay] = [:]
    
    /// Active subscriptions
    private var subscriptions: [String: PoolSubscription] = [:]
    
    /// Pending OK responses tracked by relay URL and event ID
    private var pendingOKResponses: [String: [EventID: CheckedContinuation<PublishResult, Never>]] = [:]

    /// Monitor tasks per relay URL, so they can be cancelled when the relay
    /// is removed (or when the whole pool shuts down) instead of leaking.
    private var monitorTasks: [String: Task<Void, Never>] = [:]

    /// Identifies the monitor that belongs to each relay's current
    /// connection. A monitor whose connection has since been replaced is
    /// still running until it notices the old stream end, and by then it no
    /// longer speaks for the relay.
    private var currentMonitors: [String: UUID] = [:]

    /// Identifies the dial by which each relay is to be connected.
    ///
    /// A relay can be disconnected and dialed again while it is still being
    /// dialed, as when an app returns to the foreground in that moment. The
    /// earlier dial is under way until its connection says how it went, and
    /// by then it no longer speaks for the relay.
    private var currentDials: [String: UUID] = [:]

    /// Pending reconnection backoff tasks per relay URL. Tracked so an
    /// intentional disconnect, relay removal, or explicit connect can cancel
    /// the timer instead of letting it dial a relay nobody wants anymore.
    private var reconnectTasks: [String: Task<Void, Never>] = [:]

    /// Relays the caller deliberately disconnected. A monitor exiting for one
    /// of these URLs must NOT schedule an auto-reconnect — `disconnectAll()`
    /// means *stay down* until the caller connects again.
    private var intentionallyDisconnected: Set<String> = []

    /// How many connections in a row each relay has dropped before they had
    /// lasted ``provingTime``.
    ///
    /// A relay that lets clients in only to drop them has not been reached,
    /// whatever its handshake says. Counting only the dials that fail would
    /// have such a relay dialed again every ``Configuration/initialReconnectDelay``
    /// for as long as the pool lives.
    private var unprovenConnections: [String: Int] = [:]

    /// How long a connection has to last before the relay counts as reached.
    private var provingTime: TimeInterval = 10

    /// Changes how long a connection has to last to count. For tests, which
    /// cannot wait that long for one.
    func setProvingTime(_ time: TimeInterval) {
        provingTime = time
    }

    /// NIP-42 authenticator installed on every current and future relay.
    private var authenticator: (@Sendable (AuthChallenge) async throws -> AuthResponse)?

    /// Per-(subscription|relay) resubscribe attempts after a server-side
    /// CLOSED, so a relay that keeps closing us can't cause an infinite REQ
    /// loop. Reset when the relay (re)connects.
    private var closedResubscribeAttempts: [String: Int] = [:]

    /// Whoever is watching ``relayStates()``.
    private var stateObservers: [UUID: AsyncStream<[String: ConnectionState]>.Continuation] = [:]

    /// The picture ``relayStates()`` last showed its watchers, so that the
    /// same one is not shown twice in a row.
    private var announcedStates: [String: ConnectionState] = [:]

    /// How many pictures a reader of ``relayStates()`` can be behind before
    /// the oldest are let go.
    private static let relayStateBacklog = 32
    
    /// Configuration for the relay pool
    public let configuration: Configuration
    
    /// Delegate for relay pool events
    public weak var delegate: RelayPoolDelegate?

    /// Sets the delegate that is told about connections, health and
    /// subscriptions.
    ///
    /// The pool is an actor, so ``delegate`` cannot be assigned from outside
    /// it; this is how a delegate is installed.
    public func setDelegate(_ delegate: (any RelayPoolDelegate)?) {
        self.delegate = delegate
    }
    
    /// Currently connected relays
    public var connectedRelays: [Relay] {
        relays.values.filter { $0.state == .connected }
    }
    
    /// Healthy relays (connected with good health score).
    ///
    /// Advisory: use it to prefer relays when there is a choice. Publishing
    /// does not consult it — see ``publish(_:)``.
    public var healthyRelays: [Relay] {
        connectedRelays.filter { $0.healthScore >= configuration.minHealthScore }
    }

    /// Connected relays that accept writes.
    private var writableRelays: [Relay] {
        connectedRelays.filter { $0.metadata?.write ?? true }
    }

    /// The connection state of every relay in the pool, now and as it
    /// changes.
    ///
    /// Each call returns a stream of its own. It opens with the states as
    /// they are, and yields the whole picture again whenever a relay
    /// connects, drops, starts over, or is added to or removed from the
    /// pool. The keys are the relays' URLs as they were added:
    ///
    /// ```swift
    /// for await states in await pool.relayStates() {
    ///     isOnline = states.values.contains(.connected)
    /// }
    /// ```
    ///
    /// A relay is shown as connected once the pool's subscriptions have been
    /// sent to it, so whoever takes that as the moment to publish something
    /// also hears what comes back.
    ///
    /// The stream ends when the task reading it is cancelled. A reader that
    /// falls far behind is handed the most recent pictures rather than every
    /// one in between; the last one it gets is always how things stand.
    public func relayStates() -> AsyncStream<[String: ConnectionState]> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: [String: ConnectionState].self,
            bufferingPolicy: .bufferingNewest(Self.relayStateBacklog)
        )
        let id = UUID()
        stateObservers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeStateObserver(id) }
        }
        continuation.yield(announcedStates)
        return stream
    }

    private func removeStateObserver(_ id: UUID) {
        stateObservers[id] = nil
    }

    /// Tells everyone watching ``relayStates()`` how things stand, if that
    /// is not what they were told last.
    private func announceRelayStates() {
        let states = relays.mapValues(\.state)
        guard states != announcedStates else { return }
        announcedStates = states
        for observer in stateObservers.values {
            observer.yield(states)
        }
    }
    
    // MARK: - Initialization
    
    /// Creates a new relay pool with the specified configuration
    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }
    
    // MARK: - Relay Management
    
    /// Adds a relay to the pool
    /// - Parameters:
    ///   - url: The WebSocket URL of the relay
    ///   - metadata: Optional metadata for the relay
    /// - Returns: The added relay
    @discardableResult
    public func addRelay(url: String, metadata: RelayMetadata? = nil) throws -> Relay {
        guard Validation.isValidRelayURL(url) else {
            throw NostrError.invalidURI(uri: url, reason: "Invalid WebSocket URL format")
        }
        return try addRelay(
            url: url,
            metadata: metadata,
            connection: RelayService(url: url, verifiesEvents: configuration.verifiesEvents)
        )
    }

    /// Adds a relay backed by an explicit connection. Internal so tests can
    /// inject scripted `RelayConnection` conformances; the public overload
    /// always creates a real `RelayService`.
    @discardableResult
    func addRelay(url: String, metadata: RelayMetadata? = nil, connection: any RelayConnection) throws -> Relay {
        // Check if relay already exists
        if let existingRelay = relays[url] {
            return existingRelay
        }

        // Check max connections
        if relays.count >= configuration.maxConnections {
            throw NostrError.rateLimited(
                limit: configuration.maxConnections,
                resetTime: nil
            )
        }

        let relay = Relay(
            connection: connection,
            url: url,
            metadata: metadata
        )

        relays[url] = relay
        announceRelayStates()

        // Note: the monitor task is started in `connect(to:)`, not here.
        // RelayService recreates its message stream on each connect, so the
        // monitor must be (re)created per connection to use the fresh stream.

        return relay
    }
    
    /// Removes a relay from the pool
    /// - Parameter url: The URL of the relay to remove
    public func removeRelay(url: String) async {
        // Out of the pool first, before anything here suspends: a dial of
        // this relay that is under way, and a reconnect about to be
        // scheduled, then find it gone and stand down.
        guard let relay = relays.removeValue(forKey: url) else { return }
        announceRelayStates()

        // Cancel the monitor task so it doesn't try to read the relay after
        // we've removed it, and kill any pending reconnect timer.
        monitorTasks.removeValue(forKey: url)?.cancel()
        currentMonitors.removeValue(forKey: url)
        currentDials.removeValue(forKey: url)
        reconnectTasks.removeValue(forKey: url)?.cancel()
        intentionallyDisconnected.remove(url)
        unprovenConnections[url] = nil
        clearClosedResubscribeAttempts(for: url)

        // Clean up any pending OK responses
        if let pendingResponses = pendingOKResponses.removeValue(forKey: url) {
            for (_, continuation) in pendingResponses {
                continuation.resume(returning: PublishResult(
                    relay: url,
                    success: false,
                    message: "Relay removed",
                    error: RelayError.notConnected
                ))
            }
        }

        // Whatever state it is in. One that is still being dialed has a
        // socket too, or is about to, and nobody would ever close that.
        await relay.connection.disconnect()

        // Clean up subscriptions for this relay
        for subscription in subscriptions.values {
            await subscription.removeRelay(url: url)
        }
    }
    
    /// Connects to a specific relay
    /// - Parameter url: The URL of the relay to connect
    public func connect(to url: String) async throws {
        guard let connection = relays[url]?.connection else {
            throw NostrError.notFound(resource: "Relay with URL \(url)")
        }

        // An explicit connect always re-arms auto-reconnect for this relay.
        intentionallyDisconnected.remove(url)

        // A live connection stays live — re-dialing a healthy socket tears it
        // down mid-flight (cancelling handshakes and NIP-11 fetches) only to
        // rebuild what already worked.
        if relays[url]?.state == .connected { return }

        // A dial is already in flight — wait for it to resolve rather than
        // stomping the half-open socket with a second dial. Concurrent callers
        // (retry loops) all converge on the one dial.
        if relays[url]?.state == .connecting {
            try await waitForInFlightDial(url: url)
            return
        }

        let attempt = await beginDialing(url)
        try await dial(url, as: attempt, over: connection)
    }

    /// Begins to connect to relays of the pool, without waiting for any.
    ///
    /// When this returns, the relays count as being dialed, and what is asked
    /// of the pool next waits for their answers too, as
    /// ``PoolSubscription/hasReceivedStoredEvents`` describes. It is the call
    /// for an app that has come back to the foreground and wants to know what
    /// is new:
    ///
    /// ```swift
    /// await pool.disconnectAll()
    /// await pool.startConnecting()
    /// let notes = try await pool.fetchEvents(matching: filters, patience: 1)
    /// ```
    ///
    /// ``connectAll()`` would have the app wait for the slowest relay first.
    /// Called in a task of its own, it may not have begun by the time of the
    /// fetch, which would then take the first relay to be up for the only one.
    ///
    /// A relay that is connected, or is being dialed already, is left alone.
    /// One that cannot be reached is tried again as after any failed dial.
    ///
    /// - Parameter relayURLs: The relays to connect to, or `nil` for all of
    ///   them. One that is not in the pool is passed over.
    public func startConnecting(to relayURLs: [String]? = nil) async {
        for url in relayURLs ?? Array(relays.keys) {
            guard let relay = relays[url] else { continue }
            intentionallyDisconnected.remove(url)
            guard relay.state != .connected, relay.state != .connecting else { continue }

            let attempt = await beginDialing(url)
            Task { [weak self] in
                try? await self?.dial(url, as: attempt, over: relay.connection)
            }
        }
    }

    /// Marks the relay at `url` as being dialed, for everyone who looks and
    /// for the subscriptions that are waiting for it.
    ///
    /// - Returns: What identifies the dial that is to follow; see
    ///   ``currentDials``.
    private func beginDialing(_ url: String) async -> UUID {
        // `.reconnecting` means a backoff timer is pending, not a live dial —
        // the caller wants a connection NOW, so cancel the timer and dial.
        reconnectTasks.removeValue(forKey: url)?.cancel()

        // Whatever connection came before this dial is over, and its monitor
        // no longer speaks for the relay, even if it has not got round to
        // noticing yet. Left in charge, it would find the relay no longer
        // marked as disconnected on purpose, take the end of its own
        // connection for a loss in the middle of this dial, and leave a
        // reconnect timer behind for a connection that is about to be up.
        currentMonitors.removeValue(forKey: url)

        let attempt = UUID()
        currentDials[url] = attempt
        mutateRelay(url) { $0.state = .connecting }
        await expectOnSubscriptions(url)
        return attempt
    }

    /// Dials a relay that has been marked as being dialed, and sees to
    /// everything that depends on how that goes.
    ///
    /// - Parameter attempt: What ``beginDialing(_:)`` returned for this dial.
    private func dial(_ url: String, as attempt: UUID, over connection: any RelayConnection) async throws {
        do {
            await connection.setAuthenticator(authenticator)
            try await connection.connect()

            // The stream of the connection just made, taken here rather than
            // when its monitor gets to run. By then it could be a later
            // connection's — and cancelling a task ends the stream it is
            // reading, so a monitor reading its successor's stream would
            // take it down the moment it was replaced, leaving the relay
            // connected and silent.
            let messages = await connection.messages

            // The relay can have been taken out of the pool while it was
            // being dialed — and put back, as another connection. Either
            // way this one is nobody's any more.
            guard relays[url]?.connection === connection else {
                await connection.disconnect()
                throw NostrError.notFound(resource: "Relay with URL \(url)")
            }

            // Or the caller disconnected it while it was being dialed, just
            // as the relay picked up. It was asked to stay down.
            guard !intentionallyDisconnected.contains(url) else {
                await connection.disconnect()
                throw RelayError.notConnected
            }

            // Or it was disconnected and is being dialed again. That dial
            // sees to the relay; two of them would each start a monitor, on
            // what may be one stream.
            guard currentDials[url] == attempt else {
                try await waitForInFlightDial(url: url)
                return
            }

            // Connected from here on, and announced as such a little further
            // down, when the subscriptions are on it.
            mutateRelay(url, announcing: false) {
                $0.state = .connected
                $0.lastConnectedAt = Date()
                $0.failureCount = 0
                $0.lastError = nil
                $0.healthScore = 1.0
            }
            clearClosedResubscribeAttempts(for: url)

            // Start a fresh monitor for this connection. The previous monitor
            // (if any) has already exited because its message stream finished
            // when the prior connection dropped; we cancel defensively in case
            // it was still in-flight.
            let monitor = UUID()
            currentMonitors[url] = monitor
            monitorTasks[url]?.cancel()
            monitorTasks[url] = Task { [weak self] in
                await self?.monitorRelay(url: url, as: monitor, reading: messages)
            }

            // Re-attach every active subscription. On a RECONNECT this is what
            // keeps long-lived subscriptions alive — the previous socket's
            // REQs died with it, and a bunker that silently loses its request
            // subscription is deaf. On a first connect it attaches
            // subscriptions that were registered while this relay was down.
            await attachSubscriptions(to: url)
            announceRelayStates()

            // Fetched on the side. The information document is a courtesy,
            // served over HTTP by a server that may be slow or not there at
            // all, and a connection that is up is not made to wait for it.
            Task { [weak self] in
                await self?.fetchRelayInformation(for: url)
            }

            // Notify delegate
            await delegate?.relayPool(self, didConnectTo: url)

        } catch {
            // A failure of a connection the pool no longer has says nothing
            // about the relay it has now, if it has one. Nor is a relay that
            // was disconnected on purpose in the meantime one that failed.
            guard relays[url]?.connection === connection,
                  !intentionallyDisconnected.contains(url) else { throw error }

            // Nor is one that was disconnected and is being dialed again:
            // how that goes is what counts, for whoever asked for this too.
            guard currentDials[url] == attempt else {
                try await waitForInFlightDial(url: url)
                return
            }

            mutateRelay(url) {
                $0.state = .failed
                $0.lastError = error
                $0.failureCount += 1
            }
            await stopExpectingOnSubscriptions(url)

            // Update health score
            await updateHealthScore(for: url, eventType: .connectionFailure)

            // Schedule reconnection if enabled
            if configuration.autoReconnect {
                scheduleReconnection(for: url)
            }

            throw error
        }
    }

    /// Tells the subscriptions that are for the relay at `url` that it is
    /// being dialed: what it has stored is on its way too, and whoever waits
    /// for the stored events waits for those as well.
    private func expectOnSubscriptions(_ url: String) async {
        guard let relay = relays[url], relay.isExpected else { return }
        for subscription in subscriptions.values where subscription.reads(from: relay) {
            await subscription.relayIsBeingDialed(url)
        }
    }

    /// Tells the subscriptions that the relay at `url` is not going to be up
    /// after all.
    private func stopExpectingOnSubscriptions(_ url: String) async {
        for subscription in subscriptions.values {
            await subscription.relayWasNotReached(url)
        }
    }

    /// Waits for an in-flight dial on `url` to resolve.
    ///
    /// Returns once the relay reaches `.connected`; throws the dial's error if
    /// it resolves to a failure, or `RelayError.timeout` if it never resolves
    /// within the deadline. Sleeping yields the actor, so the owning dial makes
    /// progress while callers wait. A caller that is cancelled waits no longer.
    private func waitForInFlightDial(url: String, deadline: Duration = .seconds(15)) async throws {
        let clock = ContinuousClock()
        let start = clock.now

        while clock.now - start < deadline {
            switch relays[url]?.state {
            case .connected:
                return
            case .connecting, .reconnecting:
                try await Task.sleep(for: .milliseconds(100))
            case .failed, .disconnected:
                throw relays[url]?.lastError ?? RelayError.notConnected
            case nil:
                throw NostrError.notFound(resource: "Relay with URL \(url)")
            }
        }

        throw RelayError.timeout
    }

    /// Connects to all relays in the pool
    public func connectAll() async {
        await withTaskGroup(of: Void.self) { group in
            for url in relays.keys {
                group.addTask {
                    try? await self.connect(to: url)
                }
            }
        }
    }
    
    /// Disconnects from a specific relay and keeps it down.
    ///
    /// This is an *intentional* disconnect: auto-reconnect is suppressed for
    /// this relay until the next `connect(to:)`/`connectAll()`.
    /// - Parameter url: The URL of the relay to disconnect
    public func disconnect(from url: String) async {
        guard let connection = relays[url]?.connection else { return }

        // Mark BEFORE tearing down the socket: the monitor observes the
        // stream finishing and must already know this drop is deliberate.
        // And settle everything else before suspending, too. The relay can
        // be connected again meanwhile, by someone who has to find it
        // disconnected, and whose dial this must not write over.
        intentionallyDisconnected.insert(url)
        reconnectTasks.removeValue(forKey: url)?.cancel()
        unprovenConnections[url] = nil
        mutateRelay(url) { $0.state = .disconnected }

        // Clean up any pending OK responses
        if let pendingResponses = pendingOKResponses.removeValue(forKey: url) {
            for (_, continuation) in pendingResponses {
                continuation.resume(returning: PublishResult(
                    relay: url,
                    success: false,
                    message: "Relay disconnected",
                    error: RelayError.notConnected
                ))
            }
        }

        await connection.disconnect()
        if intentionallyDisconnected.contains(url) {
            await stopExpectingOnSubscriptions(url)
        }

        await delegate?.relayPool(self, didDisconnectFrom: url)
    }
    
    /// Disconnects from all relays
    public func disconnectAll() async {
        await withTaskGroup(of: Void.self) { group in
            for url in relays.keys {
                group.addTask {
                    await self.disconnect(from: url)
                }
            }
        }
    }
    
    // MARK: - Event Publishing
    
    /// Publishes an event to every connected relay that accepts writes.
    ///
    /// A relay's health score does not decide whether it is published to.
    /// Request/response traffic such as NIP-46 and NIP-47 only works if the
    /// event reaches the relay the other party is listening on, and a relay
    /// that turned down or failed to acknowledge earlier events is still the
    /// only route to whoever listens there. Relays also answer `OK false` for
    /// reasons that say nothing about the next event — `mute:` when nobody
    /// was subscribed to an ephemeral kind, `rate-limited:`,
    /// `auth-required:` — so skipping a relay on its record would silently
    /// drop traffic.
    ///
    /// - Parameter event: The event to publish
    /// - Returns: Results from each relay
    public func publish(_ event: NostrEvent) async -> [PublishResult] {
        await publish(event, until: .everyRelayAnswered)
    }

    /// Publishes an event to every connected relay that accepts writes,
    /// returning at the point `completion` names.
    ///
    /// See ``publish(_:)`` for which relays are published to, and
    /// ``PublishCompletion`` for the choice of when to return.
    ///
    /// - Parameters:
    ///   - event: The event to publish
    ///   - completion: How much of the relays' answers to wait for
    /// - Returns: Results from the relays that had answered on return
    public func publish(_ event: NostrEvent, until completion: PublishCompletion) async -> [PublishResult] {
        var targets = writableRelays

        // If nothing is connected, attempt to reconnect before giving up
        if targets.isEmpty {
            await reconnectDroppedRelays()
            targets = writableRelays
        }
        guard !targets.isEmpty else { return [] }

        // Each relay is published to from a task of its own, not from a task
        // group: a group does not let go of its caller until its slowest
        // child has finished, and that is the wait `.firstAcceptance` exists
        // to avoid. The tasks left running on return still deliver the event
        // and score the relay on its answer.
        let (results, continuation) = AsyncStream.makeStream(of: PublishResult.self)
        for relay in targets {
            Task {
                continuation.yield(await self.publishToRelay(event, relay: relay))
            }
        }

        var answered: [PublishResult] = []
        for await result in results {
            answered.append(result)
            if answered.count == targets.count { break }
            if completion == .firstAcceptance, result.success { break }
        }
        return answered
    }

    /// Dials every relay that is down without having been told to be.
    ///
    /// Unlike ``connectAll()``, this leaves alone the relays the caller
    /// disconnected on purpose. It is what a publish falls back on when
    /// nothing is connected, and a publish still in flight when the caller
    /// shuts the pool down must not bring the connections back up.
    private func reconnectDroppedRelays() async {
        let dropped = relays.keys.filter { !intentionallyDisconnected.contains($0) }
        await withTaskGroup(of: Void.self) { group in
            for url in dropped {
                group.addTask {
                    try? await self.connect(to: url)
                }
            }
        }
    }

    /// Publishes an event to specific relays
    /// - Parameters:
    ///   - event: The event to publish
    ///   - relayURLs: URLs of relays to publish to
    /// - Returns: Results from each relay
    public func publish(_ event: NostrEvent, to relayURLs: [String]) async -> [PublishResult] {
        let targetRelays = relayURLs.compactMap { url in
            relays[url]
        }.filter { relay in
            relay.state == .connected && (relay.metadata?.write ?? true)
        }
        
        return await withTaskGroup(of: PublishResult.self) { group in
            for relay in targetRelays {
                group.addTask {
                    await self.publishToRelay(event, relay: relay)
                }
            }
            
            var results: [PublishResult] = []
            for await result in group {
                results.append(result)
            }
            return results
        }
    }
    
    // MARK: - Subscriptions
    
    /// Creates a subscription across all readable relays.
    ///
    /// The subscription is registered with the pool first and attached to
    /// every currently-connected readable relay. Relays that are offline (or
    /// added later) pick the subscription up automatically when they connect —
    /// so subscribing while temporarily offline succeeds and goes live as
    /// relays come up, and reconnects transparently re-establish it.
    ///
    /// - Parameters:
    ///   - filters: Filters for the subscription
    ///   - id: Optional subscription ID (generated if not provided). A
    ///     subscription the pool already has under it is replaced, as a
    ///     relay replaces one on a `REQ` with an id it knows: the earlier
    ///     subscription is closed and its ``PoolSubscription/events`` end.
    /// - Returns: A pool subscription that aggregates events from all relays.
    ///   It delivers what its filters ask for; anything else a relay sends
    ///   under its id is dropped.
    /// - Throws: `NostrError.notFound` if the pool has no relays at all
    public func subscribe(
        filters: [Filter],
        id: String? = nil
    ) async throws -> PoolSubscription {
        guard !relays.isEmpty else {
            throw NostrError.notFound(resource: "No relays in pool")
        }
        return await openSubscription(filters: filters, id: id, on: nil)
    }

    /// Creates a subscription on some of the pool's relays and on no others.
    ///
    /// The `REQ` goes to the relays named, and stays with them: when one of
    /// them reconnects the subscription is taken up there again, and a relay
    /// that joins the pool later is not asked. This is how one pool serves
    /// questions that belong on different relays — a search on the relays
    /// that can search, someone's notes on the relays they write to.
    ///
    /// A relay that is named is asked whether or not its metadata marks it
    /// for reading: naming it is the more specific instruction.
    ///
    /// - Parameters:
    ///   - filters: Filters for the subscription
    ///   - id: Optional subscription ID (generated if not provided)
    ///   - relayURLs: The relays to ask, written as they were added to the
    ///     pool. Those that are not connected yet are asked when they are.
    /// - Returns: A pool subscription that aggregates events from the named relays
    /// - Throws: `NostrError.validationError` if no relay is named, or
    ///   `NostrError.notFound` if one that is named is not in the pool —
    ///   asking nobody is not a subscription, and would look like one that
    ///   found nothing.
    public func subscribe(
        filters: [Filter],
        id: String? = nil,
        relays relayURLs: [String]
    ) async throws -> PoolSubscription {
        guard !relayURLs.isEmpty else {
            throw NostrError.validationError(field: "relays", reason: "A subscription on named relays needs at least one")
        }
        if let stranger = relayURLs.first(where: { relays[$0] == nil }) {
            throw NostrError.notFound(resource: "Relay \(stranger) in the pool")
        }
        return await openSubscription(filters: filters, id: id, on: Set(relayURLs))
    }

    /// Registers a subscription and sends its `REQ` to the relays it is for
    /// that are connected right now; the rest attach on (re)connect via
    /// ``attachSubscriptions(to:)``.
    private func openSubscription(filters: [Filter], id: String?, on scope: Set<String>?) async -> PoolSubscription {
        let subscription = PoolSubscription(
            id: id ?? UUID().uuidString,
            filters: filters,
            pool: self,
            relayURLs: scope,
            expecting: relays.values.filter(\.isExpected)
        )

        // An id that is taken changes hands, as it does on a relay, where a
        // `REQ` replaces the subscription of the same id (NIP-01). The one
        // replaced is closed: nothing is routed to it any more, and left
        // open it would keep whoever reads its events waiting for good.
        let replaced = subscriptions.updateValue(subscription, forKey: subscription.id)
        await replaced?.close()

        // Closed, or replaced in turn, while the last one was being closed:
        // the id is no longer this subscription's to ask relays with.
        guard subscriptions[subscription.id] === subscription else { return subscription }

        let urls = connectedRelays
            .filter { subscription.reads(from: $0) }
            .map(\.url)
        await subscription.subscribeToRelays(urls)

        return subscription
    }
    
    /// Whether a relay that `subscription` is for is up, or may well be in a
    /// moment: it has not failed since it was last reached, and is not kept
    /// down on purpose.
    func mayAnswer(_ subscription: PoolSubscription) -> Bool {
        relays.values.contains { relay in
            subscription.reads(from: relay)
                && relay.failureCount == 0
                && !intentionallyDisconnected.contains(relay.url)
        }
    }

    /// Closes a subscription
    /// - Parameter id: The subscription ID to close
    public func closeSubscription(id: String) async {
        // Taken out before anything suspends: by the time the relays have
        // been told, the id may belong to a subscription opened since, and
        // that one is not this call's to remove.
        guard let subscription = subscriptions.removeValue(forKey: id) else { return }

        await subscription.close()
    }

    /// Closes `subscription`, unless its id has passed to another one since.
    ///
    /// For whoever holds a subscription and not just its id: an id can be
    /// taken over (see ``subscribe(filters:id:)``), and the subscription
    /// that took it is not theirs to close.
    func close(_ subscription: PoolSubscription) async {
        guard subscriptions[subscription.id] === subscription else { return }
        await closeSubscription(id: subscription.id)
    }

    // MARK: - Authentication (NIP-42)

    /// Installs a NIP-42 authenticator on every current and future relay in
    /// the pool. Relays that demand auth (AUTH challenges, `auth-required:`
    /// CLOSED reasons) are answered automatically once this is set.
    public func setAuthenticator(_ handler: (@Sendable (AuthChallenge) async throws -> AuthResponse)?) async {
        authenticator = handler
        for relay in relays.values {
            await relay.connection.setAuthenticator(handler)
        }
    }

    /// Convenience: authenticate to relays with the given key pair.
    public func setAuthenticator(keyPair: KeyPair) async {
        await setAuthenticator { challenge in
            try CoreNostr.authenticate(challenge: challenge, keyPair: keyPair)
        }
    }
    
    // MARK: - Private Methods

    /// Mutate the relay record at `url` atomically from within the actor's
    /// context. Centralizes the read-modify-write on `relays[url]` so callers
    /// never hold a stale struct copy across an `await` — a re-entrant update
    /// to the same dict (e.g. stats increments from `monitorRelay`) would
    /// otherwise be silently overwritten when the stale copy is written back.
    ///
    /// - Parameter announcing: Whether a change of state is passed on to
    ///   ``relayStates()`` at once. `false` when the caller does that itself
    ///   at a better moment.
    @discardableResult
    private func mutateRelay(_ url: String, announcing: Bool = true, _ body: (inout Relay) -> Void) -> Relay? {
        guard var relay = relays[url] else { return nil }
        body(&relay)
        relays[url] = relay
        if announcing {
            announceRelayStates()
        }
        return relay
    }

    private func publishToRelay(_ event: NostrEvent, relay: Relay) async -> PublishResult {
        let startTime = Date()
        var result = await sendAndAwaitAcknowledgement(of: event, to: relay)

        // NIP-42: a relay may refuse an event until the client has
        // authenticated. Its challenge travels with the refusal, and the
        // relay service answers challenges as they come, so the handshake is
        // already under way. Once it has gone through, the event that was
        // turned away is worth sending once more.
        if result.wasRefusedForLackOfAuthentication,
           authenticator != nil,
           await Self.becomesAuthenticated(relay.connection, within: .seconds(3)) {
            result = await sendAndAwaitAcknowledgement(of: event, to: relay)
        }

        // Update response time statistics
        if result.success {
            let responseTime = Date().timeIntervalSince(startTime)
            mutateRelay(relay.url) {
                $0.stats.averageResponseTime =
                    ($0.stats.averageResponseTime + responseTime) / 2
            }
        }

        // Score the outcome here, and only here, so every publish moves the
        // relay's health exactly once — up as well as down.
        if let healthEvent = Self.healthEvent(for: result) {
            await updateHealthScore(for: relay.url, eventType: healthEvent)
        }

        return result
    }

    /// Whether `connection` completes its NIP-42 handshake within `patience`.
    ///
    /// Not the pool's own business while it waits: whoever calls this from a
    /// task of its own does not have to hold the pool for that long.
    private static func becomesAuthenticated(_ connection: any RelayConnection, within patience: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: patience)

        while true {
            switch await connection.authenticationStatus {
            case .authenticated:
                return true
            case .failed, .restricted:
                return false
            case .notAuthenticated, .authenticationRequired, .authenticating:
                break
            }
            guard clock.now < deadline, (try? await Task.sleep(for: .milliseconds(50))) != nil else {
                return false
            }
        }
    }

    /// Sends `event` to one relay and waits for its `OK`, or for the time
    /// allowed for one to run out.
    private func sendAndAwaitAcknowledgement(of event: NostrEvent, to relay: Relay) async -> PublishResult {
        let relayURL = relay.url
        let eventId = event.id

        // Three paths can resume the continuation: the OK handler in `monitorRelay`,
        // the 5s timeout below, and the publish-failure branch. Because `publishEvent`
        // is an `await` on this actor, the OK handler can run (and remove+resume the
        // continuation) during that suspension. Every resume path must therefore claim
        // the continuation atomically via `removeValue(forKey:)`; whoever wins resumes
        // exactly once and everyone else becomes a no-op.
        return await withCheckedContinuation { (continuation: CheckedContinuation<PublishResult, Never>) in
            if pendingOKResponses[relayURL] == nil {
                pendingOKResponses[relayURL] = [:]
            }
            pendingOKResponses[relayURL]?[eventId] = continuation

            Task {
                do {
                    try await relay.connection.publishEvent(event)

                    mutateRelay(relayURL) {
                        $0.stats.eventsSent += 1
                        $0.stats.lastActivity = Date()
                    }

                    try? await Task.sleep(nanoseconds: 5_000_000_000) // 5s OK timeout

                    if let pending = pendingOKResponses[relayURL]?.removeValue(forKey: eventId) {
                        pending.resume(returning: PublishResult(
                            relay: relayURL,
                            success: false,
                            message: "Timeout waiting for OK response",
                            error: RelayError.timeout
                        ))
                    }
                } catch {
                    if let pending = pendingOKResponses[relayURL]?.removeValue(forKey: eventId) {
                        pending.resume(returning: PublishResult(
                            relay: relayURL,
                            success: false,
                            message: nil,
                            error: error
                        ))
                    }
                }
            }
        }
    }

    /// The effect a publish outcome has on the relay's health score.
    private static func healthEvent(for result: PublishResult) -> HealthEvent? {
        if result.success {
            return .publishSuccess
        }

        guard let error = result.error as? RelayError else {
            return .publishFailure
        }

        switch error {
        case .eventRejected:
            // The relay answered, and said no to this event.
            return .eventRejected
        case .notConnected:
            // The relay was disconnected or removed while the publish was in
            // flight — our doing, not a failing of the relay.
            return nil
        case .timeout, .connectionFailed:
            return .publishFailure
        }
    }
    
    /// Handles everything one connection of a relay delivers, until that
    /// connection ends.
    ///
    /// - Parameters:
    ///   - monitor: Identifies this monitor; see ``currentMonitors``.
    ///   - stream: The messages of the connection this monitor belongs to.
    ///     Each `connect()` mints a new stream, so the loop below lasts
    ///     exactly as long as that one connection.
    private func monitorRelay(url: String, as monitor: UUID, reading stream: AsyncStream<RelayMessage>) async {
        for await message in stream {
            // Stats update is done synchronously via the helper so any
            // concurrent mutation (e.g. `publishToRelay` bumping `eventsSent`)
            // isn't overwritten by a stale copy held across an await below.
            mutateRelay(url) { r in
                r.stats.lastActivity = Date()
                if case .event = message {
                    r.stats.eventsReceived += 1
                }
            }

            switch message {
            case .event(_, let event):
                if event.kind == EventKind.nwcResponse.rawValue {
                    poolLogger.debug("NWC response received - id: \(event.id.prefix(16)), from: \(event.pubkey.prefix(16))...")
                }
            case .notice(let notice):
                poolLogger.info("Notice from \(url): \(notice)")
            case .ok(let eventId, let accepted, let okMessage):
                if let pending = pendingOKResponses[url]?.removeValue(forKey: eventId) {
                    pending.resume(returning: PublishResult(
                        relay: url,
                        success: accepted,
                        message: okMessage,
                        error: accepted ? nil : RelayError.eventRejected(reason: okMessage)
                    ))
                }
                // Health is scored by `publishToRelay`, which owns the
                // outcome. An `OK` nobody is waiting on — the answer to an
                // AUTH event, or one that arrived after its timeout — is not
                // a publish result and must not count against the relay.
                if !accepted {
                    poolLogger.warning("Event rejected by \(url): \(okMessage ?? "No reason")")
                }
            case .closed(let subscriptionId, let closedMessage):
                poolLogger.info("Subscription \(subscriptionId) closed by \(url): \(closedMessage ?? "No reason")")
                await handleServerClosedSubscription(subscriptionId, on: url, reason: closedMessage)
            default:
                break
            }

            // Forward the message to the subscription it is for
            switch message {
            case .event(let subscriptionId, _), .eose(let subscriptionId):
                await subscriptions[subscriptionId]?.handleMessage(message, from: url)
            default:
                break
            }
        }

        // Connection dropped — this monitor task is done. Drop our handle so
        // a future `connect(to:)` doesn't see a stale entry, then optionally
        // schedule a reconnection that will spawn a fresh monitor on success.
        // A deliberate `disconnect(from:)` stays down: reconnecting after the
        // caller asked to disconnect would resurrect connections forever.
        //
        // All of that is this monitor's to do only while it is still the
        // relay's current one. If the relay has been connected again in the
        // meantime, the connection that just ended is not the one in use:
        // marking the relay disconnected would be wrong, and the reconnect it
        // schedules would tear the live connection down.
        guard currentMonitors[url] == monitor else { return }
        currentMonitors.removeValue(forKey: url)

        // Before the state changes: how long the connection lasted decides
        // how soon the relay is dialed again.
        noteConnectionEnded(for: url)

        mutateRelay(url) { $0.state = .disconnected }
        monitorTasks.removeValue(forKey: url)

        if configuration.autoReconnect && !intentionallyDisconnected.contains(url) {
            scheduleReconnection(for: url)
        }

        // Nothing more is coming from this relay on this connection, so a
        // subscription still waiting for its stored events stops waiting for
        // them. Last, because it suspends: everything above has to be
        // settled before anyone else gets a look at the pool.
        for subscription in subscriptions.values {
            await subscription.relayDidDisconnect(url)
        }
    }

    /// A relay closed one of our subscriptions server-side (CLOSED message).
    ///
    /// Left alone this deafens the subscription on that relay even though the
    /// socket is healthy — fatal for long-lived listeners like a NIP-46
    /// bunker. Retry a bounded number of times; an `auth-required:` reason
    /// waits for the NIP-42 handshake (driven by the relay service's
    /// authenticator) before re-REQ-ing.
    private func handleServerClosedSubscription(_ subscriptionId: String, on url: String, reason: String?) async {
        guard let subscription = subscriptions[subscriptionId] else { return }

        let attemptKey = "\(subscriptionId)|\(url)"
        let attempts = closedResubscribeAttempts[attemptKey, default: 0]
        guard attempts < 3 else {
            poolLogger.warning("Subscription \(subscriptionId) closed by \(url) \(attempts) times — not retrying")
            await subscription.relayDidCloseSubscription(url)
            return
        }
        closedResubscribeAttempts[attemptKey] = attempts + 1

        let authRequired = reason?.hasPrefix("auth-required:") == true
        if authRequired && authenticator == nil {
            poolLogger.warning("\(url) requires NIP-42 auth for subscription \(subscriptionId) but no authenticator is set")
            await subscription.relayDidCloseSubscription(url)
            return
        }

        // Detached so the monitor loop keeps draining messages while we wait
        // — among them the `OK` that completes the handshake a subscription
        // closed for lack of authentication is waiting for.
        guard authRequired, let connection = relays[url]?.connection else {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                await self?.finishClosedResubscribe(subscriptionId, on: url)
            }
            return
        }

        // The relay service answers the relay's challenge by itself. How
        // long that takes is the signer's affair — a remote one has to be
        // asked over relays of its own — so the `REQ` goes out again when
        // the relay has accepted the answer, not after a guess at how long
        // that might take.
        Task { [weak self] in
            let isAuthenticated = await Self.becomesAuthenticated(connection, within: Self.authenticationPatience)
            await self?.finishClosedResubscribe(subscriptionId, on: url, authenticated: isAuthenticated)
        }
    }

    /// How long a subscription closed for lack of authentication waits for
    /// the NIP-42 handshake to go through.
    private static let authenticationPatience: Duration = .seconds(10)

    /// The handshake a relay asked for by closing a subscription has ended,
    /// one way or the other.
    private func finishClosedResubscribe(_ subscriptionId: String, on url: String, authenticated: Bool) async {
        guard authenticated else {
            // The relay is not going to serve the subscription, and has sent
            // all it is going to: nobody should wait for more from it.
            poolLogger.warning("\(url) closed subscription \(subscriptionId) for lack of authentication, and none was established")
            await subscriptions[subscriptionId]?.relayDidCloseSubscription(url)
            return
        }
        await finishClosedResubscribe(subscriptionId, on: url)
    }

    private func finishClosedResubscribe(_ subscriptionId: String, on url: String) async {
        guard let subscription = subscriptions[subscriptionId] else { return }
        guard relays[url]?.state == .connected else { return }
        await subscription.attachRelay(url)
    }

    /// Re-attaches every active subscription to a relay that just
    /// (re)connected. REQs reusing a subscription id replace the previous
    /// server-side subscription, so this is safe on fresh connects too.
    private func attachSubscriptions(to url: String) async {
        guard let relay = relays[url] else { return }
        for subscription in subscriptions.values where subscription.reads(from: relay) {
            await subscription.attachRelay(url)
        }
    }

    private func clearClosedResubscribeAttempts(for url: String) {
        let suffix = "|\(url)"
        for key in closedResubscribeAttempts.keys where key.hasSuffix(suffix) {
            closedResubscribeAttempts.removeValue(forKey: key)
        }
    }
    
    /// Schedules a backoff-delayed reconnect as a tracked, cancellable task.
    ///
    /// Task-based (rather than sleeping inline) so intentional disconnects and
    /// relay removal can cancel a pending timer, and so repeated failures
    /// chain through fresh tasks instead of recursing through an ever-growing
    /// await stack during long outages.
    private func scheduleReconnection(for url: String) {
        guard !intentionallyDisconnected.contains(url) else { return }
        guard let updated = mutateRelay(url, { $0.state = .reconnecting }) else { return }
        // A timer that is running already will do. The relay is marked as
        // waiting for it all the same: that mark is what the timer looks for
        // when it fires, and without it the relay would stay down.
        guard reconnectTasks[url] == nil else { return }

        // One connection that did not last may be chance, and is dialed
        // again as soon as any other. From the second in a row on, each
        // counts like a dial that failed.
        let setbacks = updated.failureCount + max((unprovenConnections[url] ?? 0) - 1, 0)
        let delay = min(
            configuration.initialReconnectDelay * pow(configuration.backoffMultiplier, Double(setbacks)),
            configuration.maxReconnectDelay
        )

        reconnectTasks[url] = Task { [weak self] in
            try? await Task.sleep(for: .wait(seconds: delay))
            guard let self, !Task.isCancelled else { return }
            await self.performScheduledReconnect(for: url)
        }
    }

    /// Keeps count of the connections a relay drops before they have lasted.
    private func noteConnectionEnded(for url: String) {
        guard !intentionallyDisconnected.contains(url),
              let connectedAt = relays[url]?.lastConnectedAt,
              Date().timeIntervalSince(connectedAt) < provingTime else {
            // It lasted, or it was ended from here: the relay starts afresh.
            unprovenConnections[url] = nil
            return
        }
        unprovenConnections[url, default: 0] += 1
    }

    private func performScheduledReconnect(for url: String) async {
        reconnectTasks[url] = nil
        guard relays[url]?.state == .reconnecting else { return }
        // A failed dial schedules the next attempt itself (with an increased
        // failure count feeding the backoff).
        try? await connect(to: url)
    }
    
    /// Adjusts a relay's `healthScore` (0.0–1.0) by a per-event-type delta and
    /// notifies the delegate if the score crosses the unhealthy threshold.
    ///
    /// The weights are tuned so that a single connection failure (−0.3)
    /// dominates several successes (+0.05 each), which pushes chronically
    /// flaky relays below `configuration.minHealthScore` quickly while
    /// transient blips recover within a few successful operations. The score
    /// is clamped to `[0, 1]` on each update.
    ///
    /// The score is advisory. It feeds ``healthyRelays`` and the delegate
    /// callback; it never takes a connected relay out of ``publish(_:)``,
    /// because a relay that is skipped can never earn its score back.
    ///
    /// | Event                | Impact |
    /// |----------------------|--------|
    /// | connectionSuccess    | +0.10  |
    /// | connectionFailure    | −0.30  |
    /// | publishSuccess       | +0.05  |
    /// | publishFailure       | −0.10  |
    /// | subscriptionSuccess  | +0.05  |
    /// | subscriptionFailure  | −0.10  |
    /// | eventRejected        | −0.05  |
    /// | timeout              | −0.20  |
    private func updateHealthScore(for url: String, eventType: HealthEvent) async {
        let impact: Double
        switch eventType {
        case .connectionSuccess:
            impact = 0.1
        case .connectionFailure:
            impact = -0.3
        case .publishSuccess:
            impact = 0.05
        case .publishFailure:
            impact = -0.1
        case .subscriptionSuccess:
            impact = 0.05
        case .subscriptionFailure:
            impact = -0.1
        case .eventRejected:
            impact = -0.05
        case .timeout:
            impact = -0.2
        }

        guard let updated = mutateRelay(url, {
            $0.healthScore = max(0, min(1, $0.healthScore + impact))
        }) else { return }

        // Notify delegate if relay became unhealthy
        if updated.healthScore < configuration.minHealthScore {
            await delegate?.relayPool(self, relay: url, becameUnhealthyWithScore: updated.healthScore)
        }
    }
    
    /// Asks a relay what it says about itself (NIP-11) and keeps the answer
    /// in ``Relay/info``. A relay that has no document, or serves one that
    /// cannot be read, simply has none.
    private func fetchRelayInformation(for url: String) async {
        guard relays[url] != nil else { return }

        do {
            let information = try await RelayInformation.fetch(fromRelayAt: url)

            // Written back through the helper, and not through a copy of the
            // relay made before the request: it may have changed since.
            mutateRelay(url) { $0.info = information }
            relayLogger.debug("Fetched relay information for \(url): \(information.name ?? "Unknown")")
        } catch {
            relayLogger.debug("No relay information from \(url): \(error.localizedDescription)")
        }
    }
    
    private enum HealthEvent {
        case connectionSuccess
        case connectionFailure
        case publishSuccess
        case publishFailure
        case subscriptionSuccess
        case subscriptionFailure
        case eventRejected
        case timeout
    }
}

// MARK: - PoolSubscription

/// A subscription that aggregates events from multiple relays
public actor PoolSubscription {
    /// Cap on remembered event ids for deduplication. Long-lived
    /// subscriptions (a NIP-46 bunker listens for days) would otherwise grow
    /// this set without bound. Oldest ids are evicted first; a relay
    /// re-delivering an event older than the window re-yields it, which
    /// consumers already tolerate far better than unbounded memory growth.
    private static let maxSeenEventIds = 4096

    nonisolated public let id: String
    nonisolated public let filters: [Filter]

    /// The relays this subscription is limited to, or `nil` if it is open on
    /// every relay of its pool that is read from — see
    /// ``RelayPool/subscribe(filters:id:relays:)``.
    nonisolated public let relayURLs: Set<String>?
    private weak var pool: RelayPool?

    /// The relays this subscription's `REQ` is open on, and for each whether
    /// it has sent everything it had stored (its `EOSE`).
    private var relaySubscriptions: [String: Bool] = [:]

    /// The relays this subscription is about to be open on: they are being
    /// dialed, and its `REQ` goes out to each as soon as it is up.
    private var expectedRelays: Set<String>
    private var seenEventIds: Set<String> = []
    private var seenEventOrder: [String] = []
    private let eventSubject = AsyncStream<NostrEvent>.makeStream()

    /// How many events have been put on ``events`` so far.
    ///
    /// Read once the stored events are in, it says how many events make up
    /// the first load — which lets whoever reads the stream tell when it has
    /// caught up with it.
    private(set) var deliveredEventCount = 0

    /// Callers suspended in ``waitForStoredEvents(timeout:)``.
    private var storedEventsWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// Callers waiting for the first relay to have sent its stored events.
    private var firstAnswerWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var isClosed = false

    /// Stream of deduplicated events from all relays
    public var events: AsyncStream<NostrEvent> {
        eventSubject.stream
    }

    // MARK: Stored events

    /// Whether every relay this subscription is open on has sent all the
    /// events it had stored.
    ///
    /// It is `false` until the subscription has reached at least one relay —
    /// a subscription made while offline has not finished loading, it has
    /// not started — and goes back to `false` while a relay that reconnected
    /// sends its stored events again.
    ///
    /// A relay that is being dialed counts as one the subscription is open
    /// on: it is about to be. Right after an app was opened, the first relay
    /// to be up would otherwise speak for all of them. The exception is a
    /// relay that could not be reached the last time either. One that is
    /// down is dialed over and over, and would be waited for every time.
    public var hasReceivedStoredEvents: Bool {
        !relaySubscriptions.isEmpty && expectedRelays.isEmpty && relaySubscriptions.values.allSatisfy { $0 }
    }

    /// Waits until every relay this subscription is open on has sent the
    /// events it had stored.
    ///
    /// That is the moment a first load is complete: what arrives on
    /// ``events`` afterwards is new. A relay that is being dialed is waited
    /// for, as ``hasReceivedStoredEvents`` describes. A relay that
    /// disconnects before it is done, that cannot be reached, or that turns
    /// the subscription down, is not.
    ///
    /// - Parameter timeout: The longest to wait, in seconds, or `nil` to wait
    ///   for as long as it takes.
    /// - Returns: `true` once the stored events are in. `false` if the wait
    ///   timed out, the subscription was closed or the calling task was
    ///   cancelled first.
    @discardableResult
    public func waitForStoredEvents(timeout: TimeInterval? = nil) async -> Bool {
        guard !hasReceivedStoredEvents, !isClosed else { return hasReceivedStoredEvents }

        let waiter = UUID()
        let deadline = timeout.map { timeout in
            Task { [weak self] in
                try? await Task.sleep(for: .wait(seconds: timeout))
                await self?.finishWaiting(waiter, storedEventsReceived: false)
            }
        }
        defer { deadline?.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                storedEventsWaiters[waiter] = continuation
            }
        } onCancel: {
            Task { await self.finishWaiting(waiter, storedEventsReceived: false) }
        }
    }

    /// Waits for the stored events, without letting one slow relay hold up
    /// the rest.
    ///
    /// Returns when every relay the subscription is open on has sent what it
    /// had stored — or, once the first of them has, when `patience` more
    /// seconds have passed. `timeout` bounds the whole wait, and a relay that
    /// is being dialed counts, as they do in
    /// ``waitForStoredEvents(timeout:)``.
    ///
    /// For reads a person is waiting on: most relays answer within a few
    /// hundred milliseconds, and the one that takes five seconds, or never
    /// answers, should not decide how long a screen stays empty. What a slow
    /// relay sends after the return is still delivered on ``events``.
    ///
    /// - Returns: Whether every relay had answered by the time of the return.
    @discardableResult
    public func waitForStoredEvents(timeout: TimeInterval? = nil, patienceAfterFirst patience: TimeInterval) async -> Bool {
        let start = ContinuousClock.now
        guard await waitForFirstStoredEvents(timeout: timeout) else { return hasReceivedStoredEvents }
        guard !hasReceivedStoredEvents, !isClosed else { return hasReceivedStoredEvents }

        let elapsed = ContinuousClock.now - start
        let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let remaining = timeout.map { max($0 - elapsedSeconds, 0) } ?? patience
        return await waitForStoredEvents(timeout: min(patience, remaining))
    }

    /// Waits for the stored events of several subscriptions — one question,
    /// asked of several pools — as
    /// ``waitForStoredEvents(timeout:patienceAfterFirst:)`` does for one:
    /// once a relay has sent what it had stored for any of them, all the
    /// others get `patience` more seconds.
    ///
    /// - Returns: Whether every relay had answered by the time of the return.
    static func waitForStoredEvents(
        of subscriptions: [PoolSubscription],
        timeout: TimeInterval,
        patienceAfterFirst patience: TimeInterval
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + .wait(seconds: timeout)
        let isAnswered = await withTaskGroup(of: Bool.self) { group in
            for subscription in subscriptions {
                group.addTask { await subscription.waitForFirstStoredEvents(timeout: timeout) }
            }
            // One that ends without an answer leaves the others to wait for.
            for await isAnswered in group where isAnswered {
                group.cancelAll()
                return true
            }
            return false
        }
        guard isAnswered else { return false }

        let left = min(.wait(seconds: patience), clock.now.duration(to: deadline))
        return await withTaskGroup(of: Bool.self) { group in
            for subscription in subscriptions {
                group.addTask {
                    // Nobody to wait for, in a pool whose relays are all
                    // down: that is as much of an answer as there will be.
                    guard await subscription.mayBeAnswered else { return true }
                    return await subscription.waitForStoredEvents(timeout: left / .seconds(1))
                }
            }
            return await group.reduce(true) { $0 && $1 }
        }
    }

    /// Whether there is a relay that may still answer: one this subscription
    /// is open on, or could be in a moment.
    private var mayBeAnswered: Bool {
        get async { await pool?.mayAnswer(self) ?? false }
    }

    /// Whether any relay has sent all its stored events.
    private var hasFirstStoredEvents: Bool {
        relaySubscriptions.values.contains(true)
    }

    /// Waits until one relay has sent its stored events.
    private func waitForFirstStoredEvents(timeout: TimeInterval?) async -> Bool {
        guard !hasFirstStoredEvents, !isClosed else { return hasFirstStoredEvents }

        let waiter = UUID()
        let deadline = timeout.map { timeout in
            Task { [weak self] in
                try? await Task.sleep(for: .wait(seconds: timeout))
                await self?.finishWaitingForFirst(waiter, answered: false)
            }
        }
        defer { deadline?.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                firstAnswerWaiters[waiter] = continuation
            }
        } onCancel: {
            Task { await self.finishWaitingForFirst(waiter, answered: false) }
        }
    }

    private func finishWaitingForFirst(_ waiter: UUID, answered: Bool) {
        firstAnswerWaiters.removeValue(forKey: waiter)?.resume(returning: answered)
    }

    private func resumeFirstAnswerWaiters(answered: Bool) {
        let waiters = firstAnswerWaiters.values
        firstAnswerWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: answered)
        }
    }

    private func finishWaiting(_ waiter: UUID, storedEventsReceived: Bool) {
        storedEventsWaiters.removeValue(forKey: waiter)?.resume(returning: storedEventsReceived)
    }

    /// Lets everyone waiting for the stored events go, if they are all in —
    /// and those waiting for the first relay's, as soon as one relay's are.
    private func resumeWaitersIfStoredEventsReceived() {
        if hasFirstStoredEvents {
            resumeFirstAnswerWaiters(answered: true)
        }
        guard hasReceivedStoredEvents else { return }
        resumeWaiters(storedEventsReceived: true)
    }

    private func resumeWaiters(storedEventsReceived: Bool) {
        let waiters = storedEventsWaiters.values
        storedEventsWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: storedEventsReceived)
        }
    }

    // MARK: Relays

    /// - Parameter relays: The relays of the pool that are being dialed at
    ///   the moment. Those the subscription is for are waited for like the
    ///   ones it is open on.
    init(
        id: String,
        filters: [Filter],
        pool: RelayPool,
        relayURLs: Set<String>? = nil,
        expecting relays: [RelayPool.Relay] = []
    ) {
        self.id = id
        self.filters = filters
        self.pool = pool
        self.relayURLs = relayURLs
        expectedRelays = Set(relays.filter { Self.isRequest(for: relayURLs, meantFor: $0) }.map(\.url))
    }

    /// Whether this subscription's `REQ` belongs on `relay`: one of the
    /// relays it names, or, if it names none, any relay that is read from.
    nonisolated func reads(from relay: RelayPool.Relay) -> Bool {
        Self.isRequest(for: relayURLs, meantFor: relay)
    }

    private static func isRequest(for relayURLs: Set<String>?, meantFor relay: RelayPool.Relay) -> Bool {
        relayURLs?.contains(relay.url) ?? (relay.metadata?.read ?? true)
    }

    /// A relay this subscription is for has begun to be dialed.
    func relayIsBeingDialed(_ url: String) {
        guard !isClosed, relaySubscriptions[url] == nil else { return }
        expectedRelays.insert(url)
    }

    /// A relay that was being dialed is not going to be up, or not now.
    func relayWasNotReached(_ url: String) {
        guard expectedRelays.remove(url) != nil else { return }
        resumeWaitersIfStoredEventsReceived()
    }

    func subscribeToRelays(_ urls: [String]) async {
        for url in urls {
            await attachRelay(url)
        }
    }

    /// Sends this subscription's REQ to one connected relay.
    ///
    /// Called on initial subscribe AND every time a relay (re)connects —
    /// resetting the relay's EOSE flag so end-of-stored-events is tracked per
    /// connection, not per process lifetime. Re-REQ-ing an id the relay
    /// already knows simply replaces the server-side subscription (NIP-01).
    func attachRelay(_ url: String) async {
        guard relayURLs?.contains(url) ?? true else { return }
        guard let pool = pool else { return }
        guard let relay = await pool.getRelay(url), relay.state == .connected else {
            // Up a moment ago, and gone again.
            relayWasNotReached(url)
            return
        }
        // Nobody would ever close it there.
        guard !isClosed else { return }

        // Awaited from before the `REQ` goes out. The send suspends, and a
        // relay's answer can be handled before it returns; marking the relay
        // afterwards would then overwrite an `EOSE` that had already come
        // in, and leave the subscription waiting for one that had been and
        // gone.
        relaySubscriptions[url] = false
        expectedRelays.remove(url)
        do {
            try await relay.connection.subscribe(id: id, filters: filters)
        } catch {
            subscriptionLogger.warning("Failed to subscribe to \(url): \(error)")
            relaySubscriptions.removeValue(forKey: url)
            resumeWaitersIfStoredEventsReceived()
        }

        // Closed while the `REQ` was on its way: the relay was told before
        // it had heard of the subscription, and has to be told again — but
        // not if the id has passed to another subscription since, which is
        // the one it would close.
        if isClosed, await !pool.hasSubscription(id: id) {
            try? await relay.connection.closeSubscription(id: id)
        }
    }

    /// The connection to a relay ended. Whatever the relay had not sent yet
    /// is not coming, so it is no longer waited for; if it reconnects, it is
    /// attached again and starts over.
    func relayDidDisconnect(_ url: String) async {
        // The relay may be back, and attached again, by the time this runs.
        if let relay = await pool?.getRelay(url), relay.state == .connected { return }
        relaySubscriptions.removeValue(forKey: url)
        resumeWaitersIfStoredEventsReceived()
    }

    /// A relay closed this subscription and it is not going to be reopened
    /// there: the relay has sent all it is going to.
    func relayDidCloseSubscription(_ url: String) {
        guard relaySubscriptions[url] != nil else { return }
        relaySubscriptions[url] = true
        resumeWaitersIfStoredEventsReceived()
    }

    func handleMessage(_ message: RelayMessage, from url: String) async {
        // A relay this subscription was never opened on has nothing to say
        // about it, whatever subscription id it writes on what it sends.
        guard relayURLs?.contains(url) ?? true else { return }

        switch message {
        case .event(let subId, let event):
            if subId == id {
                // A relay answers a subscription with what was asked for.
                // What is not, is not delivered: whoever reads the events
                // relies on the filters they wrote, and a relay could
                // otherwise put any signed event in front of them.
                guard isAskedFor(event) else {
                    subscriptionLogger.debug("Dropped an event from \(url) that subscription \(id.prefix(8)) did not ask for")
                    return
                }
                // Deduplicate events, bounding the memory used to remember them
                if seenEventIds.insert(event.id).inserted {
                    seenEventOrder.append(event.id)
                    trimSeenEventsIfNeeded()
                    // Log NWC response events for debugging
                    if event.kind == EventKind.nwcResponse.rawValue {
                        subscriptionLogger.debug("Yielding NWC response - subId: \(id.prefix(8)), eventId: \(event.id.prefix(16))")
                    }
                    deliveredEventCount += 1
                    eventSubject.continuation.yield(event)
                }
            }

        case .eose(let subId):
            if subId == id {
                relaySubscriptions[url] = true
                resumeWaitersIfStoredEventsReceived()

                // Check if all relays have sent EOSE
                let allEOSE = relaySubscriptions.values.allSatisfy { $0 }
                if allEOSE, let pool = pool {
                    // All relays have sent their stored events
                    await pool.delegate?.relayPool(pool, subscription: id, receivedEOSEFromAllRelays: true)
                }
            }

        default:
            break
        }
    }

    /// Whether one of this subscription's filters asks for `event` (NIP-01).
    ///
    /// A search filter is judged by its other conditions: what a relay's
    /// index finds for the words cannot be told from here.
    private func isAskedFor(_ event: NostrEvent) -> Bool {
        filters.isEmpty || filters.contains { $0.matches(event) }
    }

    /// Evicts the oldest remembered event ids once the cap is exceeded.
    /// Trims in batches so the O(n) array compaction amortizes instead of
    /// running on every event at the cap.
    private func trimSeenEventsIfNeeded() {
        guard seenEventOrder.count > Self.maxSeenEventIds + 512 else { return }
        let overflow = seenEventOrder.count - Self.maxSeenEventIds
        for evicted in seenEventOrder.prefix(overflow) {
            seenEventIds.remove(evicted)
        }
        seenEventOrder.removeFirst(overflow)
    }

    func removeRelay(url: String) async {
        relaySubscriptions.removeValue(forKey: url)
        expectedRelays.remove(url)
        resumeWaitersIfStoredEventsReceived()
    }

    func close() async {
        isClosed = true

        // Whoever reads the events, or waits for the stored ones, is let go
        // whether or not the relays can still be told.
        defer {
            eventSubject.continuation.finish()
            resumeFirstAnswerWaiters(answered: hasFirstStoredEvents)
            resumeWaiters(storedEventsReceived: hasReceivedStoredEvents)
        }

        guard let pool = pool else { return }

        // Close subscription on all relays
        for url in relaySubscriptions.keys {
            if let relay = await pool.getRelay(url),
               relay.state == .connected {
                try? await relay.connection.closeSubscription(id: id)
            }
        }
    }
}

// MARK: - RelayPoolDelegate

/// Delegate protocol for relay pool events
public protocol RelayPoolDelegate: AnyObject, Sendable {
    /// Called when a relay connects successfully
    func relayPool(_ pool: RelayPool, didConnectTo relay: String) async
    
    /// Called when a relay disconnects
    func relayPool(_ pool: RelayPool, didDisconnectFrom relay: String) async
    
    /// Called when a relay becomes unhealthy
    func relayPool(_ pool: RelayPool, relay: String, becameUnhealthyWithScore score: Double) async
    
    /// Called when all relays in a subscription have sent EOSE
    func relayPool(_ pool: RelayPool, subscription: String, receivedEOSEFromAllRelays: Bool) async
}

// MARK: - Helper Extensions

extension RelayPool {
    /// Gets a relay by URL (internal use)
    func getRelay(_ url: String) -> Relay? {
        relays[url]
    }

    /// Whether a subscription is open under `id` (internal use)
    func hasSubscription(id: String) -> Bool {
        subscriptions[id] != nil
    }
}

// MARK: - Publish Outcomes

extension RelayPool.PublishResult {
    /// Whether the relay turned the event down because the client has not
    /// authenticated (NIP-42's `auth-required:` prefix).
    var wasRefusedForLackOfAuthentication: Bool {
        !success && message?.hasPrefix("auth-required:") == true
    }

    /// Whether the relay received the event and said no to it — as opposed
    /// to never having been reached, or not having answered.
    var wasRejectedByRelay: Bool {
        if case .eventRejected? = error as? RelayError { return true }
        return false
    }
}

extension Sequence where Element == RelayPool.PublishResult {
    /// Whether the event can have reached a relay: one accepted it, or one
    /// was sent it and has not said either way.
    ///
    /// A relay that is slow to acknowledge has usually passed the event on
    /// all the same, so for request/response traffic its silence is no reason
    /// to give up on the request — the wait for the response covers the case
    /// where it never comes. A refusal from every relay, or having none
    /// connected, is.
    var mayHaveBeenDelivered: Bool {
        contains { result in
            if result.success { return true }
            if case .timeout? = result.error as? RelayError { return true }
            return false
        }
    }
}
