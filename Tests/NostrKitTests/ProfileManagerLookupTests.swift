//
//  ProfileManagerLookupTests.swift
//  NostrKitTests
//
//  What a profile manager finds out about an account from elsewhere: whether
//  a domain vouches for its name (NIP-05), and which badges it was awarded
//  (NIP-58). Both are claims until they are checked.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

/// Answers NIP-05 lookups from what a test put there, and keeps count.
private actor StubNIP05Transport: NIP05Transport {
    private var documents: [String: String]
    private var isDown = false

    /// Every lookup that was made, as `name@domain`, in order.
    private(set) var lookups: [String] = []

    /// - Parameter documents: The well-known document of each domain
    init(documents: [String: String]) {
        self.documents = documents
    }

    func setDown(_ down: Bool) {
        isDown = down
    }

    func wellKnown(domain: String, name: String) async throws -> Data {
        lookups.append("\(name)@\(domain)")
        guard !isDown, let document = documents[domain] else {
            throw URLError(.cannotConnectToHost)
        }
        return Data(document.utf8)
    }
}

@Suite("Profile manager lookups", .timeLimit(.minutes(1)))
struct ProfileManagerLookupTests {

    private let alice: PublicKey
    private let bob: PublicKey

    init() throws {
        alice = try KeyPair.generate().publicKey
        bob = try KeyPair.generate().publicKey
    }

    // MARK: - NIP-05

    /// A manager that asks `transport` about names. Its pool has no relays:
    /// a name is looked up at its domain, not on a relay.
    private func manager(asking transport: StubNIP05Transport) -> ProfileManager {
        ProfileManager(relayPool: NostrKit.RelayPool(), eventCache: EventCache(), nip05Transport: transport)
    }

    @Test("a name is verified when its domain names the key, and the answer is remembered")
    func nip05Verified() async throws {
        let transport = StubNIP05Transport(documents: [
            "example.com": #"{"names":{"alice":"\#(alice)"},"relays":{"\#(alice)":["wss://relay.example.com","not a relay"]}}"#
        ])
        let manager = manager(asking: transport)

        let verification = try await manager.verifyNIP05(identifier: "alice@example.com", pubkey: alice)
        #expect(verification.verified)
        #expect(verification.identifier == "alice@example.com")
        #expect(verification.pubkey == alice)
        #expect(verification.relays == ["wss://relay.example.com"])

        // The same name, however it is spelled, is not looked up again.
        #expect(try await manager.verifyNIP05(identifier: " Alice@Example.COM ", pubkey: alice.uppercased()).verified)
        #expect(await transport.lookups == ["alice@example.com"])

        // Unless asked to.
        #expect(try await manager.verifyNIP05(identifier: "alice@example.com", pubkey: alice, forceRefresh: true).verified)
        #expect(await transport.lookups.count == 2)
    }

    @Test("a name is not verified when its domain names another key, or does not know it")
    func nip05NotVerified() async throws {
        let transport = StubNIP05Transport(documents: [
            "example.com": #"{"names":{"alice":"\#(alice)"}}"#
        ])
        let manager = manager(asking: transport)

        let impostor = try await manager.verifyNIP05(identifier: "alice@example.com", pubkey: bob)
        #expect(impostor.verified == false)
        #expect(impostor.relays == nil)

        #expect(try await manager.verifyNIP05(identifier: "bob@example.com", pubkey: bob).verified == false)

        // That, too, is an answer, and remembered.
        #expect(try await manager.verifyNIP05(identifier: "alice@example.com", pubkey: bob).verified == false)
        #expect(await transport.lookups == ["alice@example.com", "bob@example.com"])
    }

    @Test("a name is compared without regard to case, as NIP-05 has it")
    func nip05NamesIgnoreCase() async throws {
        let transport = StubNIP05Transport(documents: [
            "example.com": #"{"names":{"Alice":"\#(alice.uppercased())"}}"#
        ])

        #expect(try await manager(asking: transport).verifyNIP05(identifier: "alice@example.com", pubkey: alice).verified)
    }

    @Test("a domain that could not be asked is not taken for one that said no")
    func nip05Unreachable() async throws {
        let transport = StubNIP05Transport(documents: [
            "example.com": #"{"names":{"alice":"\#(alice)"}}"#,
            "broken.example.com": "<html>Not found</html>"
        ])
        let manager = manager(asking: transport)

        await transport.setDown(true)
        await #expect(throws: URLError.self) {
            _ = try await manager.verifyNIP05(identifier: "alice@example.com", pubkey: alice)
        }

