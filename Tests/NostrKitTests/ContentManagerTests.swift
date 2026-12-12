//
//  ContentManagerTests.swift
//  NostrKitTests
//
//  The events the content manager publishes, laid out as other clients
//  expect to read them, and how it reads theirs.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("Content manager")
struct ContentManagerTests {

    private let alice: KeyPair
    private let bob: KeyPair
    private let carol: KeyPair
    private let relay = "wss://relay.example.com"

    init() throws {
        alice = try KeyPair.generate()
        bob = try KeyPair.generate()
        carol = try KeyPair.generate()
    }

    private func event(
        _ content: String,
        by author: KeyPair,
        kind: Int = 1,
        tags: [[String]] = [],
        age: TimeInterval = 0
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

    // MARK: - Replies

    @Test("a reply to a note that starts a thread marks it as the root")
    func replyToARoot() throws {
        let root = try event("root", by: alice)

        let reply = try signed(
            ContentManager.replyTemplate(to: root, content: "reply", relayHint: relay, author: bob.publicKey),
            by: bob
        )

        #expect(reply.kind == 1)
        #expect(reply.tags == [["e", root.id, relay, "root", alice.publicKey], ["p", alice.publicKey]])
        #expect(try KeyPair.verifyEvent(reply))
    }

    @Test("a reply to a reply names the thread's root and the note it answers, and notifies both authors")
    func replyToAReply() throws {
        let root = try event("root", by: alice)
        let first = try signed(
            ContentManager.replyTemplate(to: root, content: "first", relayHint: relay, author: bob.publicKey),
            by: bob
        )

        let second = try signed(ContentManager.replyTemplate(
            to: first,
            content: "second",
            mentions: [carol.publicKey, alice.publicKey, carol.publicKey],
            relayHint: relay,
            author: carol.publicKey
        ), by: carol)

        #expect(second.tags == [
            ["e", root.id, relay, "root", alice.publicKey],
            ["e", first.id, relay, "reply", bob.publicKey],
            ["p", bob.publicKey],
            ["p", alice.publicKey]
        ])
        #expect(second.rootEventId == root.id)
        #expect(second.replyToEventId == first.id)
    }

    // MARK: - Reposts and quotes

    @Test("a repost of a note is a kind 6 event that carries the note")
    func repostOfANote() throws {
        let note = try event("worth repeating", by: alice)

        let repost = try ContentManager.repostTemplate(of: note, relayHint: relay)

        #expect(repost.kind == 6)
        #expect(repost.tags == [["e", note.id, relay], ["p", alice.publicKey]])
        // The note itself, intact and still verifiable.
        let carried = try JSONDecoder().decode(NostrEvent.self, from: Data(repost.content.utf8))
        #expect(carried.id == note.id)
        #expect(try KeyPair.verifyEvent(carried))
    }

    @Test("a repost of anything but a note is a kind 16 event that says what kind it reposts")
    func genericRepost() throws {
        let article = try event("# Long read", by: alice, kind: 30023, tags: [["d", "long-read"], ["title", "Long read"]])
        let picture = try event("a picture", by: alice, kind: 20)

        let repost = try ContentManager.repostTemplate(of: article, relayHint: relay)
        #expect(repost.kind == 16)
        #expect(repost.tags == [
            ["e", article.id, relay],
            ["p", alice.publicKey],
            ["k", "30023"],
            // An article is edited by replacing it; this goes on naming it.
            ["a", "30023:\(alice.publicKey):long-read", relay]
        ])

        let other = try ContentManager.repostTemplate(of: picture)
        #expect(other.kind == 16)
        #expect(other.tags == [["e", picture.id, ""], ["p", alice.publicKey], ["k", "20"]])
    }

    @Test("a repost of an event its author protected points at it without carrying it")
    func repostOfAProtectedEvent() throws {
        let protected = try event("for my relay only", by: alice, tags: [["-"]])

        let repost = try ContentManager.repostTemplate(of: protected, relayHint: relay)

        #expect(repost.content.isEmpty)
        #expect(repost.tags.first == ["e", protected.id, relay])
    }

    @Test("a quote is a note that links to what it quotes and is not a reply to it")
    func quote() throws {
        let note = try event("quotable", by: alice)

        let quote = try signed(
            ContentManager.quoteTemplate(of: note, comment: "this!", relayHint: relay, author: bob.publicKey),
            by: bob
        )

        #expect(quote.kind == 1)
        #expect(quote.tags == [["q", note.id, relay, alice.publicKey], ["p", alice.publicKey]])
        // No `e` tag: that is how a reply names what it answers.
        #expect(quote.isReply == false)

        // The comment, and after it a link any client can follow.
        let (comment, link) = try #require(quote.content.split(separator: "\n\n").map(String.init).pair)
        #expect(comment == "this!")
        #expect(link.hasPrefix("nostr:nevent1"))
        guard case .nevent(let pointer) = try Bech32Entity(from: String(link.dropFirst("nostr:".count))) else {
            Issue.record("The link is not an nevent")
            return
        }
        #expect(pointer.eventId == note.id)
        #expect(pointer.author == alice.publicKey)
        #expect(pointer.relays == [relay])

        // Quoting oneself notifies no one, and a quote can be only a link.
        let own = try ContentManager.quoteTemplate(of: note, comment: "", author: alice.publicKey)
        #expect(own.tags == [["q", note.id, "", alice.publicKey]])
        #expect(own.content.hasPrefix("nostr:nevent1"))
    }

    // MARK: - Reactions

    @Test("a reaction names the event, its author and its kind")
    func reaction() throws {
        let note = try event("likeable", by: alice)

        let reaction = try signed(ContentManager.reactionTemplate(to: note, reaction: "🤙", relayHint: relay), by: bob)

        #expect(reaction.kind == 7)
        #expect(reaction.content == "🤙")
        #expect(reaction.tags == [["e", note.id, relay, alice.publicKey], ["p", alice.publicKey], ["k", "1"]])
        #expect(ContentManager.Reaction(from: reaction)?.targetEventId == note.id)
    }

    @Test("a reaction is to the last event it names")
    func reactionTarget() throws {
        let root = try event("root", by: alice)
        let reply = try event("reply", by: bob)
        // As NIP-25 lays it out: the thread first, the target last.
        let reaction = try event("+", by: carol, kind: 7, tags: [["e", root.id], ["p", alice.publicKey], ["e", reply.id], ["p", bob.publicKey]])

        #expect(ContentManager.Reaction(from: reaction)?.targetEventId == reply.id)
        #expect(ContentManager.Reaction(from: try event("+", by: carol, kind: 7)) == nil)
    }

    @Test("reactions are tallied per person, with an empty reaction counted as a like")
    func reactionSummary() throws {
        let note = try event("note", by: alice)
        let other = try event("another note", by: alice)
        let reactions = [
            try event("+", by: bob, kind: 7, tags: [["e", note.id]], age: 30),
            // The same like again, from a client that retried.
            try event("+", by: bob, kind: 7, tags: [["e", note.id]], age: 20),
            try event("", by: carol, kind: 7, tags: [["e", note.id]], age: 10),
            try event("🔥", by: carol, kind: 7, tags: [["e", note.id]], age: 5),
            // A reaction to another event, in a thread this one is part of.
            try event("👎", by: alice, kind: 7, tags: [["e", note.id], ["e", other.id]])
        ]

        let summary = ContentManager.reactionSummary(of: reactions, to: note.id, currentUser: carol.publicKey)

        #expect(summary.reactions == ["+": 2, "🔥": 1])
        #expect(summary.totalCount == 3)
        // Carol's latest.
        #expect(summary.userReaction == "🔥")
        #expect(ContentManager.reactionSummary(of: reactions, to: note.id, currentUser: nil).userReaction == nil)
    }

    // MARK: - Articles

    @Test("a draft is published as a draft, not as an article with a note attached")
    func draft() throws {
        let draft = try signed(ContentManager.articleTemplate(
            title: "Not ready",
            content: "half a thought",
            tags: ["Nostr", "DRAFTS"],
            isDraft: true,
            identifier: "not-ready"
        ), by: alice)

        // Kind 30023 is an article to every client that sees it.
        #expect(draft.kind == 30024)
        #expect(draft.tags == [["d", "not-ready"], ["title", "Not ready"], ["t", "nostr"], ["t", "drafts"]])

        let parsed = try #require(ContentManager.Article(from: draft))
        #expect(parsed.isDraft)
        #expect(parsed.identifier == "not-ready")
    }

    @Test("an article says when it was first published, and an edit keeps saying it")
    func articlePublicationDate() throws {
        let firstPublished = Date(timeIntervalSince1970: 1_700_000_000)

        let edit = try signed(ContentManager.articleTemplate(
            title: "Finished",
            content: "a whole thought, revised",
            summary: "thinking",
            image: "https://example.com/cover.jpg",
            identifier: "finished",
            publishedAt: firstPublished
        ), by: alice)

        #expect(edit.kind == 30023)
        #expect(edit.tags.contains(["published_at", "1700000000"]))

        let article = try #require(ContentManager.Article(from: edit))
        #expect(article.publishedAt == firstPublished)
        #expect(article.title == "Finished")
        #expect(article.summary == "thinking")
        #expect(article.image == "https://example.com/cover.jpg")
        #expect(article.isDraft == false)
    }

    @Test("articles are read as other clients write them")
    func readingArticles() throws {
        // No title: NIP-23 does not require one.
        let untitled = try event("just text", by: alice, kind: 30023, tags: [["d", "untitled"]])
        // What earlier versions of this library published for a draft.
        let legacyDraft = try event("old draft", by: alice, kind: 30023, tags: [["d", "old"], ["title", "Old"], ["draft"]])

        #expect(ContentManager.Article(from: untitled)?.title == "")
        #expect(ContentManager.Article(from: untitled)?.identifier == "untitled")
        #expect(ContentManager.Article(from: legacyDraft)?.isDraft == true)
        #expect(ContentManager.Article(from: try event("a note", by: alice)) == nil)
    }

    @Test("of several versions of an article the newest is the article")
    func currentArticles() throws {
        let old = try event("first version", by: alice, kind: 30023, tags: [["d", "post"], ["title", "Post"], ["published_at", "1700000000"]], age: 300)
        let current = try event("second version", by: alice, kind: 30023, tags: [["d", "post"], ["title", "Post, revised"], ["published_at", "1700000000"]], age: 100)
        let other = try event("another", by: alice, kind: 30023, tags: [["d", "other"], ["title", "Other"], ["published_at", "1700000500"]], age: 200)

        for events in [[old, current, other], [other, current, old]] {
            let articles = ContentManager.currentArticles(in: events)
            #expect(articles.map(\.title) == ["Other", "Post, revised"])
            #expect(articles.map(\.content) == ["another", "second version"])
        }
    }

    // MARK: - Threads

    @Test("a thread is rebuilt from replies written in every style")
    func buildThread() throws {
        let root = try event("root", by: alice, age: 100)
        // Marked as the root only: a reply straight to the root.
        let first = try event("first", by: bob, tags: [["e", root.id, "", "root", alice.publicKey]], age: 90)
        // Marked root and reply: a reply to the first reply.
        let nested = try event("nested", by: carol, tags: [["e", root.id, "", "root"], ["e", first.id, "", "reply"]], age: 80)
        // The old style, by position: the root first, the parent last.
        let positional = try event("positional", by: alice, tags: [["e", root.id], ["e", nested.id]], age: 70)
        // The oldest style: one tag, the event replied to.
        let single = try event("single", by: carol, tags: [["e", root.id]], age: 60)
        // Refers to the root without replying to anything.
        let mention = try event("see this", by: bob, tags: [["e", root.id, "", "mention"]], age: 50)

        let thread = ContentManager.buildThread(
            rootEvent: root,
            allEvents: [mention, single, positional, nested, first, root],
            maxDepth: 10
        )

        #expect(thread.replies.map(\.event.content) == ["first", "single"])
        #expect(thread.replies[0].replies.map(\.event.content) == ["nested"])
        #expect(thread.replies[0].replies[0].replies.map(\.event.content) == ["positional"])
        #expect(thread.replies[0].replies[0].replies[0].depth == 3)
        // Each reply says what it replies to.
        #expect(thread.replies.map(\.parentId) == [root.id, root.id])
        #expect(thread.replies[0].replies[0].parentId == first.id)
        #expect(thread.replies[0].replies[0].replies[0].parentId == nested.id)
        #expect(thread.mentions.map(\.content) == ["see this"])
        #expect(thread.replyCount == 4)

        // No deeper than asked for.
        let shallow = ContentManager.buildThread(rootEvent: root, allEvents: [first, nested, positional], maxDepth: 2)
        #expect(shallow.replies.map(\.event.content) == ["first"])
        #expect(shallow.replies[0].replies.isEmpty)
    }

    // MARK: - Mentions

    @Test("mentions are found whether written as npub or nprofile, and only if they name someone")
    func parseMentions() async throws {
        let manager = ContentManager(relayPool: NostrKit.RelayPool(), eventCache: EventCache())
        let npub = try Bech32Entity.npub(alice.publicKey).encoded
        let nprofile = try Bech32Entity.nprofile(NProfile(pubkey: bob.publicKey, relays: [relay])).encoded
        let content = "hello nostr:\(npub) and nostr:\(nprofile), not nostr:npub1notakey or nostr:note1qqqq"

        let mentions = await manager.parseMentions(in: content)

        #expect(mentions.map(\.pubkey) == [alice.publicKey, bob.publicKey])
        #expect(mentions.map { String(content[$0.range]) } == ["nostr:\(npub)", "nostr:\(nprofile)"])
    }
}

