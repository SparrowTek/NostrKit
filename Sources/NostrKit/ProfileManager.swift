import Foundation
import CoreNostr

/// Manages user profiles and metadata in NOSTR.
///
/// ProfileManager provides comprehensive profile management including:
/// - Profile metadata storage and retrieval
/// - NIP-05 verification
/// - Profile badges (NIP-58)
/// - Contact list management
/// - Mute/block lists (NIP-51)
///
/// ## Example
/// ```swift
/// let profileManager = ProfileManager(relayPool: relayPool, cache: eventCache)
/// 
/// // Fetch a user's profile
/// let profile = try await profileManager.fetchProfile(pubkey: pubkey)
/// 
/// // Update your own profile
/// try await profileManager.updateProfile(
///     name: "Alice",
///     about: "NOSTR enthusiast",
///     picture: "https://example.com/avatar.jpg"
/// )
/// 
/// // Verify NIP-05 identifier
/// let isVerified = try await profileManager.verifyNIP05(
///     identifier: "alice@nostr.example.com",
///     pubkey: pubkey
/// )
/// ```
public actor ProfileManager {
    
    // MARK: - Types
    
    /// User profile metadata (NIP-01)
    public struct Profile: Codable, Sendable {
        public let pubkey: PublicKey
        public let name: String?
        public let displayName: String?
        public let about: String?
        public let picture: String?
        public let banner: String?
        public let website: String?
        public let lud06: String? // LNURL
        public let lud16: String? // Lightning Address
        public let nip05: String? // NIP-05 identifier
        public let bot: Bool?
        public let lastUpdated: Date
        public let relays: [String]? // Recommended relays
        
        // Additional fields
        public var additionalFields: [String: String]
        
        public init(
            pubkey: PublicKey,
            name: String? = nil,
            displayName: String? = nil,
            about: String? = nil,
            picture: String? = nil,
            banner: String? = nil,
            website: String? = nil,
            lud06: String? = nil,
            lud16: String? = nil,
            nip05: String? = nil,
            bot: Bool? = nil,
            lastUpdated: Date = Date(),
            relays: [String]? = nil,
            additionalFields: [String: String] = [:]
        ) {
            self.pubkey = pubkey
            self.name = name
            self.displayName = displayName
            self.about = about
            self.picture = picture
            self.banner = banner
            self.website = website
            self.lud06 = lud06
            self.lud16 = lud16
            self.nip05 = nip05
            self.bot = bot
            self.lastUpdated = lastUpdated
            self.relays = relays
            self.additionalFields = additionalFields
        }
        
        /// Creates a profile from a metadata event
        public init?(from event: NostrEvent) {
            guard event.kind == 0 else { return nil }
            
            self.pubkey = event.pubkey
            self.lastUpdated = Date(timeIntervalSince1970: TimeInterval(event.createdAt))
            
            // Parse JSON content
            guard let data = event.content.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                self.name = nil
                self.displayName = nil
                self.about = nil
                self.picture = nil
                self.banner = nil
                self.website = nil
                self.lud06 = nil
                self.lud16 = nil
                self.nip05 = nil
                self.bot = nil
                self.relays = nil
                self.additionalFields = [:]
                return
            }
            
            self.name = json["name"] as? String
            self.displayName = json["display_name"] as? String
            self.about = json["about"] as? String
            self.picture = json["picture"] as? String
            self.banner = json["banner"] as? String
            self.website = json["website"] as? String
            self.lud06 = json["lud06"] as? String
            self.lud16 = json["lud16"] as? String
            self.nip05 = json["nip05"] as? String
            self.bot = json["bot"] as? Bool
            self.relays = json["relays"] as? [String]
            
            // Collect additional fields
            var additional: [String: String] = [:]
            let knownFields = Set(["name", "display_name", "about", "picture", "banner", 
                                  "website", "lud06", "lud16", "nip05", "bot", "relays"])
            for (key, value) in json where !knownFields.contains(key) {
                if let stringValue = value as? String {
                    additional[key] = stringValue
                }
            }
            self.additionalFields = additional
        }
        
        /// Converts the profile to JSON for event content
        public func toJSON() throws -> String {
            var json: [String: Any] = [:]
            
            if let name = name { json["name"] = name }
            if let displayName = displayName { json["display_name"] = displayName }
            if let about = about { json["about"] = about }
            if let picture = picture { json["picture"] = picture }
            if let banner = banner { json["banner"] = banner }
            if let website = website { json["website"] = website }
            if let lud06 = lud06 { json["lud06"] = lud06 }
            if let lud16 = lud16 { json["lud16"] = lud16 }
            if let nip05 = nip05 { json["nip05"] = nip05 }
            if let bot = bot { json["bot"] = bot }
            if let relays = relays { json["relays"] = relays }
            
            // Add additional fields
            for (key, value) in additionalFields {
                json[key] = value
            }
            
            let data = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
            guard let string = String(data: data, encoding: .utf8) else {
                throw NostrError.serializationError(type: "Profile", reason: "Failed to encode JSON")
            }
            
            return string
        }
        
        /// Display name with fallback to name or shortened pubkey
        public var displayNameOrFallback: String {
            if let displayName = displayName, !displayName.isEmpty {
                return displayName
            }
            if let name = name, !name.isEmpty {
                return name
            }
            // Return shortened pubkey
            return String(pubkey.prefix(8)) + "..."
        }
    }
    
    /// NIP-05 verification result
    public struct NIP05Verification: Sendable {
        public let identifier: String
        public let pubkey: PublicKey
        public let relays: [String]?
        public let verified: Bool
        public let verifiedAt: Date
        
        public init(
            identifier: String,
            pubkey: PublicKey,
            relays: [String]? = nil,
            verified: Bool,
            verifiedAt: Date = Date()
        ) {
            self.identifier = identifier
            self.pubkey = pubkey
            self.relays = relays
            self.verified = verified
            self.verifiedAt = verifiedAt
        }
    }
    
    /// Contact list (NIP-02)
    public struct ContactList: Sendable {
        public let pubkey: PublicKey
        public let contacts: Set<PublicKey>
        public let relayList: [String: RelayUsage]
        public let lastUpdated: Date
        
        public struct RelayUsage: Codable, Sendable {
            public let read: Bool
            public let write: Bool
            
            public init(read: Bool = true, write: Bool = true) {
                self.read = read
                self.write = write
            }
        }
        
        public init(
            pubkey: PublicKey,
            contacts: Set<PublicKey> = [],
            relayList: [String: RelayUsage] = [:],
            lastUpdated: Date = Date()
        ) {
            self.pubkey = pubkey
            self.contacts = contacts
            self.relayList = relayList
            self.lastUpdated = lastUpdated
        }
        
        /// Creates a contact list from an event
        public init?(from event: NostrEvent) {
            guard event.kind == 3 else { return nil }
            
            self.pubkey = event.pubkey
            self.lastUpdated = Date(timeIntervalSince1970: TimeInterval(event.createdAt))
            
            // Extract contacts from tags
            var contacts = Set<PublicKey>()
            for tag in event.tags {
                if tag.count >= 2 && tag[0] == "p" {
                    contacts.insert(tag[1])
                }
            }
            self.contacts = contacts
            
            // Parse relay list from content
            if let data = event.content.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Bool]] {
                var relayList: [String: RelayUsage] = [:]
                for (relay, usage) in json {
                    relayList[relay] = RelayUsage(
                        read: usage["read"] ?? true,
                        write: usage["write"] ?? true
                    )
                }
                self.relayList = relayList
            } else {
                self.relayList = [:]
            }
        }
    }
    
    /// List types for NIP-51
    public enum ListType: String, CaseIterable, Sendable {
        case mute = "mute"
        case pin = "pin"
        case bookmark = "bookmark"
        case communities = "communities"
        case publicChats = "public_chats"
        case blockedRelays = "blocked_relays"
        case searchRelays = "search_relays"
        case interests = "interests"
        case emojis = "emojis"
        
        /// The event kind NIP-51 assigns the list.
        ///
        /// These are replaceable kinds: a user has one event of each, and a
        /// new one takes the old one's place. Two lists sharing a kind would
        /// overwrite each other every time either was saved.
        var eventKind: Int {
            switch self {
            case .mute:
                return 10000
            case .pin:
                return 10001
            case .bookmark:
                return 10003
            case .communities:
                return 10004
            case .publicChats:
                return 10005
            case .blockedRelays:
                return 10006
            case .searchRelays:
                return 10007
            case .interests:
                return 10015
            case .emojis:
                return 10030
            }
        }
    }
    
    /// User list (NIP-51)
    public struct UserList: Sendable {
        public let type: ListType
        public let pubkey: PublicKey
        public let name: String?
        public let items: [ListItem]
        public let encrypted: Bool
        public let lastUpdated: Date
        
        public enum ListItem: Sendable {
            case pubkey(PublicKey, relay: String?, petname: String?)
            case event(EventID, relay: String?)
            case hashtag(String)
            case relay(String)
            case word(String)
            case emoji(shortcode: String, url: String)
            case community(id: String, relay: String?)
            
            /// The tag this item is written as — among a list's public tags,
            /// or in the encrypted array of its private ones.
            var tag: [String] {
                switch self {
                case .pubkey(let pubkey, let relay, let petname):
                    // Positional: a petname is the fourth element, so the
                    // relay before it is written even when there is none.
                    if let petname {
                        return ["p", pubkey, relay ?? "", petname]
                    }
                    return relay.map { ["p", pubkey, $0] } ?? ["p", pubkey]
                case .event(let eventId, let relay):
                    return relay.map { ["e", eventId, $0] } ?? ["e", eventId]
                case .hashtag(let hashtag):
                    return ["t", hashtag]
                case .relay(let url):
                    return ["relay", url]
                case .word(let word):
                    return ["word", word]
                case .emoji(let shortcode, let url):
                    return ["emoji", shortcode, url]
                case .community(let id, let relay):
                    return relay.map { ["a", id, $0] } ?? ["a", id]
                }
            }
            
            /// Initialize from a tag array
            init?(fromTag tag: [String]) {
                guard tag.count >= 2 else { return nil }
                
                switch tag[0] {
                case "p":
                    let relay = tag.count > 2 ? tag[2] : nil
                    let petname = tag.count > 3 ? tag[3] : nil
                    self = .pubkey(tag[1], relay: relay, petname: petname)
                    
                case "e":
                    let relay = tag.count > 2 ? tag[2] : nil
                    self = .event(tag[1], relay: relay)
                    
                case "t":
                    self = .hashtag(tag[1])
                    
                // NIP-51 writes a relay as "relay". "r" is what this library
                // wrote before, and is still read.
                case "relay", "r":
                    self = .relay(tag[1])
                    
                case "word":
                    self = .word(tag[1])
                    
                case "emoji":
                    guard tag.count >= 3 else { return nil }
                    self = .emoji(shortcode: tag[1], url: tag[2])
                    
                case "a":
                    let relay = tag.count > 2 ? tag[2] : nil
                    self = .community(id: tag[1], relay: relay)
                    
                default:
                    return nil
                }
            }
        }
        
        public init(
            type: ListType,
            pubkey: PublicKey,
            name: String? = nil,
            items: [ListItem] = [],
            encrypted: Bool = false,
            lastUpdated: Date = Date()
        ) {
            self.type = type
            self.pubkey = pubkey
            self.name = name
            self.items = items
            self.encrypted = encrypted
            self.lastUpdated = lastUpdated
        }
    }
    
    // MARK: - Properties
    
    private let relayPool: RelayPool
    private let eventCache: EventCache
    private let keyStore: SecureKeyStore?
    private var profileCache: [PublicKey: Cached<Profile>] = [:]
    private var nip05Cache: [String: NIP05Verification] = [:]
    private var contactListCache: [PublicKey: Cached<ContactList>] = [:]
    
    /// For each list type that was asked about: the list, or `nil` if the
    /// user is known not to have one.
    private var userListsCache: [PublicKey: [ListType: Cached<UserList?>]] = [:]
    private let cacheExpiration: TimeInterval = 3600 // 1 hour
    
    /// How long relays are given to answer a lookup, in seconds. A lookup
    /// returns sooner, as soon as every relay has answered.
    private var lookupTimeout: TimeInterval = 5
    
    /// Changes how long relays are given to answer a lookup. For tests, which
    /// would otherwise wait out the whole of it for each relay that is made
    /// to stay silent.
    func setLookupTimeout(_ timeout: TimeInterval) {
        lookupTimeout = timeout
    }
    
    /// Something that was fetched, and when.
    ///
    /// How long a cached value is good for goes by when it was fetched. The
    /// date inside it is another matter: a profile says when it was last
    /// edited, which for most profiles is long ago, and does not make it any
    /// less current.
    private struct Cached<Value: Sendable>: Sendable {
        let value: Value
        let fetchedAt = Date()
        
        func isFresh(for lifetime: TimeInterval) -> Bool {
            Date().timeIntervalSince(fetchedAt) < lifetime
        }
    }
    
    // MARK: - Initialization
    
    public init(
        relayPool: RelayPool,
        eventCache: EventCache,
        keyStore: SecureKeyStore? = nil
    ) {
        self.relayPool = relayPool
        self.eventCache = eventCache
        self.keyStore = keyStore
    }
    
    // MARK: - Profile Management
    
    /// Fetches a user's profile
    /// - Parameters:
    ///   - pubkey: The user's public key
    ///   - forceRefresh: Whether to bypass cache
    /// - Returns: The user's profile
    public func fetchProfile(
        pubkey: PublicKey,
        forceRefresh: Bool = false
    ) async throws -> Profile {
        // Check cache first
        if !forceRefresh,
           let cached = profileCache[pubkey],
           cached.isFresh(for: cacheExpiration) {
            return cached.value
        }
        
        // Create filter for metadata events
        let filter = Filter(
            authors: [pubkey],
            kinds: [0],
            limit: 1
        )
        
        // Subscribe to relays
        let (events, isComplete) = try await relayPool.fetchStoredEvents(
            matching: [filter],
            timeout: lookupTimeout
        )
        
        // Find the most recent metadata event
        let metadataEvent = events
            .filter { $0.kind == 0 && $0.pubkey == pubkey }
            .max { $0.createdAt < $1.createdAt }
        
        if let event = metadataEvent,
           let profile = Profile(from: event) {
            profileCache[pubkey] = Cached(value: profile)
            return profile
        }
        
        // Return empty profile if not found. It is only remembered as
        // missing if every relay said so: one that was merely slow may have
        // it the next time.
        let emptyProfile = Profile(pubkey: pubkey)
        if isComplete {
            profileCache[pubkey] = Cached(value: emptyProfile)
        }
        return emptyProfile
    }
    
    /// Updates the current user's profile
    ///
    /// Only the fields that are given change. The rest of the profile stays
    /// as it is on the relays, including fields other apps put there that
    /// this library has no name for. To remove a field, set it to an empty
    /// string.
    ///
    /// - Throws: `NostrError.networkError` if the profile as it now stands
    ///   could not be read: not every relay answered, and none that did has
    ///   it. Publishing then would replace a profile sight unseen.
    /// - Parameters:
    ///   - name: Username
    ///   - displayName: Display name
    ///   - about: Bio/description
    ///   - picture: Avatar URL
    ///   - banner: Banner image URL
    ///   - website: Website URL
    ///   - lud06: LNURL
    ///   - lud16: Lightning address
    ///   - nip05: NIP-05 identifier
    ///   - bot: Whether this is a bot account
    ///   - identity: Identity to use for signing
    /// - Returns: The profile event
    @discardableResult
    public func updateProfile(
        name: String? = nil,
        displayName: String? = nil,
        about: String? = nil,
        picture: String? = nil,
        banner: String? = nil,
        website: String? = nil,
        lud06: String? = nil,
        lud16: String? = nil,
        nip05: String? = nil,
        bot: Bool? = nil,
        additionalFields: [String: String] = [:],
        using identity: String
    ) async throws -> NostrEvent {
        guard let keyStore = keyStore else {
            throw NostrError.configurationError(message: "KeyStore required for profile updates")
        }
        
        let keyPair = try await keyStore.retrieve(identity: identity)
        
        // What is to change
        let given: [String: Any?] = [
            "name": name,
            "display_name": displayName,
            "about": about,
            "picture": picture,
            "banner": banner,
            "website": website,
            "lud06": lud06,
            "lud16": lud16,
            "nip05": nip05,
            "bot": bot
        ]
        var changes: [String: Any] = additionalFields
        for (field, value) in given {
            if let value {
                changes[field] = value
            }
        }
        
        // A profile event replaces the one before it whole, so the new one
        // starts from the old.
        let current = try await currentEvent(ofKind: 0, by: keyPair.publicKey)
        
        // Create metadata event
        let event = try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            createdAt: Self.replacementDate(after: current),
            kind: 0,
            tags: current?.tags ?? [],
            content: try Self.profileContent(changing: changes, in: current?.content)
        ))
        
        // Publish to relays
        try await relayPool.publish(event: event)
        
        // Update cache
        if let profile = Profile(from: event) {
            profileCache[keyPair.publicKey] = Cached(value: profile)
        }
        
        return event
    }
    
    /// The content of a profile event: the profile whose content is
    /// `current`, with `changes` made to it.
    ///
    /// Fields that are not named in `changes` are carried over whatever they
    /// hold. A field changed to an empty string is removed.
    static func profileContent(changing changes: [String: Any], in current: String?) throws -> String {
        var profile = current
            .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        
        for (field, value) in changes {
            if let text = value as? String, text.isEmpty {
                profile.removeValue(forKey: field)
            } else {
                profile[field] = value
            }
        }
        
        let data = try JSONSerialization.data(withJSONObject: profile, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
    
    // MARK: - Replacing Events
    
    /// The newest event of a replaceable kind by `author` that the pool's
    /// relays hold: the one a new event of that kind would take the place
    /// of.
    ///
    /// - Returns: The event, or `nil` if every relay says there is none.
    /// - Throws: `NostrError.networkError` if none was found and not every
    ///   relay finished answering. Whether there is one cannot then be told,
    ///   and what is built on "there is none" would erase it.
    private func currentEvent(ofKind kind: Int, by author: PublicKey) async throws -> NostrEvent? {
        let (events, isComplete) = try await relayPool.fetchStoredEvents(
            matching: [Filter(authors: [author], kinds: [kind], limit: 1)],
            timeout: lookupTimeout
        )
        
        let newest = events
            .filter { $0.kind == kind && $0.pubkey == author }
            .max { $0.createdAt < $1.createdAt }
        
        guard newest != nil || isComplete else {
            throw NostrError.networkError(
                operation: .receive,
                reason: "Not every relay answered, and none that did has an event of kind \(kind) to build on"
            )
        }
        return newest
    }
    
    /// When an event that replaces `current` is to be dated: now, and in any
    /// case later than the event it replaces. Relays keep the newer of two,
    /// and two edits in the same second, or an earlier one made with a clock
    /// that ran ahead, would otherwise leave the old one standing.
    static func replacementDate(after current: NostrEvent?) -> Date {
        guard let current else { return Date() }
        return max(Date(), Date(timeIntervalSince1970: TimeInterval(current.createdAt + 1)))
    }
    
    // MARK: - NIP-05 Verification
    
    /// Verifies a NIP-05 identifier
    /// - Parameters:
    ///   - identifier: The NIP-05 identifier (e.g., "alice@example.com")
    ///   - pubkey: The public key to verify
    ///   - forceRefresh: Whether to bypass cache
    /// - Returns: Verification result
    public func verifyNIP05(
        identifier: String,
        pubkey: PublicKey,
        forceRefresh: Bool = false
    ) async throws -> NIP05Verification {
        let cacheKey = "\(identifier):\(pubkey)"
        
        // Check cache
        if !forceRefresh,
           let cached = nip05Cache[cacheKey],
           cached.verifiedAt.timeIntervalSinceNow > -cacheExpiration {
            return cached
        }
        
        // Parse identifier
        let parts = identifier.split(separator: "@")
        guard parts.count == 2 else {
            throw NostrError.validationError(
                field: "identifier",
                reason: "Invalid NIP-05 format"
            )
        }
        
        let name = String(parts[0])
        let domain = String(parts[1])

        // Build URL — use URLComponents so the `name` query value is correctly
        // percent-encoded and an invalid domain produces a clean error.
        var components = URLComponents()
        components.scheme = "https"
        components.host = domain
        components.path = "/.well-known/nostr.json"
        components.queryItems = [URLQueryItem(name: "name", value: name)]

        guard let url = components.url else {
            throw NostrError.validationError(
                field: "identifier",
                reason: "Invalid NIP-05 domain or name"
            )
        }
        
        // Fetch JSON
        let (data, _) = try await URLSession.shared.data(from: url)
        
        // Parse response
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let names = json["names"] as? [String: String],
              let returnedPubkey = names[name] else {
            let verification = NIP05Verification(
                identifier: identifier,
                pubkey: pubkey,
                verified: false
            )
            nip05Cache[cacheKey] = verification
            return verification
        }
        
        // Check if pubkey matches
        let verified = returnedPubkey.lowercased() == pubkey.lowercased()
        
        // Extract relays if present
        let relays = (json["relays"] as? [String: [String]])?[pubkey]
        
        let verification = NIP05Verification(
            identifier: identifier,
            pubkey: pubkey,
            relays: relays,
            verified: verified
        )
        
        nip05Cache[cacheKey] = verification
        return verification
    }
    
    // MARK: - Contact List Management
    
    /// Fetches a user's contact list
    /// - Parameters:
    ///   - pubkey: The user's public key
    ///   - forceRefresh: Whether to bypass cache
    /// - Returns: The contact list. It is empty if every relay says the user
    ///   has none.
    /// - Throws: `NostrError.networkError` if no contact list was found and
    ///   not every relay answered. "Could not find out" is not "follows no
    ///   one", and a list built on the mistake would replace the real one.
    public func fetchContactList(
        pubkey: PublicKey,
        forceRefresh: Bool = false
    ) async throws -> ContactList {
        // Check cache
        if !forceRefresh,
           let cached = contactListCache[pubkey],
           cached.isFresh(for: cacheExpiration) {
            return cached.value
        }
        
        // Find the most recent contact list
        if let event = try await currentEvent(ofKind: 3, by: pubkey),
           let contactList = ContactList(from: event) {
            contactListCache[pubkey] = Cached(value: contactList)
            return contactList
        }
        
        // Return empty contact list if not found
        let emptyList = ContactList(pubkey: pubkey)
        contactListCache[pubkey] = Cached(value: emptyList)
        return emptyList
    }
    
    /// Updates the current user's contact list
    ///
    /// `contacts` is the whole list: whoever is not in it is unfollowed. To
    /// add or remove one contact, ``follow(_:using:)`` and
    /// ``unfollow(_:using:)`` are safer, because they start from the list as
    /// it stands on the relays rather than from a copy.
    ///
    /// What the present list says about a contact that stays — a relay, a
    /// pet name — is kept, as is anything else the list carries.
    ///
    /// - Parameters:
    ///   - contacts: Set of public keys to follow
    ///   - relayList: Relay usage preferences. If empty, the list's present
    ///     ones are kept.
    ///   - identity: Identity to use for signing
    /// - Returns: The contact list event
    @discardableResult
    public func updateContactList(
        contacts: Set<PublicKey>,
        relayList: [String: ContactList.RelayUsage] = [:],
        using identity: String
    ) async throws -> NostrEvent {
        guard let keyStore = keyStore else {
            throw NostrError.configurationError(message: "KeyStore required for contact list updates")
        }
        
        let keyPair = try await keyStore.retrieve(identity: identity)
        
        // The list as it stands, to carry over what it says. The caller has
        // named everyone who is to be on it, so not being able to read it is
        // no reason not to publish.
        let current = try? await currentEvent(ofKind: 3, by: keyPair.publicKey)
        
        return try await publishContactList(
            Self.contactListEvent(contacts: contacts, relayList: relayList, replacing: current, keyPair: keyPair)
        )
    }
    
    /// Follows a user: adds them to the current user's contact list.
    ///
    /// The list is read from the relays first, and nothing is published if
    /// the user is on it already.
    ///
    /// - Parameters:
    ///   - pubkey: The public key to follow
    ///   - identity: Identity to use for signing
    /// - Throws: `NostrError.networkError` if the contact list as it now
    ///   stands could not be read. Adding one contact to a list that could
    ///   not be seen would publish a list of one.
    public func follow(
        _ pubkey: PublicKey,
        using identity: String
    ) async throws {
        try Validation.validatePublicKey(pubkey)
        try await changeContacts(using: identity) { $0.insert(pubkey) }
    }
    
    /// Unfollows a user: removes them from the current user's contact list.
    ///
    /// The list is read from the relays first, and nothing is published if
    /// the user is not on it.
    ///
    /// - Parameters:
    ///   - pubkey: The public key to unfollow
    ///   - identity: Identity to use for signing
    /// - Throws: `NostrError.networkError` if the contact list as it now
    ///   stands could not be read.
    public func unfollow(
        _ pubkey: PublicKey,
        using identity: String
    ) async throws {
        try await changeContacts(using: identity) { $0.remove(pubkey) }
    }
    
    /// Makes a change to the contact list as it stands on the relays.
    private func changeContacts(
        using identity: String,
        _ change: (inout Set<PublicKey>) -> Void
    ) async throws {
        guard let keyStore = keyStore else {
            throw NostrError.configurationError(message: "KeyStore required for contact list updates")
        }
        
        let keyPair = try await keyStore.retrieve(identity: identity)
        let current = try await currentEvent(ofKind: 3, by: keyPair.publicKey)
        
        let contacts = current.flatMap(ContactList.init(from:))?.contacts ?? []
        var changed = contacts
        change(&changed)
        guard changed != contacts else { return }
        
        try await publishContactList(
            Self.contactListEvent(contacts: changed, relayList: [:], replacing: current, keyPair: keyPair)
        )
    }
    
    @discardableResult
    private func publishContactList(_ event: NostrEvent) async throws -> NostrEvent {
        // Publish to relays
        try await relayPool.publish(event: event)
        
        // Update cache
        if let contactList = ContactList(from: event) {
            contactListCache[event.pubkey] = Cached(value: contactList)
        }
        
        return event
    }
    
    /// The contact list event for following `contacts`, built on the one it
    /// replaces.
    ///
    /// A contact who was on the list keeps their tag as it is, relay and pet
    /// name included; a new one is added with nothing but their key. Tags
    /// that are not contacts are kept, and so is the content unless
    /// `relayList` has something to put in its place.
    static func contactListEvent(
        contacts: Set<PublicKey>,
        relayList: [String: ContactList.RelayUsage],
        replacing current: NostrEvent?,
        keyPair: KeyPair
    ) throws -> NostrEvent {
        var listed: Set<PublicKey> = []
        var tags = (current?.tags ?? []).filter { tag in
            guard tag.first == "p" else { return true }
            // A contact is on the list once.
            return tag.count >= 2 && contacts.contains(tag[1]) && listed.insert(tag[1]).inserted
        }
        tags += contacts.subtracting(listed).sorted().map { ["p", $0] }
        
        // Create relay list content
        var content = current?.content ?? ""
        if !relayList.isEmpty {
            let relayJson = relayList.mapValues { ["read": $0.read, "write": $0.write] }
            let data = try JSONSerialization.data(withJSONObject: relayJson, options: [.sortedKeys, .withoutEscapingSlashes])
            content = String(decoding: data, as: UTF8.self)
        }
        
        // Create contact list event
        return try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            createdAt: replacementDate(after: current),
            kind: 3,
            tags: tags,
            content: content
        ))
    }
    
    // MARK: - User Lists (NIP-51)
    
    /// Fetches user lists
    /// - Parameters:
    ///   - pubkey: The user's public key
    ///   - types: List types to fetch (nil for all)
    ///   - forceRefresh: Whether to bypass cache
    /// - Returns: Dictionary of list types to lists
    public func fetchUserLists(
        pubkey: PublicKey,
        types: [ListType]? = nil,
        forceRefresh: Bool = false
    ) async throws -> [ListType: UserList] {
        let wanted = types ?? ListType.allCases
        
        // What is cached, and what has to be asked for. A type that was
        // never asked about is not a list the user does not have.
        var lists: [ListType: UserList] = [:]
        var missing: [ListType] = []
        for type in wanted {
            if !forceRefresh, let cached = userListsCache[pubkey]?[type], cached.isFresh(for: cacheExpiration) {
                lists[type] = cached.value
            } else {
                missing.append(type)
            }
        }
        guard !missing.isEmpty else { return lists }
        
        // Subscribe to relays
        let (events, isComplete) = try await relayPool.fetchStoredEvents(
            matching: [Filter(authors: [pubkey], kinds: missing.map(\.eventKind))],
            timeout: lookupTimeout
        )
        
        // Parse lists
        for type in missing {
            // Find most recent event for this list type
            let event = events
                .filter { $0.kind == type.eventKind && $0.pubkey == pubkey }
                .max { $0.createdAt < $1.createdAt }
            
            if let event {
                let list = try parseUserList(from: event, type: type)
                lists[type] = list
                userListsCache[pubkey, default: [:]][type] = Cached(value: list)
            } else if isComplete {
                // Every relay says there is none.
                userListsCache[pubkey, default: [:]][type] = Cached(value: nil)
            }
        }
        
        return lists
    }
    
    /// Updates a user list
    /// - Parameters:
    ///   - type: The list type
    ///   - items: List items
    ///   - name: Optional list name
    ///   - encrypted: Whether to keep the items private. They are then encrypted
    ///     to the list's own author and left out of the event's public tags;
    ///     if they cannot be encrypted, nothing is published.
    ///   - identity: Identity to use for signing
    /// - Returns: The list event
    @discardableResult
    public func updateUserList(
        type: ListType,
        items: [UserList.ListItem],
        name: String? = nil,
        encrypted: Bool = false,
        using identity: String
    ) async throws -> NostrEvent {
        guard let keyStore = keyStore else {
            throw NostrError.configurationError(message: "KeyStore required for list updates")
        }
        
        let keyPair = try await keyStore.retrieve(identity: identity)
        let event = try Self.listEvent(type: type, items: items, name: name, encrypted: encrypted, keyPair: keyPair)
        
        // Publish to relays
        try await relayPool.publish(event: event)
        
        // Update cache
        let userList = UserList(
            type: type,
            pubkey: keyPair.publicKey,
            name: name,
            items: items,
            encrypted: encrypted
        )
        
        userListsCache[keyPair.publicKey, default: [:]][type] = Cached(value: userList)
        
        return event
    }
    
    // MARK: - Convenience Methods
    
    /// Checks if a user is muted
    ///
    /// Only the public part of the mute list can be looked at here. A user
    /// who was muted privately — the part of the list only its owner can
    /// decrypt — is not reported as muted.
    ///
    /// - Parameters:
    ///   - pubkey: The pubkey to check
    ///   - by: The user doing the muting
    /// - Returns: Whether the user is muted
    public func isMuted(
        _ pubkey: PublicKey,
        by mutedBy: PublicKey
    ) async throws -> Bool {
        let lists = try await fetchUserLists(
            pubkey: mutedBy,
            types: [.mute]
        )
        
        guard let muteList = lists[.mute] else { return false }
        
        return muteList.items.contains { item in
            if case .pubkey(let mutedPubkey, _, _) = item {
                return mutedPubkey == pubkey
            }
            return false
        }
    }
    
    /// Adds a user to the mute list
    ///
    /// The list is read from the relays first and the user added to it, in
    /// its public part. Everything else on the list stays as it is: the
    /// other entries, public and private, and tags this library has no name
    /// for.
    ///
    /// - Parameters:
    ///   - pubkey: The pubkey to mute
    ///   - identity: Identity to use for signing
    /// - Throws: `NostrError.networkError` if the mute list as it now stands
    ///   could not be read. Adding to a list that could not be seen would
    ///   publish a list of one.
    public func mute(
        _ pubkey: PublicKey,
        using identity: String
    ) async throws {
        try Validation.validatePublicKey(pubkey)
        try await changeMuteList(using: identity) { current, keyPair in
            try Self.muteListEvent(muting: pubkey, in: current, keyPair: keyPair)
        }
    }
    
    /// Removes a user from the mute list
    ///
    /// The list is read from the relays first and the user removed from it,
    /// from its public part and from its private one. Everything else on the
    /// list stays as it is.
    ///
    /// - Parameters:
    ///   - pubkey: The pubkey to unmute
    ///   - identity: Identity to use for signing
    /// - Throws: `NostrError.networkError` if the mute list as it now stands
    ///   could not be read.
    public func unmute(
        _ pubkey: PublicKey,
        using identity: String
    ) async throws {
        try await changeMuteList(using: identity) { current, keyPair in
            try Self.muteListEvent(unmuting: pubkey, in: current, keyPair: keyPair)
        }
    }
    
    /// Publishes the mute list that `change` makes of the one on the relays,
    /// if it makes a different one.
    private func changeMuteList(
        using identity: String,
        _ change: (_ current: NostrEvent?, _ keyPair: KeyPair) throws -> NostrEvent?
    ) async throws {
        guard let keyStore = keyStore else {
            throw NostrError.configurationError(message: "KeyStore required for muting")
        }
        
        let keyPair = try await keyStore.retrieve(identity: identity)
        let current = try await currentEvent(ofKind: ListType.mute.eventKind, by: keyPair.publicKey)
        
        guard let event = try change(current, keyPair) else { return }
        
        // Publish to relays
        try await relayPool.publish(event: event)
        
        // Update cache
        userListsCache[keyPair.publicKey, default: [:]][.mute] = Cached(value: try parseUserList(from: event, type: .mute))
    }
    
    /// The mute list with `pubkey` added to it, or `nil` if `pubkey` is on
    /// it already, in public or in private.
    static func muteListEvent(
        muting pubkey: PublicKey,
        in current: NostrEvent?,
        keyPair: KeyPair
    ) throws -> NostrEvent? {
        let isEntry: ([String]) -> Bool = { $0.count >= 2 && $0[0] == "p" && $0[1] == pubkey }
        let tags = current?.tags ?? []
        
        // The private part is only looked at. If it cannot be read, the
        // worst that follows is someone muted twice.
        let privateTags = current.flatMap { try? privateTags(in: $0.content, keyPair: keyPair) } ?? []
        guard !tags.contains(where: isEntry), !privateTags.contains(where: isEntry) else { return nil }
        
        return try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            createdAt: replacementDate(after: current),
            kind: ListType.mute.eventKind,
            tags: tags + [["p", pubkey]],
            content: current?.content ?? ""
        ))
    }
    
    /// The mute list with `pubkey` taken off it, or `nil` if `pubkey` is not
    /// on it.
    ///
    /// - Throws: If `pubkey` is not in the public part and the private part
    ///   cannot be decrypted: it cannot then be told whether there is
    ///   anything to take off.
    static func muteListEvent(
        unmuting pubkey: PublicKey,
        in current: NostrEvent?,
        keyPair: KeyPair
    ) throws -> NostrEvent? {
        guard let current else { return nil }
        let isEntry: ([String]) -> Bool = { $0.count >= 2 && $0[0] == "p" && $0[1] == pubkey }
        
        let tags = current.tags.filter { !isEntry($0) }
        var content = current.content
        
        // The private part is rewritten only if the entry is in it. What
        // need not be touched is not put through a decryption and back.
        if !content.isEmpty {
            do {
                let privateTags = try privateTags(in: content, keyPair: keyPair)
                let remaining = privateTags.filter { !isEntry($0) }
                if remaining.count != privateTags.count {
                    let json = String(decoding: try JSONSerialization.data(withJSONObject: remaining), as: UTF8.self)
                    content = try keyPair.encryptNIP44(message: json, to: keyPair.publicKey)
                }
            } catch where tags.count != current.tags.count {
                // Unreadable, but the entry was in the public part, and that
                // much can be done.
            }
        }
        
        guard tags.count != current.tags.count || content != current.content else { return nil }
        
        return try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            createdAt: replacementDate(after: current),
            kind: ListType.mute.eventKind,
            tags: tags,
            content: content
        ))
    }
    
    // MARK: - List Events
    
    /// Builds the signed event for a list.
    ///
    /// A list keeps its items in its tags, where anyone can read them, or in
    /// its content, encrypted to the list's own author (NIP-51). With
    /// `encrypted` all of them go into the content and none into the tags.
    /// If they cannot be encrypted this throws: a list its owner asked to
    /// keep private is not published in the clear instead.
    static func listEvent(
        type: ListType,
        items: [UserList.ListItem],
        name: String?,
        encrypted: Bool,
        keyPair: KeyPair
    ) throws -> NostrEvent {
        var tags: [[String]] = []
        
        // Add d-tag for replaceable lists
        if type.eventKind >= 30000 {
            tags.append(["d", type.rawValue])
        }
        
        // Add name tag if provided
        if let name {
            tags.append(["name", name])
        }
        
        let itemTags = items.map(\.tag)
        var content = ""
        if encrypted {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: itemTags), as: UTF8.self)
            content = try keyPair.encryptNIP44(message: json, to: keyPair.publicKey)
        } else {
            tags += itemTags
        }
        
        return try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            createdAt: Date(),
            kind: type.eventKind,
            tags: tags,
            content: content
        ))
    }
    
    /// Reads the private items out of a list event's content.
    ///
    /// Lists are encrypted with NIP-44 now and were with NIP-04 before; a
    /// NIP-04 payload is the one with an `?iv=` in it.
    static func privateItems(in content: String, keyPair: KeyPair) throws -> [UserList.ListItem] {
        try privateTags(in: content, keyPair: keyPair).compactMap(UserList.ListItem.init(fromTag:))
    }
    
    /// The tags in the private part of a list — its encrypted content — as
    /// they are, including ones this library has no name for. An empty
    /// content has none.
    static func privateTags(in content: String, keyPair: KeyPair) throws -> [[String]] {
        guard !content.isEmpty else { return [] }
        
        let json = content.contains("?iv=")
            ? try keyPair.decrypt(message: content, from: keyPair.publicKey)
            : try keyPair.decryptNIP44(payload: content, from: keyPair.publicKey)
        
        guard let tags = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String]] else {
            throw NostrError.serializationError(type: "list items", reason: "Failed to parse decrypted content")
        }
        return tags
    }
    
    // MARK: - Private Methods
    
    /// Decrypts list items from an encrypted list
    /// - Parameters:
    ///   - list: The encrypted list
    ///   - keyPair: Key pair to use for decryption
    /// - Returns: Decrypted list items
    public func decryptListItems(
        from list: UserList,
        using keyPair: KeyPair
    ) async throws -> [UserList.ListItem] {
        guard list.encrypted else {
            return list.items
        }
        
        // Find the event content
        let filter = Filter(
            authors: [list.pubkey],
            kinds: [list.type.eventKind],
            limit: 1
        )
        
        let events = try await relayPool.fetchEvents(
            matching: [filter],
            timeout: lookupTimeout
        )
        
        // Relays can hold different versions of the list; the newest is the
        // list.
        guard let event = events.max(by: { $0.createdAt < $1.createdAt }),
              !event.content.isEmpty else {
            return list.items // Return public items only
        }
        
        // Public items first, then the ones only the owner can read.
        return list.items + (try Self.privateItems(in: event.content, keyPair: keyPair))
    }
    
    private func parseUserList(
        from event: NostrEvent,
        type: ListType
    ) throws -> UserList {
        var items: [UserList.ListItem] = []
        var name: String?
        var isEncrypted = false
        
        // Parse public items from tags
        for tag in event.tags {
            guard tag.count >= 2 else { continue }
            
            switch tag[0] {
            case "p":
                let pubkey = tag[1]
                let relay = tag.count > 2 ? tag[2] : nil
                let petname = tag.count > 3 ? tag[3] : nil
                items.append(.pubkey(pubkey, relay: relay, petname: petname))
                
            case "e":
                let eventId = tag[1]
                let relay = tag.count > 2 ? tag[2] : nil
                items.append(.event(eventId, relay: relay))
                
            case "t":
                items.append(.hashtag(tag[1]))
                
            case "relay", "r":
                items.append(.relay(tag[1]))
                
            case "word":
                items.append(.word(tag[1]))
                
            case "emoji":
                if tag.count >= 3 {
                    items.append(.emoji(shortcode: tag[1], url: tag[2]))
                }
                
            case "a":
                let id = tag[1]
                let relay = tag.count > 2 ? tag[2] : nil
                items.append(.community(id: id, relay: relay))
                
            case "name":
                name = tag[1]
                
            default:
                break
            }
        }
        
        // Check if there's encrypted content
        if !event.content.isEmpty {
            isEncrypted = true
            // Note: Decryption would require async operation and access to keyStore
            // which is not available in this sync method. The encrypted content
            // will need to be decrypted separately when needed.
        }
        
        return UserList(
            type: type,
            pubkey: event.pubkey,
            name: name,
            items: items,
            encrypted: isEncrypted,
            lastUpdated: Date(timeIntervalSince1970: TimeInterval(event.createdAt))
        )
    }
}

