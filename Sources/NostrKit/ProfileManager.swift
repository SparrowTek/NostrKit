import Foundation
import CoreNostr

/// Manages user profiles and metadata in NOSTR.
///
/// ProfileManager provides comprehensive profile management including:
/// - Profile metadata storage and retrieval
/// - NIP-05 verification
/// - Profile badges (NIP-58)
/// - Contact list management
/// - Mute, bookmark and other lists (NIP-51)
///
/// Everything that writes comes in two forms. One takes a ``NostrSigner``,
/// and works the same whether the key is held by the app
/// (``KeyPairSigner``) or by a signer somewhere else (NIP-46). The other
/// takes the name of an identity in the manager's ``SecureKeyStore``.
///
/// A profile, a contact list and each of the other lists is one event that
/// replaces the one before it whole. So every change starts by reading the
/// event as it stands on the relays, and is refused if that cannot be done:
/// what was built on a guess would erase what the guess left out.
///
/// ## Example
/// ```swift
/// let profileManager = ProfileManager(relayPool: relayPool, eventCache: eventCache)
///
/// // Fetch a user's profile
/// let profile = try await profileManager.fetchProfile(pubkey: pubkey)
///
/// // Update your own profile
/// try await profileManager.updateProfile(
///     name: "Alice",
///     about: "NOSTR enthusiast",
///     picture: "https://example.com/avatar.jpg",
///     signer: signer
/// )
///
/// // Follow someone, and mute someone else where nobody can see it
/// try await profileManager.follow(bob, signer: signer)
/// try await profileManager.mute(mallory, privately: true, signer: signer)
///
/// // Verify NIP-05 identifier
/// let verification = try await profileManager.verifyNIP05(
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
        
        /// Whether the list is a list of relays. NIP-51 writes a relay as a
        /// `relay` tag in those, and a URL of any kind as an `r` tag
        /// everywhere else — a bookmarked page, say.
        var listsRelays: Bool {
            self == .blockedRelays || self == .searchRelays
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
        
        public enum ListItem: Sendable, Hashable {
            case pubkey(PublicKey, relay: String?, petname: String?)
            case event(EventID, relay: String?)
            case hashtag(String)
            /// A relay — or, in a list that is not a list of relays, a URL
            /// of any kind: a bookmarked page, say.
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
            
            /// The tag this item is written as in a list of the given type:
            /// ``tag``, except that a URL in a list that is not a list of
            /// relays is an `r` tag.
            func tag(in type: ListType) -> [String] {
                if case .relay(let url) = self, !type.listsRelays {
                    return ["r", url]
                }
                return tag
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
    private let nip05Verifier: NostrNIP05Verifier

    private var profileCache = ExpiringCache<PublicKey, Profile>()
    private var nip05Cache = ExpiringCache<String, NIP05Verification>()
    private var contactListCache = ExpiringCache<PublicKey, ContactList>()

    /// For each list that was asked about: the event it is, or `nil` if the
    /// user is known not to have one.
    private var listCache = ExpiringCache<ListKey, NostrEvent?>()

    /// The private items of lists that were decrypted, by the id of the
    /// list's event — so that asking twice does not send a signer on another
    /// device the same request twice.
    private var privateItemsCache = ExpiringCache<EventID, [[String]]>(capacity: 32)

    /// How long relays are given to answer a lookup, in seconds. A lookup
    /// returns sooner, as soon as every relay has answered.
    private var lookupTimeout: TimeInterval = 5

    /// How long a signer may take over a change to a profile or a list
    /// before the relays are asked again whether what it was built on is
    /// still the newest version. See ``EditError/replacedWhileSigning``.
    private var signerPatience: Duration = .seconds(10)

    /// Changes how long relays are given to answer a lookup. For tests, which
    /// would otherwise wait out the whole of it for each relay that is made
    /// to stay silent.
    func setLookupTimeout(_ timeout: TimeInterval) {
        lookupTimeout = timeout
    }

    /// Changes how long a signer may take before the relays are asked again.
    /// For tests, which would otherwise have to keep a signer waiting for
    /// ten seconds.
    func setSignerPatience(_ patience: Duration) {
        signerPatience = patience
    }

    /// One of a user's lists.
    private struct ListKey: Hashable, Sendable {
        let owner: PublicKey
        let type: ListType
    }

    // MARK: - Initialization

    /// Creates a profile manager.
    ///
    /// - Parameters:
    ///   - relayPool: The relays to read from and publish to
    ///   - eventCache: The app's event cache
    ///   - keyStore: Where the keys of the identities named in the
    ///     `using:` variants of the writing methods are kept. Not needed by
    ///     an app that signs with a ``NostrSigner``.
    ///   - nip05Transport: What fetches a domain's NIP-05 document. Pass one
    ///     to send the request through the app's own HTTP stack.
    public init(
        relayPool: RelayPool,
        eventCache: EventCache,
        keyStore: SecureKeyStore? = nil,
        nip05Transport: any NIP05Transport = URLSessionNIP05Transport()
    ) {
        self.relayPool = relayPool
        self.eventCache = eventCache
        self.keyStore = keyStore
        self.nip05Verifier = NostrNIP05Verifier(transport: nip05Transport)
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
        if !forceRefresh, let cached = profileCache[pubkey] {
            return cached
        }

        let (event, isComplete) = try await newestEvent(ofKind: EventKind.setMetadata.rawValue, by: pubkey)

        if let event, let profile = Profile(from: event) {
            profileCache.store(profile, for: pubkey)
            return profile
        }

        // Return empty profile if not found. It is only remembered as
        // missing if every relay said so: one that was merely slow may have
        // it the next time.
        let emptyProfile = Profile(pubkey: pubkey)
        if isComplete {
            profileCache.store(emptyProfile, for: pubkey)
        }
        return emptyProfile
    }

    /// Updates the signer's profile.
    ///
    /// Only the fields that are given change. The rest of the profile stays
    /// as it is on the relays, including fields other apps put there that
    /// this library has no name for. To remove a field, set it to an empty
    /// string.
    ///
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
    ///   - additionalFields: Other fields to set, by the name they have in
    ///     the profile's JSON
    ///   - signer: Who signs the profile: a key held here
    ///     (``KeyPairSigner``) or a signer somewhere else
    /// - Returns: The profile event
    /// - Throws: `NostrError.networkError` if the profile as it now stands
    ///   could not be read: not every relay answered, and none that did has
    ///   it. Publishing then would replace a profile sight unseen.
    ///   ``EditError/replacedWhileSigning`` if the profile kept being
    ///   replaced while the signer was waited for. Whatever the signer
    ///   throws; nothing is published then.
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
        signer: any NostrSigner
    ) async throws -> NostrEvent {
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
        let changes = given.reduce(into: additionalFields as [String: Any]) { changes, field in
            if let value = field.value {
                changes[field.key] = value
            }
        }

        let kind = EventKind.setMetadata.rawValue
        let event = try await changingEvent(ofKind: kind, signer: signer) { author in
            // A profile event replaces the one before it whole, so the new
            // one starts from the old.
            let current = try await currentEvent(ofKind: kind, by: author)
            let template = UnsignedEvent(
                kind: kind,
                content: try Self.profileContent(changing: changes, in: current?.content),
                tags: current?.tags ?? [],
                createdAt: Self.replacementDate(after: current)
            )
            return try await publish(template, replacing: current, signer: signer, as: author)
        }

        // Update cache
        if let profile = Profile(from: event) {
            profileCache.store(profile, for: event.pubkey)
        }

        return event
    }

    /// Updates the profile of an identity in the key store.
    ///
    /// The same as ``updateProfile(name:displayName:about:picture:banner:website:lud06:lud16:nip05:bot:additionalFields:signer:)``,
    /// signed with the key the store holds for `identity`.
    ///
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
        try await updateProfile(
            name: name,
            displayName: displayName,
            about: about,
            picture: picture,
            banner: banner,
            website: website,
            lud06: lud06,
            lud16: lud16,
            nip05: nip05,
            bot: bot,
            additionalFields: additionalFields,
            signer: try await signer(forStoredIdentity: identity)
        )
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

    // MARK: - Signing

    /// The signer for an identity whose key is in the key store.
    private func signer(forStoredIdentity identity: String) async throws -> KeyPairSigner {
        guard let keyStore else {
            throw NostrError.configurationError(message: "A key store is required to sign with a stored identity")
        }
        return KeyPairSigner(try await keyStore.retrieve(identity: identity))
    }

    // MARK: - Replacing Events

    /// Why a change to a profile or a list was not made.
    public enum EditError: Error, LocalizedError, Sendable, Equatable {
        /// The event was replaced on the relays — by another app signed in
        /// to the same account — while the signer was waited for, and again
        /// while it signed the change made anew to that version. Nothing was
        /// published.
        case replacedWhileSigning

        public var errorDescription: String? {
            switch self {
            case .replacedWhileSigning:
                "The change was not made, because another app changed the same thing while it was being signed."
            }
        }
    }

    /// One of an account's replaceable events: it has one of each kind.
    private struct ReplaceableKey: Hashable, Sendable {
        let author: PublicKey
        let kind: Int
    }

    /// A change waiting for another to the same event to finish.
    private struct WaitingChange {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    /// The newest version this manager knows of each event it changed: the
    /// one it read in order to change it, or published itself. A relay that
    /// is slow the next time, or has not caught up, does not make it any
    /// less the newest.
    private var newestKnown: [ReplaceableKey: NostrEvent] = [:]

    /// For each event that is being changed, the changes waiting for their
    /// turn at it, in the order they were asked for.
    private var waitingChanges: [ReplaceableKey: [WaitingChange]] = [:]

    /// Makes a change to one of the signer's replaceable events.
    ///
    /// A change reads the event, builds the next version and has it signed,
    /// and a signer on another device can take seconds or minutes over that.
    /// Two changes to the same event that ran side by side would both start
    /// from the same version, and the one published last would undo the
    /// other: follow two people in quick succession, keep one. So changes to
    /// the same event take turns, each starting from what the one before it
    /// left.
    ///
    /// - Parameters:
    ///   - kind: The event's kind
    ///   - signer: Whose event it is
    ///   - change: Reads the event of `author`, and publishes its next
    ///     version with ``publish(_:replacing:signer:as:)``. It runs a second
    ///     time if that finds the event replaced while the signer was waited
    ///     for.
    private func changingEvent<Value>(
        ofKind kind: Int,
        signer: any NostrSigner,
        _ change: (_ author: PublicKey) async throws -> Value
    ) async throws -> Value {
        let author = try await signer.publicKey()
        let key = ReplaceableKey(author: author, kind: kind)

        try await waitForTurn(at: key)
        defer { passTurn(at: key) }
        try Task.checkCancellation()

        do {
            return try await change(author)
        } catch EditError.replacedWhileSigning {
            // Once more, from what is there now. If the same happens again
            // the caller is told: a signer is not asked a third time.
            return try await change(author)
        }
    }

    /// Waits until no other change to the event at `key` is under way.
    ///
    /// - Throws: `CancellationError` if the task is cancelled first. The turn
    ///   was not taken then, and is not to be passed on.
    private func waitForTurn(at key: ReplaceableKey) async throws {
        guard waitingChanges[key] != nil else {
            waitingChanges[key] = []
            return
        }

        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waitingChanges[key, default: []].append(WaitingChange(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.abandonTurn(id, at: key) }
        }
    }

    /// Takes a cancelled change out of the line. If its turn came first, it
    /// is no longer in the line, and gives the turn up itself.
    private func abandonTurn(_ id: UUID, at key: ReplaceableKey) {
        guard let index = waitingChanges[key]?.firstIndex(where: { $0.id == id }) else { return }
        waitingChanges[key]?.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    /// Gives the turn at `key` to the change that has waited longest.
    private func passTurn(at key: ReplaceableKey) {
        guard var waiting = waitingChanges[key], !waiting.isEmpty else {
            waitingChanges[key] = nil
            return
        }
        let next = waiting.removeFirst()
        waitingChanges[key] = waiting
        next.continuation.resume()
    }

    /// Has `template` signed and publishes it as the next version of
    /// `current`.
    ///
    /// The template says when it was made, and that is before the signer was
    /// asked. A signer that is a person on another device may answer minutes
    /// later, and the account's other apps do not wait: if one of them
    /// replaced the event in the meantime, what was signed here is built on
    /// a version that no longer stands. Relays that have the newer one would
    /// drop it, and a relay that does not would take it — and with it lose
    /// what the other app changed. So after a long wait the relays are asked
    /// again, and if the event was replaced nothing is published.
    ///
    /// - Parameters:
    ///   - template: The next version
    ///   - current: The version it was built on, or `nil` if there was none
    ///   - signer: Who signs it
    ///   - author: The signer's public key
    /// - Returns: The published event
    /// - Throws: ``EditError/replacedWhileSigning`` if the event was replaced
    ///   while the signer was waited for; ``SignerError`` if what the signer
    ///   returned is not the template, signed by `author`; whatever the
    ///   signer throws; `NostrError.networkError` if no relay took the event.
    private func publish(
        _ template: UnsignedEvent,
        replacing current: NostrEvent?,
        signer: any NostrSigner,
        as author: PublicKey
    ) async throws -> NostrEvent {
        let key = ReplaceableKey(author: author, kind: template.kind)
        // Remembered before the signer is asked: a second look at the relays
        // must not come back with less than the first.
        newestKnown[key] = current

        let asked = ContinuousClock.now
        let event = try await signer.signChecked(template, as: author)

        if ContinuousClock.now - asked > signerPatience,
           let newest = try? await currentEvent(ofKind: template.kind, by: author),
           newest.id != current?.id {
            throw EditError.replacedWhileSigning
        }

        try await relayPool.publish(event: event)
        newestKnown[key] = event
        return event
    }

    /// The newest version of a replaceable event that the pool's relays hold
    /// — or that this manager published itself, if that is newer — and
    /// whether every relay got to the end of what it has.
    private func newestEvent(
        ofKind kind: Int,
        by author: PublicKey
    ) async throws -> (event: NostrEvent?, isComplete: Bool) {
        let (events, isComplete) = try await relayPool.fetchStoredEvents(
            matching: [Filter(authors: [author], kinds: [kind], limit: 1)],
            timeout: lookupTimeout
        )

        // The next version of an event is built on this one and signed, so
        // it has to be the author's own whatever the pool was told to check.
        let verified = relayPool.configuration.verifiesEvents
        let held = events.filter {
            $0.kind == kind && $0.pubkey == author && (verified || (try? KeyPair.verifyEvent($0)) == true)
        }

        // Read after the relays have answered: a change that was published
        // while they were asked counts too.
        let known = newestKnown[ReplaceableKey(author: author, kind: kind)]
        return ((held + [known].compactMap(\.self)).newestVersion, isComplete)
    }

    /// The newest event of a replaceable kind by `author`: the one a new
    /// event of that kind would take the place of.
    ///
    /// - Returns: The event, or `nil` if every relay says there is none.
    /// - Throws: `NostrError.networkError` if none was found and not every
    ///   relay finished answering. Whether there is one cannot then be told,
    ///   and what is built on "there is none" would erase it.
    private func currentEvent(ofKind kind: Int, by author: PublicKey) async throws -> NostrEvent? {
        let (newest, isComplete) = try await newestEvent(ofKind: kind, by: author)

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
    ///
    /// The domain's document is fetched as NIP-05 requires: over HTTPS,
    /// without following a redirect, and without reading more than a
    /// well-known document can reasonably weigh.
    ///
    /// - Parameters:
    ///   - identifier: The NIP-05 identifier (e.g., "alice@example.com")
    ///   - pubkey: The public key to verify
    ///   - forceRefresh: Whether to bypass cache
    /// - Returns: Whether the domain names `pubkey` for the identifier, and
    ///   the relays it lists for the key
    /// - Throws: `NostrError.invalidNIP05` if `identifier` is not one; an
    ///   error if the domain could not be asked or did not answer with a
    ///   NIP-05 document. "Could not find out" is not "not verified", and is
    ///   not remembered as such.
    public func verifyNIP05(
        identifier: String,
        pubkey: PublicKey,
        forceRefresh: Bool = false
    ) async throws -> NIP05Verification {
        let name = try NostrNIP05Identifier(identifier: identifier)
        let cacheKey = "\(name.identifier):\(pubkey.lowercased())"

        // Check cache
        if !forceRefresh, let cached = nip05Cache[cacheKey] {
            return cached
        }

        let document = try await nip05Verifier.fetchWellKnownResponse(for: name)
        let relays = document.relayURLs(for: pubkey)

        let verification = NIP05Verification(
            identifier: identifier,
            pubkey: pubkey,
            relays: relays.isEmpty ? nil : relays,
            verified: document.publicKey(for: name.localPart) == pubkey.lowercased()
        )

        nip05Cache.store(verification, for: cacheKey)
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
        if !forceRefresh, let cached = contactListCache[pubkey] {
            return cached
        }

        // Find the most recent contact list
        let event = try await currentEvent(ofKind: EventKind.followList.rawValue, by: pubkey)

        // An empty contact list if there is none
        let contactList = event.flatMap(ContactList.init(from:)) ?? ContactList(pubkey: pubkey)
        contactListCache.store(contactList, for: pubkey)
        return contactList
    }

    /// Updates the signer's contact list
    ///
    /// `contacts` is the whole list: whoever is not in it is unfollowed. To
    /// add or remove one contact, ``follow(_:signer:)`` and
    /// ``unfollow(_:signer:)`` are safer, because they start from the list as
    /// it stands on the relays rather than from a copy.
    ///
    /// What the present list says about a contact that stays — a relay, a
    /// pet name — is kept, as is anything else the list carries.
    ///
    /// - Parameters:
    ///   - contacts: Set of public keys to follow
    ///   - relayList: Relay usage preferences. If empty, the list's present
    ///     ones are kept.
    ///   - signer: Who signs the list
    /// - Returns: The contact list event
    @discardableResult
    public func updateContactList(
        contacts: Set<PublicKey>,
        relayList: [String: ContactList.RelayUsage] = [:],
        signer: any NostrSigner
    ) async throws -> NostrEvent {
        let kind = EventKind.followList.rawValue
        let event = try await changingEvent(ofKind: kind, signer: signer) { author in
            // The list as it stands, to carry over what it says. The caller
            // has named everyone who is to be on it, so not being able to
            // read it is no reason not to publish.
            let current = try? await currentEvent(ofKind: kind, by: author)
            let template = try Self.contactListTemplate(contacts: contacts, relayList: relayList, replacing: current)
            return try await publish(template, replacing: current, signer: signer, as: author)
        }
        rememberContactList(event)
        return event
    }

    /// Updates the contact list of an identity in the key store.
    ///
    /// The same as ``updateContactList(contacts:relayList:signer:)``, signed
    /// with the identity's key.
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
        try await updateContactList(
            contacts: contacts,
            relayList: relayList,
            signer: try await signer(forStoredIdentity: identity)
        )
    }

    /// Follows a user: adds them to the signer's contact list.
    ///
    /// The list is read from the relays first, and nothing is published — and
    /// the signer not asked — if the user is on it already.
    ///
    /// - Parameters:
    ///   - pubkey: The public key to follow
    ///   - signer: Who signs the list
    /// - Throws: `NostrError.networkError` if the contact list as it now
    ///   stands could not be read. Adding one contact to a list that could
    ///   not be seen would publish a list of one.
    ///   ``EditError/replacedWhileSigning`` if the list kept being replaced
    ///   while the signer was waited for.
    public func follow(
        _ pubkey: PublicKey,
        signer: any NostrSigner
    ) async throws {
        try Validation.validatePublicKey(pubkey)
        try await changeContacts(signer: signer) { $0.insert(pubkey.lowercased()) }
    }

    /// Follows a user with an identity in the key store. The same as
    /// ``follow(_:signer:)``, signed with the identity's key.
    ///
    /// - Parameters:
    ///   - pubkey: The public key to follow
    ///   - identity: Identity to use for signing
    public func follow(
        _ pubkey: PublicKey,
        using identity: String
    ) async throws {
        try await follow(pubkey, signer: try await signer(forStoredIdentity: identity))
    }

    /// Unfollows a user: removes them from the signer's contact list.
    ///
    /// The list is read from the relays first, and nothing is published — and
    /// the signer not asked — if the user is not on it.
    ///
    /// - Parameters:
    ///   - pubkey: The public key to unfollow
    ///   - signer: Who signs the list
    /// - Throws: `NostrError.networkError` if the contact list as it now
    ///   stands could not be read. ``EditError/replacedWhileSigning`` if the
    ///   list kept being replaced while the signer was waited for.
    public func unfollow(
        _ pubkey: PublicKey,
        signer: any NostrSigner
    ) async throws {
        try await changeContacts(signer: signer) { $0.remove(pubkey.lowercased()) }
    }

    /// Unfollows a user with an identity in the key store. The same as
    /// ``unfollow(_:signer:)``, signed with the identity's key.
    ///
    /// - Parameters:
    ///   - pubkey: The public key to unfollow
    ///   - identity: Identity to use for signing
    public func unfollow(
        _ pubkey: PublicKey,
        using identity: String
    ) async throws {
        try await unfollow(pubkey, signer: try await signer(forStoredIdentity: identity))
    }

    /// Makes a change to the contact list as it stands on the relays.
    private func changeContacts(
        signer: any NostrSigner,
        _ change: (inout Set<PublicKey>) -> Void
    ) async throws {
        let kind = EventKind.followList.rawValue
        let event: NostrEvent? = try await changingEvent(ofKind: kind, signer: signer) { author in
            let current = try await currentEvent(ofKind: kind, by: author)

            let contacts = current.flatMap(ContactList.init(from:))?.contacts ?? []
            var changed = contacts
            change(&changed)
            guard changed != contacts else { return nil }

            let template = try Self.contactListTemplate(contacts: changed, relayList: [:], replacing: current)
            return try await publish(template, replacing: current, signer: signer, as: author)
        }

        if let event {
            rememberContactList(event)
        }
    }

    private func rememberContactList(_ event: NostrEvent) {
        if let contactList = ContactList(from: event) {
            contactListCache.store(contactList, for: event.pubkey)
        }
    }

    /// The contact list for following `contacts`, built on the one it
    /// replaces and ready for a signer.
    ///
    /// A contact who was on the list keeps their tag as it is, relay and pet
    /// name included; a new one is added with nothing but their key. Tags
    /// that are not contacts are kept, and so is the content unless
    /// `relayList` has something to put in its place.
    static func contactListTemplate(
        contacts: Set<PublicKey>,
        relayList: [String: ContactList.RelayUsage],
        replacing current: NostrEvent?
    ) throws -> UnsignedEvent {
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

        return UnsignedEvent(
            kind: EventKind.followList.rawValue,
            content: content,
            tags: tags,
            createdAt: replacementDate(after: current)
        )
    }

    // MARK: - User Lists (NIP-51)

    /// Fetches user lists
    ///
    /// A list comes back with its public items. Whether it has private ones
    /// as well is what ``UserList/encrypted`` says; only the list's owner can
    /// read those, with ``decryptListItems(from:signer:)``.
    ///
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
            if !forceRefresh, let cached = listCache[ListKey(owner: pubkey, type: type)] {
                lists[type] = cached.map { Self.userList(from: $0, type: type) }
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
            // The most recent event for this list type, a version this
            // manager published itself included.
            let known = newestKnown[ReplaceableKey(author: pubkey, kind: type.eventKind)]
            let held = events.filter { $0.kind == type.eventKind && $0.pubkey == pubkey }

            if let event = (held + [known].compactMap(\.self)).newestVersion {
                lists[type] = Self.userList(from: event, type: type)
                listCache.store(event, for: ListKey(owner: pubkey, type: type))
            } else if isComplete {
                // Every relay says there is none.
                listCache.store(nil, for: ListKey(owner: pubkey, type: type))
            }
        }

        return lists
    }

    /// Sets the items of one of the signer's lists.
    ///
    /// A list has two parts: public items, in the event's tags, and private
    /// ones, encrypted to the list's own author in its content (NIP-51).
    /// This sets one part and leaves the other as it is: `items` take the
    /// place of the public items, or with `encrypted` of the private ones.
    /// The list is read from the relays first, so that the part that is not
    /// set, and tags this library has no name for, are carried over.
    ///
    /// To add or remove one item, ``add(_:to:privately:signer:)`` and
    /// ``remove(_:from:signer:)`` are safer, because they start from the list
    /// as it stands on the relays rather than from a copy.
    ///
    /// - Parameters:
    ///   - type: The list type
    ///   - items: List items
    ///   - name: Optional list name. With `nil` the list keeps the name it
    ///     has.
    ///   - encrypted: Whether to keep the items private. They are then
    ///     encrypted to the list's own author and left out of the event's
    ///     public tags; if they cannot be encrypted, nothing is published.
    ///   - signer: Who signs the list, and encrypts its private part
    /// - Returns: The list event
    /// - Throws: `NostrError.networkError` if the list as it now stands could
    ///   not be read. With `encrypted`, an error if the private part it has
    ///   cannot be decrypted: what is in it cannot then be carried over.
    ///   ``EditError/replacedWhileSigning`` if the list kept being replaced
    ///   while the signer was waited for.
    @discardableResult
    public func updateUserList(
        type: ListType,
        items: [UserList.ListItem],
        name: String? = nil,
        encrypted: Bool = false,
        signer: any NostrSigner
    ) async throws -> NostrEvent {
        let event = try await changingEvent(ofKind: type.eventKind, signer: signer) { author in
            let current = try await currentEvent(ofKind: type.eventKind, by: author)
            let template = try await Self.listTemplate(
                type: type,
                items: items,
                name: name,
                encrypted: encrypted,
                replacing: current,
                signer: signer
            )
            return try await publish(template, replacing: current, signer: signer, as: author)
        }

        // Update cache
        listCache.store(event, for: ListKey(owner: event.pubkey, type: type))
        return event
    }

    /// Sets the items of a list of an identity in the key store.
    ///
    /// The same as ``updateUserList(type:items:name:encrypted:signer:)``,
    /// signed and encrypted with the identity's key.
    ///
    /// - Parameters:
    ///   - type: The list type
    ///   - items: List items
    ///   - name: Optional list name
    ///   - encrypted: Whether to keep the items private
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
        try await updateUserList(
            type: type,
            items: items,
            name: name,
            encrypted: encrypted,
            signer: try await signer(forStoredIdentity: identity)
        )
    }

    /// Adds an item to one of the signer's lists: a bookmark, a muted word,
    /// a community.
    ///
    /// The list is read from the relays first and the item added to it.
    /// Everything else on the list stays as it is: the other items, public
    /// and private, and tags this library has no name for. Nothing is
    /// published — and the signer not asked to sign — if the item is on the
    /// list already, in public or in private.
    ///
    /// - Parameters:
    ///   - item: The item to add
    ///   - type: The list to add it to
    ///   - privately: Whether the item goes into the list's private part,
    ///     which only its owner can read, rather than into its tags
    ///   - signer: Who signs the list, and reads and writes its private part
    /// - Throws: `NostrError.networkError` if the list as it now stands could
    ///   not be read. Adding to a list that could not be seen would publish
    ///   a list of one. With `privately`, an error if the private part
    ///   cannot be decrypted. ``EditError/replacedWhileSigning`` if the list
    ///   kept being replaced while the signer was waited for.
    public func add(
        _ item: UserList.ListItem,
        to type: ListType,
        privately: Bool = false,
        signer: any NostrSigner
    ) async throws {
        try await changeList(type, signer: signer) { current in
            try await Self.listTemplate(adding: item, to: type, privately: privately, in: current, signer: signer)
        }
    }

    /// Adds an item to a list of an identity in the key store. The same as
    /// ``add(_:to:privately:signer:)``, signed with the identity's key.
    ///
    /// - Parameters:
    ///   - item: The item to add
    ///   - type: The list to add it to
    ///   - privately: Whether the item goes into the list's private part
    ///   - identity: Identity to use for signing
    public func add(
        _ item: UserList.ListItem,
        to type: ListType,
        privately: Bool = false,
        using identity: String
    ) async throws {
        try await add(item, to: type, privately: privately, signer: try await signer(forStoredIdentity: identity))
    }

    /// Removes an item from one of the signer's lists.
    ///
    /// The list is read from the relays first and the item removed from it,
    /// from its public part and from its private one. Everything else on the
    /// list stays as it is. Nothing is published if the item is not on the
    /// list.
    ///
    /// - Parameters:
    ///   - item: The item to remove. What makes it this item is what it
    ///     names — a public key, an event, a word; the relay or pet name it
    ///     is given with plays no part.
    ///   - type: The list to remove it from
    ///   - signer: Who signs the list, and reads and writes its private part
    /// - Throws: `NostrError.networkError` if the list as it now stands could
    ///   not be read. An error if the item is not in the public part and the
    ///   private part cannot be decrypted: it cannot then be told whether
    ///   there is anything to remove. ``EditError/replacedWhileSigning`` if
    ///   the list kept being replaced while the signer was waited for.
    public func remove(
        _ item: UserList.ListItem,
        from type: ListType,
        signer: any NostrSigner
    ) async throws {
        try await changeList(type, signer: signer) { current in
            try await Self.listTemplate(removing: item, from: type, in: current, signer: signer)
        }
    }

    /// Removes an item from a list of an identity in the key store. The same
    /// as ``remove(_:from:signer:)``, signed with the identity's key.
    ///
    /// - Parameters:
    ///   - item: The item to remove
    ///   - type: The list to remove it from
    ///   - identity: Identity to use for signing
    public func remove(
        _ item: UserList.ListItem,
        from type: ListType,
        using identity: String
    ) async throws {
        try await remove(item, from: type, signer: try await signer(forStoredIdentity: identity))
    }

    /// Publishes the list that `next` makes of the one on the relays, if it
    /// makes a different one.
    private func changeList(
        _ type: ListType,
        signer: any NostrSigner,
        _ next: (_ current: NostrEvent?) async throws -> UnsignedEvent?
    ) async throws {
        let event: NostrEvent? = try await changingEvent(ofKind: type.eventKind, signer: signer) { author in
            let current = try await currentEvent(ofKind: type.eventKind, by: author)
            guard let template = try await next(current) else { return nil }
            return try await publish(template, replacing: current, signer: signer, as: author)
        }

        if let event {
            listCache.store(event, for: ListKey(owner: event.pubkey, type: type))
        }
    }

    // MARK: - Muting

    /// Checks if a user is muted
    ///
    /// Only the public part of the mute list can be looked at here. A user
    /// who was muted privately — the part of the list only its owner can
    /// decrypt — is not reported as muted. The owner asks with
    /// ``isMuted(_:signer:)``.
    ///
    /// - Parameters:
    ///   - pubkey: The pubkey to check
    ///   - mutedBy: The user doing the muting
    /// - Returns: Whether the user is muted
    public func isMuted(
        _ pubkey: PublicKey,
        by mutedBy: PublicKey
    ) async throws -> Bool {
        guard let muteList = try await fetchUserLists(pubkey: mutedBy, types: [.mute])[.mute] else {
            return false
        }
        return Self.isMuted(pubkey, in: muteList.items)
    }

    /// Checks whether the signer has muted a user, in public or in private.
    ///
    /// The private part of a mute list is decrypted once and remembered for
    /// as long as the list stays as it is, so asking about one user after
    /// another does not ask the signer each time.
    ///
    /// - Parameters:
    ///   - pubkey: The pubkey to check
    ///   - signer: The user doing the muting
    /// - Returns: Whether the user is muted
    /// - Throws: If the user is not in the public part and the private part
    ///   cannot be decrypted
    public func isMuted(
        _ pubkey: PublicKey,
        signer: any NostrSigner
    ) async throws -> Bool {
        let owner = try await signer.publicKey()
        guard let muteList = try await fetchUserLists(pubkey: owner, types: [.mute])[.mute] else {
            return false
        }
        if Self.isMuted(pubkey, in: muteList.items) {
            return true
        }
        return Self.isMuted(pubkey, in: try await decryptListItems(from: muteList, signer: signer))
    }

    private static func isMuted(_ pubkey: PublicKey, in items: [UserList.ListItem]) -> Bool {
        items.contains { item in
            if case .pubkey(let muted, _, _) = item {
                return muted == pubkey.lowercased()
            }
            return false
        }
    }

    /// Adds a user to the signer's mute list
    ///
    /// The list is read from the relays first and the user added to it.
    /// Everything else on the list stays as it is: the other entries, public
    /// and private, and tags this library has no name for.
    ///
    /// - Parameters:
    ///   - pubkey: The pubkey to mute
    ///   - privately: Whether to mute in the part of the list only its owner
    ///     can read, so that nobody else learns of it
    ///   - signer: Who signs the list
    /// - Throws: `NostrError.networkError` if the mute list as it now stands
    ///   could not be read. Adding to a list that could not be seen would
    ///   publish a list of one.
    public func mute(
        _ pubkey: PublicKey,
        privately: Bool = false,
        signer: any NostrSigner
    ) async throws {
        try Validation.validatePublicKey(pubkey)
        try await add(.pubkey(pubkey.lowercased(), relay: nil, petname: nil), to: .mute, privately: privately, signer: signer)
    }

    /// Adds a user to the mute list of an identity in the key store. The
    /// same as ``mute(_:privately:signer:)``, signed with the identity's
    /// key.
    ///
    /// - Parameters:
    ///   - pubkey: The pubkey to mute
    ///   - privately: Whether to mute in the part of the list only its owner
    ///     can read
    ///   - identity: Identity to use for signing
    public func mute(
        _ pubkey: PublicKey,
        privately: Bool = false,
        using identity: String
    ) async throws {
        try await mute(pubkey, privately: privately, signer: try await signer(forStoredIdentity: identity))
    }

    /// Removes a user from the signer's mute list
    ///
    /// The list is read from the relays first and the user removed from it,
    /// from its public part and from its private one. Everything else on the
    /// list stays as it is.
    ///
    /// - Parameters:
    ///   - pubkey: The pubkey to unmute
    ///   - signer: Who signs the list
    /// - Throws: `NostrError.networkError` if the mute list as it now stands
    ///   could not be read.
    public func unmute(
        _ pubkey: PublicKey,
        signer: any NostrSigner
    ) async throws {
        try await remove(.pubkey(pubkey.lowercased(), relay: nil, petname: nil), from: .mute, signer: signer)
    }

    /// Removes a user from the mute list of an identity in the key store.
    /// The same as ``unmute(_:signer:)``, signed with the identity's key.
    ///
    /// - Parameters:
    ///   - pubkey: The pubkey to unmute
    ///   - identity: Identity to use for signing
    public func unmute(
        _ pubkey: PublicKey,
        using identity: String
    ) async throws {
        try await unmute(pubkey, signer: try await signer(forStoredIdentity: identity))
    }

    // MARK: - List Events

    /// Whether a tag names what `item` names: the same kind of thing and the
    /// same value, whatever else the tag says about it.
    private static func naming(_ item: UserList.ListItem) -> ([String]) -> Bool {
        var spellings: Set<[String]> = [Array(item.tag.prefix(2))]
        // A URL is a `relay` tag in a list of relays and an `r` tag
        // everywhere else, and this library once wrote `r` in both.
        if case .relay(let url) = item {
            spellings.insert(["r", url])
        }
        return { $0.count >= 2 && spellings.contains(Array($0.prefix(2))) }
    }

    /// The next version of a list whose items are set: the list it replaces
    /// with `items` in place of its public items, or with `encrypted` of its
    /// private ones, ready for a signer.
    ///
    /// The other part stays as it is, and so do the tags that are not items
    /// this library can read, in the part that is set as well. If the items
    /// cannot be encrypted this throws: a list its owner asked to keep
    /// private is not written in the clear instead.
    static func listTemplate(
        type: ListType,
        items: [UserList.ListItem],
        name: String?,
        encrypted: Bool,
        replacing current: NostrEvent?,
        signer: any NostrSigner
    ) async throws -> UnsignedEvent {
        let isItem: ([String]) -> Bool = { UserList.ListItem(fromTag: $0) != nil }
        let itemTags = items.map { $0.tag(in: type) }

        var tags = current?.tags ?? []
        var content = current?.content ?? ""

        if let name {
            tags.removeAll { $0.first == "name" }
            tags.insert(["name", name], at: 0)
        }

        if encrypted {
            let kept = try await NIP51.decryptPrivateItems(from: content, signer: signer).filter { !isItem($0) }
            content = try await NIP51.encryptPrivateItems(kept + itemTags, signer: signer)
        } else {
            tags = tags.filter { !isItem($0) } + itemTags
        }

        return UnsignedEvent(
            kind: type.eventKind,
            content: content,
            tags: tags,
            createdAt: replacementDate(after: current)
        )
    }

    /// The list with `item` added to it, or `nil` if `item` is on it
    /// already, in public or in private.
    ///
    /// - Throws: With `privately`, if the private part cannot be decrypted:
    ///   it cannot then be added to.
    static func listTemplate(
        adding item: UserList.ListItem,
        to type: ListType,
        privately: Bool = false,
        in current: NostrEvent?,
        signer: any NostrSigner
    ) async throws -> UnsignedEvent? {
        let isEntry = naming(item)
        let tags = current?.tags ?? []
        let content = current?.content ?? ""

        // Looked at first: the public part says so without a signer.
        guard !tags.contains(where: isEntry) else { return nil }

        if privately {
            let privateTags = try await NIP51.decryptPrivateItems(from: content, signer: signer)
            guard !privateTags.contains(where: isEntry) else { return nil }

            return UnsignedEvent(
                kind: type.eventKind,
                content: try await NIP51.encryptPrivateItems(privateTags + [item.tag(in: type)], signer: signer),
                tags: tags,
                createdAt: replacementDate(after: current)
            )
        }

        // The private part is only looked at. If it cannot be read, the
        // worst that follows is an item listed twice.
        let privateTags = (try? await NIP51.decryptPrivateItems(from: content, signer: signer)) ?? []
        guard !privateTags.contains(where: isEntry) else { return nil }

        return UnsignedEvent(
            kind: type.eventKind,
            content: content,
            tags: tags + [item.tag(in: type)],
            createdAt: replacementDate(after: current)
        )
    }

    /// The list with `item` taken off it, or `nil` if `item` is not on it.
    ///
    /// - Throws: If `item` is not in the public part and the private part
    ///   cannot be decrypted: it cannot then be told whether there is
    ///   anything to take off.
    static func listTemplate(
        removing item: UserList.ListItem,
        from type: ListType,
        in current: NostrEvent?,
        signer: any NostrSigner
    ) async throws -> UnsignedEvent? {
        guard let current else { return nil }
        let isEntry = naming(item)

        let tags = current.tags.filter { !isEntry($0) }
        let wasPublic = tags.count != current.tags.count

        let privateTags: [[String]]
        do {
            privateTags = try await NIP51.decryptPrivateItems(from: current.content, signer: signer)
        } catch where wasPublic {
            // Unreadable, but the item was in the public part, and that much
            // can be done.
            privateTags = []
        }
        let remaining = privateTags.filter { !isEntry($0) }
        let wasPrivate = remaining.count != privateTags.count

        guard wasPublic || wasPrivate else { return nil }

        // The private part is rewritten only if the item was in it. What
        // need not be touched is not put through a decryption and back.
        return UnsignedEvent(
            kind: type.eventKind,
            content: wasPrivate ? try await NIP51.encryptPrivateItems(remaining, signer: signer) : current.content,
            tags: tags,
            createdAt: replacementDate(after: current)
        )
    }

    // MARK: - Private List Items

    /// The items of a list, the ones only its owner can read included.
    ///
    /// - Parameters:
    ///   - list: A list of the signer's own
    ///   - signer: The list's owner
    /// - Returns: The list's public items, followed by its private ones. If
    ///   the list was replaced since `list` was fetched, they are those of
    ///   the version that now stands.
    /// - Throws: `NostrError.networkError` if the list's event could not be
    ///   fetched; `NostrError.notPermitted` if the list is not the signer's;
    ///   an error if the private part cannot be decrypted
    public func decryptListItems(
        from list: UserList,
        signer: any NostrSigner
    ) async throws -> [UserList.ListItem] {
        guard list.encrypted else {
            return list.items
        }

        guard let event = try await event(of: list) else {
            return list.items // Return public items only
        }

        // Public items first, then the ones only the owner can read.
        return Self.userList(from: event, type: list.type).items
            + (try await privateTags(of: event, signer: signer)).compactMap(UserList.ListItem.init(fromTag:))
    }

    /// Decrypts list items from an encrypted list
    /// - Parameters:
    ///   - list: The encrypted list
    ///   - keyPair: Key pair to use for decryption
    /// - Returns: Decrypted list items
    public func decryptListItems(
        from list: UserList,
        using keyPair: KeyPair
    ) async throws -> [UserList.ListItem] {
        try await decryptListItems(from: list, signer: KeyPairSigner(keyPair))
    }

    /// The event a list was read from: the cached one if `list` is that
    /// version, otherwise the newest on the relays.
    private func event(of list: UserList) async throws -> NostrEvent? {
        if let cached = listCache[ListKey(owner: list.pubkey, type: list.type)] ?? nil,
           cached.createdAt == Int64(list.lastUpdated.timeIntervalSince1970) {
            return cached
        }
        return try await currentEvent(ofKind: list.type.eventKind, by: list.pubkey)
    }

    /// The tags in the private part of a list — its encrypted content — as
    /// they are, including ones this library has no name for.
    private func privateTags(of event: NostrEvent, signer: any NostrSigner) async throws -> [[String]] {
        guard !event.content.isEmpty else { return [] }

        // A list's private part is encrypted to its author and to nobody
        // else. Saying so here spares a signer on another device a request
        // it can only fail, and keeps what was decrypted for the owner from
        // being handed to anyone who asks.
        guard try await signer.publicKey() == event.pubkey else {
            throw NostrError.notPermitted(
                operation: "reading a list's private items",
                reason: "Only the list's owner can decrypt them"
            )
        }

        if let cached = privateItemsCache[event.id] {
            return cached
        }
        let tags = try await NIP51.decryptPrivateItems(from: event.content, signer: signer)
        privateItemsCache.store(tags, for: event.id)
        return tags
    }

    /// Reads a list from its event: its public items, its name, and whether
    /// it has a private part.
    private static func userList(from event: NostrEvent, type: ListType) -> UserList {
        let name = ["name", "title"].lazy
            .compactMap { tagName in event.tags.first { $0.count >= 2 && $0[0] == tagName }?[1] }
            .first

        return UserList(
            type: type,
            pubkey: event.pubkey,
            name: name,
            items: event.tags.compactMap(UserList.ListItem.init(fromTag:)),
            // The private part can only be read by the list's owner, with
            // ``decryptListItems(from:signer:)``.
            encrypted: !event.content.isEmpty,
            lastUpdated: Date(timeIntervalSince1970: TimeInterval(event.createdAt))
        )
    }
}

// MARK: - Profile Badges (NIP-58)

extension ProfileManager {

    /// Badge definition
    public struct Badge: Sendable {
        /// The badge's address: `30009:<issuer>:<identifier>`
        public let id: String

        /// The badge's name, or its identifier if its definition gives it
        /// none or could not be found
        public let name: String
        public let description: String?
        public let image: String?

        /// A small version of the image, for a list or next to a name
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

    /// Fetches the badges a user was awarded
    ///
    /// An award counts if it was made by whoever defined the badge (NIP-58).
    /// Anyone can publish an event that "awards" somebody else's badge; such
    /// events are left out.
    ///
    /// - Parameter pubkey: The user's public key
    /// - Returns: The awards, newest first
    public func fetchBadges(for pubkey: PublicKey) async throws -> [BadgeAward] {
        let events = try await relayPool.fetchEvents(
            matching: [.badgeAwards(recipients: [pubkey])],
            timeout: lookupTimeout
        )

        let awards = events
            .compactMap(NIP58.parseBadgeAward(from:))
            .filter { $0.awardedTo.contains(pubkey) }
        guard !awards.isEmpty else { return [] }

        let definitions = try await badgeDefinitions(at: Set(awards.map(\.badgeReference)))

        return awards
            .sorted { $0.event.createdAt == $1.event.createdAt ? $0.event.id < $1.event.id : $0.event.createdAt > $1.event.createdAt }
            .map { award in
                let definition = definitions[award.badgeReference]
                return BadgeAward(
                    badge: Badge(
                        id: award.badgeReference,
                        name: definition?.name ?? Self.badgeIdentifier(in: award.badgeReference),
                        description: definition?.description,
                        image: definition?.image,
                        thumbImage: definition?.thumbnail(forWidth: Self.badgeThumbnailWidth)?.url
                    ),
                    awardedTo: pubkey,
                    awardedBy: award.awarder,
                    awardedAt: award.awardedAt
                )
            }
    }

    /// The width in pixels a badge's thumbnail is picked for: a badge in a
    /// list or next to a name, on a screen with three pixels to the point.
    private static let badgeThumbnailWidth = 128

    /// The identifier in a badge's address `30009:<issuer>:<identifier>`.
    private static func badgeIdentifier(in coordinate: String) -> String {
        coordinate
            .split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            .last
            .map(String.init) ?? coordinate
    }

    /// The definitions of the badges at `coordinates`, each as it now
    /// stands, by coordinate. A badge whose definition no relay has is not
    /// in the result.
    private func badgeDefinitions(at coordinates: Set<String>) async throws -> [String: NIP58.BadgeDefinition] {
        let issuers = Set(coordinates.compactMap(NIP58.issuer(ofBadgeAt:)))
        guard !issuers.isEmpty else { return [:] }

        // One request for all of them. It also matches a badge of one
        // issuer that has the identifier of another's, which is then not
        // among the coordinates asked for.
        let events = try await relayPool.fetchEvents(
            matching: [.badgeDefinitions(
                issuers: issuers.sorted(),
                identifiers: Set(coordinates.map(Self.badgeIdentifier(in:))).sorted()
            )],
            timeout: lookupTimeout
        )

        // A definition can be published again, and relays do not all learn
        // of it: the newest version is the badge.
        return Dictionary(grouping: events.compactMap(NIP58.parseBadgeDefinition(from:)), by: \.coordinate)
            .filter { coordinates.contains($0.key) }
            .compactMapValues { versions in
                versions.max { older, newer in newer.event.replaces(older.event) }
            }
    }
}
