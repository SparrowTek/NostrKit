import Foundation
import CoreNostr

/// Extensions to RelayPool for simplified subscription operations
extension RelayPool {
    
    /// Fetches the events relays have stored that match `filters`.
    ///
    /// Every connected, readable relay is asked, and the call returns as soon
    /// as each of them has sent what it has — usually well within a second —
    /// or after `timeout` at the latest, with what arrived until then. The
    /// subscription is closed either way, also when the calling task is
    /// cancelled.
    ///
    /// Events come back deduplicated, in the order they arrived. Relays can
    /// hold different versions of a replaceable event, such as a profile or
    /// a relay list, so more than one may come back; the one with the
    /// latest `createdAt` is current.
    ///
    /// - Parameters:
    ///   - filters: The filters to apply
    ///   - timeout: The longest to wait for the relays, in seconds
    /// - Returns: The matching events
    /// - Throws: `NostrError.notFound` if the pool has no relays, or
    ///   `CancellationError` if the calling task was cancelled
    public func fetchEvents(
        matching filters: [Filter],
        timeout: TimeInterval = 5
    ) async throws -> [NostrEvent] {
        try await fetchStoredEvents(matching: filters, timeout: timeout).events
    }
    
    /// Fetches the events some of the pool's relays have stored that match
    /// `filters`.
    ///
    /// Like ``fetchEvents(matching:timeout:)``, asked of the relays named
    /// and of no others — see ``subscribe(filters:id:relays:)``.
    ///
    /// - Parameters:
    ///   - filters: The filters to apply
    ///   - relayURLs: The relays to ask, written as they were added to the pool
    ///   - timeout: The longest to wait for the relays, in seconds
    /// - Returns: The matching events
    /// - Throws: `NostrError.validationError` if no relay is named,
    ///   `NostrError.notFound` if one that is named is not in the pool, or
    ///   `CancellationError` if the calling task was cancelled
    public func fetchEvents(
        matching filters: [Filter],
        from relayURLs: [String],
        timeout: TimeInterval = 5
    ) async throws -> [NostrEvent] {
        try await collectEvents(matching: filters, from: relayURLs) { subscription in
            await subscription.waitForStoredEvents(timeout: timeout)
        }.events
    }
    
    /// Fetches the events relays have stored for `filters`, without letting
    /// one slow relay hold up the answer.
    ///
    /// Like ``fetchEvents(matching:timeout:)``, except that once the first
    /// relay has sent everything it has, the others get only `patience` more
    /// seconds. What they have not sent by then is not in the result.
    ///
    /// - Parameters:
    ///   - filters: The filters to match
    ///   - timeout: The longest the whole fetch waits, in seconds
    ///   - patience: How long the remaining relays are waited for after the
    ///     first has finished, in seconds
    /// - Returns: The matching events received in time, each once
    public func fetchEvents(
        matching filters: [Filter],
        timeout: TimeInterval = 5,
        patience: TimeInterval
    ) async throws -> [NostrEvent] {
        try await collectEvents(matching: filters) { subscription in
            await subscription.waitForStoredEvents(timeout: timeout, patienceAfterFirst: patience)
        }.events
    }
    
    /// Fetches the events relays have stored that match `filters`, and says
    /// whether that is all of them.
    ///
    /// - Returns: The events, and whether every relay that was asked got to
    ///   the end of what it has. If not — a relay was too slow, or there was
    ///   none to ask — the events are what arrived in time. That is enough
    ///   to show, and not enough to conclude that something does not exist:
    ///   whoever is about to replace a profile or a list needs to know the
    ///   difference.
    func fetchStoredEvents(
        matching filters: [Filter],
        timeout: TimeInterval = 5
    ) async throws -> (events: [NostrEvent], isComplete: Bool) {
        try await collectEvents(matching: filters) { subscription in
            await subscription.waitForStoredEvents(timeout: timeout)
        }
    }
    
