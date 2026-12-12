import Foundation
import Observation
import CoreNostr

/// Events from a relay pool, kept in the order they arrive for a view to show.
///
/// A stream holds any number of subscriptions, each under a name of the
/// caller's choosing. What they deliver lands in ``events`` once, however
/// many of the subscriptions and relays send it, and the oldest arrivals
/// make room once there are more than the buffer holds.
///
/// ```swift
/// struct NotesView: View {
///     let stream: NostrEventStream
///
///     var body: some View {
///         List(stream.events, id: \.id) { event in
///             Text(event.content)
///         }
///         .overlay { if stream.isLoading { ProgressView() } }
///         .task { await stream.subscribe(to: Filter(kinds: [1], limit: 50), id: "notes") }
///     }
/// }
/// ```
///
/// A stream that goes away closes its subscriptions: the relays are told to
/// stop sending whether or not anyone unsubscribed first.
@MainActor
@Observable
public final class NostrEventStream {

    // MARK: - State

    /// The events received, in the order they arrived, each once.
    public private(set) var events: [NostrEvent] = []

    /// Whether a subscription is still waiting for what relays had stored.
    ///
    /// It is `true` from the moment a subscription is asked for until the
    /// events its relays had stored are in ``events`` — or, once the first
    /// relay has sent all of its own, a few seconds later, so that one slow
    /// relay does not keep a progress indicator on screen. A subscription
    /// made without a connected relay has not begun to load, and this stays
    /// `true` until one answers.
    public var isLoading: Bool {
        !loading.isEmpty
    }

    /// What went wrong last: a subscription that could not be made, or an
    /// event no relay accepted.
    public private(set) var error: (any Error)?

    /// How the pool's relays are doing, taken together: connected as soon as
    /// one of them is.
    public private(set) var connectionState: ConnectionState = .disconnected

    /// The state of each of the pool's relays, by URL.
    public private(set) var relayStates: [String: RelayPool.ConnectionState] = [:]

    // MARK: - Properties

    /// One of the stream's subscriptions.
    private struct Subscription {
        /// The id the pool and the relays know it by.
        ///
        /// Made here, not taken from the caller: a name means something
        /// within one stream, and two streams on one pool — or two calls
        /// that overlap — must not find themselves holding the same
        /// subscription.
        let poolID: String
        var listener: Task<Void, Never>?
        /// How many events it has handed over.
        var receivedCount = 0
        /// How many events made up what its relays had stored, once they
        /// have said so.
        var storedCount: Int?
    }

    /// How long relays are waited for once the first has sent everything it
    /// had stored, in seconds.
    private static let patienceWithSlowRelays: TimeInterval = 3

    /// The most arrivals that are remembered after they have left the
    /// buffer.
    private static let mostRemembered = 16_384

    private let relayPool: RelayPool
    private let bufferSize: Int
    private let deduplicationWindow: Duration

    @ObservationIgnored private var subscriptions: [String: Subscription] = [:]
    private var loading: Set<String> = []

