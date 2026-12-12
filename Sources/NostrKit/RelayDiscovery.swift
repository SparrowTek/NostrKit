import Foundation
import CoreNostr

/// Finds the relays to talk to: the ones people say they use (NIP-65), and a
/// few well-known ones to start from.
///
/// - ``discoverRelaysForUser(pubkey:using:)`` reads one person's relay list.
/// - ``discoverRelaysFromUsers(pubkeys:using:)`` and
///   ``discoverRelaysFromFollows(userPubkey:using:)`` read many, and order
///   the relays by how many of those people use them.
/// - ``bootstrapRelays`` are where to ask when nothing is known yet.
///
/// Relay lists that were read are remembered for as long as the instance
/// lives; ``clearCache()`` forgets them.
///
/// ## Example
/// ```swift
/// let discovery = RelayDiscovery()
/// 
/// // Discover relays from a user's NIP-65 relay list
/// let userRelays = try await discovery.discoverRelaysForUser(pubkey: userPubkey, using: relayPool)
/// 
/// // Get bootstrap relays for initial connection
/// let bootstrapRelays = await discovery.bootstrapRelays
/// ```
public actor RelayDiscovery {
    
    // MARK: - Types
    
    /// A discovered relay with metadata
    public struct DiscoveredRelay: Sendable {
        public let url: String
        public let source: DiscoverySource
        public let metadata: RelayPool.RelayMetadata
        public let discoveredAt: Date
        public let recommendedBy: [String]? // Public keys that recommend this relay
        
        /// Describes a relay, for example one the person typed in
        /// (`source: .manual`), to hand to
        /// ``RelayPool/addDiscoveredRelays(_:limit:)``.
        public init(
            url: String,
            source: DiscoverySource,
            metadata: RelayPool.RelayMetadata = RelayPool.RelayMetadata(),
            discoveredAt: Date = Date(),
            recommendedBy: [String]? = nil
        ) {
            self.url = url
            self.source = source
            self.metadata = metadata
            self.discoveredAt = discoveredAt
            self.recommendedBy = recommendedBy
        }
    }
    
    /// Source of relay discovery
    public enum DiscoverySource: String, Sendable {
        case bootstrap = "bootstrap"
        case nip65 = "nip65"
        case recommendation = "recommendation"
        case dns = "dns"
        case manual = "manual"
    }
    
    // MARK: - Properties
    
    /// Well-known bootstrap relays for initial connections
    public let bootstrapRelays: [DiscoveredRelay] = [
        DiscoveredRelay(
            url: "wss://relay.damus.io",
            source: .bootstrap,
            metadata: RelayPool.RelayMetadata(read: true, write: true, isPrimary: true),
            discoveredAt: Date(),
            recommendedBy: nil
        ),
        DiscoveredRelay(
            url: "wss://relay.nostr.band",
            source: .bootstrap,
            metadata: RelayPool.RelayMetadata(read: true, write: true, isPrimary: false),
            discoveredAt: Date(),
            recommendedBy: nil
        ),
        DiscoveredRelay(
            url: "wss://nos.lol",
            source: .bootstrap,
            metadata: RelayPool.RelayMetadata(read: true, write: true, isPrimary: false),
            discoveredAt: Date(),
            recommendedBy: nil
        ),
        DiscoveredRelay(
            url: "wss://relay.snort.social",
            source: .bootstrap,
            metadata: RelayPool.RelayMetadata(read: true, write: true, isPrimary: false),
            discoveredAt: Date(),
            recommendedBy: nil
        ),
        DiscoveredRelay(
            url: "wss://relay.primal.net",
            source: .bootstrap,
            metadata: RelayPool.RelayMetadata(read: true, write: true, isPrimary: false),
            discoveredAt: Date(),
            recommendedBy: nil
        )
    ]
    
    /// Cache of discovered relays
    private var discoveredRelays: [String: DiscoveredRelay] = [:]
    
    /// Cache of user relay lists (NIP-65)
    private var userRelayLists: [String: RelayListMetadata] = [:]
    
    /// Creates a discovery that knows nothing yet.
    public init() {}
    
    // MARK: - Public Methods
    
    /// Discovers relays for a specific user from their NIP-65 relay list
    /// - Parameters:
    ///   - pubkey: The user's public key
    ///   - relayPool: The relay pool to query
    /// - Returns: Array of discovered relays
    /// - Throws: `NostrError.notFound` if none of the pool's relays has a
    ///   relay list for the user
    public func discoverRelaysForUser(
        pubkey: PublicKey,
        using relayPool: RelayPool
    ) async throws -> [DiscoveredRelay] {
        // Check cache first
        if let cached = userRelayLists[pubkey] {
            return relaysFromMetadata(cached, source: .nip65, recommendedBy: [pubkey])
        }
        
        // Relay list metadata (kind 10002)
        let events = try await relayPool.fetchEvents(
            matching: [Filter(authors: [pubkey], kinds: [EventKind.relayList.rawValue], limit: 1)],
            timeout: Self.fetchTimeout
        )
        
        guard let relayList = Self.currentRelayLists(in: events)[pubkey] else {
            throw NostrError.notFound(resource: "Relay list for user \(pubkey)")
        }
        
        userRelayLists[pubkey] = relayList
        return relaysFromMetadata(relayList, source: .nip65, recommendedBy: [pubkey])
    }
    
    /// Discovers relays from multiple users' relay lists
    /// - Parameters:
    ///   - pubkeys: Array of user public keys
    ///   - relayPool: The relay pool to query
    /// - Returns: Array of discovered relays with aggregated recommendations,
    ///   the most recommended first. Empty if none of the users has
    ///   published a relay list.
    public func discoverRelaysFromUsers(
        pubkeys: [PublicKey],
        using relayPool: RelayPool
    ) async throws -> [DiscoveredRelay] {
        guard !pubkeys.isEmpty else { return [] }
        
        // Relays cap how many authors one filter may name, so a long list
        // of users is asked about in several filters.
        let filters = stride(from: 0, to: pubkeys.count, by: Self.authorsPerFilter).map { start in
            Filter(
                authors: Array(pubkeys[start..<min(start + Self.authorsPerFilter, pubkeys.count)]),
                kinds: [EventKind.relayList.rawValue]
            )
        }
        let events = try await relayPool.fetchEvents(matching: filters, timeout: Self.fetchTimeout)
        
        // Only the users that were asked about get a say: a relay is free to
        // send lists nobody requested.
        let requested = Set(pubkeys)
        let relayLists = Self.currentRelayLists(in: events).filter { requested.contains($0.key) }
        for (pubkey, relayList) in relayLists {
            userRelayLists[pubkey] = relayList
        }
        
        return Self.recommendations(from: relayLists)
    }
    
    /// Discovers relays from your follows' relay lists
    /// - Parameters:
    ///   - userPubkey: Your public key
    ///   - relayPool: The relay pool to query
    /// - Returns: Array of discovered relays recommended by your follows
    /// - Throws: `NostrError.notFound` if none of the pool's relays has a
    ///   follow list for the user, or the list is empty
    public func discoverRelaysFromFollows(
        userPubkey: PublicKey,
        using relayPool: RelayPool
    ) async throws -> [DiscoveredRelay] {
        // First, get the user's follow list
        let events = try await relayPool.fetchEvents(
            matching: [Filter(authors: [userPubkey], kinds: [EventKind.followList.rawValue], limit: 1)],
            timeout: Self.fetchTimeout
        )
        
        // Relays can hold different versions of it; the newest is the list.
        let followList = events
            .filter { $0.kind == EventKind.followList.rawValue && $0.pubkey == userPubkey }
            .max { $0.createdAt < $1.createdAt }
            .flatMap(NostrFollowList.from(event:))
        let followPubkeys = followList?.follows.map(\.pubkey) ?? []
        
        guard !followPubkeys.isEmpty else {
            throw NostrError.notFound(resource: "Follow list for user \(userPubkey)")
        }
        
        // Discover relays from follows
        return try await discoverRelaysFromUsers(pubkeys: followPubkeys, using: relayPool)
    }
    
    /// Clears the discovery cache
    public func clearCache() {
        discoveredRelays.removeAll()
        userRelayLists.removeAll()
    }
    
    /// Gets cached relay list for a user
    /// - Parameter pubkey: The user's public key
    /// - Returns: The cached relay list metadata if available
    public func getCachedRelayList(for pubkey: PublicKey) -> RelayListMetadata? {
        userRelayLists[pubkey]
    }
    
    // MARK: - Reading Relay Lists
    
    /// How long relays are given to answer a lookup, in seconds. A lookup
    /// returns sooner, as soon as every relay has answered.
    private static let fetchTimeout: TimeInterval = 5
    
    /// The most authors asked about in one filter.
    private static let authorsPerFilter = 250
    
    /// The relay list each author in `events` currently has.
    ///
    /// A relay list replaces the one before it, but relays do not all learn
    /// of the replacement, so several versions can come back. The newest is
    /// the one that counts.
    static func currentRelayLists(in events: [NostrEvent]) -> [PublicKey: RelayListMetadata] {
        let newest = Dictionary(
            events
                .filter { $0.kind == EventKind.relayList.rawValue }
                .map { ($0.pubkey, $0) },
            uniquingKeysWith: { $0.createdAt >= $1.createdAt ? $0 : $1 }
        )
        return newest.compactMapValues { $0.parseRelayListMetadata() }
    }
    
    /// The relays in `relayLists`, each with the users who list it, the most
    /// listed first.
    ///
    /// A relay counts as readable, or writable, if any of those users reads
    /// from it, or writes to it.
    static func recommendations(from relayLists: [PublicKey: RelayListMetadata]) -> [DiscoveredRelay] {
        struct Recommendation {
            var recommenders: Set<PublicKey> = []
            var read = false
            var write = false
            
            mutating func add(_ relay: RelayPreference, listedBy pubkey: PublicKey) {
                recommenders.insert(pubkey)
                read = read || relay.usage != .write
                write = write || relay.usage != .read
            }
        }
        
        var recommendations: [String: Recommendation] = [:]
        for (pubkey, relayList) in relayLists {
            for relay in relayList.relays {
                recommendations[relay.url, default: Recommendation()].add(relay, listedBy: pubkey)
            }
        }
        
        let discoveredAt = Date()
        return recommendations
            .map { url, recommendation in
                DiscoveredRelay(
                    url: url,
                    source: .nip65,
                    metadata: RelayPool.RelayMetadata(
                        read: recommendation.read,
                        write: recommendation.write,
                        isPrimary: false
                    ),
                    discoveredAt: discoveredAt,
                    recommendedBy: recommendation.recommenders.sorted()
                )
            }
            // By number of recommendations, and by address between equals so
            // that the order does not change from one call to the next.
            .sorted { first, second in
                let (firstCount, secondCount) = (first.recommendedBy?.count ?? 0, second.recommendedBy?.count ?? 0)
                return firstCount == secondCount ? first.url < second.url : firstCount > secondCount
            }
    }
    
    // MARK: - Private Methods
    
    private func relaysFromMetadata(
        _ metadata: RelayListMetadata,
        source: DiscoverySource,
        recommendedBy: [String]?
    ) -> [DiscoveredRelay] {
        metadata.relays.map { relay in
            return DiscoveredRelay(
                url: relay.url,
                source: source,
                metadata: RelayPool.RelayMetadata(
                    read: relay.usage == .read || relay.usage == .readWrite,
                    write: relay.usage == .write || relay.usage == .readWrite,
                    isPrimary: false
                ),
                discoveredAt: Date(),
                recommendedBy: recommendedBy
            )
        }
    }
}

