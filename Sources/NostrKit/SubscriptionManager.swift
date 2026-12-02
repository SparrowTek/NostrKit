import Foundation
import CoreNostr

/// Manages multiple subscriptions efficiently with automatic renewal, caching, and optimization.
///
/// SubscriptionManager provides high-level subscription management with features like:
/// - Automatic subscription renewal
/// - Result caching and deduplication
/// - EOSE tracking for data loading
/// - Automatic cleanup of subscriptions nobody reads any more
///
/// Every subscription is its own request to the relays and receives every
/// event that matches its filters, whatever other subscriptions have
/// received.
///
/// ## Example
/// ```swift
/// let manager = SubscriptionManager(relayPool: pool, cache: cache)
/// 
/// // Create a managed subscription
/// let subscription = try await manager.subscribe(
///     query: QueryBuilder().kinds(.textNote).limit(50),
///     options: .init(autoRenew: true, cacheResults: true)
/// )
/// 
/// // Listen for events
/// for await event in subscription.events {
///     print("New event: \(event.content)")
/// }
/// ```
public actor SubscriptionManager {
    
    // MARK: - Types
    
    /// A managed subscription with additional features
    ///
    /// A value of this type is a snapshot: ``lastActivity``, ``isEOSE`` and
    /// ``eventCount`` are as they were when it was handed out. Ask the
    /// manager again, with ``SubscriptionManager/subscription(id:)``, for
    /// how they stand now.
    public struct ManagedSubscription: Sendable {
        /// Unique subscription ID
        public let id: String
        
        /// The underlying pool subscription
        public let poolSubscription: PoolSubscription
        
        /// Original filters
        public let filters: [Filter]
        
        /// Subscription options
        public let options: SubscriptionOptions
        
        /// Creation time
        public let createdAt: Date
        
        /// Last activity time
        public var lastActivity: Date
        
        /// Whether EOSE has been received from all relays
        public var isEOSE: Bool = false
        
        /// Number of events received
        public var eventCount: Int = 0
        
        /// Stream of events from this subscription
        public let events: AsyncStream<NostrEvent>
        
        /// Continuation for the event stream
        fileprivate let continuation: AsyncStream<NostrEvent>.Continuation
    }
    
    /// Options for subscription behavior
    public struct SubscriptionOptions: Sendable {
        /// Whether to automatically renew the subscription
        public let autoRenew: Bool
        
        /// Whether to cache received events
        public let cacheResults: Bool
        
        /// Whether an event the subscription has already delivered is dropped
        /// when a relay sends it again, as relays do with their stored events
        /// when a subscription is renewed.
        public let deduplicate: Bool
        
        /// How long a subscription that does not renew itself may go without
        /// an event before it is closed, in seconds.
        ///
        /// A subscription with ``autoRenew`` is meant to stay open however
        /// quiet it is, and is never closed for this.
        public let inactivityTimeout: TimeInterval
        
        /// Whether to automatically close after EOSE
        public let closeAfterEOSE: Bool
        
        /// Maximum number of events to buffer for a consumer that has fallen
        /// behind. Beyond it, the oldest are dropped.
        public let maxBufferSize: Int
        
        /// Priority for subscription ordering
        public let priority: SubscriptionPriority
        
        public init(
            autoRenew: Bool = true,
            cacheResults: Bool = true,
            deduplicate: Bool = true,
            inactivityTimeout: TimeInterval = 300, // 5 minutes
            closeAfterEOSE: Bool = false,
            maxBufferSize: Int = 1000,
            priority: SubscriptionPriority = .normal
        ) {
            self.autoRenew = autoRenew
            self.cacheResults = cacheResults
            self.deduplicate = deduplicate
            self.inactivityTimeout = inactivityTimeout
            self.closeAfterEOSE = closeAfterEOSE
            self.maxBufferSize = maxBufferSize
            self.priority = priority
        }
        
        /// Default options for real-time subscriptions
        public static let realtime = SubscriptionOptions(
            autoRenew: true,
            cacheResults: true,
            closeAfterEOSE: false,
            priority: .high
        )
        
        /// Default options for one-time queries
        public static let oneTime = SubscriptionOptions(
            autoRenew: false,
            cacheResults: true,
            closeAfterEOSE: true,
            priority: .normal
        )
        
        /// Default options for background sync
        public static let background = SubscriptionOptions(
            autoRenew: true,
            cacheResults: true,
            inactivityTimeout: 600,
            priority: .low
        )
    }
    
    /// Subscription priority levels
    public enum SubscriptionPriority: Int, Sendable, Comparable {
        case low = 0
        case normal = 1
        case high = 2
        case critical = 3
        
        public static func < (lhs: SubscriptionPriority, rhs: SubscriptionPriority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }
    
    /// Statistics about managed subscriptions
    public struct Statistics: Sendable {
        public let activeSubscriptions: Int
        public let totalEventsReceived: Int
        public let cachedEvents: Int
        public let duplicatesFiltered: Int
        public let subscriptionsMerged: Int
        public let oldestSubscription: Date?
        public let averageEventsPerSubscription: Double
    }
    
    // MARK: - Properties
    
    /// A subscription, and what the manager keeps about it for itself.
    private struct Entry {
        var managed: ManagedSubscription
        
        /// Identifies the task that feeds the subscription. Renewing puts a
        /// new pool subscription underneath; the task that was reading the
        /// old one finds it is not this any more, and leaves everything
        /// alone.
        var feed = UUID()
        
        /// The events already handed to the consumer.
        var delivered = RecentEventIDs()
        
        /// Whether the subscription is ending because its stored events are
        /// in, and only has what is still on its way left to deliver.
        var isFinishing = false
    }
    
    private let relayPool: RelayPool
    private let cache: EventCache?
    private var subscriptions: [String: Entry] = [:]
    private var stats = ManagerStats()
    private var cleanupTask: Task<Void, Never>?
    
    // MARK: - Initialization
    
    /// Creates a new subscription manager
    /// - Parameters:
    ///   - relayPool: The relay pool to use for subscriptions
    ///   - cache: Optional event cache for storing results
    public init(relayPool: RelayPool, cache: EventCache? = nil) {
        self.relayPool = relayPool
        self.cache = cache
    }
    
    deinit {
        cleanupTask?.cancel()
    }
    
    // MARK: - Subscription Management
    
    /// Creates a managed subscription
    ///
    /// The subscription is closed when it is asked to be, when its stored
    /// events are in if `options` say so, and when the task reading its
    /// events is cancelled.
    ///
    /// - Parameters:
    ///   - filters: Filters for the subscription
    ///   - options: Subscription options
    ///   - id: Optional subscription ID. A subscription that already has it
    ///     is closed and replaced.
    /// - Returns: A managed subscription
    public func subscribe(
        filters: [Filter],
        options: SubscriptionOptions = .realtime,
        id: String? = nil
    ) async throws -> ManagedSubscription {
        let subscriptionId = id ?? UUID().uuidString
        await closeSubscription(subscriptionId)
        
        // Create new pool subscription
        let poolSubscription = try await relayPool.subscribe(
            filters: filters,
            id: subscriptionId
        )
        
        // Create event stream
        let (events, continuation) = AsyncStream.makeStream(
            of: NostrEvent.self,
            bufferingPolicy: .bufferingNewest(max(1, options.maxBufferSize))
        )
        // Nobody is reading any more: a view went away, a task was
        // cancelled. Left open, the subscription would go on receiving for
        // no one.
        continuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            Task { await self?.closeSubscription(subscriptionId) }
        }

        let managed = ManagedSubscription(
            id: subscriptionId,
            poolSubscription: poolSubscription,
            filters: filters,
            options: options,
            createdAt: Date(),
            lastActivity: Date(),
            events: events,
            continuation: continuation
        )
        
        subscriptions[subscriptionId] = Entry(managed: managed)
        startFeeding(subscriptionId)
        startCleanupTaskIfNeeded()
        
        return managed
    }
    
    /// Creates a managed subscription using a query builder
    /// - Parameters:
    ///   - query: Query builder
    ///   - options: Subscription options
    ///   - id: Optional subscription ID
    /// - Returns: A managed subscription
    public func subscribe(
        query: QueryBuilder,
        options: SubscriptionOptions = .realtime,
        id: String? = nil
    ) async throws -> ManagedSubscription {
        try await subscribe(
            filters: [query.build()],
            options: options,
            id: id
        )
    }
    
    /// Creates multiple managed subscriptions
    /// - Parameters:
    ///   - queries: Array of query builders
    ///   - options: Subscription options
    /// - Returns: Array of managed subscriptions
    public func subscribeMany(
        queries: [QueryBuilder],
        options: SubscriptionOptions = .realtime
    ) async throws -> [ManagedSubscription] {
        var subscriptions: [ManagedSubscription] = []
        
        for query in queries {
            let subscription = try await subscribe(
                query: query,
                options: options
            )
            subscriptions.append(subscription)
        }
        
        return subscriptions
    }
    
    /// Closes a subscription
    /// - Parameter id: Subscription ID to close
    public func closeSubscription(_ id: String) async {
        guard let entry = subscriptions.removeValue(forKey: id) else { return }
        
        entry.managed.continuation.finish()
        await relayPool.closeSubscription(id: entry.managed.poolSubscription.id)
    }
    
    /// Closes all subscriptions
    public func closeAll() async {
        let allIds = Array(subscriptions.keys)
        for id in allIds {
            await closeSubscription(id)
        }
    }
    
    /// Renews a subscription: asks the relays for it afresh.
    ///
    /// Relays send their stored events again. With
    /// ``SubscriptionOptions/deduplicate`` the ones already delivered are not
    /// delivered a second time.
    ///
    /// - Parameter id: Subscription ID to renew
    public func renewSubscription(_ id: String) async throws {
        guard var entry = subscriptions[id] else {
            throw NostrError.notFound(resource: "Subscription with ID \(id)")
        }
        
        // From here on whatever was feeding the subscription is out of date,
        // and the end of the old pool subscription is not the end of this
        // one.
        let feed = UUID()
        entry.feed = feed
        entry.isFinishing = false
        subscriptions[id] = entry
        
        // Close old pool subscription
        await relayPool.closeSubscription(id: entry.managed.poolSubscription.id)
        
        // Create new pool subscription
        let newPoolSubscription: PoolSubscription
        do {
            newPoolSubscription = try await relayPool.subscribe(
                filters: entry.managed.filters,
                id: id
            )
        } catch {
            // Without relays to ask there is nothing left of it.
            if subscriptions[id]?.feed == feed {
                await closeSubscription(id)
            }
            throw error
        }
        
        // Closed while the relays were being asked: close what was just
        // opened. Renewed again by someone else: it is theirs now.
        guard var current = subscriptions[id] else {
            await relayPool.closeSubscription(id: newPoolSubscription.id)
            return
        }
        guard current.feed == feed else { return }
        
        // Update managed subscription
        current.managed = ManagedSubscription(
            id: current.managed.id,
            poolSubscription: newPoolSubscription,
            filters: current.managed.filters,
            options: current.managed.options,
            createdAt: current.managed.createdAt,
            lastActivity: Date(),
            isEOSE: false,
            eventCount: current.managed.eventCount,
            events: current.managed.events,
            continuation: current.managed.continuation
        )
        subscriptions[id] = current
        startFeeding(id)
    }
    
    // MARK: - Query Methods
    
    /// Gets current statistics
    public func statistics() async -> Statistics {
        let activeCount = subscriptions.count
        let totalEvents = subscriptions.values.reduce(0) { $0 + $1.managed.eventCount }
        let avgEvents = activeCount > 0 ? Double(totalEvents) / Double(activeCount) : 0
        let oldest = subscriptions.values.map { $0.managed.createdAt }.min()
        
        return Statistics(
            activeSubscriptions: activeCount,
            totalEventsReceived: stats.totalEventsReceived,
            cachedEvents: stats.cachedEvents,
            duplicatesFiltered: stats.duplicatesFiltered,
            subscriptionsMerged: stats.subscriptionsMerged,
            oldestSubscription: oldest,
            averageEventsPerSubscription: avgEvents
        )
    }
    
    /// Gets active subscriptions
    public func activeSubscriptions() -> [ManagedSubscription] {
        subscriptions.values.map(\.managed)
    }
    
    /// Gets subscription by ID
    public func subscription(id: String) -> ManagedSubscription? {
        subscriptions[id]?.managed
    }
    
    // MARK: - Private Methods
    
    /// Starts passing the events of a subscription's pool subscription on to
    /// its consumer, and watching for the end of its stored events.
    private func startFeeding(_ id: String) {
        guard let entry = subscriptions[id] else { return }
        let feed = entry.feed
        let poolSubscription = entry.managed.poolSubscription
        
        Task { [weak self] in
            for await event in await poolSubscription.events {
                await self?.deliver(event, to: id, feed: feed)
            }
            await self?.feedEnded(for: id, feed: feed)
        }
        
        // Not bounded by a timeout: a subscription made while offline has
        // its first load whenever a relay comes up. The wait ends with the
        // pool subscription, at the latest.
        Task { [weak self] in
            guard await poolSubscription.waitForStoredEvents() else { return }
            await self?.storedEventsReceived(for: id, feed: feed)
        }
    }
    
    private func deliver(_ event: NostrEvent, to id: String, feed: UUID) async {
        guard var entry = subscriptions[id], entry.feed == feed else { return }
        
        // Update activity
        entry.managed.lastActivity = Date()
        entry.managed.eventCount += 1
        stats.totalEventsReceived += 1
        
        // Deduplicate if enabled
        let isNew = entry.delivered.insert(event.id) || !entry.managed.options.deduplicate
        subscriptions[id] = entry
        guard isNew else {
            stats.duplicatesFiltered += 1
            return
        }
        
        // Cache if enabled
        if entry.managed.options.cacheResults, let cache,
           (try? await cache.store(event)) == true {
            stats.cachedEvents += 1
        }
        
        // Yield to subscription stream
        entry.managed.continuation.yield(event)
    }
    
    /// Every relay has sent what it had stored for a subscription.
    private func storedEventsReceived(for id: String, feed: UUID) async {
        guard var entry = subscriptions[id], entry.feed == feed else { return }
        
        entry.managed.isEOSE = true
        entry.isFinishing = entry.managed.options.closeAfterEOSE
        subscriptions[id] = entry
        
        // Close if configured. Only the pool's side is closed here: that
        // ends its stream once everything it delivered has been read, and
        // the feed then ends ours. Ending ours now would cut off the events
        // still on their way through.
        if entry.isFinishing {
            await relayPool.closeSubscription(id: entry.managed.poolSubscription.id)
        }
    }
    
    /// The pool subscription underneath a subscription has ended.
    private func feedEnded(for id: String, feed: UUID) async {
        guard let entry = subscriptions[id], entry.feed == feed else { return }
        
        if entry.managed.options.autoRenew && !entry.isFinishing {
            // Closed from outside the manager. A subscription that renews
            // itself is opened again.
            try? await renewSubscription(id)
        } else {
            await closeSubscription(id)
        }
    }
    
    private func startCleanupTaskIfNeeded() {
        guard cleanupTask == nil else { return }
        
        cleanupTask = Task { [weak self] in
            while (try? await Task.sleep(for: .seconds(60))) != nil {
                guard let self else { return }
                await self.performCleanup()
            }
        }
    }
    
    /// Closes the subscriptions that were to end by themselves and have
    /// gone quiet without doing so. Runs once a minute; `internal` so that
    /// tests need not wait for it.
    func performCleanup() async {
        let now = Date()
        let abandoned = subscriptions.values
            .map(\.managed)
            .filter { !$0.options.autoRenew && now.timeIntervalSince($0.lastActivity) > $0.options.inactivityTimeout }
        
        for subscription in abandoned {
            await closeSubscription(subscription.id)
        }
    }
}