    /// The ids of the events in ``events``.
    @ObservationIgnored private var bufferedIDs: Set<EventID> = []
    /// When each event of the recent past first arrived, whether or not it
    /// is still in ``events``.
    @ObservationIgnored private var arrivals: [EventID: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var lastForgot = ContinuousClock.now

    @ObservationIgnored private var relayWatch: Task<Void, Never>?
    @ObservationIgnored private var connectionAttempts = 0

    // MARK: - Initialization

    /// Creates a stream on a pool.
    ///
    /// - Parameters:
    ///   - relayPool: The pool whose relays are subscribed to
    ///   - bufferSize: The most events kept in ``events``
    ///   - deduplicationWindow: For how long, in seconds, an event that has
    ///     left the buffer is still recognised when a relay sends it again
    public init(
        relayPool: RelayPool,
        bufferSize: Int = 1000,
        deduplicationWindow: TimeInterval = 300 // 5 minutes
    ) {
        self.relayPool = relayPool
        self.bufferSize = max(bufferSize, 0)
        self.deduplicationWindow = .wait(seconds: deduplicationWindow)
        watchRelays()
    }

    // Runs on the main actor (SE-0371), so it can read what the main actor
    // guards. The listeners are stopped, and the pool is told to close what
    // they listened to: without that the relays would go on sending for
    // subscriptions nobody reads.
    isolated deinit {
        relayWatch?.cancel()

        let poolIDs = subscriptions.values.map(\.poolID)
        for subscription in subscriptions.values {
            subscription.listener?.cancel()
        }
        guard !poolIDs.isEmpty else { return }

        Task { [relayPool] in
            for id in poolIDs {
                await relayPool.closeSubscription(id: id)
            }
        }
    }

    // MARK: - Public Methods

    /// Subscribes to events matching the filter
    ///
    /// - Parameters:
    ///   - filter: What to ask the relays for
    ///   - id: The name to unsubscribe by. A subscription already held
    ///     under it is replaced.
    public func subscribe(
        to filter: Filter,
        id: String? = nil
    ) async {
        await subscribe(to: [filter], id: id)
    }

    /// Subscribes to events matching any of several filters
    ///
    /// Returns once the relays that are connected have been asked. If the
    /// subscription cannot be made — the pool has no relays — ``error`` says
    /// why.
    ///
    /// - Parameters:
    ///   - filters: What to ask the relays for
    ///   - id: The name to unsubscribe by. A subscription already held
    ///     under it is replaced.
    public func subscribe(
        to filters: [Filter],
        id: String? = nil
    ) async {
        let name = id ?? UUID().uuidString
        let poolID = UUID().uuidString
        error = nil

        // The name is taken before anything suspends, so that calls that
        // overlap each know afterwards whether it is still theirs.
        let replaced = subscriptions.updateValue(Subscription(poolID: poolID), forKey: name)
        loading.insert(name)
        if let replaced {
            await close(replaced)
        }

        do {
            let subscription = try await relayPool.subscribe(filters: filters, id: poolID)

            // Unsubscribed, or replaced in turn, while the relays were asked.
            guard subscriptions[name]?.poolID == poolID else {
                await relayPool.closeSubscription(id: poolID)
                return
            }
            subscriptions[name]?.listener = listener(for: subscription, named: name)
        } catch {
            guard subscriptions[name]?.poolID == poolID else { return }
            subscriptions[name] = nil
            finishLoading(name)
            self.error = error
        }
    }

    /// Unsubscribes from a specific subscription
    /// - Parameter id: The name the subscription was made under
    public func unsubscribe(id: String) async {
        guard let subscription = subscriptions.removeValue(forKey: id) else { return }
        finishLoading(id)
        await close(subscription)
    }

    /// Unsubscribes from all subscriptions
    public func unsubscribeAll() async {
        let open = Array(subscriptions.values)
        subscriptions.removeAll()
        if !loading.isEmpty {
            loading.removeAll()
        }

        for subscription in open {
            await close(subscription)
        }
    }

    /// Publishes an event to the pool's relays
    ///
    /// Relays turn events down for reasons of their own — an account they do
    /// not serve, a limit on how often one may write — so one refusal among
    /// several acceptances is no failure. ``error`` is set when no relay
    /// took the event.
    ///
    /// - Parameter event: The signed event
    /// - Returns: What each relay answered
    @discardableResult
    public func publish(_ event: NostrEvent) async -> [RelayPool.PublishResult] {
        let results = await relayPool.publish(event)

        if !results.contains(where: \.success) {
            let reason = results.isEmpty
                ? "No relay to publish to"
                : results.lazy.compactMap(\.message).first ?? "No relay accepted the event"
            error = NostrKitError.publishFailed(eventId: event.id, message: reason)
        }
        return results
    }

    /// Clears the events received so far
    ///
    /// What was cleared is forgotten altogether: a relay that sends one of
    /// those events again puts it back.
    public func clearEvents() {
        events.removeAll()
        bufferedIDs.removeAll()
        arrivals.removeAll()
    }

    /// Clears the current error
    public func clearError() {
        error = nil
    }

    // MARK: - Subscriptions

    /// Stops listening to a subscription and has the pool close it.
    private func close(_ subscription: Subscription) async {
        subscription.listener?.cancel()
        // Does nothing if the pool has not heard of it yet; the call that is
        // still opening it closes it on finding the name gone.
        await relayPool.closeSubscription(id: subscription.poolID)
    }

    /// Starts the task that takes a subscription's events for as long as it
    /// delivers any.
    ///
    /// The task holds the stream only while it hands something over. Held
    /// for as long as it listens, the stream could never go away, and so
    /// could never close what it had opened.
    private func listener(for subscription: PoolSubscription, named name: String) -> Task<Void, Never> {
        let poolID = subscription.id
        let patience = Self.patienceWithSlowRelays

        return Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await event in await subscription.events {
                        await self?.receive(event, from: poolID, named: name)
                    }
                }
                group.addTask {
                    await subscription.waitForStoredEvents(patienceAfterFirst: patience)
                    guard !Task.isCancelled else { return }
                    // Events are counted where they are put on the stream,
                    // in the order relays sent them: once as many have been
                    // taken here, everything that was stored has arrived.
                    let storedCount = await subscription.deliveredEventCount
                    await self?.storedEventsArrived(storedCount, from: poolID, named: name)
                }
            }