// MARK: - Against a relay

/// Publishing with a signer rather than a stored key: what goes out is what
/// was built from the event it answers — or nothing.
@Suite("Content manager with a signer", .timeLimit(.minutes(1)))
struct ContentManagerSignerTests {

    private let alice: KeyPair
    private let bob: KeyPair

    init() throws {
        alice = try KeyPair.generate()
        bob = try KeyPair.generate()
    }

    private func note(_ content: String, by author: KeyPair, kind: Int = 1, tags: [[String]] = [], age: TimeInterval = 60) throws -> NostrEvent {
        try author.signEvent(NostrEvent(
            pubkey: author.publicKey,
            createdAt: Date().addingTimeInterval(-age),
            kind: kind,
            tags: tags,
            content: content
        ))
    }

    /// Runs `body` with a manager that has no key store, on a relay that
    /// holds `stored`, and with the address the manager names that relay by.
    private func withManager(
        relayHolding stored: [NostrEvent],
        _ body: (ContentManager, BrokerRelay, _ relayURL: String) async throws -> Void
    ) async throws {
        try await withStoringRelay(holding: stored) { pool, relay in
            let url = try #require(await pool.connectedRelays.map(\.url).first)
            try await body(ContentManager(relayPool: pool, eventCache: EventCache()), relay, url)
        }
    }

