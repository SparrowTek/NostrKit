import Foundation
import CoreNostr

/// Manages content operations in NOSTR including threads, reactions, reposts, and long-form content.
///
/// ContentManager provides comprehensive content management including:
/// - Thread reconstruction (NIP-10)
/// - Long-form content (NIP-23)
/// - Reactions (NIP-25)
/// - Reposts (NIP-18)
/// - Content search (NIP-50)
///
/// Everything that writes comes in two forms. One takes a ``NostrSigner``,
/// and works the same whether the key is held by the app
/// (``KeyPairSigner``) or by a signer somewhere else (NIP-46). The other
/// takes the name of an identity in the manager's ``SecureKeyStore``.
///
/// ## Example
/// ```swift
/// let contentManager = ContentManager(relayPool: relayPool, eventCache: eventCache)
///
/// // Reconstruct a thread
/// let thread = try await contentManager.reconstructThread(for: eventId)
///
/// // Get reactions for an event, and which of them is the user's own
/// let reactions = try await contentManager.fetchReactions(
///     for: eventId,
///     currentUser: try await signer.publicKey()
/// )
///
/// // Create a reaction
/// try await contentManager.react(to: eventId, with: "❤️", signer: signer)
/// ```
public actor ContentManager {
    
    // MARK: - Types
    
    /// Thread structure for NIP-10
    public struct Thread: Sendable {
        public let rootEvent: NostrEvent
        public let replies: [ThreadReply]
        public let mentions: [NostrEvent]
        
        public struct ThreadReply: Sendable {
            public let event: NostrEvent
            public let depth: Int
            public let parentId: EventID?
            public let rootId: EventID
            public let replies: [ThreadReply]
            
            public init(
                event: NostrEvent,
                depth: Int,
                parentId: EventID? = nil,
                rootId: EventID,
                replies: [ThreadReply] = []
            ) {
                self.event = event
                self.depth = depth
                self.parentId = parentId
                self.rootId = rootId
                self.replies = replies
            }
        }
        
        public init(
            rootEvent: NostrEvent,
            replies: [ThreadReply] = [],
            mentions: [NostrEvent] = []
        ) {
            self.rootEvent = rootEvent
            self.replies = replies
            self.mentions = mentions
        }
        
        /// Total number of replies in the thread
        public var replyCount: Int {
            countReplies(in: replies)
        }
        
        private func countReplies(in replies: [ThreadReply]) -> Int {
            replies.reduce(0) { total, reply in
                total + 1 + countReplies(in: reply.replies)
            }
        }
    }
    
    /// Event tags for NIP-10
    public enum EventTagType: String, Sendable {
        case root = "root"
        case reply = "reply"
        case mention = "mention"
    }
    
    /// Long-form content article (NIP-23)
    public struct Article: Sendable {
        public let id: EventID
        public let author: PublicKey
        public let title: String
        public let summary: String?
        public let content: String
        public let image: String?
        public let publishedAt: Date
        public let tags: [String]
        public let isDraft: Bool
        
        /// What tells this article from its author's others: the event's
        /// `d` tag. Publishing again under the same identifier replaces the
        /// article.
        public let identifier: String
        
        public init(
            id: EventID,
            author: PublicKey,
            title: String,
            summary: String? = nil,
            content: String,
            image: String? = nil,
            publishedAt: Date,
            tags: [String] = [],
            isDraft: Bool = false,
            identifier: String = ""
        ) {
            self.id = id
            self.author = author
            self.title = title
            self.summary = summary
            self.content = content
            self.image = image
            self.publishedAt = publishedAt
            self.tags = tags
            self.isDraft = isDraft
            self.identifier = identifier
        }
        
        /// Creates an article from a long-form content event: a published
        /// article (kind 30023) or a draft of one (kind 30024).
        ///
        /// An article need not have a title; one without has an empty
        /// ``title``.
        public init?(from event: NostrEvent) {
            guard Self.kinds.contains(event.kind) else { return nil }
            
            self.id = event.id
            self.author = event.pubkey
            self.content = event.content
            
            // Extract metadata from tags
            var title: String?
            var summary: String?
            var image: String?
            var tags: [String] = []
            var identifier: String?
            var publishedAt: Date?
            // Drafts have a kind of their own. Earlier versions of this
            // library published them as articles with a `draft` tag instead.
            var isDraft = event.kind == Self.draftKind
            
            for tag in event.tags {
                if tag.first == "draft" {
                    isDraft = true
                }
                guard tag.count >= 2 else { continue }
                
                switch tag[0] {
                case "title":
                    title = title ?? tag[1]
                case "summary":
                    summary = summary ?? tag[1]
                case "image":
                    image = image ?? tag[1]
                case "t":
                    tags.append(tag[1])
                case "published_at":
                    publishedAt = publishedAt ?? TimeInterval(tag[1]).map(Date.init(timeIntervalSince1970:))
                case "d":
                    identifier = identifier ?? tag[1]
                default:
                    break
                }
            }
            
            self.title = title ?? ""
            self.summary = summary
            self.image = image
            self.tags = tags
            self.isDraft = isDraft
            self.identifier = identifier ?? ""
            // When it was first published, if the event says; an edit is a
            // new event with a new date of its own.
            self.publishedAt = publishedAt ?? Date(timeIntervalSince1970: TimeInterval(event.createdAt))
        }
        
        /// The kind of a published article.
        static let articleKind = 30023
        
        /// The kind of a draft: laid out like an article, and not one yet.
        static let draftKind = 30024
        
        static let kinds: Set<Int> = [articleKind, draftKind]
    }
    
    /// Reaction to an event (NIP-25)
    public struct Reaction: Sendable {
        public let id: EventID
        public let reactor: PublicKey
        public let targetEventId: EventID
        public let content: String
        public let createdAt: Date
        
        public init(
            id: EventID,
            reactor: PublicKey,
            targetEventId: EventID,
            content: String,
            createdAt: Date
        ) {
            self.id = id
            self.reactor = reactor
            self.targetEventId = targetEventId
            self.content = content
            self.createdAt = createdAt
        }
        
        /// Creates a reaction from an event
        public init?(from event: NostrEvent) {
            guard event.kind == 7 else { return nil }
            
            // Find the event being reacted to: the last `e` tag. Any before
            // it are the events that one was itself in reply to (NIP-25).
            guard let eTag = event.tags.last(where: { $0.count >= 2 && $0[0] == "e" }) else {
                return nil
            }
            
            self.id = event.id
            self.reactor = event.pubkey
            self.targetEventId = eTag[1]
            self.content = event.content
            self.createdAt = Date(timeIntervalSince1970: TimeInterval(event.createdAt))
        }
        
        /// Whether this is a positive reaction
        ///
        /// A reaction with no content at all is a like, the same as `+`.
        public var isPositive: Bool {
            let positive = ["", "❤️", "💜", "🤙", "👍", "🔥", "+", "1", "👌", "💯", "🚀"]
            return positive.contains(content)
        }
    }
    
    /// Aggregated reactions for an event
    public struct ReactionSummary: Sendable {
        public let eventId: EventID
        public let reactions: [String: Int] // reaction -> count
        public let totalCount: Int
        public let userReaction: String? // Current user's reaction if any
        
        public init(
            eventId: EventID,
            reactions: [String: Int],
            userReaction: String? = nil
        ) {
            self.eventId = eventId
            self.reactions = reactions
            self.totalCount = reactions.values.reduce(0, +)
            self.userReaction = userReaction
        }
    }
    
    /// Repost of an event (NIP-18)
    public struct Repost: Sendable {
        public let id: EventID
        public let reposter: PublicKey
        public let originalEvent: NostrEvent
        public let comment: String?
        public let createdAt: Date
        
        public init(
            id: EventID,
            reposter: PublicKey,
            originalEvent: NostrEvent,
            comment: String? = nil,
            createdAt: Date
        ) {
            self.id = id
            self.reposter = reposter
            self.originalEvent = originalEvent
            self.comment = comment
            self.createdAt = createdAt
        }
    }
    
    // MARK: - Properties

    private let relayPool: RelayPool
    private let eventCache: EventCache
    private let keyStore: SecureKeyStore?

    /// Threads grow and reactions accumulate, so neither is right for long.
    private static let cacheLifetime: Duration = .seconds(300)

    private var threadCache = ExpiringCache<ThreadKey, Thread>(lifetime: cacheLifetime, capacity: 200)

    /// The reactions to each event that was asked about. Kept as they came
    /// rather than tallied, because a tally says which reaction is the
    /// user's own, and that depends on who is asking.
    private var reactionCache = ExpiringCache<EventID, [Reaction]>(lifetime: cacheLifetime, capacity: 500)

    /// A thread as it was asked for: the same root read to another depth is
    /// another thread.
    private struct ThreadKey: Hashable, Sendable {
        let rootId: EventID
        let maxDepth: Int
    }

    // MARK: - Initialization

    /// Creates a content manager.
    ///
    /// - Parameters:
    ///   - relayPool: The relays to read from and publish to
    ///   - eventCache: The app's event cache
    ///   - keyStore: Where the keys of the identities named in the
    ///     `using:` variants of the writing methods are kept. Not needed by
    ///     an app that signs with a ``NostrSigner``.
    public init(
        relayPool: RelayPool,
        eventCache: EventCache,
        keyStore: SecureKeyStore? = nil
    ) {
        self.relayPool = relayPool
        self.eventCache = eventCache
        self.keyStore = keyStore
    }

    // MARK: - Thread Reconstruction (NIP-10)

    /// Reconstructs a thread from a root event
    /// - Parameters:
    ///   - eventId: The root event ID
    ///   - maxDepth: Maximum depth to traverse
    /// - Returns: The reconstructed thread
    public func reconstructThread(
        for eventId: EventID,
        maxDepth: Int = 10
    ) async throws -> Thread {
        // Check cache
        let key = ThreadKey(rootId: eventId, maxDepth: maxDepth)
        if let cached = threadCache[key] {
            return cached
        }

        // Fetch root event
        guard let rootEvent = try await fetchEvent(eventId) else {
            throw NostrError.notFound(resource: "Root event \(eventId)")
        }

        // Create filter for all replies
        let filter = Filter(
            kinds: [1], // Text notes
            e: [eventId]
        )

        // Subscribe to get all related events
        let events = try await relayPool.fetchEvents(
            matching: [filter],
            timeout: 5.0
        )

        // Build thread structure
        let thread = Self.buildThread(
            rootEvent: rootEvent,
            allEvents: events,
            maxDepth: maxDepth
        )

        // Cache result
        threadCache.store(thread, for: key)

        return thread
    }

    /// Creates a reply to an event
    ///
    /// The event replied to is fetched first: a reply names the thread's
    /// root and the author it answers, and those are in the event.
    ///
    /// - Parameters:
    ///   - eventId: The event to reply to
    ///   - content: Reply content
    ///   - rootId: Optional root event ID (for deep threads)
    ///   - mentions: Additional mentions
    ///   - signer: Who signs the reply: a key held here
    ///     (``KeyPairSigner``) or a signer somewhere else
    /// - Returns: The reply event
    /// - Throws: `NostrError.notFound` if the event replied to cannot be
    ///   found; ``SignerError`` if the signer returns something other than
    ///   the reply it was asked to sign; whatever the signer throws. Nothing
    ///   is published in any of these cases.
    @discardableResult
    public func reply(
        to eventId: EventID,
        content: String,
        rootId: EventID? = nil,
        mentions: [PublicKey] = [],
        signer: any NostrSigner
    ) async throws -> NostrEvent {
        let author = try await signer.publicKey()

        // Fetch the event we're replying to
        guard let parentEvent = try await fetchEvent(eventId) else {
            throw NostrError.notFound(resource: "Parent event \(eventId)")
        }

        // Build the reply according to NIP-10
        let template = Self.replyTemplate(
            to: parentEvent,
            content: content,
            rootId: rootId,
            mentions: mentions,
            relayHint: await relayHint(),
            author: author
        )
        let event = try await publish(template, signer: signer, as: author)

        // Cache in event cache
        _ = try? await eventCache.store(event)
        // The thread it belongs to has grown.
        threadCache.removeAll()

        return event
    }

    /// Creates a reply to an event with an identity in the key store. The
    /// same as ``reply(to:content:rootId:mentions:signer:)``, signed with the
    /// identity's key.
    ///
    /// - Parameters:
    ///   - eventId: The event to reply to
    ///   - content: Reply content
    ///   - rootId: Optional root event ID (for deep threads)
    ///   - mentions: Additional mentions
    ///   - identity: Identity to use for signing
    /// - Returns: The reply event
    @discardableResult
    public func reply(
        to eventId: EventID,
        content: String,
        rootId: EventID? = nil,
        mentions: [PublicKey] = [],
        using identity: String
    ) async throws -> NostrEvent {
        try await reply(
            to: eventId,
            content: content,
            rootId: rootId,
            mentions: mentions,
            signer: try await signer(forStoredIdentity: identity)
        )
    }

    // MARK: - Long-form Content (NIP-23)

    /// Fetches articles by an author
    /// - Parameters:
    ///   - author: The author's public key
    ///   - limit: Maximum number of articles
    /// - Returns: Array of articles
    public func fetchArticles(
        by author: PublicKey,
        limit: Int = 50
    ) async throws -> [Article] {
        let filter = Filter(
            authors: [author],
            kinds: [Article.articleKind], // Long-form content
            limit: limit
        )

        let events = try await relayPool.fetchEvents(
            matching: [filter],
            timeout: 5.0
        )

        return Self.currentArticles(in: events)
    }

    /// The articles in `events`, newest first, each as it now stands.
    ///
    /// Publishing an article again replaces it, but relays do not all learn
    /// of the replacement, so several versions of one article can come back.
    /// The newest version is the article.
    static func currentArticles(in events: [NostrEvent]) -> [Article] {
        struct Coordinate: Hashable {
            let author: PublicKey
            let kind: Int
            let identifier: String
        }

        var newest: [Coordinate: (event: NostrEvent, article: Article)] = [:]
        for event in events {
            guard let article = Article(from: event) else { continue }
            let coordinate = Coordinate(author: event.pubkey, kind: event.kind, identifier: article.identifier)
            if let known = newest[coordinate], !event.replaces(known.event) { continue }
            newest[coordinate] = (event, article)
        }

        return newest.values
            .map(\.article)
            .sorted { $0.publishedAt == $1.publishedAt ? $0.id < $1.id : $0.publishedAt > $1.publishedAt }
    }

    /// Creates or updates an article
    /// - Parameters:
    ///   - title: Article title
    ///   - content: Article content (markdown)
    ///   - summary: Optional summary
    ///   - image: Optional header image URL
    ///   - tags: Content tags
    ///   - isDraft: Whether this is a draft. A draft is published as a
    ///     draft (kind 30024), which clients do not show as an article.
    ///   - identifier: Optional identifier for updates
    ///   - publishedAt: When the article was first published. Pass the
    ///     article's ``Article/publishedAt`` when publishing an edit, so
    ///     that the edit does not look like a new article; left out, it is
    ///     now.
    ///   - signer: Who signs the article
    /// - Returns: The article event
    /// - Throws: ``SignerError`` if the signer returns something other than
    ///   the article it was asked to sign; whatever the signer throws.
    ///   Nothing is published then.
    @discardableResult
    public func publishArticle(
        title: String,
        content: String,
        summary: String? = nil,
        image: String? = nil,
        tags: [String] = [],
        isDraft: Bool = false,
        identifier: String? = nil,
        publishedAt: Date? = nil,
        signer: any NostrSigner
    ) async throws -> NostrEvent {
        let template = Self.articleTemplate(
            title: title,
            content: content,
            summary: summary,
            image: image,
            tags: tags,
            isDraft: isDraft,
            identifier: identifier ?? UUID().uuidString,
            publishedAt: publishedAt ?? Date()
        )
        return try await publish(template, signer: signer, as: try await signer.publicKey())
    }

    /// Creates or updates an article with an identity in the key store. The
    /// same as ``publishArticle(title:content:summary:image:tags:isDraft:identifier:publishedAt:signer:)``,
    /// signed with the key the store holds for `identity`.
    ///
    /// - Returns: The article event
    @discardableResult
    public func publishArticle(
        title: String,
        content: String,
        summary: String? = nil,
        image: String? = nil,
        tags: [String] = [],
        isDraft: Bool = false,
        identifier: String? = nil,
        publishedAt: Date? = nil,
        using identity: String
    ) async throws -> NostrEvent {
        try await publishArticle(
            title: title,
            content: content,
            summary: summary,
            image: image,
            tags: tags,
            isDraft: isDraft,
            identifier: identifier,
            publishedAt: publishedAt,
            signer: try await signer(forStoredIdentity: identity)
        )
    }

    // MARK: - Reactions (NIP-25)

    /// Fetches reactions for an event
    ///
    /// - Parameters:
    ///   - eventId: The event ID
    ///   - currentUser: The account whose own reaction
    ///     ``ReactionSummary/userReaction`` is to report — with a signer,
    ///     its ``NostrSigner/publicKey()`` — or `nil` for nobody's
    ///   - forceRefresh: Whether to bypass cache
    /// - Returns: Reaction summary
    public func fetchReactions(
        for eventId: EventID,
        currentUser: PublicKey?,
        forceRefresh: Bool = false
    ) async throws -> ReactionSummary {
        // Check cache
        if !forceRefresh, let cached = reactionCache[eventId] {
            return Self.reactionSummary(of: cached, to: eventId, currentUser: currentUser)
        }

        // Create filter for reactions
        let filter = Filter(
            kinds: [7], // Reaction events
            e: [eventId]
        )

        // Subscribe to get reactions
        let events = try await relayPool.fetchEvents(
            matching: [filter],
            timeout: 3.0
        )

        // A reaction to another event that merely mentions this one is not a
        // reaction to this one.
        let reactions = events.compactMap(Reaction.init(from:)).filter { $0.targetEventId == eventId }

        // Cache result
        reactionCache.store(reactions, for: eventId)

        return Self.reactionSummary(of: reactions, to: eventId, currentUser: currentUser)
    }

    /// Fetches reactions for an event, reporting as the user's own reaction
    /// that of the identity in the key store that was used most recently.
    ///
    /// An app that signs with a ``NostrSigner`` has no identity in a key
    /// store, and says whose reaction it wants with
    /// ``fetchReactions(for:currentUser:forceRefresh:)``.
    ///
    /// - Parameters:
    ///   - eventId: The event ID
    ///   - forceRefresh: Whether to bypass cache
    /// - Returns: Reaction summary
    public func fetchReactions(
        for eventId: EventID,
        forceRefresh: Bool = false
    ) async throws -> ReactionSummary {
        try await fetchReactions(
            for: eventId,
            currentUser: try? await storedUserPubkey(),
            forceRefresh: forceRefresh
        )
    }

    /// Tallies the reactions in `events` that are to the event with
    /// `eventId`.
    ///
    /// A reaction with no content is a like, and is counted with the `+`
    /// ones. Someone who sent the same reaction twice has reacted once.
    static func reactionSummary(
        of events: [NostrEvent],
        to eventId: EventID,
        currentUser: PublicKey?
    ) -> ReactionSummary {
        reactionSummary(of: events.compactMap(Reaction.init(from:)), to: eventId, currentUser: currentUser)
    }

    /// Tallies those of `reactions` that are to the event with `eventId`.
    static func reactionSummary(
        of reactions: [Reaction],
        to eventId: EventID,
        currentUser: PublicKey?
    ) -> ReactionSummary {
        struct Vote: Hashable {
            let reactor: PublicKey
            let content: String
        }

        var votes: Set<Vote> = []
        var userReaction: (content: String, createdAt: Date)?

        // A reaction to another event that merely mentions this one is not a
        // reaction to this one.
        for reaction in reactions where reaction.targetEventId == eventId {
            let content = reaction.content.isEmpty ? "+" : reaction.content

            votes.insert(Vote(reactor: reaction.reactor, content: content))

            // The latest one, if the user reacted more than once
            if reaction.reactor == currentUser, reaction.createdAt >= userReaction?.createdAt ?? .distantPast {
                userReaction = (content, reaction.createdAt)
            }
        }

        return ReactionSummary(
            eventId: eventId,
            reactions: votes.reduce(into: [:]) { $0[$1.content, default: 0] += 1 },
            userReaction: userReaction?.content
        )
    }

    /// Creates a reaction to an event
    ///
    /// The event reacted to is fetched first: a reaction names its author
    /// and its kind.
    ///
    /// - Parameters:
    ///   - eventId: The event to react to
    ///   - reaction: The reaction (emoji or text)
    ///   - signer: Who signs the reaction
    /// - Returns: The reaction event
    /// - Throws: `NostrError.notFound` if the event reacted to cannot be
    ///   found; ``SignerError`` if the signer returns something other than
    ///   the reaction it was asked to sign; whatever the signer throws.
    ///   Nothing is published in any of these cases.
    @discardableResult
    public func react(
        to eventId: EventID,
        with reaction: String,
        signer: any NostrSigner
    ) async throws -> NostrEvent {
        let author = try await signer.publicKey()

        // Fetch the event we're reacting to
        guard let targetEvent = try await fetchEvent(eventId) else {
            throw NostrError.notFound(resource: "Target event \(eventId)")
        }

        let template = Self.reactionTemplate(to: targetEvent, reaction: reaction, relayHint: await relayHint())
        let event = try await publish(template, signer: signer, as: author)

        // What was cached no longer counts this one; it is fetched again
        // when next asked for.
        reactionCache.remove(eventId)

        return event
    }

    /// Creates a reaction to an event with an identity in the key store. The
    /// same as ``react(to:with:signer:)``, signed with the identity's key.
    ///
    /// - Parameters:
    ///   - eventId: The event to react to
    ///   - reaction: The reaction (emoji or text)
    ///   - identity: Identity to use for signing
    /// - Returns: The reaction event
    @discardableResult
    public func react(
        to eventId: EventID,
        with reaction: String,
        using identity: String
    ) async throws -> NostrEvent {
        try await react(to: eventId, with: reaction, signer: try await signer(forStoredIdentity: identity))
    }

    // MARK: - Reposts (NIP-18)

    /// Creates a repost of an event
    ///
    /// Without a comment this is a repost: kind 6 for a text note, and the
    /// generic kind 16 for anything else. With a comment it is a quote: a
    /// text note of its own that links to the event and names it in a `q`
    /// tag, so that clients show it as a quote and not as a reply.
    ///
    /// - Parameters:
    ///   - eventId: The event to repost
    ///   - comment: Optional comment
    ///   - signer: Who signs the repost
    /// - Returns: The repost event
    /// - Throws: `NostrError.notFound` if the event to repost cannot be
    ///   found; ``SignerError`` if the signer returns something other than
    ///   the repost it was asked to sign; whatever the signer throws.
    ///   Nothing is published in any of these cases.
    @discardableResult
    public func repost(
        _ eventId: EventID,
        comment: String? = nil,
        signer: any NostrSigner
    ) async throws -> NostrEvent {
        let author = try await signer.publicKey()

        // Fetch the event we're reposting
        guard let originalEvent = try await fetchEvent(eventId) else {
            throw NostrError.notFound(resource: "Original event \(eventId)")
        }

        let hint = await relayHint()
        let template = if let comment {
            try Self.quoteTemplate(of: originalEvent, comment: comment, relayHint: hint, author: author)
        } else {
            try Self.repostTemplate(of: originalEvent, relayHint: hint)
        }

        return try await publish(template, signer: signer, as: author)
    }

    /// Creates a repost of an event with an identity in the key store. The
    /// same as ``repost(_:comment:signer:)``, signed with the identity's key.
    ///
    /// - Parameters:
    ///   - eventId: The event to repost
    ///   - comment: Optional comment
    ///   - identity: Identity to use for signing
    /// - Returns: The repost event
    @discardableResult
    public func repost(
        _ eventId: EventID,
        comment: String? = nil,
        using identity: String
    ) async throws -> NostrEvent {
        try await repost(eventId, comment: comment, signer: try await signer(forStoredIdentity: identity))
    }

    // MARK: - Content Search (NIP-50)

    /// Searches for content
    /// - Parameters:
    ///   - query: Search query
    ///   - kinds: Event kinds to search
    ///   - authors: Authors to filter by
    ///   - since: Start time
    ///   - until: End time
    ///   - limit: Maximum results
    /// - Returns: Array of matching events
    public func search(
        query: String,
        kinds: [Int]? = nil,
        authors: [PublicKey]? = nil,
        since: Date? = nil,
        until: Date? = nil,
        limit: Int = 100
    ) async throws -> [NostrEvent] {
        // Build filter with search extension
        let filter = Filter(
            authors: authors,
            kinds: kinds ?? [1, 30023], // Default to text notes and articles
            since: since,
            until: until,
            limit: limit,
            search: query
        )

        // Subscribe to search-capable relays
        let events = try await relayPool.fetchEvents(
            matching: [filter],
            timeout: 10.0
        )

        return events.sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: - Private Methods

    private func fetchEvent(_ eventId: EventID) async throws -> NostrEvent? {
        // Check cache first
        let cachedFilter = Filter(ids: [eventId], limit: 1)
        let cached = await eventCache.query(filter: cachedFilter)
        if let event = cached.first {
            return event
        }

        // Fetch from relays
        let filter = Filter(
            ids: [eventId],
            limit: 1
        )

        let events = try await relayPool.fetchEvents(
            matching: [filter],
            timeout: 3.0
        )

        // An event is the one that was asked for if its id says so; a relay
        // that answers with another has not found it.
        if let event = events.first(where: { $0.id == eventId }) {
            _ = try? await eventCache.store(event)
            return event
        }

        return nil
    }

    /// A relay to name as a place where an event the pool has just read can
    /// be found. A hint, and no more than that.
    private func relayHint() async -> String? {
        await relayPool.connectedRelays.map(\.url).min()
    }

    /// The public key of the identity in the key store that was used most
    /// recently. It is not the name the identity is stored under, and it
    /// can be read without unlocking the private key.
    private func storedUserPubkey() async throws -> PublicKey? {
        guard let keyStore else { return nil }
        guard let identity = try await keyStore.listIdentities().first else { return nil }
        return try await keyStore.publicKey(for: identity.id)
    }

    /// The signer for an identity whose key is in the key store.
    private func signer(forStoredIdentity identity: String) async throws -> KeyPairSigner {
        guard let keyStore else {
            throw NostrError.configurationError(message: "A key store is required to sign with a stored identity")
        }
        return KeyPairSigner(try await keyStore.retrieve(identity: identity))
    }

    /// Has `template` signed and publishes it.
    ///
    /// A signer in another app is another program. What it returns is
    /// published only if it is the template that went out, signed by
    /// `author`, with a signature that verifies.
    private func publish(
        _ template: UnsignedEvent,
        signer: any NostrSigner,
        as author: PublicKey
    ) async throws -> NostrEvent {
        let event = try await signer.signChecked(template, as: author)
        try await relayPool.publish(event: event)
        return event
    }

    // MARK: - Building Events

    /// A reply to `parent` by `author`: a text note laid out as NIP-10 has
    /// it, ready for a signer.
    static func replyTemplate(
        to parent: NostrEvent,
        content: String,
        rootId: EventID? = nil,
        mentions: [PublicKey] = [],
        relayHint: String? = nil,
        author: PublicKey
    ) -> UnsignedEvent {
        var tags = NostrEvent.replyTags(to: parent, rootId: rootId, relayHint: relayHint, author: author)

        // Add additional mentions
        for mention in mentions where mention != author {
            if !tags.contains(where: { $0.count >= 2 && $0[0] == "p" && $0[1] == mention }) {
                tags.append(["p", mention])
            }
        }

        return UnsignedEvent(kind: EventKind.textNote.rawValue, content: content, tags: tags)
    }

    /// A repost of `original` (NIP-18): kind 6 for a text note, and the
    /// generic kind 16, which says what kind it reposts, for anything else.
    static func repostTemplate(
        of original: NostrEvent,
        relayHint: String? = nil
    ) throws -> UnsignedEvent {
        let isTextNote = original.kind == EventKind.textNote.rawValue
        let relay = relayHint ?? ""

        var tags = [["e", original.id, relay], ["p", original.pubkey]]
        if !isTextNote {
            tags.append(["k", String(original.kind)])
        }
        // An addressable event is also named by its coordinate, which goes
        // on naming it after it is edited.
        if Validation.eventKindRange(original.kind) == .parameterizedReplaceable,
           let identifier = original.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] {
            tags.append(["a", "\(original.kind):\(original.pubkey):\(identifier)", relay])
        }

        // The reposted event travels along, unless its author marked it as
        // one that only they may publish (NIP-70).
        let isProtected = original.tags.contains { $0.first == "-" }

        return UnsignedEvent(
            kind: isTextNote ? 6 : 16,
            content: isProtected ? "" : try original.jsonString(),
            tags: tags
        )
    }

    /// A quote of `original` by `author` (NIP-18): a text note carrying the
    /// comment and a link to the quoted event, which a `q` tag names.
    ///
    /// The tag is what keeps the note from being taken for a reply: an `e`
    /// tag is how replies name what they answer.
    static func quoteTemplate(
        of original: NostrEvent,
        comment: String,
        relayHint: String? = nil,
        author: PublicKey
    ) throws -> UnsignedEvent {
        let pointer = try Bech32Entity.nevent(NEvent(
            eventId: original.id,
            relays: relayHint.map { [$0] },
            author: original.pubkey,
            kind: original.kind
        )).encoded

        var tags = [["q", original.id, relayHint ?? "", original.pubkey]]
        if original.pubkey != author {
            tags.append(["p", original.pubkey])
        }

        return UnsignedEvent(
            kind: EventKind.textNote.rawValue,
            content: comment.isEmpty ? "nostr:\(pointer)" : "\(comment)\n\nnostr:\(pointer)",
            tags: tags
        )
    }

    /// A reaction to `target` (NIP-25).
    static func reactionTemplate(
        to target: NostrEvent,
        reaction: String,
        relayHint: String? = nil
    ) -> UnsignedEvent {
        UnsignedEvent(
            kind: 7,
            content: reaction,
            tags: [
                ["e", target.id, relayHint ?? "", target.pubkey],
                ["p", target.pubkey],
                ["k", String(target.kind)]
            ]
        )
    }

    /// An article (NIP-23), or a draft of one.
    ///
    /// A draft is its own kind of event. Published as an article it would
    /// be one, in every client, whatever tag it carried to say otherwise.
    static func articleTemplate(
        title: String,
        content: String,
        summary: String? = nil,
        image: String? = nil,
        tags: [String] = [],
        isDraft: Bool = false,
        identifier: String,
        publishedAt: Date = Date()
    ) -> UnsignedEvent {
        // Add d-tag (identifier) for replaceability
        var eventTags = [["d", identifier], ["title", title]]

        // Add metadata tags
        if let summary {
            eventTags.append(["summary", summary])
        }
        if let image {
            eventTags.append(["image", image])
        }

        // Add content tags
        eventTags.append(contentsOf: tags.map { ["t", $0.lowercased()] })

        // Add published timestamp. A draft has not been published.
        if !isDraft {
            eventTags.append(["published_at", String(Int(publishedAt.timeIntervalSince1970))])
        }

        return UnsignedEvent(
            kind: isDraft ? Article.draftKind : Article.articleKind,
            content: content,
            tags: eventTags
        )
    }

    // MARK: - Building Threads
    
    /// Arranges the events that refer to `rootEvent` into the thread they
    /// form.
    static func buildThread(
        rootEvent: NostrEvent,
        allEvents: [NostrEvent],
        maxDepth: Int
    ) -> Thread {
        var childrenMap: [EventID: [NostrEvent]] = [:]
        var mentions: [NostrEvent] = []
        
        // Sort each event under the one it replies to. What refers to the
        // thread without replying to anything only mentions it.
        for event in allEvents where event.id != rootEvent.id {
            if let parentId = event.replyToEventId {
                childrenMap[parentId, default: []].append(event)
            } else {
                mentions.append(event)
            }
        }
        
        // Build thread structure recursively
        func buildReplies(to eventId: EventID, depth: Int) -> [Thread.ThreadReply] {
            guard depth < maxDepth else { return [] }
            
            return (childrenMap[eventId] ?? [])
                .sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
                .map { child in
                    Thread.ThreadReply(
                        event: child,
                        depth: depth,
                        // The event this one replies to: for the first
                        // level of replies, the root.
                        parentId: eventId,
                        rootId: rootEvent.id,
                        replies: buildReplies(to: child.id, depth: depth + 1)
                    )
                }
        }
        
        return Thread(
            rootEvent: rootEvent,
            replies: buildReplies(to: rootEvent.id, depth: 1),
            mentions: mentions
        )
    }
}