            // The subscription ended without having been unsubscribed from
            // here: someone closed it on the pool.
            guard !Task.isCancelled else { return }
            self?.subscriptionEnded(poolID, named: name)
        }
    }

    private func receive(_ event: NostrEvent, from poolID: String, named name: String) {
        // A listener that was stopped may still have had this on its way.
        guard subscriptions[name]?.poolID == poolID else { return }

        subscriptions[name]?.receivedCount += 1
        add(event)
        finishLoadingIfCaughtUp(name)
    }

    private func storedEventsArrived(_ count: Int, from poolID: String, named name: String) {
        guard subscriptions[name]?.poolID == poolID else { return }

        subscriptions[name]?.storedCount = count
        finishLoadingIfCaughtUp(name)
    }

    private func subscriptionEnded(_ poolID: String, named name: String) {
        guard subscriptions[name]?.poolID == poolID else { return }

        subscriptions[name] = nil
        finishLoading(name)
    }

    private func finishLoadingIfCaughtUp(_ name: String) {
        guard let subscription = subscriptions[name],
              let storedCount = subscription.storedCount,
              subscription.receivedCount >= storedCount else { return }
        finishLoading(name)
    }

    private func finishLoading(_ name: String) {
        // Checked first: a mutation tells every observer, changed or not.
        guard loading.contains(name) else { return }
        loading.remove(name)
    }

    // MARK: - Events

    private func add(_ event: NostrEvent) {
        let now = ContinuousClock.now

        // In the buffer, or out of it not long ago.
        guard !bufferedIDs.contains(event.id) else { return }
        if let arrival = arrivals[event.id], now - arrival < deduplicationWindow { return }

        arrivals[event.id] = now
        guard bufferSize > 0 else { return }

        bufferedIDs.insert(event.id)
        events.append(event)

        let overflow = events.count - bufferSize
        if overflow > 0 {
            for dropped in events.prefix(overflow) {
                bufferedIDs.remove(dropped.id)
            }
            events.removeFirst(overflow)
        }

        forgetOldArrivals(at: now)
    }

    /// Drops the arrivals that are older than the deduplication window.
    ///
    /// Looking through all of them is not done for every event that comes
    /// in — that is work in proportion to their number, on the main actor —
    /// but a few times per window, or when there are too many of them.
    private func forgetOldArrivals(at now: ContinuousClock.Instant) {
        let isDue = now - lastForgot >= deduplicationWindow / 4
        guard isDue || arrivals.count > Self.mostRemembered else { return }
        lastForgot = now

        arrivals = arrivals.filter { now - $0.value < deduplicationWindow }

        // More arrivals within one window than are worth remembering. What
        // is on screen is still told apart by the buffer's own ids.
        if arrivals.count > Self.mostRemembered {
            arrivals = arrivals.filter { bufferedIDs.contains($0.key) }
        }
    }

    // MARK: - Relays

    /// Follows the pool's relays for as long as the stream exists.
    private func watchRelays() {
        relayWatch = Task { [weak self, relayPool] in
            for await states in await relayPool.relayStates() {
                guard let self else { return }
                self.relaysChanged(to: states)
            }
        }
    }

    private func relaysChanged(to states: [String: RelayPool.ConnectionState]) {
        if relayStates != states {
            relayStates = states
        }

        if states.values.contains(.connected) {
            connectionAttempts = 0
            if !connectionState.isConnected {
                connectionState = .connected(since: Date())
            }
        } else if states.values.contains(where: { $0 == .connecting || $0 == .reconnecting }) {
            if case .connecting = connectionState { return }
            connectionAttempts += 1
            connectionState = .connecting(attempt: connectionAttempts)
        } else if !states.isEmpty, states.values.allSatisfy({ $0 == .failed }) {
            if case .failed = connectionState { return }
            connectionState = .failed(reason: "No relay could be reached")
        } else {
            if case .disconnected = connectionState { return }
            connectionState = .disconnected
        }
    }
}