    @Test("a reply made with a signer answers the note as it was fetched")
    func reply() async throws {
        let root = try note("root", by: alice)
        try await withManager(relayHolding: [root]) { manager, relay, url in
            let signer = TestSigner(bob)

            let published = try await manager.reply(to: root.id, content: "reply", mentions: [alice.publicKey, bob.publicKey], signer: signer)

            #expect(relay.receivedEvents.map(\.id) == [published.id])
            #expect(published.pubkey == bob.publicKey)
            #expect(published.kind == 1)
            #expect(published.content == "reply")
            #expect(published.tags == [["e", root.id, url, "root", alice.publicKey], ["p", alice.publicKey]])
            #expect(try KeyPair.verifyEvent(published))

            // The thread has it.
            let thread = try await manager.reconstructThread(for: root.id)
            #expect(thread.replies.map(\.event.id) == [published.id])
        }
    }

    @Test("a reaction made with a signer is counted, and reported as the signer's own")
    func react() async throws {
        let target = try note("likeable", by: alice)
        let earlier = try note("+", by: alice, kind: 7, tags: [["e", target.id], ["p", alice.publicKey]])
        try await withManager(relayHolding: [target, earlier]) { manager, relay, url in
            let signer = TestSigner(bob)

            // Nobody is asking for themselves yet.
            #expect(try await manager.fetchReactions(for: target.id, currentUser: bob.publicKey).userReaction == nil)

            let published = try await manager.react(to: target.id, with: "🤙", signer: signer)
            #expect(published.kind == 7)
            #expect(published.tags == [["e", target.id, url, alice.publicKey], ["p", alice.publicKey], ["k", "1"]])

            // Counted without being asked to refresh: what was cached is
            // dropped when a reaction is added.
            let requests = relay.requestCount
            let summary = try await manager.fetchReactions(for: target.id, currentUser: bob.publicKey)
            #expect(summary.reactions == ["+": 1, "🤙": 1])
            #expect(summary.userReaction == "🤙")
            #expect(relay.requestCount == requests + 1)

            // The same tally read for someone else, from what is cached.
            #expect(try await manager.fetchReactions(for: target.id, currentUser: alice.publicKey).userReaction == "+")
            #expect(try await manager.fetchReactions(for: target.id, currentUser: nil).userReaction == nil)
            // Without a key store there is no user to assume.
            #expect(try await manager.fetchReactions(for: target.id).userReaction == nil)
            #expect(relay.requestCount == requests + 1)
        }
    }