// MARK: - Supporting Types

private struct ManagerStats {
    var totalEventsReceived: Int = 0
    var cachedEvents: Int = 0
    var duplicatesFiltered: Int = 0
    var subscriptionsMerged: Int = 0
}

/// A memory of the event ids seen most recently, which forgets the oldest
/// once it holds more than it is meant to.
private struct RecentEventIDs {
    private static let capacity = 10_000
    
    private var ids: Set<EventID> = []
    private var order: [EventID] = []
    
    /// Remembers `id`.
    /// - Returns: Whether it was not already remembered.
    mutating func insert(_ id: EventID) -> Bool {
        guard ids.insert(id).inserted else { return false }
        order.append(id)
        
        // Forgotten a batch at a time, so that the cost of shifting the
        // array is not paid on every event once the memory is full.
        if order.count > Self.capacity + Self.capacity / 8 {
            let overflow = order.count - Self.capacity
            ids.subtract(order.prefix(overflow))
            order.removeFirst(overflow)
        }
        return true
    }
}

// MARK: - RelayPoolDelegate Extension

/// The manager follows its subscriptions by itself and does not need to be
/// the pool's delegate. An app that makes it the delegate anyway loses
/// nothing by it.
extension SubscriptionManager: RelayPoolDelegate {
    
    public func relayPool(_ pool: RelayPool, didConnectTo relay: String) async {
        // The pool sends every open subscription to a relay that connects.
    }
    
