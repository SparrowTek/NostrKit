import Foundation
import CoreNostr

/// Manages social features in NOSTR including zaps, communities, and notifications.
///
/// SocialManager provides social interaction features including:
/// - Lightning Zaps (NIP-57)
/// - Moderated communities (NIP-72)
/// - Notifications: mentions, replies, reactions, reposts, zaps and follows
/// - User status updates (NIP-38)
///
/// Everything that signs comes in two forms. One takes a ``NostrSigner``,
/// and works the same whether the key is held by the app
/// (``KeyPairSigner``) or by a signer somewhere else (NIP-46). The other
/// takes the name of an identity in the manager's ``SecureKeyStore``.
///
/// ## Example
/// ```swift
/// let socialManager = SocialManager(
///     relayPool: relayPool,
///     profileManager: profileManager,
///     eventCache: eventCache
/// )
///
/// // Zap: have the request signed, ask for the invoice it is paid with,
/// // and hand the invoice to a wallet
/// let request = try await socialManager.createZapRequest(
///     to: recipientPubkey,
///     amount: 21_000, // millisats
///     comment: "Great post!",
///     signer: signer
/// )
/// let invoice = try await socialManager.fetchZapInvoice(for: request)
/// try await wallet.payInvoice(invoice.string)
///
/// // Join a community
/// try await socialManager.joinCommunity("34550:\(owner):swift", signer: signer)
///
/// // Check notifications
/// let notifications = try await socialManager.fetchNotifications(
///     pubkey: try await signer.publicKey(),
///     since: lastChecked
/// )
/// ```
public actor SocialManager {

    // MARK: - Types

    /// A zap request (NIP-57): signed, and ready to be sent to the
    /// recipient's Lightning service with ``fetchZapInvoice(for:)``.
    ///
    /// A zap request is never published to relays. It travels to the
    /// Lightning service, which publishes a receipt carrying it once the
    /// invoice is paid.
    public struct ZapRequest: Sendable {
        public let id: EventID
        public let recipient: PublicKey
        public let amount: Int64 // millisatoshis
        public let comment: String?

        /// The relays the request asks the receipt to be published on.
        public let relays: [String]

        /// The signed request (kind 9734).
        public let event: NostrEvent

        /// The recipient's LNURL in its bech32 form (`lnurl1…`), as the
        /// request's `lnurl` tag names it.
        public let lnurl: String

        /// The recipient's Lightning service as it described itself when the
        /// request was made: where the invoice is asked for, and the key the
        /// receipt will be signed with.
        public let service: LNURLPayInfo

        public init(
            id: EventID,
            recipient: PublicKey,
            amount: Int64,
            comment: String? = nil,
            relays: [String],
            event: NostrEvent,
            lnurl: String,
            service: LNURLPayInfo
        ) {
            self.id = id
            self.recipient = recipient
            self.amount = amount
            self.comment = comment
            self.relays = relays
            self.event = event
            self.lnurl = lnurl
            self.service = service
        }
    }

    /// Why a payment cannot be made as a zap.
    public enum ZapError: Error, LocalizedError, Sendable, Equatable {
        /// The recipient's profile names no Lightning address (`lud16`) and
        /// no LNURL (`lud06`) that can be used.
        case noLightningAddress

        /// The recipient's Lightning service does not issue zap receipts. A
        /// payment through it would arrive, and would not be a zap.
        case zapsNotSupported

        public var errorDescription: String? {
            switch self {
            case .noLightningAddress:
                "This account has no Lightning address to zap."
            case .zapsNotSupported:
                "This account's Lightning service does not support zaps."
            }
        }
    }

    /// A moderated community (NIP-72)
    public struct Community: Sendable {
        /// The community's address: `34550:<author>:<identifier>`.
        ///
        /// The address is what tells one community from another — anyone can
        /// define a community under an identifier that is already in use —
        /// and what posts, approvals and lists of communities name a
        /// community by.
        public let id: String

        /// Who defined the community, and says who moderates it.
        public let author: PublicKey

        /// The definition's `d` tag.
        public let identifier: String

        /// The community's name; its identifier if the definition gives no
        /// other.
        public let name: String
        public let description: String?
        public let picture: String?

        /// The moderators the definition names. Their approvals (kind 4550)
        /// are what make a post part of the community. The author is among
        /// them only if the definition says so.
        public let moderators: Set<PublicKey>

        /// The relays the definition names, in its order.
        public let relays: [Relay]

        /// When this version of the definition was published.
        public let createdAt: Date

        /// A relay a community definition names, and what for.
        public struct Relay: Sendable, Hashable {
            public let url: String

            /// What the definition says the relay is for — `author`,
            /// `requests` or `approvals` — or `nil` if it says nothing, in
            /// which case the relay is for both posts and approvals.
            public let purpose: String?

            public init(url: String, purpose: String? = nil) {
                self.url = url
                self.purpose = purpose
            }
        }

        /// The relay the community asks for posts to be sent to: the one its
        /// definition marks `requests`, or else one it names without saying
        /// what for.
        public var relay: String? {
            (relays.first { $0.purpose == "requests" } ?? relays.first { $0.purpose == nil })?.url
        }

        public init(
            author: PublicKey,
            identifier: String,
            name: String? = nil,
            description: String? = nil,
            picture: String? = nil,
            moderators: Set<PublicKey> = [],
            relays: [Relay] = [],
            createdAt: Date = Date()
        ) {
            self.id = Self.address(author: author, identifier: identifier)
            self.author = author.lowercased()
            self.identifier = identifier
            self.name = name ?? identifier
            self.description = description
            self.picture = picture
            self.moderators = moderators
            self.relays = relays
            self.createdAt = createdAt
        }

        /// Creates a community from a community definition event
        ///
        /// The event is read as it is: whether its signature holds is for
        /// whoever fetched it to have checked.
        public init?(from event: NostrEvent) {
            guard event.kind == Self.kind, let identifier = event.identifier else { return nil }

            func value(of name: String) -> String? {
                event.tags.first { $0.count >= 2 && $0[0] == name && !$0[1].isEmpty }?[1]
            }

            self.init(
                author: event.pubkey,
                identifier: identifier,
                name: value(of: "name"),
                description: value(of: "description"),
                picture: value(of: "image"),
                // ["p", <pubkey>, <relay, or nothing>, "moderator"]. Some
                // clients leave the relay out altogether.
                moderators: Set(event.tags.compactMap { tag in
                    guard tag.count >= 3, tag[0] == "p", tag.dropFirst(2).contains("moderator"),
                          Validation.isValidPublicKey(tag[1]) else {
                        return nil
                    }
                    return tag[1].lowercased()
                }),
                relays: event.tags.compactMap { tag in
                    guard tag.count >= 2, tag[0] == "relay", Validation.isValidRelayURL(tag[1]) else { return nil }
                    return Relay(url: tag[1], purpose: tag.count > 2 && !tag[2].isEmpty ? tag[2] : nil)
                },
                createdAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt))
            )
        }

        /// The kind of a community definition.
        static let kind = 34550

        /// The address of the community `author` defined as `identifier`.
        static func address(author: PublicKey, identifier: String) -> String {
            "\(kind):\(author.lowercased()):\(identifier)"
        }

        /// Takes a community's address apart.
        ///
        /// - Throws: `NostrError.validationError` for anything that is not
        ///   `34550:<public key>:<identifier>` — the bare identifier of a
        ///   community included: it does not say whose community is meant.
        static func parts(ofAddress address: String) throws -> (author: PublicKey, identifier: String) {
            let parts = address.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == String(kind), Validation.isValidPublicKey(String(parts[1])) else {
                throw NostrError.validationError(
                    field: "community",
                    reason: "A community is named by its address: \(kind):<author>:<identifier>"
                )
            }
            return (parts[1].lowercased(), String(parts[2]))
        }
    }

    /// Notification types
    public enum NotificationType: String, CaseIterable, Sendable {
        case mention = "mention"
        case reply = "reply"
        case reaction = "reaction"
        case repost = "repost"
        case zap = "zap"
        case follow = "follow"
        case unfollow = "unfollow"
        case dm = "dm"
    }

    /// Notification
    public struct Notification: Sendable {
        public let id: String
        public let type: NotificationType
        public let event: NostrEvent
        public let relatedEvent: NostrEvent?
        public let actor: PublicKey
        public let createdAt: Date
        public let isRead: Bool

        public init(
            id: String,
            type: NotificationType,
            event: NostrEvent,
            relatedEvent: NostrEvent? = nil,
            actor: PublicKey,
            createdAt: Date,
            isRead: Bool = false
        ) {
            self.id = id
            self.type = type
            self.event = event
            self.relatedEvent = relatedEvent
            self.actor = actor
            self.createdAt = createdAt
            self.isRead = isRead
        }
    }

    /// User status (NIP-38)
    public struct UserStatus: Sendable {
        public let pubkey: PublicKey
        public let status: StatusType
        public let content: String?
        public let linkUrl: String?
        public let expiresAt: Date?
        public let createdAt: Date

        /// The kind of a status: the `d` tag of its event.
        ///
        /// NIP-38 defines `general` and `music` and leaves every other name
        /// free. The rest of these are this library's own; a status of a
        /// type that is not listed here is not read.
        public enum StatusType: String, CaseIterable, Sendable {
            case general = "general"
            case music = "music"
            case video = "video"
            case gaming = "gaming"
            case working = "working"
            case traveling = "traveling"
            case eating = "eating"
            case custom = "custom"
        }

        public init(
            pubkey: PublicKey,
            status: StatusType,
            content: String? = nil,
            linkUrl: String? = nil,
            expiresAt: Date? = nil,
            createdAt: Date = Date()
        ) {
            self.pubkey = pubkey
            self.status = status
            self.content = content
            self.linkUrl = linkUrl
            self.expiresAt = expiresAt
            self.createdAt = createdAt
        }

        /// Whether the status has run out: a song that has finished, a
        /// meeting that is over.
        public func isExpired(at date: Date = Date()) -> Bool {
            expiresAt.map { $0 <= date } ?? false
        }

        /// The kind of a status event.
        static let kind = 30315
    }

    // MARK: - Properties

    private let relayPool: RelayPool
    private let profileManager: ProfileManager
    private let eventCache: EventCache
    private let keyStore: SecureKeyStore?
    private let lnurlTransport: any LNURLTransport

    /// What Lightning services said about themselves, by the address they
    /// were asked at. A service changes its limits now and then, and its
    /// key hardly ever.
    private var serviceCache = ExpiringCache<URL, LNURLPayInfo>(lifetime: .seconds(600), capacity: 500)

    /// The zaps of what was asked about. They keep arriving, so not for
    /// long.
    private var zapCache = ExpiringCache<ZapQuery, [Zap]>(lifetime: .seconds(60), capacity: 500)

    private var communityCache = ExpiringCache<String, Community>(lifetime: .seconds(600), capacity: 200)

    private var statusCache = ExpiringCache<PublicKey, [UserStatus.StatusType: UserStatus]>(
        lifetime: .seconds(120),
        capacity: 1_000
    )

    /// The statuses this manager published, which a relay may not serve yet
    /// when it is next asked.
    private var publishedStatuses = ExpiringCache<StatusKey, NostrEvent>(lifetime: .seconds(3_600), capacity: 100)

    /// The notifications that were marked as read. Kept in memory, and so
    /// for as long as the manager lives.
    private var readNotifications = ExpiringCache<String, Bool>(lifetime: .seconds(30 * 86_400), capacity: 10_000)

    private struct ZapQuery: Hashable, Sendable {
        let eventID: EventID?
        let recipient: PublicKey?
    }

    private struct StatusKey: Hashable, Sendable {
        let author: PublicKey
        let type: UserStatus.StatusType
    }

    // MARK: - Initialization

    /// Creates a social manager.
    ///
    /// - Parameters:
    ///   - relayPool: The relays to read from and publish to
    ///   - profileManager: Where profiles are looked up — a zap goes to the
    ///     Lightning address in the recipient's profile — and who keeps the
    ///     list of communities an account has joined
    ///   - eventCache: The app's event cache
    ///   - keyStore: Where the keys of the identities named in the `using:`
    ///     variants of the signing methods are kept. Not needed by an app
    ///     that signs with a ``NostrSigner``.
    ///   - lnurlTransport: How Lightning services are asked
    public init(
        relayPool: RelayPool,
        profileManager: ProfileManager,
        eventCache: EventCache,
        keyStore: SecureKeyStore? = nil,
        lnurlTransport: any LNURLTransport = URLSessionLNURLTransport()
    ) {
        self.relayPool = relayPool
        self.profileManager = profileManager
        self.eventCache = eventCache
        self.keyStore = keyStore
        self.lnurlTransport = lnurlTransport
    }

    // MARK: - Lightning Zaps (NIP-57)

    /// Creates a zap request
    ///
    /// The recipient's Lightning service is asked about itself first: a
    /// request is only made if the service issues zap receipts and takes the
    /// amount. The request is signed and returned, not published; send it to
    /// the service with ``fetchZapInvoice(for:)`` to get the invoice that
    /// pays it.
    ///
    /// To zap an event that is at hand, ``createZapRequest(for:to:amount:comment:signer:)``
    /// names it more fully.
    ///
    /// - Parameters:
    ///   - recipient: The recipient's public key
    ///   - amount: Amount in millisatoshis
    ///   - comment: Optional comment
    ///   - eventId: Optional event to zap
    ///   - signer: Who signs the request
    /// - Returns: The zap request
    /// - Throws: ``ZapError`` if the recipient cannot be zapped; `LNURLError`
    ///   if the Lightning service refuses, answers with something else than
    ///   LNURL-pay describes, or does not take the amount;
    ///   `NostrError.validationError` if the pool is connected to no relay
    ///   a receipt could be sent to; ``SignerError`` if the signer returns
    ///   something other than the request it was asked to sign; whatever
    ///   the signer throws.
    public func createZapRequest(
        to recipient: PublicKey,
        amount: Int64,
        comment: String? = nil,
        eventId: EventID? = nil,
        signer: any NostrSigner
    ) async throws -> ZapRequest {
        try await zapRequest(
            to: recipient,
            amount: amount,
            comment: comment,
            eventID: eventId,
            coordinate: nil,
            eventKind: nil,
            signer: signer
        )
    }

    /// Creates a zap request with an identity in the key store. The same as
    /// ``createZapRequest(to:amount:comment:eventId:signer:)``, signed with
    /// the identity's key.
    ///
    /// - Parameters:
    ///   - recipient: The recipient's public key
    ///   - amount: Amount in millisatoshis
    ///   - comment: Optional comment
    ///   - eventId: Optional event to zap
    ///   - identity: Identity to use for signing
    /// - Returns: The zap request
    public func createZapRequest(
        to recipient: PublicKey,
        amount: Int64,
        comment: String? = nil,
        eventId: EventID? = nil,
        using identity: String
    ) async throws -> ZapRequest {
        try await createZapRequest(
            to: recipient,
            amount: amount,
            comment: comment,
            eventId: eventId,
            signer: try await signer(forStoredIdentity: identity)
        )
    }

    /// Creates a zap request for an event
    ///
    /// The request names the event, its kind and — for an addressable event
    /// such as an article — its address, which goes on naming it after it is
    /// edited.
    ///
    /// - Parameters:
    ///   - event: The event to zap
    ///   - recipient: Who is paid. Left out, the event's author. An event
    ///     can name its own receivers (`NostrEvent.zapSplits`); each of
    ///     them is zapped with a request of their own.
    ///   - amount: Amount in millisatoshis
    ///   - comment: Optional comment
    ///   - signer: Who signs the request
    /// - Returns: The zap request
    /// - Throws: As ``createZapRequest(to:amount:comment:eventId:signer:)``
    public func createZapRequest(
        for event: NostrEvent,
        to recipient: PublicKey? = nil,
        amount: Int64,
        comment: String? = nil,
        signer: any NostrSigner
    ) async throws -> ZapRequest {
        try await zapRequest(
            to: recipient ?? event.pubkey,
            amount: amount,
            comment: comment,
            eventID: event.id,
            coordinate: event.isAddressable ? event.coordinate : nil,
            eventKind: event.kind,
            signer: signer
        )
    }

    /// Creates a zap request for an event with an identity in the key store.
    /// The same as ``createZapRequest(for:to:amount:comment:signer:)``,
    /// signed with the identity's key.
    ///
    /// - Parameters:
    ///   - event: The event to zap
    ///   - recipient: Who is paid. Left out, the event's author.
    ///   - amount: Amount in millisatoshis
    ///   - comment: Optional comment
    ///   - identity: Identity to use for signing
    /// - Returns: The zap request
    public func createZapRequest(
        for event: NostrEvent,
        to recipient: PublicKey? = nil,
        amount: Int64,
        comment: String? = nil,
        using identity: String
    ) async throws -> ZapRequest {
        try await createZapRequest(
            for: event,
            to: recipient,
            amount: amount,
            comment: comment,
            signer: try await signer(forStoredIdentity: identity)
        )
    }

    /// Asks the recipient's Lightning service for the invoice that pays a
    /// zap request.
    ///
    /// The invoice is returned only if it is for the amount of the request:
    /// a service — or anything between it and the app — could answer with an
    /// invoice for more. Paying it is a wallet's part, for instance
    /// ``WalletConnectManager/payInvoice(_:amount:metadata:)`` with the
    /// invoice's `string`. The service publishes the receipt once it has
    /// been paid.
    ///
    /// - Parameter request: A request from one of the `createZapRequest`
    ///   methods
    /// - Returns: The invoice to pay
    /// - Throws: `LNURLError` if the service refuses, answers with something
    ///   that is not an invoice, or with an invoice for another amount;
    ///   what the transport throws if the service cannot be asked.
    public func fetchZapInvoice(for request: ZapRequest) async throws -> Bolt11Invoice {
        let address = try request.service.invoiceRequestURL(
            amountMillisats: request.amount,
            zapRequest: request.event,
            lnurl: request.lnurl
        )
        let answer = try await lnurlTransport.data(from: address)
        return try LNURLPayInvoice.decode(from: answer, expectingMillisats: request.amount).invoice
    }

    /// Fetches the zaps an event or a user received
    ///
    /// A zap receipt is a claim by whoever published it, and anyone can
    /// publish one. A zap is returned only if its receipt holds up as NIP-57
    /// has it (Appendix F): it was issued by the recipient's own Lightning
    /// service — which is asked which key it signs receipts with — for a
    /// signed zap request, and with an invoice made for that request and for
    /// the amount it asks. The amount of a zap is the amount of its invoice.
    ///
    /// For an event, the recipients that count are its author and the
    /// receivers the event names itself (`NostrEvent.zapSplits`).
    ///
    /// - Parameters:
    ///   - eventId: Optional event ID to get zaps for
    ///   - pubkey: Optional pubkey to get zaps for. With an event as well,
    ///     only what this account received for the event.
    ///   - since: Optional start date
    /// - Returns: The zaps, newest first
    /// - Throws: `NostrError.validationError` if neither an event nor an
    ///   account is named; `NostrError.notFound` if the event cannot be
    ///   found; what the transport throws if a recipient's Lightning service
    ///   cannot be asked — without its key a receipt cannot be told from a
    ///   forgery.
    public func fetchZaps(
        for eventId: EventID? = nil,
        pubkey: PublicKey? = nil,
        since: Date? = nil
    ) async throws -> [Zap] {
        let eventId = eventId?.lowercased()
        let pubkey = pubkey?.lowercased()

        // Check cache
        let query = ZapQuery(eventID: eventId, recipient: pubkey)
        if since == nil, let cached = zapCache[query] {
            return cached
        }

        // Who a receipt can say was paid. Receipts are looked into only for
        // these: anyone can publish a receipt that names anyone.
        var recipients: Set<PublicKey>
        if let eventId {
            guard let event = try await fetchEvent(eventId) else {
                throw NostrError.notFound(resource: "Event \(eventId)")
            }
            recipients = Set(([event.pubkey] + event.zapSplits.map(\.pubkey)).map { $0.lowercased() })
            if let pubkey {
                recipients.formIntersection([pubkey])
            }
        } else if let pubkey {
            recipients = [pubkey]
        } else {
            throw NostrError.validationError(
                field: "zaps",
                reason: "Name the event or the account whose zaps are wanted"
            )
        }
        guard !recipients.isEmpty else { return [] }

        // Subscribe to get zap receipts
        let receipts = try await relayPool.fetchEvents(
            matching: [Filter.zapReceipts(for: eventId, recipient: pubkey, since: since)],
            timeout: 5.0
        )

        let zaps = try await validZaps(in: receipts, to: recipients, for: eventId)

        if since == nil {
            zapCache.store(zaps, for: query)
        }
        return zaps
    }

    /// Gets total zap amount for an event or user
    ///
    /// Only zaps that hold up are counted; see ``fetchZaps(for:pubkey:since:)``.
    ///
    /// - Parameters:
    ///   - eventId: Optional event ID
    ///   - pubkey: Optional pubkey
    /// - Returns: Total amount in millisatoshis
    public func getTotalZapAmount(
        for eventId: EventID? = nil,
        pubkey: PublicKey? = nil
    ) async throws -> Int64 {
        let zaps = try await fetchZaps(for: eventId, pubkey: pubkey)
        return Self.total(of: zaps.map(\.amountMillisats))
    }

    /// Adds up amounts read from zap receipts.
    ///
    /// One that is not above zero is not counted, and a total too large for
    /// an `Int64` stops at the largest one instead of trapping.
    static func total(of amounts: some Sequence<Int64>) -> Int64 {
        amounts.reduce(0) { total, amount in
            guard amount > 0 else { return total }
            let (sum, overflowed) = total.addingReportingOverflow(amount)
            return overflowed ? .max : sum
        }
    }

    // MARK: - Communities (NIP-72)

    /// Fetches a community
    ///
    /// - Parameters:
    ///   - communityId: The community's address,
    ///     `34550:<author>:<identifier>` (``Community/id``)
    ///   - forceRefresh: Whether to bypass cache
    /// - Returns: The community, as its author last defined it
    /// - Throws: `NostrError.validationError` if `communityId` is not a
    ///   community's address; `NostrError.notFound` if no relay has the
    ///   definition.
    public func fetchCommunity(
        _ communityId: String,
        forceRefresh: Bool = false
    ) async throws -> Community {
        let (author, identifier) = try Community.parts(ofAddress: communityId)
        let address = Community.address(author: author, identifier: identifier)

        // Check cache
        if !forceRefresh, let cached = communityCache[address] {
            return cached
        }

        // Subscribe to get community
        let events = try await relayPool.fetchEvents(
            matching: [Filter(authors: [author], kinds: [Community.kind], tags: ["d": [identifier]])],
            timeout: 5.0
        )

        // A relay answers with what it likes. The community is its author's
        // definition under this identifier, and of several versions the
        // newest.
        let definition = events
            .filter { $0.kind == Community.kind && $0.pubkey == author && $0.identifier == identifier }
            .newestVersion

        guard let definition, let community = Community(from: definition) else {
            throw NostrError.notFound(resource: "Community \(address)")
        }

        // Cache result
        communityCache.store(community, for: address)

        return community
    }

    /// Fetches the communities an account has joined: the addresses on its
    /// list of communities (NIP-51, kind 10004).
    ///
    /// - Parameter pubkey: The account's public key
    /// - Returns: The communities' addresses, in the order of the list
    public func fetchJoinedCommunities(pubkey: PublicKey) async throws -> [String] {
        let lists = try await profileManager.fetchUserLists(pubkey: pubkey, types: [.communities])
        return lists[.communities]?.items.compactMap { item in
            if case .community(let id, _) = item { id } else { nil }
        } ?? []
    }

    /// Joins a community
    ///
    /// Joining a community is following it: its address goes on the
    /// account's list of communities (NIP-51, kind 10004). The list is read
    /// from the relays first and the community added to it; nothing is
    /// published if it is on the list already.
    ///
    /// The community is looked up first. An address nobody defined a
    /// community at is not joined, and the definition says on which relay
    /// the community is found.
    ///
    /// - Parameters:
    ///   - communityId: The community's address,
    ///     `34550:<author>:<identifier>`
    ///   - signer: Who signs the list
    /// - Throws: As ``fetchCommunity(_:forceRefresh:)`` and
    ///   ``ProfileManager/add(_:to:privately:signer:)``
    public func joinCommunity(
        _ communityId: String,
        signer: any NostrSigner
    ) async throws {
        let community = try await fetchCommunity(communityId)
        try await profileManager.add(
            .community(id: community.id, relay: community.relay),
            to: .communities,
            signer: signer
        )
    }

    /// Joins a community with an identity in the key store. The same as
    /// ``joinCommunity(_:signer:)``, signed with the identity's key.
    ///
    /// - Parameters:
    ///   - communityId: The community's address
    ///   - identity: Identity to use
    public func joinCommunity(
        _ communityId: String,
        using identity: String
    ) async throws {
        try await joinCommunity(communityId, signer: try await signer(forStoredIdentity: identity))
    }

    /// Leaves a community: takes its address off the account's list of
    /// communities. Nothing is published if it is not on the list.
    ///
    /// - Parameters:
    ///   - communityId: The community's address,
    ///     `34550:<author>:<identifier>`
    ///   - signer: Who signs the list
    /// - Throws: `NostrError.validationError` if `communityId` is not a
    ///   community's address; as ``ProfileManager/remove(_:from:signer:)``
    public func leaveCommunity(
        _ communityId: String,
        signer: any NostrSigner
    ) async throws {
        let (author, identifier) = try Community.parts(ofAddress: communityId)
        try await profileManager.remove(
            .community(id: Community.address(author: author, identifier: identifier), relay: nil),
            from: .communities,
            signer: signer
        )
    }

    /// Leaves a community with an identity in the key store. The same as
    /// ``leaveCommunity(_:signer:)``, signed with the identity's key.
    ///
    /// - Parameters:
    ///   - communityId: The community's address
    ///   - identity: Identity to use
    public func leaveCommunity(
        _ communityId: String,
        using identity: String
    ) async throws {
        try await leaveCommunity(communityId, signer: try await signer(forStoredIdentity: identity))
    }

    /// Posts to a community
    ///
    /// A post is a comment (NIP-22, kind 1111) on the community's
    /// definition, and an answer to a post is a comment on that post in the
    /// same community. Moderators decide what is shown as part of the
    /// community by approving it; a post is a request until then.
    ///
    /// The post is published to the relays of the pool. A community can ask
    /// for posts to be sent to a relay of its own (``Community/relay``);
    /// they reach it if it is one of the pool's.
    ///
    /// - Parameters:
    ///   - content: Post content
    ///   - communityId: The community's address,
    ///     `34550:<author>:<identifier>`
    ///   - parent: The post or the answer in this community that is being
    ///     answered; left out, the post starts a conversation of its own
    ///   - signer: Who signs the post
    /// - Returns: The post event
    /// - Throws: As ``fetchCommunity(_:forceRefresh:)``;
    ///   `NostrError.validationError` if `parent` is not a post in this
    ///   community; ``SignerError`` if the signer returns something other
    ///   than the post it was asked to sign; whatever the signer throws.
    ///   Nothing is published in any of these cases.
    @discardableResult
    public func postToCommunity(
        content: String,
        communityId: String,
        replyingTo parent: NostrEvent? = nil,
        signer: any NostrSigner
    ) async throws -> NostrEvent {
        let author = try await signer.publicKey()

        // Fetch community to get relay hint
        let community = try await fetchCommunity(communityId)

        let template = try Self.communityPostTemplate(content: content, community: community, replyingTo: parent)
        let event = try await signer.signChecked(template, as: author)

        // Publish to relays
        try await relayPool.publish(event: event)

        return event
    }

    /// Posts to a community with an identity in the key store. The same as
    /// ``postToCommunity(content:communityId:replyingTo:signer:)``, signed
    /// with the identity's key.
    ///
    /// - Parameters:
    ///   - content: Post content
    ///   - communityId: The community's address
    ///   - parent: The post that is being answered, if one is
    ///   - identity: Identity to use
    /// - Returns: The post event
    @discardableResult
    public func postToCommunity(
        content: String,
        communityId: String,
        replyingTo parent: NostrEvent? = nil,
        using identity: String
    ) async throws -> NostrEvent {
        try await postToCommunity(
            content: content,
            communityId: communityId,
            replyingTo: parent,
            signer: try await signer(forStoredIdentity: identity)
        )
    }

    // MARK: - Notifications

    /// Fetches notifications for a user
    ///
    /// What an account is notified of is what others did that names it:
    /// notes that mention it and replies in conversations it is part of,
    /// reactions to and reposts of what it wrote, zaps it received, and
    /// contact lists it is on.
    ///
    /// - A zap is listed only if its receipt holds up (see
    ///   ``fetchZaps(for:pubkey:since:)``). When the account's Lightning
    ///   service cannot be asked which key it signs receipts with, zaps are
    ///   left out.
    /// - A follow is listed once for each follower, as of the newest contact
    ///   list of theirs that was found. A contact list does not say when a
    ///   name was put on it: with `since`, these are the followers who
    ///   changed their list since then, not the ones who are new.
    /// - ``NotificationType/unfollow`` and ``NotificationType/dm`` are never
    ///   reported, and ``Notification/relatedEvent`` is not filled in.
    ///
    /// Which notifications were read is remembered by this manager, for as
    /// long as it lives (``markNotificationsAsRead(_:)``).
    ///
    /// - Parameters:
    ///   - pubkey: The account to get notifications for
    ///   - types: Notification types to fetch (nil for all)
    ///   - since: Start date
    ///   - unreadOnly: Whether to fetch only unread
    ///   - limit: The most events of each kind to ask the relays for
    /// - Returns: Array of notifications, newest first
    public func fetchNotifications(
        pubkey: PublicKey,
        types: [NotificationType]? = nil,
        since: Date? = nil,
        unreadOnly: Bool = false,
        limit: Int = 100
    ) async throws -> [Notification] {
        let pubkey = pubkey.lowercased()
        let wanted = Set(types ?? NotificationType.allCases)

        // What to ask for. Each kind is its own request: a relay that cuts
        // the answer short would otherwise let one kind crowd out the rest.
        var kinds: [[Int]] = []
        if wanted.contains(.mention) || wanted.contains(.reply) {
            kinds.append([EventKind.textNote.rawValue])
        }
        if wanted.contains(.reaction) {
            kinds.append([EventKind.reaction.rawValue])
        }
        if wanted.contains(.repost) {
            kinds.append(Self.repostKinds)
        }
        if wanted.contains(.zap) {
            kinds.append([EventKind.zapReceipt.rawValue])
        }
        if wanted.contains(.follow) {
            kinds.append([EventKind.followList.rawValue])
        }
        guard !kinds.isEmpty else { return [] }

        // Subscribe to get all notification events
        let events = try await relayPool.fetchEvents(
            matching: kinds.map { Filter(kinds: $0, since: since, limit: max(1, limit), p: [pubkey]) },
            timeout: 5.0
        )

        // Parse notifications
        var notifications = events.compactMap { Self.notification(from: $0, for: pubkey) }

        // A zap is what its receipt proves, and who sent it is in the
        // request the receipt carries.
        let receipts = events.filter { $0.kind == EventKind.zapReceipt.rawValue }
        if !receipts.isEmpty, let zaps = try? await validZaps(in: receipts, to: [pubkey], for: nil) {
            let receiptsByID = Dictionary(receipts.map { ($0.id, $0) }) { first, _ in first }
            notifications += zaps.compactMap { zap in
                guard zap.senderPubkey != pubkey, let receipt = receiptsByID[zap.id] else { return nil }
                return Notification(
                    id: Self.notificationID(of: receipt, for: pubkey),
                    type: .zap,
                    event: receipt,
                    actor: zap.senderPubkey,
                    createdAt: zap.createdAt
                )
            }
        }

        return Self.newestFollows(in: notifications)
            .filter { wanted.contains($0.type) }
            .map { notification in
                readNotifications[notification.id] == nil ? notification : notification.read
            }
            .filter { !unreadOnly || !$0.isRead }
            .sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt }
    }

    /// Fetches notifications for an identity in the key store. The same as
    /// ``fetchNotifications(pubkey:types:since:unreadOnly:limit:)`` for the
    /// identity's public key, which is read without unlocking the private
    /// one.
    ///
    /// - Parameters:
    ///   - identity: Identity to get notifications for
    ///   - types: Notification types to fetch (nil for all)
    ///   - since: Start date
    ///   - unreadOnly: Whether to fetch only unread
    ///   - limit: The most events of each kind to ask the relays for
    /// - Returns: Array of notifications, newest first
    public func fetchNotifications(
        for identity: String,
        types: [NotificationType]? = nil,
        since: Date? = nil,
        unreadOnly: Bool = false,
        limit: Int = 100
    ) async throws -> [Notification] {
        guard let keyStore else {
            throw NostrError.configurationError(message: "A key store is required to name an account by a stored identity")
        }
        return try await fetchNotifications(
            pubkey: try await keyStore.publicKey(for: identity),
            types: types,
            since: since,
            unreadOnly: unreadOnly,
            limit: limit
        )
    }

    /// Marks notifications as read
    ///
    /// They are reported as read, and left out when only unread ones are
    /// asked for, by every later fetch from this manager.
    ///
    /// - Parameter notificationIds: IDs of notifications to mark as read
    public func markNotificationsAsRead(_ notificationIds: [String]) async {
        for id in notificationIds {
            readNotifications.store(true, for: id)
        }
    }

    // MARK: - User Status (NIP-38)

    /// Updates user status
    ///
    /// An account has one status of each type; setting one replaces the one
    /// that was there. A status with no content clears it.
    ///
    /// - Parameters:
    ///   - status: Status type
    ///   - content: Status content. `nil` or empty clears the status of
    ///     this type.
    ///   - linkUrl: Optional link URL
    ///   - expiresIn: Optional expiration duration, in seconds: for a song,
    ///     until it ends
    ///   - signer: Who signs the status
    /// - Returns: The status event
    /// - Throws: ``SignerError`` if the signer returns something other than
    ///   the status it was asked to sign; whatever the signer throws.
    ///   Nothing is published then.
    @discardableResult
    public func updateStatus(
        _ status: UserStatus.StatusType,
        content: String? = nil,
        linkUrl: String? = nil,
        expiresIn: TimeInterval? = nil,
        signer: any NostrSigner
    ) async throws -> NostrEvent {
        let author = try await signer.publicKey()
        let key = StatusKey(author: author, type: status)

        let template = Self.statusTemplate(
            status,
            content: content,
            linkUrl: linkUrl,
            expiresIn: expiresIn,
            replacing: publishedStatuses[key]
        )
        let event = try await signer.signChecked(template, as: author)

        // Publish to relays
        try await relayPool.publish(event: event)

        // What was cached is no longer the account's status.
        publishedStatuses.store(event, for: key)
        statusCache.remove(author)

        return event
    }

    /// Updates the status of an identity in the key store. The same as
    /// ``updateStatus(_:content:linkUrl:expiresIn:signer:)``, signed with
    /// the identity's key.
    ///
    /// - Parameters:
    ///   - status: Status type
    ///   - content: Status content
    ///   - linkUrl: Optional link URL
    ///   - expiresIn: Optional expiration duration
    ///   - identity: Identity to use
    /// - Returns: The status event
    @discardableResult
    public func updateStatus(
        _ status: UserStatus.StatusType,
        content: String? = nil,
        linkUrl: String? = nil,
        expiresIn: TimeInterval? = nil,
        using identity: String
    ) async throws -> NostrEvent {
        try await updateStatus(
            status,
            content: content,
            linkUrl: linkUrl,
            expiresIn: expiresIn,
            signer: try await signer(forStoredIdentity: identity)
        )
    }

    /// Fetches user status
    ///
    /// - Parameters:
    ///   - pubkey: The user's public key
    ///   - forceRefresh: Whether to bypass cache
    /// - Returns: The user's current status: of the statuses that are set
    ///   and have not run out, the one that was set last
    public func fetchStatus(
        for pubkey: PublicKey,
        forceRefresh: Bool = false
    ) async throws -> UserStatus? {
        try await fetchStatuses(for: pubkey, forceRefresh: forceRefresh).values
            .max { $0.createdAt < $1.createdAt }
    }

    /// Fetches every status a user has set: what they are doing, what they
    /// are listening to.
    ///
    /// - Parameters:
    ///   - pubkey: The user's public key
    ///   - forceRefresh: Whether to bypass cache
    /// - Returns: The statuses that are set and have not run out, by type
    public func fetchStatuses(
        for pubkey: PublicKey,
        forceRefresh: Bool = false
    ) async throws -> [UserStatus.StatusType: UserStatus] {
        let pubkey = pubkey.lowercased()

        // Check cache. What was current when it was cached may have run out
        // since.
        if !forceRefresh, let cached = statusCache[pubkey] {
            return cached.filter { !$0.value.isExpired() }
        }

        // Subscribe to get status
        let events = try await relayPool.fetchEvents(
            matching: [Filter(authors: [pubkey], kinds: [UserStatus.kind], limit: 20)],
            timeout: 3.0
        )

        // What this manager published counts too: a relay may not serve it
        // yet.
        let published = UserStatus.StatusType.allCases.compactMap {
            publishedStatuses[StatusKey(author: pubkey, type: $0)]
        }

        let statuses = Self.currentStatuses(in: events + published, of: pubkey)
        statusCache.store(statuses, for: pubkey)
        return statuses
    }

    // MARK: - Private Methods

    /// The signer for an identity whose key is in the key store.
    private func signer(forStoredIdentity identity: String) async throws -> KeyPairSigner {
        guard let keyStore else {
            throw NostrError.configurationError(message: "A key store is required to sign with a stored identity")
        }
        return KeyPairSigner(try await keyStore.retrieve(identity: identity))
    }

    private func fetchEvent(_ eventId: EventID) async throws -> NostrEvent? {
        // Check cache first
        if let event = await eventCache.query(filter: Filter(ids: [eventId], limit: 1)).first {
            return event
        }

        // Fetch from relays
        let events = try await relayPool.fetchEvents(
            matching: [Filter(ids: [eventId], limit: 1)],
            timeout: 3.0
        )

        guard let event = events.first(where: { $0.id == eventId }) else { return nil }
        _ = try? await eventCache.store(event)
        return event
    }

    private func zapRequest(
        to recipient: PublicKey,
        amount: Int64,
        comment: String?,
        eventID: EventID?,
        coordinate: String?,
        eventKind: Int?,
        signer: any NostrSigner
    ) async throws -> ZapRequest {
        let sender = try await signer.publicKey()

        // Where the recipient is paid, and whether a payment there can be a
        // zap. Asked before the signer is: a request nobody can use is not
        // worth a signature.
        guard let (address, service) = try await lightningService(of: recipient) else {
            throw ZapError.noLightningAddress
        }
        guard service.supportsZaps else {
            throw ZapError.zapsNotSupported
        }
        // The comment travels in the request and is not held to the
        // service's limit for comments on plain payments.
        try service.validate(amountMillisats: amount)

        let lnurl = try LNURL.encode(address)
        let template = try NIP57.zapRequestTemplate(
            amountMillisats: amount,
            recipient: recipient,
            relays: await receiptRelays(),
            eventID: eventID,
            coordinate: coordinate,
            eventKind: eventKind,
            lnurl: lnurl,
            comment: comment ?? ""
        )
        let event = try await signer.signChecked(template, as: sender)

        return ZapRequest(
            id: event.id,
            recipient: recipient.lowercased(),
            amount: amount,
            comment: comment.flatMap { $0.isEmpty ? nil : $0 },
            relays: event.tags.first { $0.first == "relays" }.map { Array($0.dropFirst()) } ?? [],
            event: event,
            lnurl: lnurl,
            service: service
        )
    }

    /// The relays a zap receipt is asked to be published on: the ones this
    /// pool reads from, since this is where it will be looked for. No more
    /// than a service can be expected to publish to.
    private func receiptRelays() async -> [String] {
        await relayPool.connectedRelays
            .filter { $0.metadata?.read ?? true }
            .sorted {
                let (first, second) = ($0.metadata?.isPrimary ?? false, $1.metadata?.isPrimary ?? false)
                return first == second ? $0.url < $1.url : first
            }
            .prefix(Self.mostReceiptRelays)
            .map(\.url)
    }

    private static let mostReceiptRelays = 10

    /// The Lightning service of an account: the address its profile says
    /// payments go to, and what the service at that address says about
    /// itself.
    ///
    /// - Returns: `nil` if the profile names no service.
    /// - Throws: `LNURLError` if the answer is not what LNURL-pay describes;
    ///   what the transport throws if the service cannot be asked.
    private func lightningService(of pubkey: PublicKey) async throws -> (address: URL, service: LNURLPayInfo)? {
        let profile = try await profileManager.fetchProfile(pubkey: pubkey)
        guard let address = LightningAddress.payRequestURL(lud16: profile.lud16, lud06: profile.lud06) else {
            return nil
        }

        if let cached = serviceCache[address] {
            return (address, cached)
        }

        let service = try LNURLPayInfo.decode(from: try await lnurlTransport.data(from: address))
        serviceCache.store(service, for: address)
        return (address, service)
    }

    /// The key the Lightning service of an account signs zap receipts with.
    ///
    /// - Returns: `nil` if the account has no service that issues receipts:
    ///   its profile names none, or what answers there is not one.
    /// - Throws: What the transport throws if the service cannot be asked.
    ///   That is not an answer.
    private func zapProvider(of pubkey: PublicKey) async throws -> PublicKey? {
        do {
            guard let (_, service) = try await lightningService(of: pubkey), service.supportsZaps else {
                return nil
            }
            return service.nostrPubkey
        } catch is LNURLError {
            return nil
        }
    }

    /// The zaps that the receipts among `events` prove were paid to one of
    /// `recipients`, newest first.
    ///
    /// - Parameters:
    ///   - events: Zap receipts as they came from relays
    ///   - recipients: The accounts whose zaps are wanted. A receipt for
    ///     anyone else is not looked into.
    ///   - eventID: The event the zaps have to be for, if one
    private func validZaps(
        in events: [NostrEvent],
        to recipients: Set<PublicKey>,
        for eventID: EventID?
    ) async throws -> [Zap] {
        // Each recipient's service is asked once, and no more services than
        // an event can reasonably pay: the event's author chose them.
        var providers: [PublicKey: PublicKey?] = [:]
        var requests = Set<EventID>()
        var zaps: [Zap] = []

        for event in events {
            guard let receipt = ZapReceipt(from: event) else { continue }
            let recipient = receipt.recipientPubkey.lowercased()
            guard recipients.contains(recipient) else { continue }

            let provider: PublicKey?
            if let known = providers[recipient] {
                provider = known
            } else {
                guard providers.count < Self.mostZapServices else { continue }
                provider = try await zapProvider(of: recipient)
                providers.updateValue(provider, forKey: recipient)
            }

            guard let provider, let zap = try? receipt.validate(expectedProviderPubkey: provider) else { continue }
            if let eventID, zap.eventID != eventID { continue }
            // One request is one payment, however many receipts there are
            // for it.
            guard requests.insert(zap.requestID).inserted else { continue }
            zaps.append(zap)
        }

        return zaps.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt }
    }

    private static let mostZapServices = 8

    // MARK: - Building Events

    /// A post in `community` (NIP-72), or an answer to one, ready for a
    /// signer.
    ///
    /// A post names the community's definition as what it is about and as
    /// what it answers. An answer keeps the community as what the
    /// conversation is about, and names the post it answers.
    static func communityPostTemplate(
        content: String,
        community: Community,
        replyingTo parent: NostrEvent? = nil
    ) throws -> UnsignedEvent {
        if let parent {
            guard parent.commentRoot?.coordinate == community.id,
                  let answer = NIP22.replyTemplate(content: content, to: parent, relayHint: community.relay) else {
                throw NostrError.validationError(field: "replyingTo", reason: "Not a post in this community")
            }
            return answer
        }

        func tag(_ name: String, _ value: String) -> [String] {
            community.relay.map { [name, value, $0] } ?? [name, value]
        }
        let kind = String(Community.kind)

        return UnsignedEvent(
            kind: EventKind.comment,
            content: content,
            tags: [
                tag("A", community.id),
                tag("a", community.id),
                tag("P", community.author),
                tag("p", community.author),
                ["K", kind],
                ["k", kind]
            ]
        )
    }

    /// A status (NIP-38), ready for a signer.
    ///
    /// - Parameter current: The status of this type the account has now, if
    ///   it is known: the new one is dated after it, so that it replaces it
    ///   even when both are set within the same second.
    static func statusTemplate(
        _ status: UserStatus.StatusType,
        content: String? = nil,
        linkUrl: String? = nil,
        expiresIn: TimeInterval? = nil,
        replacing current: NostrEvent? = nil,
        now: Date = Date()
    ) -> UnsignedEvent {
        let createdAt = max(now, current.map { Date(timeIntervalSince1970: TimeInterval($0.createdAt + 1)) } ?? now)

        // Build tags
        var tags = [["d", status.rawValue]]

        if let linkUrl, !linkUrl.isEmpty {
            tags.append(["r", linkUrl])
        }

        // Something that is not a length of time expires nothing.
        if let expiresIn, expiresIn.isFinite, expiresIn > 0 {
            tags.append(NIP40.expirationTag(at: createdAt.addingTimeInterval(expiresIn)))
        }

        return UnsignedEvent(kind: UserStatus.kind, content: content ?? "", tags: tags, createdAt: createdAt)
    }

    // MARK: - Reading Events

    /// The kinds of a repost (NIP-18): of a text note, and of anything else.
    private static let repostKinds = [6, 16]

    private static func notificationID(of event: NostrEvent, for pubkey: PublicKey) -> String {
        "\(event.id):\(pubkey)"
    }

    /// What `event` notifies the account `pubkey` of, if anything.
    ///
    /// Zap receipts are not read here: a receipt has to be checked against
    /// the account's Lightning service before it counts.
    static func notification(from event: NostrEvent, for pubkey: PublicKey) -> Notification? {
        // Nobody is notified of what they did themselves.
        guard event.pubkey != pubkey else { return nil }

        func names(_ tag: [String]) -> Bool {
            tag.count >= 2 && tag[0] == "p" && tag[1].lowercased() == pubkey
        }
        guard event.tags.contains(where: names) else { return nil }

        let type: NotificationType
        switch event.kind {
        case EventKind.textNote.rawValue:
            type = event.replyToEventId == nil ? .mention : .reply

        case EventKind.followList.rawValue:
            type = .follow

        case _ where repostKinds.contains(event.kind):
            type = .repost

        case EventKind.reaction.rawValue:
            // A reaction is to the author its last `p` tag names (NIP-25).
            // The ones before it are the others in the thread.
            guard let author = event.tags.last(where: { $0.count >= 2 && $0[0] == "p" }), names(author) else {
                return nil
            }
            type = .reaction

        default:
            return nil
        }

        return Notification(
            id: notificationID(of: event, for: pubkey),
            type: type,
            event: event,
            actor: event.pubkey,
            createdAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt))
        )
    }

    /// `notifications` with one follow for each follower: the one from the
    /// newest of their contact lists.
    ///
    /// A contact list is replaced whenever its owner changes anything on
    /// it, and relays do not all learn of each replacement. Every version
    /// that names the account would otherwise be a follow of its own.
    static func newestFollows(in notifications: [Notification]) -> [Notification] {
        var newest: [PublicKey: NostrEvent] = [:]
        for notification in notifications where notification.type == .follow {
            if let known = newest[notification.actor], !notification.event.replaces(known) { continue }
            newest[notification.actor] = notification.event
        }
        return notifications.filter { $0.type != .follow || newest[$0.actor]?.id == $0.event.id }
    }

    /// The statuses `pubkey` has set, by type, as `events` show them.
    ///
    /// An account has one status of each type: of several versions the
    /// newest, also when that one says the status was cleared or has run
    /// out — an older version does not come back in its place.
    static func currentStatuses(
        in events: [NostrEvent],
        of pubkey: PublicKey,
        at date: Date = Date()
    ) -> [UserStatus.StatusType: UserStatus] {
        let statuses = Dictionary(grouping: events.filter { $0.kind == UserStatus.kind && $0.pubkey == pubkey }, by: \.identifier)
            .values
            .compactMap(\.newestVersion)
            .compactMap(userStatus(from:))
            .filter { !$0.isExpired(at: date) }
        return Dictionary(statuses.map { ($0.status, $0) }) { first, _ in first }
    }

    /// The status `event` sets; `nil` if it is not a status of a known type,
    /// or clears one: a status with no content is no status (NIP-38).
    static func userStatus(from event: NostrEvent) -> UserStatus? {
        guard event.kind == UserStatus.kind,
              let type = event.identifier.flatMap(UserStatus.StatusType.init(rawValue:)),
              !event.content.isEmpty else {
            return nil
        }

        return UserStatus(
            pubkey: event.pubkey,
            status: type,
            content: event.content,
            // Extract link URL
            linkUrl: event.tags.first { $0.count >= 2 && $0[0] == "r" }?[1],
            // Extract expiration
            expiresAt: NIP40.expirationDate(from: event),
            createdAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt))
        )
    }
}

private extension SocialManager.Notification {
    /// This notification, read.
    var read: SocialManager.Notification {
        SocialManager.Notification(
            id: id,
            type: type,
            event: event,
            relatedEvent: relatedEvent,
            actor: actor,
            createdAt: createdAt,
            isRead: true
        )
    }
}