        // Nothing was remembered: once the domain answers, so does this.
        await transport.setDown(false)
        #expect(try await manager.verifyNIP05(identifier: "alice@example.com", pubkey: alice).verified)

        // Something that is not a NIP-05 document says nothing either way.
        await #expect(throws: NostrError.self) {
            _ = try await manager.verifyNIP05(identifier: "alice@broken.example.com", pubkey: alice)
        }
    }

    @Test("what is not a NIP-05 identifier is turned down before anything is asked")
    func nip05InvalidIdentifier() async throws {
        let transport = StubNIP05Transport(documents: [:])
        let manager = manager(asking: transport)

        for identifier in ["alice", "alice@", "@example.com", "alice@example.com/path", "al ice@example.com", "a@b@example.com"] {
            await #expect(throws: NostrError.self, "\(identifier)") {
                _ = try await manager.verifyNIP05(identifier: identifier, pubkey: alice)
            }
        }
        #expect(await transport.lookups.isEmpty)
    }

    // MARK: - Badges

    private func event(by author: KeyPair, kind: Int, tags: [[String]], content: String = "", age: TimeInterval) throws -> NostrEvent {
        try author.signEvent(NostrEvent(
            pubkey: author.publicKey,
            createdAt: Date().addingTimeInterval(-age),
            kind: kind,
            tags: tags,
            content: content
        ))
    }

    @Test("a user's badges are the ones their issuers awarded, each as its definition now stands")
    func badges() async throws {
        let issuer = try KeyPair.generate()
        let otherIssuer = try KeyPair.generate()
        let mallory = try KeyPair.generate()
        let bravery = "30009:\(issuer.publicKey):bravery"
        let ghost = "30009:\(otherIssuer.publicKey):ghost"

        let stored = [
            // The badge as it was first defined, and as it is now.
            try event(by: issuer, kind: 30009, tags: [["d", "bravery"], ["name", "Bravery"]], age: 3_600),
            try event(by: issuer, kind: 30009, tags: [
                ["d", "bravery"],
                ["name", "Medal of Bravery"],
                ["description", "Awarded to users demonstrating bravery"],
                ["image", "https://example.com/bravery.png", "1024x1024"],
                ["thumb", "https://example.com/bravery_512.png", "512x512"],
                ["thumb", "https://example.com/bravery_64.png", "64x64"],
                ["thumb", "https://example.com/bravery_256.png", "256x256"]
            ], age: 600),
            // Another issuer's badge that goes by the same identifier, and
            // comes back with the others because of it.
            try event(by: otherIssuer, kind: 30009, tags: [["d", "bravery"], ["name", "Not that medal"]], age: 60),

            // Awarded by the badge's issuer, to Alice and to Bob.
            try event(by: issuer, kind: 8, tags: [["a", bravery], ["p", alice], ["p", bob]], age: 300),
            // A badge whose definition no relay has.
            try event(by: otherIssuer, kind: 8, tags: [["a", ghost], ["p", alice]], age: 120),
            // "Awarded" by someone who did not define the badge.
            try event(by: mallory, kind: 8, tags: [["a", bravery], ["p", alice]], age: 30),
            // Awarded to someone else.
            try event(by: issuer, kind: 8, tags: [["a", bravery], ["p", mallory.publicKey]], age: 10)
        ]

        try await withStoringRelay(holding: stored) { pool, _ in
            let manager = ProfileManager(relayPool: pool, eventCache: EventCache())
            await manager.setLookupTimeout(0.5)

            let awards = try await manager.fetchBadges(for: alice)

            // Newest first.
            #expect(awards.map(\.badge.id) == [ghost, bravery])
            #expect(awards.map(\.awardedTo) == [alice, alice])
            #expect(awards.map(\.awardedBy) == [otherIssuer.publicKey, issuer.publicKey])

            let medal = try #require(awards.last?.badge)
            #expect(medal.name == "Medal of Bravery")
            #expect(medal.description == "Awarded to users demonstrating bravery")
            #expect(medal.image == "https://example.com/bravery.png")
            // The smallest picture that is still sharp at the size of a badge.
            #expect(medal.thumbImage == "https://example.com/bravery_256.png")

            // Without a definition a badge goes by its identifier.
            let unknown = try #require(awards.first?.badge)
            #expect(unknown.name == "ghost")
            #expect(unknown.image == nil)

            #expect(try await manager.fetchBadges(for: try KeyPair.generate().publicKey).isEmpty)
        }
    }
}
