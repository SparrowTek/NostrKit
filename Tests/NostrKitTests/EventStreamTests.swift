//
//  EventStreamTests.swift
//  NostrKitTests
//
//  `NostrEventStream` and the pool's own event streams against a loopback
//  relay that stores events and passes them on: what arrives, when loading
//  is over, and that a subscription nobody reads any more is closed at the
//  relay.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

// MARK: - Fixtures

/// Notes by `author`, a second apart, the first the oldest.
private func notes(
    _ count: Int,
    by author: KeyPair,
    tags: [[String]] = [],
    from start: TimeInterval = 1_700_000_000
) throws -> [NostrEvent] {
    try (0..<count).map { index in
        try author.signEvent(NostrEvent(
            pubkey: author.publicKey,
            createdAt: Date(timeIntervalSince1970: start + TimeInterval(index)),
            kind: 1,
            tags: tags,
            content: "note \(index)"
        ))
    }
}

/// How many events `stream` holds at the moment it has finished loading, or
/// `nil` if it has not within `timeout`.
///
/// It looks again after every turn of the main actor, so that a stream which
/// said it had loaded with events still on their way would be caught at it.
@MainActor
private func eventCountOnceLoaded(_ stream: NostrEventStream, timeout: Duration = .seconds(10)) async -> Int? {
    let deadline = ContinuousClock.now + timeout
    while stream.isLoading {
        guard ContinuousClock.now < deadline else { return nil }
        await Task.yield()
    }
    return stream.events.count
}

/// Keeps the main actor busy, as a view's own work does while events come
/// in.
@MainActor
private func occupyMainActor(for interval: TimeInterval) {
    Thread.sleep(forTimeInterval: interval)
}

// MARK: - The stream

@Suite("Event stream for views", .timeLimit(.minutes(1)))
struct EventStreamTests {

    @Test("what the relay has stored arrives, each event once, and loading is over")
    func storedEvents() async throws {
        let author = try KeyPair.generate()
        let stored = try notes(3, by: author)
        let reaction = try author.signEvent(NostrEvent(pubkey: author.publicKey, kind: 7, content: "+"))

        try await withStoringRelay(holding: stored + [reaction]) { pool, _ in
            let stream = await NostrEventStream(relayPool: pool)
            #expect(await !stream.isLoading)

            await stream.subscribe(to: Filter(kinds: [1]), id: "notes")
            #expect(await eventCountOnceLoaded(stream) == 3)

            // A relay sends what it has stored newest first.
            #expect(await stream.events.map(\.id) == stored.reversed().map(\.id))
            #expect(await stream.error == nil)
        }
    }

    @Test("loading is over when the stored events are in, and not before")
    func loadingEndsWithTheStoredEvents() async throws {
        let stored = try notes(300, by: KeyPair.generate())

        try await withStoringRelay(holding: stored) { pool, _ in
            let stream = await NostrEventStream(relayPool: pool)
            await stream.subscribe(to: Filter(kinds: [1]), id: "notes")

            // By the time the stream gets to take more than the first of
            // them, the relay has sent all three hundred and said that this
            // is all. That it has said so does not make them arrived.
            await occupyMainActor(for: 0.5)
            #expect(await eventCountOnceLoaded(stream) == 300)
        }
    }

    @Test("a relay with nothing to send ends the loading too")
    func nothingStored() async throws {
        try await withStoringRelay { pool, _ in
            let stream = await NostrEventStream(relayPool: pool)
            await stream.subscribe(to: Filter(kinds: [1]))

            #expect(await eventCountOnceLoaded(stream) == 0)
        }
    }

    @Test("an event two subscriptions deliver is kept once")
    func overlappingSubscriptions() async throws {
        let author = try KeyPair.generate()
        let stored = try notes(4, by: author) + notes(2, by: KeyPair.generate())

        try await withStoringRelay(holding: stored) { pool, relay in
            let stream = await NostrEventStream(relayPool: pool)
            await stream.subscribe(to: Filter(kinds: [1]), id: "all notes")
            await stream.subscribe(to: Filter(authors: [author.publicKey]), id: "one author")

            #expect(await eventCountOnceLoaded(stream) == 6)
            #expect(relay.openSubscriptionCount == 2)
            #expect(await Set(stream.events.map(\.id)) == Set(stored.map(\.id)))
        }
    }

