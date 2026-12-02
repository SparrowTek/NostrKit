//
//  EventCacheTests.swift
//  NostrKitTests
//
//  The event cache: what it accepts, what it finds again, what it forgets,
//  and what it leaves alone on disk.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("Event cache")
struct EventCacheTests {

    private let author: KeyPair

    init() throws {
        author = try KeyPair.generate()
    }

    private func note(
        _ content: String,
        by keyPair: KeyPair? = nil,
        kind: Int = 1,
        age: TimeInterval = 0,
        tags: [[String]] = []
    ) throws -> NostrEvent {
        let keyPair = keyPair ?? author
        return try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            createdAt: Date().addingTimeInterval(-age),
            kind: kind,
            tags: tags,
            content: content
        ))
    }

    /// Runs `body` with a directory of its own for a cache to keep its
    /// events in, inside a parent that is removed afterwards.
    private func withCacheDirectory(_ body: (URL) async throws -> Void) async throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("nostrkit-cache-tests-\(UUID().uuidString)", isDirectory: true)
        let directory = parent.appendingPathComponent("events", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        try await body(directory)
    }

    private func diskCache(in directory: URL, maxMemoryEvents: Int = 100, maxEventAge: TimeInterval = 86_400) -> EventCache {
        EventCache(configuration: EventCache.Configuration(
            maxMemoryEvents: maxMemoryEvents,
            maxEventAge: maxEventAge,
            persistence: .disk(directory: directory, maxSize: 10_000_000),
            autoCleanup: false,
            cleanupInterval: 3_600
        ))
    }

    // MARK: - What is accepted

    @Test("an authentic event is cached however old it is")
    func oldEventsAreCached() async throws {
        let cache = EventCache()
        // A profile nobody has touched in three years: the usual case, not
        // a rare one.
        let profile = try note(#"{"name":"alice"}"#, kind: 0, age: 3 * 365 * 86_400)

        #expect(try await cache.store(profile))
        #expect(await cache.event(id: profile.id)?.id == profile.id)
        #expect(await cache.query(filter: Filter(authors: [author.publicKey], kinds: [0])).map(\.id) == [profile.id])
    }

    @Test("an event that is not authentic is not cached")
    func forgedEventsAreRefused() async throws {
        let cache = EventCache()
        let genuine = try note("as written")
        let altered = try NostrEvent(
            id: genuine.id,
            pubkey: genuine.pubkey,
            createdAt: genuine.createdAt,
            kind: genuine.kind,
            tags: genuine.tags,
            content: "as altered",
            sig: genuine.sig
        )

        await #expect(throws: NostrError.self) { try await cache.store(altered) }
        #expect(await cache.event(id: genuine.id) == nil)
        #expect(await cache.statistics().totalEvents == 0)
    }

    @Test("storing an event twice stores it once")
    func storingTwice() async throws {
        let cache = EventCache()
        let event = try note("once")

        #expect(try await cache.store(event))
        #expect(try await cache.store(event) == false)
        #expect(try await cache.storeMany([event, try note("another")]) == 1)
        #expect(await cache.statistics().totalEvents == 2)
    }

    // MARK: - Queries

    @Test("a query returns what matches, newest first, and no more than its limit")
    func queryOrderAndLimit() async throws {
        let cache = EventCache()
        let other = try KeyPair.generate()
        let oldest = try note("oldest", age: 300)
        let middle = try note("middle", age: 200)
        let newest = try note("newest", age: 100)
        let others = try note("someone else's", by: other, age: 150)
        let reaction = try note("+", kind: 7, age: 50)
        try await cache.storeMany([middle, reaction, oldest, others, newest])

        let mine = Filter(authors: [author.publicKey], kinds: [1])
        #expect(await cache.query(filter: mine).map(\.content) == ["newest", "middle", "oldest"])

        var limited = mine
        limited.limit = 2
        #expect(await cache.query(filter: limited).map(\.content) == ["newest", "middle"])

        #expect(await cache.query(filter: Filter(kinds: [1])).map(\.content) == ["newest", "someone else's", "middle", "oldest"])
        #expect(await cache.query(filter: Filter(ids: [others.id, reaction.id])).map(\.content) == ["+", "someone else's"])
        #expect(await cache.query(filter: Filter()).count == 5)

        var window = Filter(kinds: [1])
        window.since = middle.createdAt
        window.until = others.createdAt
        #expect(await cache.query(filter: window).map(\.content) == ["someone else's", "middle"])
    }

    @Test("events of the same second come back lowest id first")
    func tiesAreBrokenByID() async throws {
        let cache = EventCache()
        let moment = Date(timeIntervalSince1970: 1_700_000_000)
        let events = try (1...5).map { index in
            try author.signEvent(NostrEvent(pubkey: author.publicKey, createdAt: moment, kind: 1, content: "note \(index)"))
        }
        try await cache.storeMany(events.shuffled())

        #expect(await cache.query(filter: Filter(kinds: [1])).map(\.id) == events.map(\.id).sorted())
    }

    @Test("a query for a tag finds the events that carry it, and nothing when none does")
    func tagQueries() async throws {
        let cache = EventCache()
        let root = try note("root")
        let stranger = try KeyPair.generate().publicKey
        let reply = try note("reply", tags: [["e", root.id], ["p", author.publicKey]])
        let unrelated = try note("unrelated")
        try await cache.storeMany([root, reply, unrelated])

        #expect(await cache.query(filter: Filter(kinds: [1], e: [root.id])).map(\.content) == ["reply"])
        #expect(await cache.query(filter: Filter(p: [author.publicKey])).map(\.content) == ["reply"])
        // Nothing refers to this event. That is no matches, not no condition.
        #expect(await cache.query(filter: Filter(kinds: [1], e: [unrelated.id])).isEmpty)
        #expect(await cache.query(filter: Filter(kinds: [1], p: [stranger])).isEmpty)
    }

    @Test("a search matches the content, ignoring case")
    func search() async throws {
        let cache = EventCache()
        try await cache.storeMany([try note("Good morning, Nostr"), try note("good night")])

        var filter = Filter(kinds: [1])
        filter.search = "MORNING"
        #expect(await cache.query(filter: filter).map(\.content) == ["Good morning, Nostr"])
    }

    // MARK: - Memory

    @Test("when memory is full the event used longest ago makes room")
    func leastRecentlyUsedIsEvicted() async throws {
        let cache = EventCache(configuration: .memory(maxEvents: 2))
        let first = try note("first")
        let second = try note("second")
        let third = try note("third")

        try await cache.store(first)
        try await cache.store(second)
        // Reading the first makes the second the one used longest ago.
        #expect(await cache.event(id: first.id) != nil)
        try await cache.store(third)

        #expect(await cache.event(id: second.id) == nil)
        #expect(await cache.event(id: first.id) != nil)
        #expect(await cache.event(id: third.id) != nil)
        // And what was evicted is not found by a query either.
        #expect(Set(await cache.query(filter: Filter(kinds: [1])).map(\.content)) == ["first", "third"])
        #expect(await cache.statistics().totalEvents == 2)
    }

    @Test("many reads of the same events do not disturb which one is evicted")
    func evictionOrderAfterManyReads() async throws {
        let cache = EventCache(configuration: .memory(maxEvents: 3))
        let events = try (1...3).map { try note("note \($0)") }
        try await cache.storeMany(events)

        // Far more reads than the cache holds events, ending on the first.
        for round in 0..<500 {
            _ = await cache.event(id: events[round % 2 == 0 ? 1 : 2].id)
        }
        _ = await cache.event(id: events[2].id)
        _ = await cache.event(id: events[0].id)
        try await cache.store(try note("note 4"))

        #expect(await cache.event(id: events[1].id) == nil)
        #expect(Set(await cache.query(filter: Filter(kinds: [1])).map(\.content)) == ["note 1", "note 3", "note 4"])
    }

    // MARK: - Expiry

    @Test("an event is dropped when it has been cached for too long, not when it was written long ago")
    func expiryGoesByTimeInTheCache() async throws {
        let cache = EventCache(configuration: EventCache.Configuration(
            maxMemoryEvents: 100,
            maxEventAge: 0.3,
            persistence: .memory,
            autoCleanup: false,
            cleanupInterval: 3_600
        ))
        let ancient = try note("written years ago", age: 5 * 365 * 86_400)
        try await cache.store(ancient)

        // Just cached, so it stays, whatever its date.
        await cache.performCleanup()
        #expect(await cache.event(id: ancient.id) != nil)

        try await Task.sleep(for: .milliseconds(400))
        let fresh = try note("written just now")
        try await cache.store(fresh)
        await cache.performCleanup()

        #expect(await cache.event(id: ancient.id) == nil)
        #expect(await cache.event(id: fresh.id) != nil)
        #expect(await cache.query(filter: Filter(kinds: [1])).map(\.content) == ["written just now"])
    }

    // MARK: - Deletion requests

    @Test("a deletion request removes its author's events, and only if it is authentic")
    func deletionRequests() async throws {
        let cache = EventCache()
        let stranger = try KeyPair.generate()
        let mine = try note("mine")
        let alsoMine = try note("also mine")
        try await cache.storeMany([mine, alsoMine])

        // Someone else asks for my event to be deleted.
        await cache.processDeletion(try note("", by: stranger, kind: 5, tags: [["e", mine.id]]))
        #expect(await cache.event(id: mine.id) != nil)

        // A request in my name that I did not sign.
        let unsigned = NostrEvent(pubkey: author.publicKey, kind: 5, tags: [["e", mine.id]], content: "")
        let forged = try NostrEvent(
            id: unsigned.calculateId(),
            pubkey: unsigned.pubkey,
            createdAt: unsigned.createdAt,
            kind: unsigned.kind,
            tags: unsigned.tags,
            content: unsigned.content,
            sig: mine.sig
        )
        await cache.processDeletion(forged)
        #expect(await cache.event(id: mine.id) != nil)

        // My own.
        await cache.processDeletion(try note("", kind: 5, tags: [["e", mine.id]]))
        #expect(await cache.event(id: mine.id) == nil)
        #expect(await cache.event(id: alsoMine.id) != nil)
        #expect(await cache.query(filter: Filter(kinds: [1])).map(\.content) == ["also mine"])
    }

    // MARK: - Disk

    @Test("what was cached on disk is found again by a new cache, by id, author, kind and tag")
    func diskCacheSurvivesARelaunch() async throws {
        try await withCacheDirectory { directory in
            let other = try KeyPair.generate()
            let root = try note("root", age: 30)
            let reply = try note("reply", by: other, age: 20, tags: [["e", root.id]])
            let profile = try note(#"{"name":"alice"}"#, kind: 0, age: 10)
            try await diskCache(in: directory).storeMany([root, reply, profile])

            // The app quits and starts again: a new cache over the same files.
            let relaunched = diskCache(in: directory)

            #expect(await relaunched.query(filter: Filter(authors: [author.publicKey])).map(\.content) == [#"{"name":"alice"}"#, "root"])
            #expect(await relaunched.query(filter: Filter(kinds: [1])).map(\.content) == ["reply", "root"])
            #expect(await relaunched.query(filter: Filter(e: [root.id])).map(\.content) == ["reply"])
            #expect(await relaunched.event(id: profile.id)?.id == profile.id)

            let statistics = await relaunched.statistics()
            #expect(statistics.totalEvents == 3)
            #expect(statistics.diskEvents == 3)
            #expect(statistics.diskSize > 0)
        }
    }

    @Test("an event pushed out of memory is still in a cache that keeps events on disk")
    func evictedFromMemoryButOnDisk() async throws {
        try await withCacheDirectory { directory in
            let cache = diskCache(in: directory, maxMemoryEvents: 2)
            let events = try (1...6).map { try note("note \($0)", age: TimeInterval(100 - $0)) }
            try await cache.storeMany(events)

            #expect(await cache.statistics().memoryEvents == 2)
            #expect(await cache.statistics().totalEvents == 6)
            #expect(await cache.query(filter: Filter(kinds: [1])).map(\.content) == events.reversed().map(\.content))
            #expect(await cache.event(id: events[0].id)?.content == "note 1")
        }
    }

    @Test("clearing the cache removes its events from disk and nothing else")
    func clearLeavesOtherFilesAlone() async throws {
        try await withCacheDirectory { directory in
            // Things an app keeps in the same directory.
            let notes = directory.appendingPathComponent("notes.txt")
            let settings = directory.appendingPathComponent("settings.json")
            let folder = directory.appendingPathComponent("Drafts", isDirectory: true)
            let draft = folder.appendingPathComponent("draft.json")
            try Data("my notes".utf8).write(to: notes)
            try Data(#"{"theme":"dark"}"#.utf8).write(to: settings)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: draft)

            let cache = diskCache(in: directory)
            let event = try note("cached")
            try await cache.store(event)
            let eventFile = directory.appendingPathComponent("\(event.id).json")
            #expect(FileManager.default.fileExists(atPath: eventFile.path))

            await cache.clear()

            #expect(FileManager.default.fileExists(atPath: eventFile.path) == false)
            #expect(try String(contentsOf: notes, encoding: .utf8) == "my notes")
            #expect(try String(contentsOf: settings, encoding: .utf8) == #"{"theme":"dark"}"#)
            #expect(FileManager.default.fileExists(atPath: draft.path))
            #expect(await cache.statistics().totalEvents == 0)
            #expect(await cache.query(filter: Filter()).isEmpty)
        }
    }

    @Test("cleaning up removes expired events from disk and leaves other old files alone")
    func cleanupLeavesOtherFilesAlone() async throws {
        try await withCacheDirectory { directory in
            let longAgo = Date().addingTimeInterval(-10 * 86_400)
            let cache = diskCache(in: directory, maxEventAge: 86_400)
            let expired = try note("cached ten days ago")
            let current = try note("cached just now")
            try await cache.storeMany([expired, current])

            let expiredFile = directory.appendingPathComponent("\(expired.id).json")
            let notes = directory.appendingPathComponent("notes.txt")
            let settings = directory.appendingPathComponent("settings.json")
            try Data("my notes".utf8).write(to: notes)
            try Data("{}".utf8).write(to: settings)
            for old in [expiredFile, notes, settings] {
                try FileManager.default.setAttributes(
                    [.creationDate: longAgo, .modificationDate: longAgo],
                    ofItemAtPath: old.path
                )
            }

            // A cache that starts now: everything it knows comes from disk.
            let relaunched = diskCache(in: directory, maxEventAge: 86_400)
            await relaunched.performCleanup()

            #expect(FileManager.default.fileExists(atPath: expiredFile.path) == false)
            #expect(FileManager.default.fileExists(atPath: notes.path))
            #expect(FileManager.default.fileExists(atPath: settings.path))
            #expect(await relaunched.query(filter: Filter(kinds: [1])).map(\.content) == ["cached just now"])
            #expect(await relaunched.statistics().totalEvents == 1)
        }
    }

    @Test(
        "an id that is not an event id names no file",
        arguments: ["../outside", "../outside.json", "/etc/hosts", "", "notes", String(repeating: "A", count: 64)]
    )
    func idsThatAreNotEventIDs(_ id: String) async throws {
        try await withCacheDirectory { directory in
            // A file beside the cache's directory, which an id starting with
            // `..` would reach.
            let outside = directory.deletingLastPathComponent().appendingPathComponent("outside.json")
            let inside = directory.appendingPathComponent("notes.json")
            try Data("{}".utf8).write(to: outside)
            try Data("{}".utf8).write(to: inside)
            let cache = diskCache(in: directory)

            #expect(await cache.remove(id: id) == false)
            #expect(await cache.event(id: id) == nil)

            #expect(FileManager.default.fileExists(atPath: outside.path))
            #expect(FileManager.default.fileExists(atPath: inside.path))
        }
    }

    @Test("a file that is not the event its name says is not served")
    func mislabelledFiles() async throws {
        try await withCacheDirectory { directory in
            let event = try note("the real one")
            let other = try note("another event")
            // Another event's contents under this event's name, and a file
            // that is no event at all under a third name.
            try JSONEncoder().encode(other).write(to: directory.appendingPathComponent("\(event.id).json"))
            let third = String(repeating: "c", count: 64)
            try Data("not json".utf8).write(to: directory.appendingPathComponent("\(third).json"))

            let cache = diskCache(in: directory)

            #expect(await cache.event(id: event.id) == nil)
            #expect(await cache.event(id: third) == nil)
            #expect(await cache.query(filter: Filter(kinds: [1])).isEmpty)
        }
    }
}