// MARK: - RelayPool Extension

extension RelayPool {
    
    /// Adds discovered relays to the pool
    /// - Parameters:
    ///   - discoveredRelays: Array of discovered relays
    ///   - limit: Maximum number of relays to add
    /// - Returns: Array of successfully added relay URLs
    @discardableResult
    public func addDiscoveredRelays(
        _ discoveredRelays: [RelayDiscovery.DiscoveredRelay],
        limit: Int? = nil
    ) async throws -> [String] {
        var addedRelays: [String] = []
        let relaysToAdd = limit.map { Array(discoveredRelays.prefix($0)) } ?? discoveredRelays
        
        for discoveredRelay in relaysToAdd {
            do {
                try addRelay(
                    url: discoveredRelay.url,
                    metadata: discoveredRelay.metadata
                )
                addedRelays.append(discoveredRelay.url)
            } catch {
                relayLogger.warning("Failed to add relay \(discoveredRelay.url): \(error)")
            }
        }
        
        return addedRelays
    }
    
    /// Discovers and connects to relays for a user
    /// - Parameters:
    ///   - pubkey: The user's public key
    ///   - connectImmediately: Whether to connect to discovered relays immediately
    /// - Returns: Array of discovered relay URLs
    @discardableResult
    public func discoverAndConnectUserRelays(
        for pubkey: PublicKey,
        connectImmediately: Bool = true
    ) async throws -> [String] {
        let discovery = RelayDiscovery()
        
        // Start with bootstrap relays if we have no connections
        if connectedRelays.isEmpty {
            _ = try await addDiscoveredRelays(discovery.bootstrapRelays, limit: 3)
            
            if connectImmediately {
                // Returns once every dial has succeeded or failed.
                await connectAll()
            }
        }
        
        // Discover user's relays
        let userRelays = try await discovery.discoverRelaysForUser(pubkey: pubkey, using: self)
        let addedURLs = try await addDiscoveredRelays(userRelays)
        
        if connectImmediately {
            for url in addedURLs {
                try? await connect(to: url)
            }
        }
        
        return addedURLs
    }
    
    /// Discovers and connects to relays from user's follows
    /// - Parameters:
    ///   - pubkey: The user's public key
    ///   - limit: Maximum number of relays to add
    ///   - connectImmediately: Whether to connect immediately
    /// - Returns: Array of discovered relay URLs
    @discardableResult
    public func discoverAndConnectFollowsRelays(
        for pubkey: PublicKey,
        limit: Int = 10,
        connectImmediately: Bool = true
    ) async throws -> [String] {
        let discovery = RelayDiscovery()
        
        // Ensure we have some relays connected first
        if connectedRelays.isEmpty {
            _ = try await discoverAndConnectUserRelays(for: pubkey)
        }
        
        // Discover relays from follows
        let followRelays = try await discovery.discoverRelaysFromFollows(
            userPubkey: pubkey,
            using: self
        )
        
        // Add relays sorted by recommendation count
        let addedURLs = try await addDiscoveredRelays(followRelays, limit: limit)
        
        if connectImmediately {
            for url in addedURLs {
                try? await connect(to: url)
            }
        }
        
        return addedURLs
    }
}