    @Test("the buffer keeps the latest arrivals, and what has left it is not taken a second time")
    func bufferKeepsTheLatestArrivals() async throws {
        let stored = try notes(12, by: KeyPair.generate())

        try await withStoringRelay(holding: stored) { pool, _ in
            let stream = await NostrEventStream(relayPool: pool, bufferSize: 5)
            await stream.subscribe(to: Filter(kinds: [1]), id: "first")
            #expect(await eventCountOnceLoaded(stream) == 5)

            // Newest first off the relay: the last five to arrive are the
            // five oldest notes.
            let kept = stored.prefix(5).reversed().map(\.id)
            #expect(await stream.events.map(\.id) == kept)

            // The same twelve again, under another name.
            await stream.subscribe(to: Filter(kinds: [1]), id: "second")
            #expect(await eventCountOnceLoaded(stream) == 5)
            #expect(await stream.events.map(\.id) == kept)
        }
    }

    @Test("without a window an event that left the buffer comes back, and none is ever there twice")
    func noDeduplicationWindow() async throws {
        let stored = try notes(12, by: KeyPair.generate())

        try await withStoringRelay(holding: stored) { pool, _ in
            let stream = await NostrEventStream(relayPool: pool, bufferSize: 5, deduplicationWindow: 0)
            await stream.subscribe(to: Filter(kinds: [1]), id: "first")
            #expect(await eventCountOnceLoaded(stream) == 5)

            await stream.subscribe(to: Filter(kinds: [1]), id: "second")
            #expect(await eventCountOnceLoaded(stream) == 5)

            let ids = await stream.events.map(\.id)
            #expect(Set(ids).count == 5)
            // The seven that had left were taken again, and pushed out the
            // five that were there; those five then came back in turn.
            #expect(ids == stored.prefix(5).reversed().map(\.id))
        }
    }

    @Test("a buffer of nothing holds nothing")
    func emptyBuffer() async throws {
        let stored = try notes(3, by: KeyPair.generate())

        try await withStoringRelay(holding: stored) { pool, _ in
            let stream = await NostrEventStream(relayPool: pool, bufferSize: 0)
            await stream.subscribe(to: Filter(kinds: [1]))

            #expect(await eventCountOnceLoaded(stream) == 0)
        }
    }

    @Test("an event published through the stream is accepted, and arrives on its subscription")
    func publishing() async throws {
        let author = try KeyPair.generate()
        let note = try #require(try notes(1, by: author).first)

        try await withStoringRelay { pool, relay in
            let stream = await NostrEventStream(relayPool: pool)
            await stream.subscribe(to: Filter(authors: [author.publicKey]))
            #expect(await eventCountOnceLoaded(stream) == 0)

            let results = await stream.publish(note)
            #expect(results.count == 1)
            #expect(results.allSatisfy { $0.success })
            #expect(await stream.error == nil)
            #expect(relay.receivedEvents.map(\.id) == [note.id])

            #expect(await eventually { await stream.events.map(\.id) == [note.id] })
        }
    }

    @Test("an event no relay accepts is the stream's error, with the relay's reason")
    func publishingWhatNoRelayAccepts() async throws {
        let note = try #require(try notes(1, by: KeyPair.generate()).first)

        try await withStoringRelay { pool, relay in
            relay.refuseEvents(because: "blocked: not on the list")
            let stream = await NostrEventStream(relayPool: pool)

            let results = await stream.publish(note)
            #expect(results.count == 1)
            #expect(!results.contains { $0.success })

            guard case .publishFailed(let eventID, let message)? = await stream.error as? NostrKitError else {
                Issue.record("Expected publishFailed, got \(String(describing: await stream.error))")
                return
            }
            #expect(eventID == note.id)
            #expect(message.contains("not on the list"))

            await stream.clearError()
            #expect(await stream.error == nil)
        }
    }

