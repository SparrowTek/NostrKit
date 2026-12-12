//
//  SocialManagerTests.swift
//  NostrKitTests
//
//  Zaps, communities, notifications and statuses: what the social manager
//  writes, laid out as other clients expect to read it, and what it makes of
//  what relays and Lightning services tell it — which is whatever they like.
//

import Testing
import Foundation
@_spi(Testing) import CoreNostr
@testable import NostrKit

/// A Lightning service for tests. It answers the two questions a zap asks
/// one — what it is, and what the invoice for a zap request is — from
/// memory, the way a real one does over the web.
private actor LightningService: LNURLTransport {
    static let domain = "pay.example.com"

    /// The key the service signs its zap receipts with.
    let provider: KeyPair

    private let accounts: Set<String>
    private var isDown = false
    private var failure: String?
    private var allowsNostr = true
    private var invoicedMillisats: Int64?

    /// The accounts the service was asked about, in order.
    private(set) var lookups: [String] = []

    /// The query of every invoice request, in order.
    private(set) var invoiceRequests: [[String: String]] = []

    /// - Parameters:
    ///   - provider: The key the service signs receipts with
    ///   - accounts: The names it takes payments for
    init(provider: KeyPair, serving accounts: Set<String>) {
        self.provider = provider
        self.accounts = accounts
    }

    /// Makes the service unreachable, or reachable again.
    func setDown(_ down: Bool) {
        isDown = down
    }

    /// Makes the service turn everything down with `reason`; `nil` ends it.
    func refuse(because reason: String?) {
        failure = reason
    }

    /// Whether the service says it issues zap receipts.
    func setAllowsNostr(_ allows: Bool) {
        allowsNostr = allows
    }

    /// Makes every invoice be for this amount, whatever was asked.
    func invoice(millisats: Int64?) {
        invoicedMillisats = millisats
    }

    func data(from url: URL) async throws -> Data {
        guard !isDown, url.host() == Self.domain else {
            throw URLError(.cannotConnectToHost)
        }
        if let failure {
            return try JSONSerialization.data(withJSONObject: ["status": "ERROR", "reason": failure])
        }

        let path = url.path()
        let wellKnown = "/.well-known/lnurlp/"

        if path.hasPrefix(wellKnown) {
            let name = String(path.dropFirst(wellKnown.count))
            lookups.append(name)
            guard accounts.contains(name) else {
                return try JSONSerialization.data(withJSONObject: ["status": "ERROR", "reason": "No such account"])
            }
            return try JSONSerialization.data(withJSONObject: [
                "tag": "payRequest",
                "callback": "https://\(Self.domain)/pay/\(name)",
                "minSendable": 1_000,
                "maxSendable": 10_000_000,
                "metadata": #"[["text/plain","Pay \#(name)"]]"#,
                "allowsNostr": allowsNostr,
                "nostrPubkey": provider.publicKey
            ] as [String: Any])
        }

        if path.hasPrefix("/pay/") {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let query = Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
            invoiceRequests.append(query)

            guard let amount = query["amount"].flatMap({ Int64($0) }), let request = query["nostr"] else {
                return try JSONSerialization.data(withJSONObject: ["status": "ERROR", "reason": "Not a zap"])
            }
            let invoice = try Bolt11Invoice.write(amountMillisats: invoicedMillisats ?? amount, purpose: .hash(of: request))
            return try JSONSerialization.data(withJSONObject: ["pr": invoice, "routes": [String]()] as [String: Any])
        }

        return Data("<html>Not found</html>".utf8)
    }
}

@Suite("Social manager", .timeLimit(.minutes(1)))
struct SocialManagerTests {

    /// Has a Lightning address at the service.
    private let alice: KeyPair
    /// The account these tests act as. Has a Lightning address too.
    private let bob: KeyPair
    /// Has no Lightning address.
    private let carol: KeyPair
    /// Up to no good, with a Lightning service of their own.
    private let mallory: KeyPair

    private let provider: KeyPair
    private let service: LightningService

    init() throws {
        alice = try KeyPair.generate()
        bob = try KeyPair.generate()
        carol = try KeyPair.generate()
        mallory = try KeyPair.generate()
        provider = try KeyPair.generate()
        service = LightningService(provider: provider, serving: ["alice", "bob"])
    }

    // MARK: - Fixtures

    private func event(
        by author: KeyPair,
        kind: Int = 1,
        tags: [[String]] = [],
        content: String = "",
        age: TimeInterval = 60
    ) throws -> NostrEvent {
        try author.signEvent(NostrEvent(
            pubkey: author.publicKey,
            createdAt: Date().addingTimeInterval(-age),
            kind: kind,
            tags: tags,
            content: content
        ))
    }

    /// What a signer makes of a template.
    private func signed(_ template: UnsignedEvent, by author: KeyPair) throws -> NostrEvent {
        try author.signEvent(template.unsigned(by: author.publicKey))
    }