    public func relayPool(_ pool: RelayPool, didDisconnectFrom relay: String) async {
        // No action needed - pool handles reconnection
    }
    
    public func relayPool(_ pool: RelayPool, relay: String, becameUnhealthyWithScore score: Double) async {
        subscriptionLogger.warning("Relay \(relay) became unhealthy with score \(score)")
    }
    
    public func relayPool(_ pool: RelayPool, subscription: String, receivedEOSEFromAllRelays: Bool) async {
        guard receivedEOSEFromAllRelays, let entry = subscriptions[subscription] else { return }
        await storedEventsReceived(for: subscription, feed: entry.feed)
    }
}

// MARK: - Convenience Extensions

extension SubscriptionManager {
    
    /// Creates a one-time query subscription that closes after EOSE
    ///
    /// Returns as soon as every relay has sent what it has, and after
    /// `timeout` at the latest, with what arrived until then. The results
    /// are stored in the cache, if the manager has one.
    ///
    /// - Parameters:
    ///   - query: Query builder
    ///   - timeout: Maximum time to wait for results
    /// - Returns: Array of events
    public func query(
        _ query: QueryBuilder,
        timeout: TimeInterval = 10
    ) async throws -> [NostrEvent] {
        let events = try await relayPool.fetchEvents(matching: [query.build()], timeout: timeout)
        stats.totalEventsReceived += events.count
        
        if let cache {
            for event in events where (try? await cache.store(event)) == true {
                stats.cachedEvents += 1
            }
        }
        
        return events
    }
    
    /// Creates a real-time subscription for a specific author
    /// - Parameters:
    ///   - author: The author's public key
    ///   - kinds: Event kinds to filter
    /// - Returns: Managed subscription
    public func subscribeToAuthor(
        _ author: PublicKey,
        kinds: [EventKind]? = nil
    ) async throws -> ManagedSubscription {
        let query = QueryBuilder()
            .authors(author)
        
        let finalQuery = kinds.map { query.kinds($0) } ?? query
        
        return try await subscribe(query: finalQuery)
    }
    
    /// Creates a real-time subscription for mentions
    /// - Parameter pubkey: The public key to watch for mentions
    /// - Returns: Managed subscription
    public func subscribeToMentions(
        of pubkey: PublicKey
    ) async throws -> ManagedSubscription {
        let query = QueryBuilder()
            .referencingUsers(pubkey)
            .kinds(.textNote)
        
        return try await subscribe(query: query)
    }
}