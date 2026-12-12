//
//  ExpiringCacheTests.swift
//  NostrKitTests
//
//  What the managers remember of what they fetched, and how they tell which
//  of several versions of an event is the one that stands.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("Expiring cache")
struct ExpiringCacheTests {

    @Test("a value is served until its time is up, and storing it again starts the time anew")
    func valuesExpire() async throws {
        var cache = ExpiringCache<String, Int>(lifetime: .milliseconds(50))
        cache.store(1, for: "a")
        #expect(cache["never stored"] == nil)

        try await Task.sleep(for: .milliseconds(120))
        #expect(cache["a"] == nil)
        // Expired, and still taking up room until room is needed.
        #expect(cache.count == 1)

        cache.store(2, for: "a")
        #expect(cache["a"] == 2)

        // Within its time, a value is served as often as it is asked for.
        var lasting = ExpiringCache<String, Int>()
        lasting.store(1, for: "a")
        try await Task.sleep(for: .milliseconds(120))
        #expect(lasting["a"] == 1)
        #expect(lasting["a"] == 1)
    }

    @Test("a value that is nothing is still a value: known to be missing is not the same as not known")
    func optionalValues() {
        var cache = ExpiringCache<String, Int?>()
        cache.store(nil, for: "missing")

        #expect(cache["missing"] == .some(nil))
        #expect(cache["never asked"] == nil)
    }

    @Test("a full cache makes room, with what was stored longest ago")
    func capacity() {
        var cache = ExpiringCache<Int, Int>(capacity: 20)
        for number in 1...20 {
            cache.store(number, for: number)
        }
        #expect(cache.count == 20)

        cache.store(21, for: 21)

        // The oldest went, a few of them at once; the newest are there.
        #expect(cache.count <= 20)
        #expect(cache[1] == nil)
        #expect(cache[20] == 20)
        #expect(cache[21] == 21)

        // Storing a value again is not storing another.
        let count = cache.count
        cache.store(0, for: 21)
        #expect(cache.count == count)
        #expect(cache[21] == 0)
    }

    @Test("what has expired makes room before anything else does")
    func expiredValuesGoFirst() async throws {
        var cache = ExpiringCache<Int, Int>(lifetime: .milliseconds(50), capacity: 10)
        for number in 1...5 {
            cache.store(number, for: number)
        }
        try await Task.sleep(for: .milliseconds(100))
        for number in 6...11 {
            cache.store(number, for: number)
        }

        #expect(cache.count == 6)
        #expect((6...11).allSatisfy { cache[$0] == $0 })
    }

    @Test("values can be forgotten, one or all")
    func removing() {
        var cache = ExpiringCache<String, Int>()
        cache.store(1, for: "a")
        cache.store(2, for: "b")

        cache.remove("a")
        #expect(cache["a"] == nil)
        #expect(cache["b"] == 2)

        cache.removeAll()
        #expect(cache.count == 0)
    }
}

@Suite("Versions of a replaceable event")
struct ReplaceableEventTests {

    private func event(createdAt: Int64, content: String = "") throws -> NostrEvent {
        let keyPair = try KeyPair.generate()
        return try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            createdAt: Date(timeIntervalSince1970: TimeInterval(createdAt)),
            kind: 0,
            content: content
        ))
    }

    @Test("the later version stands, and of two from the same second the one with the lower id")
    func newestVersion() throws {
        let old = try event(createdAt: 1_700_000_000)
        let new = try event(createdAt: 1_700_000_100)
        #expect(new.replaces(old))
        #expect(!old.replaces(new))
        #expect([old, new].newestVersion?.id == new.id)
        #expect([new, old].newestVersion?.id == new.id)

        let sameSecond = try (1...4).map { try event(createdAt: 1_700_000_100, content: "\($0)") }
        let lowest = try #require(sameSecond.min { $0.id < $1.id })
        #expect(sameSecond.newestVersion?.id == lowest.id)
        #expect(sameSecond.reversed().newestVersion?.id == lowest.id)
        #expect((sameSecond + [old]).newestVersion?.id == lowest.id)

        // An event does not replace itself.
        #expect(!new.replaces(new))
        #expect([NostrEvent]().newestVersion == nil)
    }
}