    /// Subscribes to events and collects them for a specified timeout
    ///
    /// This listens for the whole of `timeout`, which makes it right for
    /// watching what happens over a while and slow for looking something up.
    /// To get what relays already have, use
    /// ``fetchEvents(matching:timeout:)``: it returns as soon as they have
    /// answered.
    ///
    /// - Parameters:
    ///   - filters: The filters to apply
    ///   - timeout: How long to listen for events
    /// - Returns: Array of collected events
    public func subscribe(
        filters: [Filter],
        timeout: TimeInterval
    ) async throws -> [NostrEvent] {
        try await collectEvents(matching: filters) { _ in
            (try? await Task.sleep(for: .wait(seconds: timeout))) != nil
        }.events
    }
    
    /// Subscribes, collects events until `isDone` returns, and closes the
    /// subscription again.
    ///
    /// - Parameter isDone: Decides how long to collect for, and returns
    ///   whether it ended because the collecting was complete. It has to
    ///   return promptly when the calling task is cancelled, which is what
    ///   lets the subscription be closed rather than left open on every
    ///   relay.
    private func collectEvents(
        matching filters: [Filter],
        from relayURLs: [String]? = nil,
        until isDone: @Sendable (PoolSubscription) async -> Bool
    ) async throws -> (events: [NostrEvent], isComplete: Bool) {
        let subscription = if let relayURLs {
            try await subscribe(filters: filters, relays: relayURLs)
        } else {
            try await subscribe(filters: filters)
        }
        let events = await subscription.events
        // A task of its own, not this one's child: it ends when the stream
        // does, and must not be cut short by a cancellation that still has
        // delivered events to hand back.
        let collecting = Task {
            await events.reduce(into: [NostrEvent]()) { $0.append($1) }
        }
        
        let isComplete = await isDone(subscription)
        
        // Closing ends the stream once everything delivered so far has been
        // read, so nothing that arrived is lost. It is done from a task that
        // cannot be cancelled: relays are told `CLOSE` even if the caller
        // has stopped waiting.
        let id = subscription.id
        await Task { await closeSubscription(id: id) }.value
        let collected = await collecting.value
        
        try Task.checkCancellation()
        return (collected, isComplete)
    }
    
    /// Publishes an event to all connected relays
    /// - Parameter event: The event to publish
    public func publish(event: NostrEvent) async throws {
        let results = await publish(event)
        
        // Check if at least one relay accepted the event
        let successCount = results.filter { $0.success }.count
        if successCount == 0 {
            let errors = results.compactMap { $0.error }.map { $0.localizedDescription }.joined(separator: ", ")
            throw NostrError.networkError(
                operation: .send,
                reason: "Failed to publish to any relay: \(errors)"
            )
        }
    }
    
    /// Publishes an event to specific relays
    /// - Parameters:
    ///   - event: The event to publish
    ///   - relayURLs: The relay URLs to publish to
    public func publish(event: NostrEvent, to relayURLs: [String]) async throws {
        let results = await publish(event, to: relayURLs)
        
        // Check if at least one relay accepted the event
        let successCount = results.filter { $0.success }.count
        if successCount == 0 {
            let errors = results.compactMap { $0.error }.map { $0.localizedDescription }.joined(separator: ", ")
            throw NostrError.networkError(
                operation: .send,
                reason: "Failed to publish to any specified relay: \(errors)"
            )
        }
    }
}

extension Duration {
    /// A wait of `seconds` that is safe to sleep for, whatever was asked.
    ///
    /// Timeouts and delays arrive as `TimeInterval`s from callers and
    /// configuration, and converting one of those to a duration traps on
    /// not-a-number and on values too large to count. A negative or
    /// not-a-number value becomes no wait at all, and the longest wait is a
    /// day.
    static func wait(seconds: TimeInterval) -> Duration {
        // The comparison is also false for not-a-number.
        guard seconds > 0 else { return .zero }
        return .seconds(min(seconds, 86_400))
    }
}

/// Extension to add missing NostrError cases
extension NostrError {
    /// Configuration error
    public static func configurationError(message: String) -> NostrError {
        return .validationError(field: "configuration", reason: message)
    }
}

/// Extension to EventCache for simpler API