// MARK: - Profile Badges (NIP-58)

extension ProfileManager {
    
    /// Badge definition
    public struct Badge: Sendable {
        public let id: String
        public let name: String
        public let description: String?
        public let image: String?
        public let thumbImage: String?
        
        public init(
            id: String,
            name: String,
            description: String? = nil,
            image: String? = nil,
            thumbImage: String? = nil
        ) {
            self.id = id
            self.name = name
            self.description = description
            self.image = image
            self.thumbImage = thumbImage
        }
    }
    
    /// Badge award
    public struct BadgeAward: Sendable {
        public let badge: Badge
        public let awardedTo: PublicKey
        public let awardedBy: PublicKey
        public let awardedAt: Date
        
        public init(
            badge: Badge,
            awardedTo: PublicKey,
            awardedBy: PublicKey,
            awardedAt: Date = Date()
        ) {
            self.badge = badge
            self.awardedTo = awardedTo
            self.awardedBy = awardedBy
            self.awardedAt = awardedAt
        }
    }
    
    /// Fetches badges for a user
    /// - Parameter pubkey: The user's public key
    /// - Returns: Array of badge awards
    public func fetchBadges(for pubkey: PublicKey) async throws -> [BadgeAward] {
        // Create filter for badge awards (kind 8)
        let filter = Filter(
            kinds: [8],
            p: [pubkey]
        )
        
        // Subscribe to relays
        let events = try await relayPool.fetchEvents(
            matching: [filter],
            timeout: lookupTimeout
        )
        
        var awards: [BadgeAward] = []
        
        for event in events {
            // Extract badge definition reference
            guard let badgeTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "a" }),
                  event.tags.first(where: { $0.count >= 2 && $0[0] == "p" && $0[1] == pubkey }) != nil else {
                continue
            }
            