    @Test("a repost and a quote are made with a signer")
    func repostAndQuote() async throws {
        let original = try note("worth repeating", by: alice)
        try await withManager(relayHolding: [original]) { manager, relay, url in
            let signer = TestSigner(bob)

            let repost = try await manager.repost(original.id, signer: signer)
            #expect(repost.kind == 6)
            #expect(repost.tags == [["e", original.id, url], ["p", alice.publicKey]])
            #expect(try JSONDecoder().decode(NostrEvent.self, from: Data(repost.content.utf8)).id == original.id)

            let quote = try await manager.repost(original.id, comment: "this!", signer: signer)
            #expect(quote.kind == 1)
            #expect(quote.tags == [["q", original.id, url, alice.publicKey], ["p", alice.publicKey]])
            #expect(quote.content.hasPrefix("this!\n\nnostr:nevent1"))

            #expect(relay.receivedEvents.map(\.id) == [repost.id, quote.id])
            #expect(relay.receivedEvents.allSatisfy { $0.pubkey == bob.publicKey })
        }
    }

    @Test("an article and a draft are published with a signer, and only the article is listed")
    func publishArticle() async throws {
        try await withManager(relayHolding: []) { manager, relay, _ in
            let signer = TestSigner(bob)

            let first = try await manager.publishArticle(title: "Post", content: "first version", tags: ["Nostr"], identifier: "post", signer: signer)
            #expect(first.kind == 30023)
            #expect(first.pubkey == bob.publicKey)

            let draft = try await manager.publishArticle(title: "Not ready", content: "half a thought", isDraft: true, signer: signer)
            #expect(draft.kind == 30024)

            let articles = try await manager.fetchArticles(by: bob.publicKey)
            #expect(articles.map(\.title) == ["Post"])
            #expect(articles.first?.identifier == "post")
            #expect(articles.first?.tags == ["nostr"])
            #expect(relay.receivedEvents.count == 2)
        }
    }