    @Test("a pool without relays cannot be subscribed to, and nothing stays loading")
    func noRelays() async throws {
        let stream = await NostrEventStream(relayPool: NostrKit.RelayPool())
        await stream.subscribe(to: Filter(kinds: [1]), id: "notes")

        #expect(await !stream.isLoading)
        guard case .notFound? = await stream.error as? NostrError else {
            Issue.record("Expected notFound, got \(String(describing: await stream.error))")
            return
        }

        // Nothing was left behind under the name.
        await stream.unsubscribe(id: "notes")
        #expect(await !stream.isLoading)
    }

    @Test("unsubscribing closes the subscription at the relay")
    func unsubscribing() async throws {
        try await withStoringRelay { pool, relay in
            let stream = await NostrEventStream(relayPool: pool)
            await stream.subscribe(to: Filter(kinds: [1]), id: "notes")
            await stream.subscribe(to: Filter(kinds: [7]), id: "reactions")
            await stream.subscribe(to: Filter(kinds: [6]), id: "reposts")
            #expect(await eventually { relay.openSubscriptionCount == 3 })

            await stream.unsubscribe(id: "reactions")
            #expect(await eventually { relay.openSubscriptionCount == 2 })

            // A name nothing is held under changes nothing.
            await stream.unsubscribe(id: "reactions")
            await stream.unsubscribe(id: "never made")
            #expect(relay.openSubscriptionCount == 2)

            await stream.unsubscribeAll()
            #expect(await eventually { relay.openSubscriptionCount == 0 })
            #expect(await !stream.isLoading)
        }
    }

    @Test("a subscription made under a name that is taken replaces the one that had it")
    func aNameIsReplaced() async throws {
        let alice = try KeyPair.generate()
        let bob = try KeyPair.generate()
        let stored = try notes(2, by: alice) + notes(3, by: bob)
        let later = Date().timeIntervalSince1970

        try await withStoringRelay(holding: stored) { pool, relay in
            let stream = await NostrEventStream(relayPool: pool)
            await stream.subscribe(to: Filter(authors: [alice.publicKey]), id: "feed")
            #expect(await eventCountOnceLoaded(stream) == 2)

            await stream.subscribe(to: Filter(authors: [bob.publicKey]), id: "feed")
            #expect(await eventCountOnceLoaded(stream) == 5)
            #expect(await eventually { relay.openSubscriptionCount == 1 })

            // Only the subscription that has the name now is listened to.
            let fromAlice = try #require(try notes(1, by: alice, from: later).first)
            let fromBob = try #require(try notes(1, by: bob, from: later).first)
            _ = await pool.publish(fromAlice)
            _ = await pool.publish(fromBob)

            #expect(await eventually { await stream.events.contains { $0.id == fromBob.id } })
            #expect(await !stream.events.contains { $0.id == fromAlice.id })
            #expect(await stream.events.count == 6)
        }
    }

    @Test("a stream that goes away closes its subscriptions at the relay")
    func streamThatGoesAway() async throws {
        let stored = try notes(2, by: KeyPair.generate())

        try await withStoringRelay(holding: stored) { pool, relay in
            var stream: NostrEventStream? = await NostrEventStream(relayPool: pool)
            await stream?.subscribe(to: Filter(kinds: [1]), id: "notes")
            await stream?.subscribe(to: Filter(kinds: [7]), id: "reactions")
            if let stream {
                #expect(await eventCountOnceLoaded(stream) == 2)
            }
            #expect(await eventually { relay.openSubscriptionCount == 2 })

            // Nothing holds on to it: not the tasks that listen for it, and
            // not the pool.
            weak let released = stream
            stream = nil
            #expect(await eventually { released == nil })
            #expect(await eventually { relay.openSubscriptionCount == 0 })
        }
    }

    @Test("the stream follows the pool's relays")
    func relayStates() async throws {
        try await withStoringRelay { pool, _ in
            let url = try #require(await pool.connectedRelays.first?.url)
            let stream = await NostrEventStream(relayPool: pool)

            #expect(await eventually { await stream.connectionState.isConnected })
            #expect(await stream.relayStates == [url: .connected])

            await pool.disconnect(from: url)
            #expect(await eventually { await !stream.connectionState.isConnected })
            #expect(await stream.relayStates == [url: .disconnected])
        }
    }

