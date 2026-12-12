//
//  RelaySubscriptionIntegrityTests.swift
//  NostrKitTests
//
//  What a pool subscription hands on, against a scripted loopback relay that
//  sends whatever a test tells it to: only what the subscription asked for,
//  only to the subscription it was sent for, and — when an id is used a
//  second time — only to the subscription that has the id now.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("What a subscription delivers, over real sockets", .timeLimit(.minutes(1)))
struct RelaySubscriptionIntegrityTests {

    private let alice: KeyPair
    private let mallory: KeyPair

    init() throws {
        alice = try KeyPair.generate()
        mallory = try KeyPair.generate()
    }

    // MARK: - Fixtures

    private func event(by author: KeyPair, kind: Int = 1, content: String = "") throws -> NostrEvent {
        try author.signEvent(NostrEvent(pubkey: author.publicKey, kind: kind, content: content))
    }

    /// Runs `body` with a pool connected to a relay that does what the test
    /// scripts.
    private func withScriptedRelay(
        _ body: (NostrKit.RelayPool, LoopbackRelayServer) async throws -> Void
    ) async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))

        let outcome: Result<Void, any Error>
        do {
            try await pool.addRelay(url: url)
            try await pool.connect(to: url)
            outcome = .success(try await body(pool, server))
        } catch {
            outcome = .failure(error)
        }

        await pool.disconnectAll()
        server.stop()
        try outcome.get()
    }

    /// Starts recording what `subscription` delivers.
    private func record(_ subscription: PoolSubscription) async -> (recorder: StreamRecorder<NostrEvent>, recording: Task<Void, Never>) {
        let recorder = StreamRecorder<NostrEvent>()
        let events = await subscription.events
        return (recorder, Task { await recorder.record(events) })
    }

    /// The kind of each frame a client sent about the subscription `id`, in
    /// order: `REQ` or `CLOSE`.
    private func frameKinds(about id: String, on server: LoopbackRelayServer) -> [String] {
        server.receivedFrames.compactMap { frame in
            guard let parts = try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [Any],
                  parts.count >= 2, parts[1] as? String == id else { return nil }
            return parts[0] as? String
        }
    }

    // MARK: - Only what was asked for

    @Test("an event the subscription did not ask for is not delivered")
    func eventsNotAskedFor() async throws {
        let wanted = try event(by: alice, content: "the note that was asked for")
        let fromSomeoneElse = try event(by: mallory, content: "a note nobody asked for")
        let ofAnotherKind = try event(by: alice, kind: 7, content: "+")

        try await withScriptedRelay { pool, server in
            // A relay that answers every request with everything it has.
            server.store([fromSomeoneElse, wanted, ofAnotherKind])

            let asked = Filter(authors: [alice.publicKey], kinds: [1])
            let subscription = try await pool.subscribe(filters: [asked], id: "notes")
            let (recorder, recording) = await record(subscription)
            defer { recording.cancel() }

            #expect(await subscription.waitForStoredEvents(timeout: 5))
            #expect(await eventually { await recorder.elements.map(\.id) == [wanted.id] })
            #expect(await subscription.deliveredEventCount == 1)

            // A fetch is a subscription like any other.
            let fetched = try await pool.fetchEvents(matching: [asked], timeout: 5)
            #expect(fetched.map(\.id) == [wanted.id])
        }
    }

    @Test("an event any one of the filters asks for is delivered")
    func anyOfTheFilters() async throws {
        let note = try event(by: alice, content: "a note")
        let reaction = try event(by: mallory, kind: 7, content: "+")
        let repost = try event(by: mallory, kind: 6)

        try await withScriptedRelay { pool, server in
            server.store([note, reaction, repost])

            let subscription = try await pool.subscribe(
                filters: [Filter(authors: [alice.publicKey], kinds: [1]), Filter(kinds: [7])],
                id: "notes and reactions"
            )
            let (recorder, recording) = await record(subscription)
            defer { recording.cancel() }

            #expect(await subscription.waitForStoredEvents(timeout: 5))
            #expect(await eventually { await recorder.elements.map(\.id) == [note.id, reaction.id] })
        }
    }

    @Test("what a search found is judged by the filter's other conditions")
    func searchFilters() async throws {
        let found = try event(by: alice, content: "nothing in here says relays")
        let ofAnotherKind = try event(by: alice, kind: 7, content: "relays")

        try await withScriptedRelay { pool, server in
            server.store([found, ofAnotherKind])

            let fetched = try await pool.fetchEvents(matching: [Filter(kinds: [1], search: "relays")], timeout: 5)
            #expect(fetched.map(\.id) == [found.id])
        }
    }

    // MARK: - Only to the subscription it is for

    @Test("an answer reaches the subscription it names, and no other")
    func routing() async throws {
        let note = try event(by: alice, content: "for the first")

        try await withScriptedRelay { pool, server in
            // The relay says nothing until told to.
            server.answerRequests { _, _ in [] }

            let first = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "first")
            let second = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "second")
            let (firstRecorder, firstRecording) = await record(first)
            let (secondRecorder, secondRecording) = await record(second)
            defer { firstRecording.cancel(); secondRecording.cancel() }
            #expect(await eventually { server.requestedSubscriptionIDs == ["first", "second"] })

            server.send(try LoopbackRelayServer.eventFrame(note, subscription: "first"))
            server.send(LoopbackRelayServer.endOfStoredEventsFrame(subscription: "first"))

            #expect(await first.waitForStoredEvents(timeout: 5))
            #expect(await firstRecorder.elements.map(\.id) == [note.id])
            #expect(await !second.hasReceivedStoredEvents)
            #expect(await secondRecorder.elements.isEmpty)

            // Under an id the pool has no subscription for, it goes nowhere.
            server.send(try LoopbackRelayServer.eventFrame(note, subscription: "nobody's"))
            server.send(LoopbackRelayServer.endOfStoredEventsFrame(subscription: "second"))
            #expect(await second.waitForStoredEvents(timeout: 5))
            #expect(await secondRecorder.elements.isEmpty)
        }
    }

    // MARK: - An id used again

    @Test("an id that is taken changes hands: the earlier subscription ends, and is closed before the id is asked with again")
    func idThatIsTaken() async throws {
        let note = try event(by: alice, content: "a note")
        let reaction = try event(by: alice, kind: 7, content: "+")

        try await withScriptedRelay { pool, server in
            server.answerRequests { subscription, _ in
                [LoopbackRelayServer.endOfStoredEventsFrame(subscription: subscription)]
            }

            let first = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "feed")
            let (firstRecorder, firstRecording) = await record(first)
            defer { firstRecording.cancel() }
            #expect(await first.waitForStoredEvents(timeout: 5))

            let second = try await pool.subscribe(filters: [Filter(kinds: [7])], id: "feed")
            let (secondRecorder, secondRecording) = await record(second)
            defer { secondRecording.cancel() }

            // Whoever read the first is let go.
            #expect(await eventually { await firstRecorder.isFinished })
            #expect(await eventually { frameKinds(about: "feed", on: server) == ["REQ", "CLOSE", "REQ"] })
            #expect(await second.waitForStoredEvents(timeout: 5))

            // What comes in under the id is the second one's, by its filters.
            server.send(try LoopbackRelayServer.eventFrame(note, subscription: "feed"))
            server.send(try LoopbackRelayServer.eventFrame(reaction, subscription: "feed"))
            #expect(await eventually { await secondRecorder.elements.map(\.id) == [reaction.id] })
            #expect(await firstRecorder.elements.isEmpty)

            // Closing the one that was replaced does not close its successor.
            await pool.close(first)
            let another = try event(by: mallory, kind: 7, content: "-")
            server.send(try LoopbackRelayServer.eventFrame(another, subscription: "feed"))
            #expect(await eventually { await secondRecorder.elements.map(\.id) == [reaction.id, another.id] })
            #expect(server.closedSubscriptionIDs == ["feed"])

            // Closing the successor does.
            await pool.close(second)
            #expect(await eventually { server.closedSubscriptionIDs == ["feed", "feed"] })
            #expect(await eventually { await secondRecorder.isFinished })
        }
    }

    @Test("a stream of the pool whose id is taken over ends, and leaves the new one open")
    func streamWhoseIdIsTaken() async throws {
        let note = try event(by: alice, content: "a note")

        try await withScriptedRelay { pool, server in
            server.answerRequests { subscription, _ in
                [LoopbackRelayServer.endOfStoredEventsFrame(subscription: subscription)]
            }

            let reading = Task {
                var received: [EventID] = []
                for try await event in await pool.events(for: Filter(kinds: [7]), subscriptionId: "feed") {
                    received.append(event.id)
                }
                return received
            }
            #expect(await eventually { server.requestedSubscriptionIDs == ["feed"] })

            let successor = try await pool.subscribe(filters: [Filter(kinds: [1])], id: "feed")
            let (recorder, recording) = await record(successor)
            defer { recording.cancel() }

            // The stream ends by itself, having received nothing.
            let received = try await value(of: reading)
            #expect(received.isEmpty)

            // Its end did not close the subscription that has the id now.
            #expect(await eventually { frameKinds(about: "feed", on: server) == ["REQ", "CLOSE", "REQ"] })
            server.send(try LoopbackRelayServer.eventFrame(note, subscription: "feed"))
            #expect(await eventually { await recorder.elements.map(\.id) == [note.id] })
            #expect(server.closedSubscriptionIDs == ["feed"])
        }
    }
}