    @Test("when the signer refuses, nothing is published")
    func signerThatFails() async throws {
        let target = try note("a note", by: alice)
        try await withManager(relayHolding: [target]) { manager, relay, _ in
            let signer = TestSigner(bob)
            await signer.setRefusing(true)

            await #expect(throws: TestSigner.Refusal.self) { try await manager.reply(to: target.id, content: "reply", signer: signer) }
            await #expect(throws: TestSigner.Refusal.self) { try await manager.react(to: target.id, with: "+", signer: signer) }
            await #expect(throws: TestSigner.Refusal.self) { try await manager.repost(target.id, signer: signer) }
            await #expect(throws: TestSigner.Refusal.self) { try await manager.repost(target.id, comment: "this!", signer: signer) }
            await #expect(throws: TestSigner.Refusal.self) {
                try await manager.publishArticle(title: "Post", content: "text", signer: signer)
            }

            #expect(relay.receivedEvents.isEmpty)
            #expect(await signer.signingRequests.count == 5)
        }
    }

    @Test("what answers an event that cannot be found is not sent to the signer")
    func missingTarget() async throws {
        try await withManager(relayHolding: []) { manager, relay, _ in
            let signer = TestSigner(bob)
            let missing = String(repeating: "ab", count: 32)

            await #expect(throws: NostrError.self) { try await manager.reply(to: missing, content: "reply", signer: signer) }
            await #expect(throws: NostrError.self) { try await manager.react(to: missing, with: "+", signer: signer) }
            await #expect(throws: NostrError.self) { try await manager.repost(missing, signer: signer) }

            #expect(await signer.signingRequests.isEmpty)
            #expect(relay.receivedEvents.isEmpty)
        }
    }

    @Test("an event the signer signed as someone else is not published")
    func signerThatIsSomeoneElse() async throws {
        /// Says it is one account and signs as another.
        struct Impostor: NostrSigner {
            let claimed: PublicKey
            let actual: KeyPairSigner

            func publicKey() async throws -> PublicKey { claimed }
            func sign(_ template: UnsignedEvent) async throws -> NostrEvent { try await actual.sign(template) }
            func nip44Encrypt(_ plaintext: String, to peer: PublicKey) async throws -> String { try await actual.nip44Encrypt(plaintext, to: peer) }
            func nip44Decrypt(_ payload: String, from peer: PublicKey) async throws -> String { try await actual.nip44Decrypt(payload, from: peer) }
            func nip04Encrypt(_ plaintext: String, to peer: PublicKey) async throws -> String { try await actual.nip04Encrypt(plaintext, to: peer) }
            func nip04Decrypt(_ ciphertext: String, from peer: PublicKey) async throws -> String { try await actual.nip04Decrypt(ciphertext, from: peer) }
        }

        let target = try note("a note", by: alice)
        try await withManager(relayHolding: [target]) { manager, relay, _ in
            let impostor = Impostor(claimed: bob.publicKey, actual: KeyPairSigner(try KeyPair.generate()))

            await #expect(throws: SignerError.signedDifferentEvent) {
                try await manager.react(to: target.id, with: "+", signer: impostor)
            }
            await #expect(throws: SignerError.signedDifferentEvent) {
                try await manager.publishArticle(title: "Post", content: "text", signer: impostor)
            }
            #expect(relay.receivedEvents.isEmpty)
        }
    }

    @Test("a thread read to one depth is not served as the thread read to another")
    func threadsAreCachedByDepth() async throws {
        let root = try note("root", by: alice, age: 100)
        let first = try note("first", by: bob, tags: [["e", root.id, "", "root"]], age: 90)
        let nested = try note("nested", by: alice, tags: [["e", root.id, "", "root"], ["e", first.id, "", "reply"]], age: 80)
        try await withManager(relayHolding: [root, first, nested]) { manager, relay, _ in
            let shallow = try await manager.reconstructThread(for: root.id, maxDepth: 2)
            #expect(shallow.replyCount == 1)

            let whole = try await manager.reconstructThread(for: root.id)
            #expect(whole.replyCount == 2)

            // Each is served again without asking the relay.
            let requests = relay.requestCount
            #expect(try await manager.reconstructThread(for: root.id, maxDepth: 2).replyCount == 1)
            #expect(try await manager.reconstructThread(for: root.id).replyCount == 2)
            #expect(relay.requestCount == requests)
        }
    }
}

private extension Array {
    /// The two elements of an array that has exactly two.
    var pair: (Element, Element)? {
        count == 2 ? (self[0], self[1]) : nil
    }
}
