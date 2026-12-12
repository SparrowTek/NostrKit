//
//  RelayPoolFlappingTests.swift
//  NostrKitTests
//
//  A relay that accepts connections and does not keep them, over real
//  sockets: how soon the pool dials it again.
//

import Testing
import Foundation
@testable import NostrKit

@Suite("A relay that does not keep its connections")
struct RelayPoolFlappingTests {

    @Test("connections that are dropped at once are dialed again after waits that grow")
    func growingWaits() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let pool = RelayPool(configuration: .flapping)
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)

        let dropping = droppingEveryConnection(of: url, in: pool, on: server)
        defer { dropping.cancel() }

        // The waits are 0.1, 0.2, 0.4, 0.8 and 1.6 seconds: five connections
        // in the first second and a half, and the sixth after three. A dial
        // every tenth of a second would have made twenty by now.
        try await Task.sleep(for: .seconds(2.2))
        let connections = server.acceptedConnectionCount
        #expect((3...6).contains(connections), "\(connections) connections in 2.2 seconds")

        dropping.cancel()
        await pool.disconnectAll()
    }

    @Test("after a connection that lasted, the relay is dialed again without the wait")
    func lastedLongEnough() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let pool = RelayPool(configuration: .flapping)
        await pool.setProvingTime(0.3)
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)

        // Four connections that do not last: the waits are 0.1, 0.2, 0.4 and
        // 0.8 seconds.
        for expected in 2...5 {
            server.dropConnections()
            #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == expected })
            #expect(await eventually(timeout: 5) { await pool.getRelay(url)?.state == .connected })
        }

        // The fifth is left alone for long enough to count, and then lost.
        try await Task.sleep(for: .milliseconds(600))
        let clock = ContinuousClock()
        let dropped = clock.now
        server.dropConnections()
        #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == 6 })

        // 0.1 seconds. With the four before it still counted against the
        // relay it would have been 0.8, and 1.6 with this one added.
        #expect(clock.now - dropped < .milliseconds(500))

        await pool.disconnectAll()
    }

    @Test("a relay that was disconnected on purpose starts afresh")
    func deliberateDisconnect() async throws {
        let server = try LoopbackRelayServer()
        let url = try await server.start()
        defer { server.stop() }

        let pool = RelayPool(configuration: .flapping)
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)

        for expected in 2...4 {
            server.dropConnections()
            #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == expected })
            #expect(await eventually(timeout: 5) { await pool.getRelay(url)?.state == .connected })
        }

        // Taken down and brought up from here, which says nothing about the
        // relay; and the connection after that is lost at once.
        await pool.disconnect(from: url)
        try await pool.connect(to: url)
        #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == 5 })

        let clock = ContinuousClock()
        let dropped = clock.now
        server.dropConnections()
        #expect(await eventually(timeout: 5) { server.acceptedConnectionCount == 6 })
        #expect(clock.now - dropped < .milliseconds(500))

        await pool.disconnectAll()
    }

    /// Drops every connection `pool` makes to `url` as soon as it is up.
    private func droppingEveryConnection(
        of url: String,
        in pool: RelayPool,
        on server: LoopbackRelayServer
    ) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                if await pool.getRelay(url)?.state == .connected {
                    server.dropConnections()
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }
}

private extension RelayPool.Configuration {
    /// Short waits, so that their growth can be seen in a couple of seconds.
    static let flapping = RelayPool.Configuration(
        initialReconnectDelay: 0.1,
        maxReconnectDelay: 30,
        backoffMultiplier: 2,
        autoDiscoverRelays: false
    )
}