    @Test("cleared events are forgotten: a relay that sends them again puts them back")
    func clearingEvents() async throws {
        let stored = try notes(3, by: KeyPair.generate())

        try await withStoringRelay(holding: stored) { pool, _ in
            let stream = await NostrEventStream(relayPool: pool)
            await stream.subscribe(to: Filter(kinds: [1]), id: "notes")
            #expect(await eventCountOnceLoaded(stream) == 3)

            await stream.clearEvents()
            #expect(await stream.events.isEmpty)

            await stream.subscribe(to: Filter(kinds: [1]), id: "notes")
            #expect(await eventCountOnceLoaded(stream) == 3)
        }
    }
}

// MARK: - The pool's own streams

@Suite("Event streams of the pool", .timeLimit(.minutes(1)))
struct PoolEventStreamTests {

    @Test("a stream that is read to a point and left closes its subscription at the relay")
    func readerThatStops() async throws {
        let author = try KeyPair.generate()
        let stored = try notes(3, by: author)

        try await withStoringRelay(holding: stored) { pool, relay in
            var received: [EventID] = []
            for try await event in await pool.userEvents(pubkey: author.publicKey, kinds: [1]) {
                received.append(event.id)
                if received.count == stored.count { break }
            }

            #expect(Set(received) == Set(stored.map(\.id)))
            #expect(await eventually { relay.openSubscriptionCount == 0 })
            #expect(relay.requestCount == 1)
        }
    }

    @Test("a reader that is cancelled closes its subscription at the relay")
    func readerThatIsCancelled() async throws {
        try await withStoringRelay { pool, relay in
            let reading = Task {
                var count = 0
                for try await _ in await pool.events(for: Filter(kinds: [1])) {
                    count += 1
                }
                return count
            }
            #expect(await eventually { relay.openSubscriptionCount == 1 })

            reading.cancel()
            let received = try await value(of: reading)
            #expect(received == 0)
            #expect(await eventually { relay.openSubscriptionCount == 0 })
        }
    }

    @Test("mentions and replies are asked for by tag")
    func mentionsAndReplies() async throws {
        let alice = try KeyPair.generate()
        let bob = try KeyPair.generate()
        let root = try #require(try notes(1, by: alice).first)
        let reply = try bob.signEvent(NostrEvent(
            pubkey: bob.publicKey,
            kind: 1,
            tags: [["e", root.id, "", "root"], ["p", alice.publicKey]],
            content: "a reply"
        ))

        try await withStoringRelay(holding: [root, reply]) { pool, _ in
            for try await event in await pool.replies(to: root.id) {
                #expect(event.id == reply.id)
                break
            }
            for try await event in await pool.mentions(for: alice.publicKey) {
                #expect(event.id == reply.id)
                break
            }
        }
    }

    @Test("without relays the stream ends with the reason")
    func noRelays() async throws {
        let pool = NostrKit.RelayPool()

        await #expect(throws: NostrError.self) {
            for try await _ in await pool.events(for: Filter(kinds: [1])) {}
        }
    }
}

// MARK: - Query builders

@Suite("Query builders")
struct QueryBuilderTests {

    private let author = "a".repeated(64)
    private let other = "b".repeated(64)

    @Test("a thread is the notes that name its root, and one filter")
    func thread() throws {
        let alice = try KeyPair.generate()
        let bob = try KeyPair.generate()
        let root = try #require(try notes(1, by: alice).first)
        let reply = try bob.signEvent(NostrEvent(
            pubkey: bob.publicKey,
            kind: 1,
            tags: [["e", root.id, "", "root"]],
            content: "a reply"
        ))
        let reaction = try bob.signEvent(NostrEvent(pubkey: bob.publicKey, kind: 7, tags: [["e", root.id]], content: "+"))

        let filter = QueryBuilder.thread(rootEvent: root).build()
        #expect(filter.ids == nil)
        #expect(filter.kinds == [1])
        #expect(filter.e == [root.id])

        #expect(filter.matches(reply))
        #expect(!filter.matches(reaction))
        #expect(!filter.matches(root))

        #expect(QueryBuilder.repliesTo(root).build().matches(reply))
    }