    /// The profiles every test starts from: who has a Lightning address, and
    /// where.
    private func profiles() throws -> [NostrEvent] {
        [
            try event(by: alice, kind: 0, content: #"{"name":"alice","lud16":"alice@pay.example.com"}"#, age: 3_600),
            try event(by: bob, kind: 0, content: #"{"name":"bob","lud16":"bob@pay.example.com"}"#, age: 3_600),
            try event(by: carol, kind: 0, content: #"{"name":"carol"}"#, age: 3_600)
        ]
    }

    /// Runs `body` with a manager that has no key store, on a relay that
    /// holds the profiles and `stored`, with the address the manager names
    /// that relay by.
    private func withManager(
        relayHolding stored: [NostrEvent] = [],
        _ body: (SocialManager, BrokerRelay, _ relayURL: String) async throws -> Void
    ) async throws {
        try await withStoringRelay(holding: try profiles() + stored) { pool, relay in
            let url = try #require(await pool.connectedRelays.map(\.url).first)
            let profileManager = ProfileManager(relayPool: pool, eventCache: EventCache())
            await profileManager.setLookupTimeout(0.5)
            let manager = SocialManager(
                relayPool: pool,
                profileManager: profileManager,
                eventCache: EventCache(),
                lnurlTransport: service
            )
            try await body(manager, relay, url)
        }
    }

    /// A signed zap request, as a client makes one.
    private func zapRequest(
        from sender: KeyPair,
        to recipient: PublicKey,
        millisats: Int64 = 21_000,
        event: EventID? = nil,
        comment: String = ""
    ) throws -> NostrEvent {
        try signed(NIP57.zapRequestTemplate(
            amountMillisats: millisats,
            recipient: recipient,
            relays: ["wss://relay.example.com"],
            eventID: event,
            comment: comment
        ), by: sender)
    }

    /// The receipt a Lightning service whose key is `issuer` publishes for
    /// `request`: an invoice made for the request, and an event that says
    /// the invoice was paid.
    ///
    /// - Parameter invoiceMillisats: What the invoice is for; left out, what
    ///   the request asks.
    private func receipt(
        for request: NostrEvent,
        invoiceMillisats: Int64? = nil,
        issuedBy issuer: KeyPair,
        age: TimeInterval = 30
    ) throws -> NostrEvent {
        let json = try #require(request.jsonString)
        let asked = try #require(request.tags.first { $0.first == "amount" }.flatMap { Int64($0[1]) })
        let invoice = try Bolt11Invoice.write(amountMillisats: invoiceMillisats ?? asked, purpose: .hash(of: json))
        return try signed(
            NIP57.zapReceiptTemplate(forRequestJSON: json, bolt11: invoice, paidAt: Date().addingTimeInterval(-age)),
            by: issuer
        )
    }

    // MARK: - Zap requests

    @Test("a zap request names the amount, the recipient's lnurl and where the receipt goes, and is not published")
    func zapRequest() async throws {
        try await withManager { manager, relay, url in
            let signer = TestSigner(bob)
            let target = String(repeating: "e", count: 64)

            let request = try await manager.createZapRequest(
                to: alice.publicKey,
                amount: 21_000,
                comment: "Great post!",
                eventId: target,
                signer: signer
            )

            // The recipient's lnurl is the address their service is asked
            // at, in bech32 — not the address invoices are asked for at.
            let address = try #require(URL(string: "https://pay.example.com/.well-known/lnurlp/alice"))
            let lnurl = try LNURL.encode(address)

            #expect(request.event.kind == 9734)
            #expect(request.event.pubkey == bob.publicKey)
            #expect(request.event.content == "Great post!")
            #expect(request.event.tags == [
                ["relays", url],
                ["amount", "21000"],
                ["lnurl", lnurl],
                ["p", alice.publicKey],
                ["e", target]
            ])
            #expect(try KeyPair.verifyEvent(request.event))

            #expect(request.id == request.event.id)
            #expect(request.recipient == alice.publicKey)
            #expect(request.amount == 21_000)
            #expect(request.comment == "Great post!")
            #expect(request.relays == [url])
            #expect(request.lnurl == lnurl)
            #expect(request.service.nostrPubkey == provider.publicKey)
            #expect(request.service.callback.absoluteString == "https://pay.example.com/pay/alice")

            // A zap request is for the Lightning service, not for relays.
            #expect(relay.receivedEvents.isEmpty)

            // What a service says about itself is remembered for a while.
            let second = try await manager.createZapRequest(to: alice.publicKey, amount: 1_000, signer: signer)
            #expect(second.comment == nil)
            #expect(second.event.content.isEmpty)
            #expect(await service.lookups == ["alice"])
        }
    }

    @Test("a zap request for an event names it by id, kind and — when it has one — address")
    func zapRequestForAnEvent() async throws {
        let article = try event(by: alice, kind: 30023, tags: [["d", "long-read"], ["title", "Long read"]], content: "# Long read")
        let note = try event(by: alice, content: "a note")

        try await withManager { manager, _, _ in
            let signer = TestSigner(bob)

            let forArticle = try await manager.createZapRequest(for: article, amount: 5_000, signer: signer)
            #expect(forArticle.recipient == alice.publicKey)
            #expect(forArticle.event.tags.suffix(4) == [
                ["p", alice.publicKey],
                ["e", article.id],
                ["a", "30023:\(alice.publicKey):long-read"],
                ["k", "30023"]
            ])

            // A note has no address.
            let forNote = try await manager.createZapRequest(for: note, amount: 5_000, signer: signer)
            #expect(forNote.event.tags.suffix(3) == [["p", alice.publicKey], ["e", note.id], ["k", "1"]])

            // An event can be zapped to someone other than its author: one
            // of the receivers it names itself.
            let forReceiver = try await manager.createZapRequest(for: note, to: bob.publicKey, amount: 5_000, signer: TestSigner(alice))
            #expect(forReceiver.recipient == bob.publicKey)
            #expect(forReceiver.event.tags.contains(["p", bob.publicKey]))
            #expect(forReceiver.event.tags.contains(["e", note.id]))
        }
    }

    @Test("the invoice for a zap is asked from the service's callback, with the request and the lnurl")
    func zapInvoice() async throws {
        try await withManager { manager, _, _ in
            let request = try await manager.createZapRequest(
                to: alice.publicKey,
                amount: 21_000,
                comment: "100% worth it + more & then some",
                signer: TestSigner(bob)
            )

            let invoice = try await manager.fetchZapInvoice(for: request)

            #expect(invoice.amountMillisats == 21_000)
            // The service made it for this request, as it arrived there.
            let json = try #require(request.event.jsonString)
            #expect(invoice.commits(to: json))

            let asked = try #require(await service.invoiceRequests.first)
            #expect(asked == ["amount": "21000", "nostr": json, "lnurl": request.lnurl])
            #expect(await service.invoiceRequests.count == 1)
        }
    }

    @Test("an invoice for another amount than the zap's is not handed on")
    func zapInvoiceForAnotherAmount() async throws {
        try await withManager { manager, _, _ in
            let request = try await manager.createZapRequest(to: alice.publicKey, amount: 21_000, signer: TestSigner(bob))

            await service.invoice(millisats: 2_100_000)
            await #expect(throws: LNURLError.invoiceAmountMismatch(expectedMillisats: 21_000, actualMillisats: 2_100_000)) {
                _ = try await manager.fetchZapInvoice(for: request)
            }

            await service.invoice(millisats: nil)
            await service.refuse(because: "Wallet is offline")
            await #expect(throws: LNURLError.service(reason: "Wallet is offline")) {
                _ = try await manager.fetchZapInvoice(for: request)
            }
        }
    }

    @Test("no request is signed for a zap that cannot be made")
    func zapsThatCannotBeMade() async throws {
        let dave = try KeyPair.generate()
        let daveProfile = try event(by: dave, kind: 0, content: #"{"lud16":"dave@pay.example.com"}"#)

        try await withManager(relayHolding: [daveProfile]) { manager, relay, _ in
            let signer = TestSigner(bob)

            // No Lightning address in the profile, and no profile at all.
            await #expect(throws: SocialManager.ZapError.noLightningAddress) {
                _ = try await manager.createZapRequest(to: carol.publicKey, amount: 21_000, signer: signer)
            }
            await #expect(throws: SocialManager.ZapError.noLightningAddress) {
                _ = try await manager.createZapRequest(to: mallory.publicKey, amount: 21_000, signer: signer)
            }

            // An address the service does not know: the service's own words.
            await #expect(throws: LNURLError.service(reason: "No such account")) {
                _ = try await manager.createZapRequest(to: dave.publicKey, amount: 21_000, signer: signer)
            }

            // Less, and more, than the service takes.
            for amount: Int64 in [999, 10_000_001, 0, -21_000] {
                await #expect(throws: LNURLError.amountOutOfRange(minimumMillisats: 1_000, maximumMillisats: 10_000_000)) {
                    _ = try await manager.createZapRequest(to: alice.publicKey, amount: amount, signer: signer)
                }
            }

            // A service that takes payments and issues no receipts.
            await service.setAllowsNostr(false)
            await #expect(throws: SocialManager.ZapError.zapsNotSupported) {
                _ = try await manager.createZapRequest(to: bob.publicKey, amount: 21_000, signer: TestSigner(alice))
            }

            // A service that cannot be reached.
            await service.setDown(true)
            await #expect(throws: URLError.self) {
                _ = try await manager.createZapRequest(to: dave.publicKey, amount: 21_000, signer: signer)
            }

            #expect(await signer.signingRequests.isEmpty)
            #expect(relay.receivedEvents.isEmpty)
        }
    }

    @Test("when the signer refuses a zap request, the service is not asked for an invoice")
    func zapSignerThatFails() async throws {
        try await withManager { manager, _, _ in
            let signer = TestSigner(bob)
            await signer.setRefusing(true)

            await #expect(throws: TestSigner.Refusal.self) {
                _ = try await manager.createZapRequest(to: alice.publicKey, amount: 21_000, signer: signer)
            }
            #expect(await signer.signingRequests.count == 1)
            #expect(await service.invoiceRequests.isEmpty)
        }
    }

    // MARK: - Zaps received

    @Test("a user's zaps are the receipts their own Lightning service issued, each payment once")
    func zaps() async throws {
        let fromBob = try zapRequest(from: bob, to: alice.publicKey, millisats: 21_000, comment: "Great post!")
        let fromCarol = try zapRequest(from: carol, to: alice.publicKey, millisats: 5_000)
        let forged = try zapRequest(from: mallory, to: alice.publicKey, millisats: 1_000_000)
        let cheap = try zapRequest(from: mallory, to: alice.publicKey, millisats: 2_000_000)

        let stored = [
            try receipt(for: fromBob, issuedBy: provider, age: 300),
            // The service published its receipt twice.
            try receipt(for: fromBob, issuedBy: provider, age: 200),
            try receipt(for: fromCarol, issuedBy: provider, age: 100),
            // A receipt anyone could write: a request they signed, an
            // invoice of their own, and no payment at all.
            try receipt(for: forged, issuedBy: mallory, age: 50),
            // From the right service, with an invoice for less than the
            // request says.
            try receipt(for: cheap, invoiceMillisats: 1_000, issuedBy: provider, age: 40)
        ]

        try await withManager(relayHolding: stored) { manager, relay, _ in
            let zaps = try await manager.fetchZaps(pubkey: alice.publicKey)

            // Newest first.
            #expect(zaps.map(\.senderPubkey) == [carol.publicKey, bob.publicKey])
            #expect(zaps.map(\.amountMillisats) == [5_000, 21_000])
            #expect(zaps.last?.comment == "Great post!")
            #expect(zaps.allSatisfy { $0.recipientPubkey == alice.publicKey && $0.providerPubkey == provider.publicKey })

            #expect(try await manager.getTotalZapAmount(pubkey: alice.publicKey) == 26_000)

            // Asked again right away, neither the relay nor the service is.
            #expect(relay.requestCount > 0)
            let requests = relay.requestCount
            #expect(try await manager.fetchZaps(pubkey: alice.publicKey.uppercased()).count == 2)
            #expect(relay.requestCount == requests)
            #expect(await service.lookups == ["alice"])

            // Someone with no Lightning service has received no zaps,
            // whatever receipts say.
            #expect(try await manager.fetchZaps(pubkey: carol.publicKey).isEmpty)

            // Neither an event nor an account: there is nothing to look for.
            await #expect(throws: NostrError.self) {
                _ = try await manager.fetchZaps()
            }
        }
    }

    @Test("an event's zaps are the ones paid to its author or to a receiver it names")
    func zapsOfAnEvent() async throws {
        let note = try event(by: alice, tags: [["zap", bob.publicKey, "", "1"]], content: "zap us", age: 600)
        let other = try event(by: alice, content: "another note", age: 600)

        let toAuthor = try zapRequest(from: carol, to: alice.publicKey, millisats: 3_000, event: note.id)
        let toReceiver = try zapRequest(from: carol, to: bob.publicKey, millisats: 4_000, event: note.id)
        let toOtherNote = try zapRequest(from: carol, to: alice.publicKey, millisats: 5_000, event: other.id)
        // Mallory zaps themselves through a service of their own and says
        // it was for Alice's note.
        let toMallory = try zapRequest(from: mallory, to: mallory.publicKey, millisats: 9_000_000, event: note.id)

        let stored = [
            note,
            other,
            // Mallory has a Lightning address too.
            try event(by: mallory, kind: 0, content: #"{"lud16":"mallory@pay.example.com"}"#),
            try receipt(for: toAuthor, issuedBy: provider, age: 300),
            try receipt(for: toReceiver, issuedBy: provider, age: 200),
            try receipt(for: toOtherNote, issuedBy: provider, age: 100),
            try receipt(for: toMallory, issuedBy: mallory, age: 50)
        ]

        try await withManager(relayHolding: stored) { manager, _, _ in
            let zaps = try await manager.fetchZaps(for: note.id)
            #expect(zaps.map(\.recipientPubkey) == [bob.publicKey, alice.publicKey])
            #expect(zaps.map(\.amountMillisats) == [4_000, 3_000])
            #expect(zaps.allSatisfy { $0.eventID == note.id })
            #expect(try await manager.getTotalZapAmount(for: note.id) == 7_000)

            // What one of them received for it.
            #expect(try await manager.fetchZaps(for: note.id, pubkey: alice.publicKey).map(\.amountMillisats) == [3_000])
            // Mallory is not someone this note pays.
            #expect(try await manager.fetchZaps(for: note.id, pubkey: mallory.publicKey).isEmpty)

            // Mallory's service was never asked anything: a receipt does not
            // decide whose service is consulted.
            #expect(Set(await service.lookups) == ["alice", "bob"])

            await #expect(throws: NostrError.self) {
                _ = try await manager.fetchZaps(for: String(repeating: "ab", count: 32))
            }
        }
    }

    @Test("zaps are not counted while the Lightning service that could vouch for them cannot be asked")
    func zapsWhenTheServiceIsDown() async throws {
        let request = try zapRequest(from: bob, to: alice.publicKey)
        let stored = [try receipt(for: request, issuedBy: provider)]

        try await withManager(relayHolding: stored) { manager, _, _ in
            await service.setDown(true)
            await #expect(throws: URLError.self) {
                _ = try await manager.fetchZaps(pubkey: alice.publicKey)
            }

            // Not remembered as "no zaps": once the service answers, they
            // are there.
            await service.setDown(false)
            let zaps = try await manager.fetchZaps(pubkey: alice.publicKey)
            #expect(zaps.count == 1)

            // A service that answers and is not one that issues receipts
            // has vouched for nothing.
            await service.setAllowsNostr(false)
            #expect(try await manager.fetchZaps(pubkey: bob.publicKey).isEmpty)
        }
    }

    // MARK: - Communities

    private func communityDefinition(
        by owner: KeyPair,
        identifier: String = "swift",
        name: String? = "Swift",
        age: TimeInterval = 600
    ) throws -> NostrEvent {
        var tags = [["d", identifier]]
        if let name {
            tags.append(["name", name])
        }
        tags += [
            ["description", "Everything Swift"],
            ["image", "https://example.com/swift.png", "512x512"],
            ["p", bob.publicKey, "wss://relay.example.com", "moderator"],
            ["p", carol.publicKey, "", "moderator"],
            // Written without a relay at all, as some clients do.
            ["p", owner.publicKey, "moderator"],
            // Named, and not a moderator.
            ["p", mallory.publicKey],
            ["relay", "wss://author.example.com", "author"],
            ["relay", "wss://approvals.example.com", "approvals"],
            ["relay", "wss://requests.example.com", "requests"],
            ["relay", "wss://both.example.com"]
        ]
        return try event(by: owner, kind: 34550, tags: tags, age: age)
    }

    @Test("a community is read from the tags of its definition")
    func communityDefinition() throws {
        let community = try #require(SocialManager.Community(from: try communityDefinition(by: alice)))

        #expect(community.id == "34550:\(alice.publicKey):swift")
        #expect(community.author == alice.publicKey)
        #expect(community.identifier == "swift")
        #expect(community.name == "Swift")
        #expect(community.description == "Everything Swift")
        #expect(community.picture == "https://example.com/swift.png")
        #expect(community.moderators == [bob.publicKey, carol.publicKey, alice.publicKey])
        #expect(community.relays.map(\.url) == [
            "wss://author.example.com", "wss://approvals.example.com", "wss://requests.example.com", "wss://both.example.com"
        ])
        #expect(community.relays.map(\.purpose) == ["author", "approvals", "requests", nil])
        // Where posts are sent.
        #expect(community.relay == "wss://requests.example.com")

        // Without a name a community goes by its identifier, and without a
        // relay marked for requests by one that is for everything.
        let plain = try #require(SocialManager.Community(from: try event(by: alice, kind: 34550, tags: [
            ["d", "plain"], ["relay", "wss://approvals.example.com", "approvals"], ["relay", "wss://both.example.com"]
        ])))
        #expect(plain.name == "plain")
        #expect(plain.relay == "wss://both.example.com")
        #expect(plain.moderators.isEmpty)

        // Not a community: another kind, or no identifier.
        #expect(SocialManager.Community(from: try event(by: alice, kind: 1, tags: [["d", "swift"]])) == nil)
        #expect(SocialManager.Community(from: try event(by: alice, kind: 34550, tags: [["name", "Swift"]])) == nil)
    }

    @Test("a community is its author's definition, as it now stands")
    func fetchCommunity() async throws {
        let stored = [
            try communityDefinition(by: alice, name: "Swift, at first", age: 3_600),
            try communityDefinition(by: alice, name: "Swift", age: 600),
            // Someone else's community that goes by the same identifier.
            try communityDefinition(by: mallory, name: "Not that Swift", age: 60),
            try communityDefinition(by: alice, identifier: "rust", name: "Rust", age: 30)
        ]

        try await withManager(relayHolding: stored) { manager, relay, _ in
            let id = "34550:\(alice.publicKey):swift"

            let community = try await manager.fetchCommunity(id)
            #expect(community.id == id)
            #expect(community.name == "Swift")

            // Remembered, however the address is spelled.
            let requests = relay.requestCount
            #expect(try await manager.fetchCommunity("34550:\(alice.publicKey.uppercased()):swift").name == "Swift")
            #expect(relay.requestCount == requests)
            #expect(try await manager.fetchCommunity(id, forceRefresh: true).name == "Swift")
            #expect(relay.requestCount == requests + 1)

            #expect(try await manager.fetchCommunity("34550:\(mallory.publicKey):swift").name == "Not that Swift")

            // An identifier alone does not say whose community is meant.
            for notAnAddress in ["swift", "34550:swift", "30023:\(alice.publicKey):swift", "34550:alice:swift"] {
                await #expect(throws: NostrError.self, "\(notAnAddress)") {
                    _ = try await manager.fetchCommunity(notAnAddress)
                }
            }
            // An address nobody defined a community at.
            await #expect(throws: NostrError.self) {
                _ = try await manager.fetchCommunity("34550:\(carol.publicKey):swift")
            }
        }
    }

    @Test("joining a community puts it on the account's list of communities, and leaving takes it off")
    func joinAndLeaveACommunity() async throws {
        let elsewhere = "34550:\(carol.publicKey):cooking"
        let list = try event(by: bob, kind: 10004, tags: [["a", elsewhere], ["client", "another app"]], age: 300)

        try await withManager(relayHolding: [try communityDefinition(by: alice), list]) { manager, relay, _ in
            let signer = TestSigner(bob)
            let id = "34550:\(alice.publicKey):swift"

            try await manager.joinCommunity(id, signer: signer)

            // The list as it was, and the community with the relay it asks
            // to be found on.
            let joined = try #require(relay.events(publishedBy: bob.publicKey).last)
            #expect(joined.kind == 10004)
            #expect(joined.tags == [["a", elsewhere], ["client", "another app"], ["a", id, "wss://requests.example.com"]])
            #expect(try await manager.fetchJoinedCommunities(pubkey: bob.publicKey) == [elsewhere, id])

            // Already a member: nothing to sign.
            try await manager.joinCommunity(id, signer: signer)
            #expect(await signer.signingRequests.count == 1)

            try await manager.leaveCommunity(id, signer: signer)
            let left = try #require(relay.events(publishedBy: bob.publicKey).last)
            #expect(left.tags == [["a", elsewhere], ["client", "another app"]])
            #expect(try await manager.fetchJoinedCommunities(pubkey: bob.publicKey) == [elsewhere])
            #expect(relay.receivedEvents.count == 2)

            // A community that does not exist is not joined.
            await #expect(throws: NostrError.self) {
                try await manager.joinCommunity("34550:\(mallory.publicKey):nowhere", signer: signer)
            }
            await #expect(throws: NostrError.self) {
                try await manager.leaveCommunity("nowhere", signer: signer)
            }
            #expect(await signer.signingRequests.count == 2)
        }
    }

    @Test("a post to a community is a comment on its definition, and an answer a comment on the post")
    func communityPosts() async throws {
        try await withManager(relayHolding: [try communityDefinition(by: alice)]) { manager, relay, _ in
            let id = "34550:\(alice.publicKey):swift"
            let hint = "wss://requests.example.com"

            let post = try await manager.postToCommunity(content: "Hi everyone.", communityId: id, signer: TestSigner(bob))

            #expect(post.kind == 1111)
            #expect(post.pubkey == bob.publicKey)
            #expect(post.content == "Hi everyone.")
            #expect(post.tags == [
                ["A", id, hint],
                ["a", id, hint],
                ["P", alice.publicKey, hint],
                ["p", alice.publicKey, hint],
                ["K", "34550"],
                ["k", "34550"]
            ])
            #expect(try KeyPair.verifyEvent(post))

            let answer = try await manager.postToCommunity(
                content: "Welcome!",
                communityId: id,
                replyingTo: post,
                signer: TestSigner(carol)
            )
            #expect(answer.kind == 1111)
            #expect(answer.tags == [
                // Still about the community…
                ["A", id, hint],
                ["P", alice.publicKey, hint],
                ["K", "34550"],
                // …and an answer to the post.
                ["e", post.id, hint, bob.publicKey],
                ["k", "1111"],
                ["p", bob.publicKey, hint]
            ])
            #expect(answer.commentRoot?.coordinate == id)
            #expect(answer.commentParent?.eventID == post.id)

            #expect(relay.receivedEvents.map(\.id) == [post.id, answer.id])
        }
    }

    @Test("nothing is posted to a community that cannot be found, as an answer to something from elsewhere, or unsigned")
    func communityPostsThatAreNotMade() async throws {
        let elsewhere = try signed(SocialManager.communityPostTemplate(
            content: "A post somewhere else",
            community: SocialManager.Community(author: carol.publicKey, identifier: "cooking")
        ), by: carol)
        let note = try event(by: carol, content: "just a note")

        try await withManager(relayHolding: [try communityDefinition(by: alice)]) { manager, relay, _ in
            let id = "34550:\(alice.publicKey):swift"
            let signer = TestSigner(bob)

            await #expect(throws: NostrError.self) {
                try await manager.postToCommunity(content: "Hello?", communityId: "34550:\(carol.publicKey):cooking", signer: signer)
            }
            for parent in [elsewhere, note] {
                await #expect(throws: NostrError.self) {
                    try await manager.postToCommunity(content: "Hello?", communityId: id, replyingTo: parent, signer: signer)
                }
            }
            #expect(await signer.signingRequests.isEmpty)

            await signer.setRefusing(true)
            await #expect(throws: TestSigner.Refusal.self) {
                try await manager.postToCommunity(content: "Hello?", communityId: id, signer: signer)
            }
            #expect(relay.receivedEvents.isEmpty)
        }
    }

    // MARK: - Notifications

    @Test("what an event notifies an account of depends on how it names the account")
    func notificationTypes() throws {
        let me = bob.publicKey
        let mine = try event(by: bob, content: "my note")

        func type(of event: NostrEvent) -> SocialManager.NotificationType? {
            SocialManager.notification(from: event, for: me)?.type
        }

        #expect(type(of: try event(by: alice, tags: [["p", me]], content: "hello bob")) == .mention)
        // A quote names the note in a `q` tag, and is not a reply to it.
        #expect(type(of: try event(by: alice, tags: [["q", mine.id, "", me], ["p", me]], content: "this!")) == .mention)
        #expect(type(of: try event(by: alice, tags: [["e", mine.id, "", "root", me], ["p", me]], content: "re")) == .reply)
        #expect(type(of: try event(by: alice, kind: 6, tags: [["e", mine.id, ""], ["p", me]])) == .repost)
        #expect(type(of: try event(by: alice, kind: 16, tags: [["e", mine.id, ""], ["p", me], ["k", "30023"]])) == .repost)
        #expect(type(of: try event(by: alice, kind: 3, tags: [["p", carol.publicKey], ["p", me]])) == .follow)

        // A reaction is to the author its last `p` tag names; the ones
        // before are the others in the thread.
        #expect(type(of: try event(by: alice, kind: 7, tags: [["e", mine.id], ["p", carol.publicKey], ["p", me]], content: "+")) == .reaction)
        #expect(type(of: try event(by: alice, kind: 7, tags: [["e", mine.id], ["p", me], ["p", carol.publicKey]], content: "+")) == nil)

        // Nobody is notified of what they did themselves, of what does not
        // name them, or of kinds that notify of nothing.
        #expect(type(of: try event(by: bob, tags: [["p", me]], content: "note to self")) == nil)
        #expect(type(of: try event(by: alice, tags: [["p", carol.publicKey]], content: "hello carol")) == nil)
        #expect(type(of: try event(by: alice, kind: 30023, tags: [["d", "x"], ["p", me]])) == nil)
        // A zap receipt is not taken at its word.
        #expect(type(of: try event(by: alice, kind: 9735, tags: [["p", me]])) == nil)

        let notification = try #require(SocialManager.notification(from: try event(by: alice, tags: [["p", me.uppercased()]]), for: me))
        #expect(notification.actor == alice.publicKey)
        #expect(notification.isRead == false)
        #expect(notification.id == "\(notification.event.id):\(me)")
    }

    @Test("notifications are what others did that names the account, with zaps that hold up and each follower once")
    func fetchNotifications() async throws {
        let me = bob.publicKey
        let mine = try event(by: bob, content: "my note", age: 3_600)

        let mention = try event(by: alice, tags: [["p", me]], content: "hello bob", age: 500)
        let reply = try event(by: carol, tags: [["e", mine.id, "", "root", me], ["p", me]], content: "re", age: 400)
        let reaction = try event(by: alice, kind: 7, tags: [["e", mine.id], ["p", me]], content: "🤙", age: 300)
        let repost = try event(by: carol, kind: 6, tags: [["e", mine.id, ""], ["p", me]], age: 200)
        // Alice follows Bob, and has changed her list since.
        let followedThen = try event(by: alice, kind: 3, tags: [["p", me]], age: 900)
        let followsNow = try event(by: alice, kind: 3, tags: [["p", me], ["p", carol.publicKey]], age: 100)
        let zap = try receipt(for: try zapRequest(from: carol, to: me, millisats: 21_000, event: mine.id), issuedBy: provider, age: 50)
        let forgedZap = try receipt(for: try zapRequest(from: mallory, to: me, millisats: 9_000_000), issuedBy: mallory, age: 40)
        let own = try event(by: bob, tags: [["p", me]], content: "note to self", age: 30)

        let stored = [mine, mention, reply, reaction, repost, followedThen, followsNow, zap, forgedZap, own]

        try await withManager(relayHolding: stored) { manager, _, _ in
            let notifications = try await manager.fetchNotifications(pubkey: me)

            // Newest first.
            #expect(notifications.map(\.type) == [.zap, .follow, .repost, .reaction, .reply, .mention])
            #expect(notifications.map(\.event.id) == [zap.id, followsNow.id, repost.id, reaction.id, reply.id, mention.id])
            // Who zapped is who signed the request, not who issued the receipt.
            #expect(notifications.map(\.actor) == [
                carol.publicKey, alice.publicKey, carol.publicKey, alice.publicKey, carol.publicKey, alice.publicKey
            ])
            #expect(notifications.allSatisfy { !$0.isRead })

            // Only some kinds, and only since some time.
            let some = try await manager.fetchNotifications(pubkey: me, types: [.reply, .zap])
            #expect(some.map(\.type) == [.zap, .reply])
            let recent = try await manager.fetchNotifications(pubkey: me, since: Date().addingTimeInterval(-250))
            #expect(recent.map(\.type) == [.zap, .follow, .repost])
            #expect(try await manager.fetchNotifications(pubkey: me, types: [.dm, .unfollow]).isEmpty)

            // What was read stays read.
            await manager.markNotificationsAsRead([notifications[0].id, notifications[4].id])
            let again = try await manager.fetchNotifications(pubkey: me)
            #expect(again.map(\.isRead) == [true, false, false, false, true, false])
            let unread = try await manager.fetchNotifications(pubkey: me, unreadOnly: true)
            #expect(unread.map(\.type) == [.follow, .repost, .reaction, .mention])

            // Without a key store there is no identity to look up.
            await #expect(throws: NostrError.self) {
                _ = try await manager.fetchNotifications(for: "main")
            }
        }
    }

    @Test("when the account's Lightning service cannot be asked, zaps are left out and the rest is still reported")
    func notificationsWhenTheServiceIsDown() async throws {
        let me = bob.publicKey
        let mention = try event(by: alice, tags: [["p", me]], content: "hello bob")
        let zap = try receipt(for: try zapRequest(from: carol, to: me), issuedBy: provider)

        try await withManager(relayHolding: [mention, zap]) { manager, _, _ in
            await service.setDown(true)
            let withoutZaps = try await manager.fetchNotifications(pubkey: me)
            #expect(withoutZaps.map(\.type) == [.mention])

            await service.setDown(false)
            #expect(try await manager.fetchNotifications(pubkey: me).map(\.type) == [.zap, .mention])
        }
    }

    // MARK: - Statuses

    @Test("a status is an event of its type, with a link and an end if it has them")
    func statusTemplate() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let music = SocialManager.statusTemplate(
            .music,
            content: "Intergalactic - Beastie Boys",
            linkUrl: "spotify:search:Intergalactic",
            expiresIn: 231,
            now: now
        )
        #expect(music.kind == 30315)
        #expect(music.content == "Intergalactic - Beastie Boys")
        #expect(music.tags == [["d", "music"], ["r", "spotify:search:Intergalactic"], ["expiration", "1800000231"]])
        #expect(music.created_at == 1_800_000_000)

        // Clearing a status is setting it to nothing.
        let cleared = SocialManager.statusTemplate(.general, now: now)
        #expect(cleared.content.isEmpty)
        #expect(cleared.tags == [["d", "general"]])

        // What is not a length of time ends nothing.
        for nonsense in [0, -60, TimeInterval.nan, .infinity] {
            #expect(SocialManager.statusTemplate(.general, content: "Working", expiresIn: nonsense, now: now).tags == [["d", "general"]])
        }

        // A status set in the same second as the one it replaces is dated
        // after it: of two versions with the same date, relays keep
        // whichever has the lower id.
        let current = try signed(SocialManager.statusTemplate(.general, content: "Working", now: now), by: bob)
        let next = SocialManager.statusTemplate(.general, content: "Hiking", expiresIn: 60, replacing: current, now: now)
        #expect(next.created_at == 1_800_000_001)
        #expect(next.tags == [["d", "general"], ["expiration", "1800000061"]])
    }

    @Test("an account's statuses are the newest of each type that is set and has not run out")
    func currentStatuses() throws {
        func status(_ type: String, _ content: String, age: TimeInterval, expiresIn: TimeInterval? = nil, by author: KeyPair? = nil) throws -> NostrEvent {
            var tags = [["d", type], ["r", "https://example.com/\(type)"]]
            if let expiresIn {
                tags.append(["expiration", String(Int(Date().timeIntervalSince1970 + expiresIn))])
            }
            return try event(by: author ?? bob, kind: 30315, tags: tags, content: content, age: age)
        }

        let events = [
            try status("general", "Working", age: 3_600),
            try status("general", "Hiking", age: 600),
            try status("music", "A song still playing", age: 100, expiresIn: 120),
            // Was set, and then cleared.
            try status("gaming", "Playing chess", age: 900),
            try status("gaming", "", age: 300),
            // Ran out; what was there before it does not come back.
            try status("video", "An old film", age: 7_200),
            try status("video", "A short clip", age: 400, expiresIn: -60),
            // A type this library has no name for, and someone else's.
            try status("sleeping", "zzz", age: 50),
            try status("general", "Not Bob", age: 10, by: mallory)
        ]

        for events in [events, events.reversed()] {
            let statuses = SocialManager.currentStatuses(in: events, of: bob.publicKey)
            #expect(Set(statuses.keys) == [.general, .music])
            #expect(statuses[.general]?.content == "Hiking")
            #expect(statuses[.general]?.linkUrl == "https://example.com/general")
            #expect(statuses[.general]?.expiresAt == nil)
            #expect(statuses[.music]?.content == "A song still playing")
            #expect(statuses[.music]?.isExpired() == false)
        }

        // A while later the song is over.
        let later = SocialManager.currentStatuses(in: events, of: bob.publicKey, at: Date().addingTimeInterval(300))
        #expect(Set(later.keys) == [.general])
    }

    @Test("a status is set with a signer, replaced by the next one, and cleared by an empty one")
    func statusRoundTrip() async throws {
        let seenElsewhere = try event(by: bob, kind: 30315, tags: [["d", "music"]], content: "A song", age: 300)

        try await withManager(relayHolding: [seenElsewhere]) { manager, relay, _ in
            let signer = TestSigner(bob)
            #expect(try await manager.fetchStatus(for: bob.publicKey)?.content == "A song")

            let working = try await manager.updateStatus(.general, content: "Working", linkUrl: "https://example.com", signer: signer)
            #expect(working.kind == 30315)
            #expect(working.pubkey == bob.publicKey)
            #expect(working.tags == [["d", "general"], ["r", "https://example.com"]])

            // The newest of what is set, and both by type.
            let current = try #require(try await manager.fetchStatus(for: bob.publicKey))
            #expect(current.status == .general)
            #expect(current.content == "Working")
            #expect(current.linkUrl == "https://example.com")
            #expect(Set(try await manager.fetchStatuses(for: bob.publicKey).keys) == [.general, .music])

            // Remembered for a while, and not past a change.
            let requests = relay.requestCount
            _ = try await manager.fetchStatus(for: bob.publicKey)
            #expect(relay.requestCount == requests)

            // Set again within the same second, and still the one that
            // counts.
            let hiking = try await manager.updateStatus(.general, content: "Hiking", signer: signer)
            #expect(hiking.createdAt > working.createdAt)
            #expect(try await manager.fetchStatuses(for: bob.publicKey)[.general]?.content == "Hiking")
            #expect(relay.requestCount == requests + 1)

            // Cleared: the status of the other type is what is left.
            let cleared = try await manager.updateStatus(.general, signer: signer)
            #expect(cleared.content.isEmpty)
            #expect(cleared.createdAt > hiking.createdAt)
            #expect(try await manager.fetchStatus(for: bob.publicKey)?.status == .music)

            #expect(relay.receivedEvents.map(\.id) == [working.id, hiking.id, cleared.id])
        }
    }

    @Test("when the signer refuses, no status is published and the one there stays")
    func statusSignerThatFails() async throws {
        let status = try event(by: bob, kind: 30315, tags: [["d", "general"]], content: "Working")

        try await withManager(relayHolding: [status]) { manager, relay, _ in
            let signer = TestSigner(bob)
            await signer.setRefusing(true)

            await #expect(throws: TestSigner.Refusal.self) {
                try await manager.updateStatus(.general, content: "Hiking", signer: signer)
            }
            // Without a key store there is no identity to sign with.
            await #expect(throws: NostrError.self) {
                try await manager.updateStatus(.general, content: "Hiking", using: "main")
            }

            #expect(relay.receivedEvents.isEmpty)
            let current = try await manager.fetchStatus(for: bob.publicKey)
            #expect(current?.content == "Working")
        }
    }

    // MARK: - Stored identities

    @Test("an identity in the key store signs like any signer, and is named for notifications without its key being unlocked")
    func storedIdentity() async throws {
        let mention = try event(by: alice, tags: [["p", bob.publicKey]], content: "hello bob")

        try await withStoringRelay(holding: try profiles() + [mention, try communityDefinition(by: alice)]) { pool, relay in
            try await withIsolatedKeyStore { keyStore in
                try await keyStore.store(bob, for: "main")
                let profileManager = ProfileManager(relayPool: pool, eventCache: EventCache(), keyStore: keyStore)
                await profileManager.setLookupTimeout(0.5)
                let manager = SocialManager(
                    relayPool: pool,
                    profileManager: profileManager,
                    eventCache: EventCache(),
                    keyStore: keyStore,
                    lnurlTransport: service
                )
                let id = "34550:\(alice.publicKey):swift"

                #expect(try await manager.fetchNotifications(for: "main").map(\.type) == [.mention])

                let request = try await manager.createZapRequest(to: alice.publicKey, amount: 21_000, using: "main")
                #expect(request.event.pubkey == bob.publicKey)
                #expect(try KeyPair.verifyEvent(request.event))

                let status = try await manager.updateStatus(.general, content: "Working", using: "main")
                let post = try await manager.postToCommunity(content: "Hi everyone.", communityId: id, using: "main")
                try await manager.joinCommunity(id, using: "main")
                try await manager.leaveCommunity(id, using: "main")

                let published = relay.receivedEvents
                #expect(published.map(\.kind) == [30315, 1111, 10004, 10004])
                #expect(published.prefix(2).map(\.id) == [status.id, post.id])
                #expect(published.allSatisfy { $0.pubkey == bob.publicKey })

                await #expect(throws: (any Error).self) {
                    _ = try await manager.fetchNotifications(for: "nobody")
                }
            }
        }
    }
}