// MARK: - Event Query Builder

/// Builds one filter, condition by condition.
///
/// The conditions hold together, as they do in a filter: the notes of one
/// author are `.authors([alice]).kinds([1])`. A condition given twice
/// replaces the one given before.
///
/// ``QueryBuilder`` does the same as a value, with more conditions to choose
/// from.
public final class EventQueryBuilder {
    private var filter = Filter()

    public init() {}

    /// Asks for events by these authors
    @discardableResult
    public func authors(_ pubkeys: [PublicKey]) -> EventQueryBuilder {
        filter.authors = pubkeys
        return self
    }

    /// Asks for events of these kinds
    @discardableResult
    public func kinds(_ kinds: [Int]) -> EventQueryBuilder {
        filter.kinds = kinds
        return self
    }

    /// Asks for events created within a time range; a bound that is left out
    /// is open
    @discardableResult
    public func timeRange(from: Date? = nil, to: Date? = nil) -> EventQueryBuilder {
        let range = Filter(since: from, until: to)
        filter.since = range.since
        filter.until = range.until
        return self
    }

    /// Asks for events referencing one of these events in an `e` tag
    @discardableResult
    public func referencingEvents(_ eventIds: [EventID]) -> EventQueryBuilder {
        filter.e = eventIds
        return self
    }

    /// Asks for events naming one of these users in a `p` tag
    @discardableResult
    public func mentioningUsers(_ pubkeys: [PublicKey]) -> EventQueryBuilder {
        filter.p = pubkeys
        return self
    }

    /// Asks for events a relay's search finds for the query (NIP-50)
    @discardableResult
    public func search(_ query: String) -> EventQueryBuilder {
        filter.search = query
        return self
    }

    /// Limits the number of stored events a relay sends
    @discardableResult
    public func limit(_ count: Int) -> EventQueryBuilder {
        filter.limit = count
        return self
    }

    /// The filter built so far, as the list of filters a subscription takes
    public func build() -> [Filter] {
        [filter]
    }
}

// MARK: - Async Stream Extensions

extension RelayPool {
    /// Returns an async stream of events for a specific filter
    ///
    /// The subscription behind the stream lasts as long as the stream is
    /// read. When the loop over it ends, or the task running it is
    /// cancelled, the subscription is closed and the relays are told to stop
    /// sending.
    ///
    /// - Parameters:
    ///   - filter: What to ask the relays for
    ///   - subscriptionId: The id to subscribe under (generated if not
    ///     provided). A subscription the pool already has under it is
    ///     replaced.
    /// - Returns: The events as they arrive. The stream ends with an error
    ///   if the subscription cannot be made.
    public func events(
        for filter: Filter,
        subscriptionId: String? = nil
    ) -> AsyncThrowingStream<NostrEvent, Error> {
        let id = subscriptionId ?? UUID().uuidString
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: NostrEvent.self)

        let forwarding = Task {
            let subscription: PoolSubscription
            do {
                subscription = try await subscribe(filters: [filter], id: id)
            } catch {
                continuation.finish(throwing: error)
                return
            }

            for await event in await subscription.events {
                continuation.yield(event)
            }
            continuation.finish()

            // Reached when the reader has stopped as much as when the
            // subscription ended by itself. From a task the reader's
            // cancellation does not reach: the relays are told either way.
            await Task { await close(subscription) }.value
        }
        continuation.onTermination = { _ in
            forwarding.cancel()
        }

        return stream
    }

    /// Returns an async stream of events for the current user
    public func userEvents(
        pubkey: PublicKey,
        kinds: [Int]? = nil
    ) -> AsyncThrowingStream<NostrEvent, Error> {
        let filter = Filter(
            authors: [pubkey],
            kinds: kinds
        )

        return events(for: filter)
    }

    /// Returns an async stream of mentions for a user
    public func mentions(
        for pubkey: PublicKey
    ) -> AsyncThrowingStream<NostrEvent, Error> {
        let filter = Filter(
            kinds: [1], // Text notes
            p: [pubkey]
        )

        return events(for: filter)
    }

    /// Returns an async stream of replies to an event
    public func replies(
        to eventId: EventID
    ) -> AsyncThrowingStream<NostrEvent, Error> {
        let filter = Filter(
            kinds: [1], // Text notes
            e: [eventId]
        )

        return events(for: filter)
    }
}