    @Test("asking for the root along with the thread no longer asks for nothing")
    @available(*, deprecated)
    func threadIncludingRoot() throws {
        let alice = try KeyPair.generate()
        let root = try #require(try notes(1, by: alice).first)
        let reply = try alice.signEvent(NostrEvent(pubkey: alice.publicKey, kind: 1, tags: [["e", root.id]], content: "more"))

        for includeRoot in [true, false] {
            let filter = QueryBuilder.thread(rootEvent: root, includeRoot: includeRoot).build()
            #expect(filter.ids == nil)
            #expect(filter.matches(reply))
        }
    }

    @Test("hashtags are asked for as they are written: lower-cased, without the sign")
    func hashtags() throws {
        let filter = QueryBuilder().kinds(.textNote).hashtags("#Nostr", "swift").build()
        #expect(filter.tags == ["t": ["nostr", "swift"]])

        let encoded = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(filter)) as? [String: Any])
        #expect(encoded["#t"] as? [String] == ["nostr", "swift"])

        let alice = try KeyPair.generate()
        let tagged = try #require(try notes(1, by: alice, tags: [["t", "nostr"]]).first)
        let untagged = try #require(try notes(1, by: alice).first)
        #expect(filter.matches(tagged))
        #expect(!filter.matches(untagged))
    }

    @Test("a tag condition goes where the filter keeps it, and the last one given counts")
    func tagConditions() {
        let filter = QueryBuilder()
            .tag("e", values: "1".repeated(64))
            .tag("p", values: author)
            .tag("d", values: "draft")
            .tag("d", values: "article")
            .referencingUsers(other)
            .build()

        #expect(filter.e == ["1".repeated(64)])
        #expect(filter.p == [other])
        #expect(filter.tags == ["d": ["article"]])
    }

    @Test("a date no timestamp can hold is the nearest one that can be, not a crash")
    func datesOutOfRange() {
        let filter = QueryBuilder()
            .since(Date(timeIntervalSince1970: -.infinity))
            .until(Date(timeIntervalSince1970: .infinity))
            .build()

        #expect(filter.since == .min)
        #expect(filter.until == .max)

        let between = QueryBuilder()
            .between(Date(timeIntervalSince1970: 10.9), and: Date(timeIntervalSince1970: 20.2))
            .build()
        #expect(between.since == 10)
        #expect(between.until == 20)
    }

    @Test("the conditions of the chained builder hold together: one filter, not one each")
    func chainedBuilder() {
        let from = Date(timeIntervalSince1970: 100)
        let filters = EventQueryBuilder()
            .authors([author])
            .kinds([1, 6])
            .timeRange(from: from)
            .referencingEvents(["1".repeated(64)])
            .mentioningUsers([other])
            .search("relays")
            .limit(20)
            .build()

        #expect(filters.count == 1)
        let filter = filters.first
        #expect(filter?.authors == [author])
        #expect(filter?.kinds == [1, 6])
        #expect(filter?.since == 100)
        #expect(filter?.until == nil)
        #expect(filter?.e == ["1".repeated(64)])
        #expect(filter?.p == [other])
        #expect(filter?.search == "relays")
        #expect(filter?.limit == 20)
    }

    @Test("a condition the chained builder is given twice is replaced, and an empty builder asks for everything")
    func chainedBuilderReplaces() {
        let builder = EventQueryBuilder()
        #expect(builder.build().count == 1)
        #expect(builder.build().first?.authors == nil)

        builder.authors([author])
        builder.authors([other])
        builder.limit(5)
        builder.limit(10)

        let filter = builder.build().first
        #expect(filter?.authors == [other])
        #expect(filter?.limit == 10)
    }
}

private extension String {
    func repeated(_ count: Int) -> String {
        String(repeating: self, count: count)
    }
}
