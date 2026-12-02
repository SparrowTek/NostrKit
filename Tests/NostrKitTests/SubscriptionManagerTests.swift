//
//  SubscriptionManagerTests.swift
//  NostrKitTests
//
//  Managed subscriptions against a loopback WebSocket relay: who receives
//  what, when a subscription ends, and what survives a renewal.
//

import Testing
import Foundation
import Synchronization
import CoreNostr
@testable import NostrKit

@Suite("Subscription manager", .timeLimit(.minutes(1)))
struct SubscriptionManagerTests {

    private func makePool(connectedTo url: String) async throws -> NostrKit.RelayPool {
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)
        return pool
    }

    private func notes(_ contents: [String], by keyPair: KeyPair) throws -> [NostrEvent] {
        try contents.map { content in
            try keyPair.signEvent(NostrEvent(pubkey: keyPair.publicKey, kind: 1, content: content))
        }
    }

    /// Records what `subscription` delivers until it ends.
    private func record(
        _ subscription: SubscriptionManager.ManagedSubscription
    ) -> (recorder: StreamRecorder<NostrEvent>, task: Task<Void, Never>) {
        let recorder = StreamRecorder<NostrEvent>()
        let events = subscription.events
        return (recorder, Task { await recorder.record(events) })
    }

    // MARK: - Who receives what

    @Test("every subscription asks the relays for itself and receives all that matches it")
    func subscriptionsDoNotShareOrStealEvents() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let alice = try KeyPair.generate()
        let bob = try KeyPair.generate()
        let alices = try notes(["from Alice"], by: alice)
        let bobs = try notes(["from Bob"], by: bob)
        // What each subscription is owed: its author's note, and for the
        // timeline both.
        server.answerRequests { subscription, _ in
            let stored: [NostrEvent] = switch subscription {
            case "alice": alices
            case "bob": bobs
            default: alices + bobs
            }
            return stored.compactMap { try? LoopbackRelayServer.eventFrame($0, subscription: subscription) }
                + [LoopbackRelayServer.endOfStoredEventsFrame(subscription: subscription)]
        }
        let pool = try await makePool(connectedTo: url)
        let manager = SubscriptionManager(relayPool: pool)

        // Three subscriptions for the same kind. They differ in whose notes
        // they want, and the last wants notes the others have had already.
        let first = try await manager.subscribe(
            filters: [Filter(authors: [alice.publicKey], kinds: [1])], id: "alice"
        )
        let second = try await manager.subscribe(
            filters: [Filter(authors: [bob.publicKey], kinds: [1])], id: "bob"
        )
        let third = try await manager.subscribe(filters: [Filter(kinds: [1])], id: "timeline")
        let (firstEvents, firstTask) = record(first)
        let (secondEvents, secondTask) = record(second)
        let (thirdEvents, thirdTask) = record(third)
        defer {
            firstTask.cancel()
            secondTask.cancel()
            thirdTask.cancel()
        }

        #expect(await eventually { await thirdEvents.elements.count == 2 })
        #expect(await firstEvents.elements.map(\.content) == ["from Alice"])
        #expect(await secondEvents.elements.map(\.content) == ["from Bob"])
        #expect(await thirdEvents.elements.map(\.content) == ["from Alice", "from Bob"])
        // Each was put to the relay as a request of its own.
        #expect(Set(server.requestedSubscriptionIDs) == ["alice", "bob", "timeline"])

        await manager.closeAll()
        await pool.disconnectAll()
    }

    // MARK: - Ending

    @Test("a one-time subscription delivers every stored event, then ends by itself")
    func oneTimeSubscriptionEndsAfterStoredEvents() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let stored = try notes((1...300).map { "note \($0)" }, by: KeyPair.generate())
        server.store(stored)
        let pool = try await makePool(connectedTo: url)
        let manager = SubscriptionManager(relayPool: pool)

        let subscription = try await manager.subscribe(
            filters: [Filter(kinds: [1])], options: .oneTime, id: "load"
        )
        let (recorder, task) = record(subscription)
        defer { task.cancel() }

        // The stream ends without anyone closing it…
        #expect(await eventually(timeout: 10) { await recorder.isFinished })
        // …and not before the last of the stored events has come through.
        #expect(await recorder.elements.map(\.id) == stored.map(\.id))
        #expect(await manager.subscription(id: "load") == nil)
        #expect(await eventually { server.closedSubscriptionIDs == ["load"] })

        await pool.disconnectAll()
    }

    @Test("a query returns what the relays have as soon as they have sent it")
    func queryReturnsAtEndOfStoredEvents() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let stored = try notes(["one", "two"], by: KeyPair.generate())
        server.store(stored)
        let pool = try await makePool(connectedTo: url)
        let manager = SubscriptionManager(relayPool: pool)

        let clock = ContinuousClock()
        var results: [NostrEvent] = []
        let elapsed = try await clock.measure {
            results = try await manager.query(QueryBuilder().kinds(.textNote), timeout: 30)
        }

        #expect(results.map(\.content) == ["one", "two"])
        #expect(elapsed < .seconds(5))
        #expect(await manager.statistics().totalEventsReceived == 2)
        #expect(await manager.activeSubscriptions().isEmpty)

        await pool.disconnectAll()
    }

    @Test("a subscription that is meant to stay open is not closed for being quiet")
    func quietSubscriptionsStayOpen() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.store([])
        let pool = try await makePool(connectedTo: url)
        let manager = SubscriptionManager(relayPool: pool)
        let late = try notes(["hours later"], by: KeyPair.generate())

        // Both have been silent for longer than they are allowed: no time at
        // all. One renews itself, as a feed does; the other does not.
        let feed = try await manager.subscribe(
            filters: [Filter(kinds: [1])],
            options: SubscriptionManager.SubscriptionOptions(autoRenew: true, inactivityTimeout: 0),
            id: "feed"
        )
        let lookup = try await manager.subscribe(
            filters: [Filter(kinds: [0])],
            options: SubscriptionManager.SubscriptionOptions(autoRenew: false, inactivityTimeout: 0),
            id: "lookup"
        )
        let (feedEvents, feedTask) = record(feed)
        let (lookupEvents, lookupTask) = record(lookup)
        defer {
            feedTask.cancel()
            lookupTask.cancel()
        }
        #expect(await eventually { server.requestCount == 2 })
        try await Task.sleep(for: .milliseconds(50))

        await manager.performCleanup()

        #expect(await manager.activeSubscriptions().map(\.id) == ["feed"])
        #expect(await eventually { await lookupEvents.isFinished })
        #expect(await feedEvents.isFinished == false)

        // And the feed is still a feed.
        server.send(try LoopbackRelayServer.eventFrame(late[0], subscription: "feed"))
        #expect(await eventually { await feedEvents.elements.map(\.content) == ["hours later"] })

        await manager.closeAll()
        await pool.disconnectAll()
    }

    @Test("closing a subscription ends its stream and closes it on the relay")
    func closingEndsTheStream() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.store([])
        let pool = try await makePool(connectedTo: url)
        let manager = SubscriptionManager(relayPool: pool)

        let subscription = try await manager.subscribe(filters: [Filter(kinds: [1])], id: "feed")
        let (recorder, task) = record(subscription)
        defer { task.cancel() }
        #expect(await eventually { server.requestCount == 1 })

        await manager.closeSubscription("feed")

        #expect(await eventually { await recorder.isFinished })
        #expect(await eventually { server.closedSubscriptionIDs == ["feed"] })
        #expect(await manager.activeSubscriptions().isEmpty)

        await pool.disconnectAll()
    }

    @Test("when the task reading a subscription is cancelled, the subscription is closed")
    func cancelledReaderClosesTheSubscription() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.store([])
        let pool = try await makePool(connectedTo: url)
        let manager = SubscriptionManager(relayPool: pool)

        let subscription = try await manager.subscribe(filters: [Filter(kinds: [1])], id: "feed")
        // A view's task, reading for as long as the view is on screen.
        let reader = Task {
            for await _ in subscription.events {}
        }
        #expect(await eventually { server.requestCount == 1 })
        try await Task.sleep(for: .milliseconds(50))

        reader.cancel()

        #expect(await eventually { await manager.subscription(id: "feed") == nil })
        #expect(await eventually { server.closedSubscriptionIDs == ["feed"] })

        await pool.disconnectAll()
    }

    // MARK: - Renewing

    @Test("a renewed subscription goes on delivering, without repeating what it had delivered")
    func renewalKeepsDelivering() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        let all = try notes(["first", "second", "published since", "live"], by: KeyPair.generate())
        // The relay has two notes at first, and a third by the time it is
        // asked again.
        let asked = Counter()
        server.answerRequests { subscription, _ in
            let stored = asked.increment() == 1 ? all.prefix(2) : all.prefix(3)
            return stored.compactMap { try? LoopbackRelayServer.eventFrame($0, subscription: subscription) }
                + [LoopbackRelayServer.endOfStoredEventsFrame(subscription: subscription)]
        }
        let pool = try await makePool(connectedTo: url)
        let manager = SubscriptionManager(relayPool: pool)

        let subscription = try await manager.subscribe(filters: [Filter(kinds: [1])], id: "feed")
        let (recorder, task) = record(subscription)
        defer { task.cancel() }
        #expect(await eventually { await recorder.elements.count == 2 })

        try await manager.renewSubscription("feed")

        // The relay sent all three again; only the new one is passed on.
        #expect(await eventually { await recorder.elements.count == 3 })
        #expect(await recorder.elements.map(\.content) == ["first", "second", "published since"])
        #expect(await recorder.isFinished == false)
        #expect(await manager.statistics().duplicatesFiltered == 2)

        // And what is published from now on arrives too.
        server.send(try LoopbackRelayServer.eventFrame(all[3], subscription: "feed"))
        #expect(await eventually {
            await recorder.elements.map(\.content) == ["first", "second", "published since", "live"]
        })

        await manager.closeAll()
        await pool.disconnectAll()
    }

    @Test("a subscription that renews itself is reopened when it is closed behind the manager's back")
    func closedBehindTheManagersBack() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.store([])
        let pool = try await makePool(connectedTo: url)
        let manager = SubscriptionManager(relayPool: pool)
        let live = try notes(["still here"], by: KeyPair.generate())

        let subscription = try await manager.subscribe(filters: [Filter(kinds: [1])], id: "feed")
        let (recorder, task) = record(subscription)
        defer { task.cancel() }
        #expect(await eventually { server.requestCount == 1 })

        // Something else that shares the pool closes it there.
        await pool.closeSubscription(id: "feed")

        #expect(await eventually { server.requestCount == 2 })
        #expect(await recorder.isFinished == false)
        server.send(try LoopbackRelayServer.eventFrame(live[0], subscription: "feed"))
        #expect(await eventually { await recorder.elements.map(\.content) == ["still here"] })

        await manager.closeAll()
        await pool.disconnectAll()
    }

    @Test("subscribing again under an id replaces the subscription that had it")
    func resubscribingUnderTheSameID() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }
        server.store([])
        let pool = try await makePool(connectedTo: url)
        let manager = SubscriptionManager(relayPool: pool)

        let old = try await manager.subscribe(filters: [Filter(kinds: [1])], id: "feed")
        let (oldEvents, oldTask) = record(old)
        defer { oldTask.cancel() }
        _ = try await manager.subscribe(filters: [Filter(kinds: [7])], id: "feed")

        #expect(await eventually { await oldEvents.isFinished })
        #expect(await manager.activeSubscriptions().count == 1)
        #expect(await manager.subscription(id: "feed")?.filters.first?.kinds == [7])

        await manager.closeAll()
        await pool.disconnectAll()
    }
}

/// Counts from one, from any thread.
private final class Counter: Sendable {
    private let count = Mutex(0)

    func increment() -> Int {
        count.withLock { count in
            count += 1
            return count
        }
    }
}