// MARK: - Content Formatting Extensions

extension ContentManager {
    
    /// Parses mentions from content (NIP-27)
    /// - Parameter content: The content to parse
    /// - Returns: Array of mention positions and pubkeys
    public func parseMentions(
        in content: String
    ) -> [(range: Range<String.Index>, pubkey: PublicKey)] {
        // `nostr:npub1…` and `nostr:nprofile1…` both name a person. One that
        // does not decode names no one, and is left out.
        NostrTextProcessor.findReferences(in: content).compactMap { reference, range in
            guard case .profile(let pubkey, _) = reference.type else { return nil }
            return (range, pubkey)
        }
    }
    
    /// Formats content with proper mention links
    /// - Parameters:
    ///   - content: Raw content
    ///   - mentions: Mention tags from the event
    /// - Returns: Formatted content
    public func formatContent(
        _ content: String,
        mentions: [[String]]
    ) -> String {
        var formatted = content
        
        // Replace #[index] mentions with proper format
        let pattern = #"#\[(\d+)\]"#
        
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return formatted
        }
        
        let nsString = formatted as NSString
        let matches = regex.matches(
            in: formatted,
            range: NSRange(location: 0, length: nsString.length)
        )
        
        // Process matches in reverse order to maintain indices
        for match in matches.reversed() {
            if let indexRange = Range(match.range(at: 1), in: formatted),
               let index = Int(formatted[indexRange]),
               index < mentions.count,
               mentions[index].count >= 2,
               mentions[index][0] == "p" {
                
                let pubkey = mentions[index][1]
                let replacement = "@\(String(pubkey.prefix(8)))..."
                
                if let range = Range(match.range, in: formatted) {
                    formatted.replaceSubrange(range, with: replacement)
                }
            }
        }
        
        return formatted
    }
}