            let badgeId = badgeTag[1]
            
            // Parse badge identifier components (kind:pubkey:d-tag)
            let badgeComponents = badgeId.split(separator: ":").map(String.init)
            guard badgeComponents.count >= 3 else { continue }
            
            let badgePubkey = badgeComponents[1]
            let badgeDTag = badgeComponents[2]
            
            // Fetch badge definition event (kind 30009)
            let badgeFilter = Filter(
                authors: [badgePubkey],
                kinds: [30009], // Badge definition
                limit: 100 // Get more and filter by d-tag
            )
            
            let badgeEvents = try await relayPool.fetchEvents(
                matching: [badgeFilter],
                timeout: 3.0
            )
            
            // Find matching badge definition by d-tag
            let badgeDefinition = badgeEvents.first { badgeEvent in
                badgeEvent.tags.contains { tag in
                    tag.count >= 2 && tag[0] == "d" && tag[1] == badgeDTag
                }
            }
            
            let badge: Badge
            if let definition = badgeDefinition {
                // Parse badge metadata from content
                var name = "Badge"
                var description: String?
                var image: String?
                var thumbImage: String?
                
                if let data = definition.content.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    name = json["name"] as? String ?? "Badge"
                    description = json["description"] as? String
                    image = json["image"] as? String
                    thumbImage = json["thumb"] as? String
                }
                
                badge = Badge(
                    id: badgeId,
                    name: name,
                    description: description,
                    image: image,
                    thumbImage: thumbImage
                )
            } else {
                // Fallback if definition not found
                badge = Badge(
                    id: badgeId,
                    name: "Unknown Badge"
                )
            }
            
            let award = BadgeAward(
                badge: badge,
                awardedTo: pubkey,
                awardedBy: event.pubkey,
                awardedAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt))
            )
            
            awards.append(award)
        }
        
        return awards
    }
}