import Foundation
import CoreNostr
import CryptoKit

/// High-level encryption manager that provides various encryption schemes for NOSTR.
///
/// EncryptionManager supports multiple encryption methods including:
/// - NIP-04 (deprecated but still supported for compatibility)
/// - NIP-44 (modern encryption standard)
/// - NIP-59 (gift wrap for anonymous events)
/// - Group encryption with a key the members share
/// - Messages sent from one-time keys
///
/// ## Example
/// ```swift
/// let encryption = EncryptionManager(keyStore: keyStore)
/// 
/// // Send an encrypted message
/// let encrypted = try await encryption.encrypt(
///     message: "Secret message",
///     to: recipientPubkey,
///     from: "main",
///     method: .nip44
/// )
/// 
/// // Create a gift-wrapped event
/// let giftWrapped = try await encryption.giftWrap(
///     event: event,
///     to: recipientPubkey,
///     from: "anon"
/// )
/// ```
public actor EncryptionManager {
    
    // MARK: - Types
    
    /// Encryption methods available
    public enum EncryptionMethod: String, CaseIterable, Sendable {
        case nip04 = "NIP-04"
        case nip44 = "NIP-44"
        case custom = "Custom"
        
        public var eventKind: Int {
            switch self {
            case .nip04:
                return 4 // Encrypted direct message
            case .nip44:
                return 13 // Kind 13 for NIP-44 sealed messages
            case .custom:
                return 30078 // Custom encrypted content
            }
        }
        
        public var isDeprecated: Bool {
            self == .nip04
        }
    }
    
    /// A run of messages to one recipient, each sent from a key of its own.
    ///
    /// Whoever watches relays cannot link such messages to the sender's
    /// identity, or to one another. That is all a session does. It is not
    /// forward secrecy: every message is encrypted to the recipient's
    /// long-term key, and whoever obtains that key later reads them all. Nor
    /// does the recipient learn who wrote a message, unless the message says
    /// so. To write privately as an identity, use
    /// ``EncryptionManager/giftWrap(event:to:from:)``.
    public struct EncryptionSession: Sendable {
        public let id: String
        public let localIdentity: String
        public let remotePublicKey: PublicKey
        /// The one-time keys used so far, in order. Their private halves are
        /// not kept: each is dropped as soon as its message is encrypted.
        public var ephemeralKeys: [EphemeralKey]
        /// How many messages the session allows.
        public let messageLimit: Int
        public let createdAt: Date
        public let expiresAt: Date
        
        /// A one-time key a message was sent from.
        public struct EphemeralKey: Codable, Sendable {
            public let publicKey: PublicKey
            public let index: Int
            public let usedAt: Date
        }
    }
    
    /// The key of an encrypted group, in the form it is handed to a member.
    ///
    /// Whoever holds it reads and writes the group's messages of that
    /// version. It travels only inside something encrypted to the member it
    /// is for — a gift wrap, say — and is kept as carefully as a private
    /// key.
    public struct GroupKey: Codable, Sendable, Equatable {
        public let groupId: String
        /// 32 random bytes.
        public let key: Data
        public let createdAt: Date
        public let members: [PublicKey]
        /// Counts up from 1 with every rotation of the group's key.
        public let version: Int
        
        public init(groupId: String, key: Data, createdAt: Date, members: [PublicKey], version: Int) {
            self.groupId = groupId
            self.key = key
            self.createdAt = createdAt
            self.members = members
            self.version = version
        }
    }
    
    /// Encrypted content with metadata
    public struct EncryptedContent: Sendable {
        public let content: String
        public let method: EncryptionMethod
        /// The one-time key the content was sent from, if it was not sent
        /// from the sender's own (see
        /// ``EncryptionManager/encryptWithSession(message:sessionId:)``).
        public let ephemeralKey: PublicKey?
        public let sessionId: String?
        
        /// Describes encrypted content, so that what was received from
        /// someone can be decrypted.
        ///
        /// - Parameters:
        ///   - content: The encrypted payload
        ///   - method: How it was encrypted
        ///   - ephemeralKey: The one-time key it was sent from, if any
        ///   - sessionId: The sender's session, if known
        public init(
            content: String,
            method: EncryptionMethod,
            ephemeralKey: PublicKey? = nil,
            sessionId: String? = nil
        ) {
            self.content = content
            self.method = method
            self.ephemeralKey = ephemeralKey
            self.sessionId = sessionId
        }
    }
    
    /// Gift wrap result
    public struct GiftWrap: Sendable {
        public let sealEvent: NostrEvent
        public let giftWrapEvent: NostrEvent
        public let ephemeralKey: KeyPair
    }
    
    // MARK: - Properties
    
    private let keyStore: SecureKeyStore
    private var sessions: [String: EncryptionSession] = [:]
    /// The keys of each group by version: the newest encrypts, all decrypt.
    private var groupKeys: [String: [Int: GroupKey]] = [:]
    private let sessionDuration: TimeInterval
    
    /// The first byte of a group message, naming how the rest is laid out.
    private static let groupMessageFormat: UInt8 = 1
    
    // MARK: - Initialization
    
    public init(keyStore: SecureKeyStore) {
        self.init(keyStore: keyStore, sessionDuration: 3600) // 1 hour
    }
    
    /// - Parameter sessionDuration: How long a session of one-time keys
    ///   lasts, in seconds
    init(keyStore: SecureKeyStore, sessionDuration: TimeInterval) {
        self.keyStore = keyStore
        self.sessionDuration = sessionDuration
    }
    
    // MARK: - Direct Encryption
    
    /// Encrypts a message to a recipient
    /// - Parameters:
    ///   - message: The message to encrypt
    ///   - recipientPublicKey: The recipient's public key
    ///   - senderIdentity: The sender's identity in the keystore
    ///   - method: Encryption method to use
    /// - Returns: Encrypted content
    public func encrypt(
        message: String,
        to recipientPublicKey: PublicKey,
        from senderIdentity: String,
        method: EncryptionMethod = .nip44
    ) async throws -> EncryptedContent {
        let senderKeyPair = try await keyStore.retrieve(identity: senderIdentity)
        
        let encryptedMessage: String
        
        switch method {
        case .nip04:
            encryptedMessage = try senderKeyPair.encrypt(
                message: message,
                to: recipientPublicKey
            )
            
        case .nip44:
            encryptedMessage = try NIP44.encrypt(
                plaintext: message,
                senderPrivateKey: senderKeyPair.privateKey,
                recipientPublicKey: recipientPublicKey
            )
            
        case .custom:
            // Custom encryption could use a different scheme
            encryptedMessage = try await customEncrypt(
                message: message,
                to: recipientPublicKey,
                from: senderKeyPair
            )
        }
        
        return EncryptedContent(
            content: encryptedMessage,
            method: method,
            ephemeralKey: nil,
            sessionId: nil
        )
    }
    
    /// Decrypts a message from a sender
    /// - Parameters:
    ///   - content: The encrypted content
    ///   - senderPublicKey: The sender's public key. Content that was sent
    ///     from a one-time key (``EncryptedContent/ephemeralKey``) is opened
    ///     with that key instead: it is the only sender its encryption
    ///     knows, and says nothing about who wrote the message.
    ///   - recipientIdentity: The recipient's identity in the keystore
    /// - Returns: Decrypted message
    public func decrypt(
        content: EncryptedContent,
        from senderPublicKey: PublicKey,
        to recipientIdentity: String
    ) async throws -> String {
        let recipientKeyPair = try await keyStore.retrieve(identity: recipientIdentity)
        let senderPublicKey = content.ephemeralKey ?? senderPublicKey
        
        switch content.method {
        case .nip04:
            return try recipientKeyPair.decrypt(
                message: content.content,
                from: senderPublicKey
            )
            
        case .nip44:
            return try NIP44.decrypt(
                payload: content.content,
                recipientPrivateKey: recipientKeyPair.privateKey,
                senderPublicKey: senderPublicKey
            )
            
        case .custom:
            return try await customDecrypt(
                content: content.content,
                from: senderPublicKey,
                to: recipientKeyPair
            )
        }
    }
    
    // MARK: - One-Time Sender Keys
    
    /// Opens a session: a run of messages to one recipient, each sent from a
    /// key of its own.
    ///
    /// See ``EncryptionSession`` for what that does and does not protect —
    /// it is not forward secrecy.
    ///
    /// - Parameters:
    ///   - remotePublicKey: The remote party's public key
    ///   - localIdentity: The identity the session is opened for. It is
    ///     recorded with the session and takes no part in the encryption.
    ///   - ephemeralKeyCount: How many messages the session allows, one
    ///     one-time key each
    /// - Returns: Session ID
    /// - Throws: `NostrError.validationError` if the public key is not one,
    ///   or the count is not positive
    @discardableResult
    public func createSession(
        with remotePublicKey: PublicKey,
        using localIdentity: String,
        ephemeralKeyCount: Int = 10
    ) async throws -> String {
        try Validation.validatePublicKey(remotePublicKey)
        guard ephemeralKeyCount > 0 else {
            throw NostrError.validationError(
                field: "ephemeralKeyCount",
                reason: "A session allows at least one message"
            )
        }
        
        removeExpiredSessions()
        
        let sessionId = UUID().uuidString
        let now = Date()
        sessions[sessionId] = EncryptionSession(
            id: sessionId,
            localIdentity: localIdentity,
            remotePublicKey: remotePublicKey,
            ephemeralKeys: [],
            messageLimit: ephemeralKeyCount,
            createdAt: now,
            expiresAt: now.addingTimeInterval(sessionDuration)
        )
        return sessionId
    }
    
    /// Encrypts a message from a one-time key of a session
    ///
    /// The key is made for this message and its private half dropped as soon
    /// as the message is encrypted. The recipient opens the result with
    /// ``decrypt(content:from:to:)``, for which it needs the content and the
    /// one-time public key (``EncryptedContent/ephemeralKey``).
    ///
    /// - Parameters:
    ///   - message: The message to encrypt
    ///   - sessionId: The session ID
    /// - Returns: Encrypted content with the one-time public key
    public func encryptWithSession(
        message: String,
        sessionId: String
    ) async throws -> EncryptedContent {
        guard var session = sessions[sessionId] else {
            throw NostrError.notFound(resource: "Encryption session \(sessionId)")
        }
        guard session.expiresAt > Date() else {
            sessions[sessionId] = nil
            throw NostrError.validationError(
                field: "session",
                reason: "Session has expired"
            )
        }
        guard session.ephemeralKeys.count < session.messageLimit else {
            throw NostrError.validationError(
                field: "ephemeralKeys",
                reason: "No unused ephemeral keys available"
            )
        }
        
        let oneTimeKey = try KeyPair.generate()
        let encrypted = try NIP44.encrypt(
            plaintext: message,
            senderPrivateKey: oneTimeKey.privateKey,
            recipientPublicKey: session.remotePublicKey
        )
        
        session.ephemeralKeys.append(
            EncryptionSession.EphemeralKey(
                publicKey: oneTimeKey.publicKey,
                index: session.ephemeralKeys.count,
                usedAt: Date()
            )
        )
        sessions[sessionId] = session
        
        return EncryptedContent(
            content: encrypted,
            method: .nip44,
            ephemeralKey: oneTimeKey.publicKey,
            sessionId: sessionId
        )
    }
    
    /// Ends a session before it runs out
    /// - Parameter sessionId: The session ID
    public func endSession(_ sessionId: String) {
        sessions[sessionId] = nil
    }
    
    // MARK: - Gift Wrap (NIP-59)
    
    /// Gift-wraps an event for a recipient (NIP-59).
    ///
    /// The event's kind, tags, content and time become an unsigned rumor;
    /// the rumor is sealed under the sender's key, and the seal wrapped
    /// under a one-time key, so that a relay sees neither who wrote it nor
    /// what it says. The result is what any NIP-59 client produces and can
    /// open.
    ///
    /// - Parameters:
    ///   - event: The event to wrap. Its author and signature are not used:
    ///     the rumor is the sender's, and a rumor is never signed.
    ///   - recipientPublicKey: The recipient's public key
    ///   - senderIdentity: The identity to seal with, or `nil` to seal with a
    ///     throwaway key, which leaves the recipient no way to tell who the
    ///     sender was
    /// - Returns: Gift wrap containing seal and gift wrap events
    public func giftWrap(
        event: NostrEvent,
        to recipientPublicKey: PublicKey,
        from senderIdentity: String? = nil
    ) async throws -> GiftWrap {
        // Create ephemeral key for the gift wrap
        let ephemeralKey = try KeyPair.generate()
        
        // Get sender key (or a throwaway one of its own for anonymous)
        let senderKey: KeyPair
        if let identity = senderIdentity {
            senderKey = try await keyStore.retrieve(identity: identity)
        } else {
            senderKey = try KeyPair.generate()
        }
        
        // Create rumor (unsigned event)
        let rumor = NostrEvent(
            pubkey: senderKey.publicKey,
            createdAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt)),
            kind: event.kind,
            tags: event.tags,
            content: event.content
        )
        
        let sealEvent = try NIP59.createSeal(
            rumor: rumor,
            senderKeyPair: senderKey,
            recipientPublicKey: recipientPublicKey
        )
        let giftWrapEvent = try NIP59.createGiftWrap(
            seal: sealEvent,
            recipientPublicKey: recipientPublicKey,
            wrappingKeyPair: ephemeralKey
        )
        
        return GiftWrap(
            sealEvent: sealEvent,
            giftWrapEvent: giftWrapEvent,
            ephemeralKey: ephemeralKey
        )
    }
    
    /// Unwraps a gift-wrapped event (NIP-59).
    ///
    /// - Parameters:
    ///   - giftWrapEvent: The gift wrap event (kind 1059)
    ///   - recipientIdentity: The recipient's identity
    /// - Returns: The rumor that was wrapped: an unsigned event (`sig` is
    ///   empty) with its id filled in, whose `pubkey` is the key that sealed
    ///   it. A rumor claiming any other author is refused, so the author can
    ///   be taken at its word.
    public func unwrapGift(
        _ giftWrapEvent: NostrEvent,
        using recipientIdentity: String
    ) async throws -> NostrEvent {
        guard giftWrapEvent.kind == EventKind.giftWrap else {
            throw NostrError.validationError(
                field: "kind",
                reason: "Not a gift wrap event"
            )
        }
        
        let recipientKey = try await keyStore.retrieve(identity: recipientIdentity)
        return try NIP59.unwrapAndOpen(giftWrapEvent, recipientKeyPair: recipientKey).rumor
    }
    
    // MARK: - Group Encryption
    
    // A group is a key its members share: messages are sealed with AES-GCM
    // under it. This is a scheme of this library, not a NIP — only apps
    // built on it read each other's group messages. It has no forward
    // secrecy, and a member is only excluded by rotating the key and not
    // handing them the new one.
    
    /// Creates a group encryption key
    ///
    /// The key exists in this manager only. Hand it to each member with
    /// ``groupKey(for:version:)``, encrypted to that member — and keep a
    /// copy the same way if the group is to outlive this manager.
    ///
    /// - Parameters:
    ///   - groupId: Unique group identifier
    ///   - members: Public keys of group members
    /// - Returns: The group ID
    /// - Throws: `NostrError.validationError` if the manager already holds
    ///   a key for a group of that id: a second key would take the first
    ///   one's place. Use ``rotateGroupKey(groupId:)`` to change it.
    @discardableResult
    public func createGroup(
        id groupId: String,
        members: [PublicKey]
    ) async throws -> String {
        guard !groupId.isEmpty else {
            throw NostrError.validationError(field: "groupId", reason: "A group needs an id")
        }
        guard groupKeys[groupId] == nil else {
            throw NostrError.validationError(
                field: "groupId",
                reason: "Group \(groupId) already has a key"
            )
        }
        
        let group = GroupKey(
            groupId: groupId,
            key: try NostrCrypto.randomBytes(count: 32),
            createdAt: Date(),
            members: members,
            version: 1
        )
        groupKeys[groupId] = [group.version: group]
        
        return groupId
    }
    
    /// The key of a group, to hand to its members
    ///
    /// - Parameters:
    ///   - groupId: The group ID
    ///   - version: The version of the key, or `nil` for the current one
    /// - Returns: The key. Send it only inside something encrypted to the
    ///   member it is for.
    public func groupKey(for groupId: String, version: Int? = nil) throws -> GroupKey {
        guard let versions = groupKeys[groupId],
              let newest = versions.keys.max(),
              let key = versions[version ?? newest] else {
            throw NostrError.notFound(resource: version.map { "Version \($0) of the key of group \(groupId)" } ?? "Group \(groupId)")
        }
        return key
    }
    
    /// Takes the key of a group that another member handed over
    ///
    /// Keys of other versions of the same group stay: the newest encrypts,
    /// every one of them decrypts what was encrypted under it.
    ///
    /// - Parameter key: The key, as ``groupKey(for:version:)`` returned it
    ///   on the other side
    /// - Throws: `NostrError.validationError` if it is not a key this
    ///   manager can use, or if the manager already holds a different key
    ///   for that version of the group
    public func importGroupKey(_ key: GroupKey) throws {
        guard !key.groupId.isEmpty else {
            throw NostrError.validationError(field: "groupId", reason: "A group needs an id")
        }
        guard key.key.count == 32 else {
            throw NostrError.validationError(field: "key", reason: "A group key is 32 bytes")
        }
        guard key.version >= 1, UInt32(exactly: key.version) != nil else {
            throw NostrError.validationError(field: "version", reason: "Not a key version")
        }
        if let known = groupKeys[key.groupId]?[key.version], known.key != key.key {
            throw NostrError.validationError(
                field: "version",
                reason: "A different key is already held for version \(key.version) of group \(key.groupId)"
            )
        }
        
        groupKeys[key.groupId, default: [:]][key.version] = key
    }
    
    /// Forgets every key of a group
    /// - Parameter groupId: The group ID
    public func removeGroup(id groupId: String) {
        groupKeys[groupId] = nil
    }
    
    /// Encrypts a message for a group
    ///
    /// The message is sealed under the group's current key, and bound to the
    /// group and the version of the key: it opens as a message of this group
    /// or not at all.
    ///
    /// - Parameters:
    ///   - message: The message to encrypt
    ///   - groupId: The group ID
    /// - Returns: Encrypted content
    public func encryptForGroup(
        message: String,
        groupId: String
    ) async throws -> String {
        let group = try groupKey(for: groupId)
        let header = try Self.groupMessageHeader(version: group.version)
        
        // The nonce is a random one of CryptoKit's own making.
        let sealed = try AES.GCM.seal(
            Data(message.utf8),
            using: SymmetricKey(data: group.key),
            authenticating: header + Data(groupId.utf8)
        )
        guard let sealedBytes = sealed.combined else {
            throw NostrError.encryptionError(operation: .encrypt, reason: "The message could not be sealed")
        }
        
        return (header + sealedBytes).base64EncodedString()
    }
    
    /// Decrypts a group message
    ///
    /// - Parameters:
    ///   - encryptedMessage: The encrypted message
    ///   - groupId: The group ID
    /// - Returns: Decrypted message
    /// - Throws: `NostrError.notFound` if the manager does not hold the key
    ///   the message was encrypted under — the group's, in the version the
    ///   message names — and `NostrError.encryptionError` if the message
    ///   does not open with it: it was altered, or belongs to another group.
    public func decryptFromGroup(
        encryptedMessage: String,
        groupId: String
    ) async throws -> String {
        guard let message = Data(base64Encoded: encryptedMessage) else {
            throw NostrError.serializationError(
                type: "GroupMessage",
                reason: "Invalid base64"
            )
        }
        
        // Format, version, and at least a nonce and a tag after them.
        let headerLength = 5
        guard message.count >= headerLength + 12 + 16,
              message.first == Self.groupMessageFormat else {
            throw NostrError.validationError(
                field: "encryptedMessage",
                reason: "Not a group message"
            )
        }
        let header = message.prefix(headerLength)
        let version = header.dropFirst().reduce(0) { $0 << 8 | Int($1) }
        let group = try groupKey(for: groupId, version: version)
        
        let decrypted: Data
        do {
            decrypted = try AES.GCM.open(
                AES.GCM.SealedBox(combined: message.dropFirst(headerLength)),
                using: SymmetricKey(data: group.key),
                authenticating: header + Data(groupId.utf8)
            )
        } catch {
            throw NostrError.encryptionError(
                operation: .decrypt,
                reason: "The message does not open with the key of group \(groupId)"
            )
        }
        
        guard let text = String(data: decrypted, encoding: .utf8) else {
            throw NostrError.serializationError(
                type: "GroupMessage",
                reason: "Invalid UTF-8"
            )
        }
        
        return text
    }
    
    /// What a group message starts with: the format, and the version of the
    /// key it is encrypted under.
    private static func groupMessageHeader(version: Int) throws -> Data {
        guard let version = UInt32(exactly: version) else {
            throw NostrError.validationError(field: "version", reason: "Not a key version")
        }
        return Data([groupMessageFormat]) + withUnsafeBytes(of: version.bigEndian) { Data($0) }
    }
    
    // MARK: - Key Rotation
    
    /// Rotates encryption keys for a group
    ///
    /// Messages are encrypted under the new key from now on. It reaches
    /// nobody by itself: hand it to those who are to go on reading, with
    /// ``groupKey(for:version:)``. A member who is not given it cannot read
    /// what is written from here on, and can still read everything written
    /// before. The earlier keys are kept, so earlier messages still open.
    ///
    /// - Parameter groupId: The group ID
    /// - Returns: New version number
    @discardableResult
    public func rotateGroupKey(groupId: String) async throws -> Int {
        let group = try groupKey(for: groupId)
        
        let rotated = GroupKey(
            groupId: group.groupId,
            key: try NostrCrypto.randomBytes(count: 32),
            createdAt: Date(),
            members: group.members,
            version: group.version + 1
        )
        guard UInt32(exactly: rotated.version) != nil else {
            throw NostrError.validationError(field: "version", reason: "The group's key cannot be rotated any further")
        }
        groupKeys[groupId, default: [:]][rotated.version] = rotated
        
        return rotated.version
    }
    
    // MARK: - Privacy Features
    
    /// Creates a signed event that asks relays to drop it after a time
    /// (NIP-40)
    ///
    /// Relays that honour the `expiration` tag stop serving the event once
    /// its time has come. Nothing makes a relay do so, and what has been
    /// read is not taken back: this is a courtesy, not a guarantee. Nor is
    /// it an event of an ephemeral kind, which relays do not store in the
    /// first place.
    ///
    /// - Parameters:
    ///   - content: Event content
    ///   - kind: Event kind
    ///   - expiresIn: Time until expiration in seconds
    ///   - identity: Identity to use for signing
    /// - Returns: The signed event, with its expiration tag
    /// - Throws: `NostrError.validationError` if `expiresIn` is not a
    ///   positive number of seconds
    public func createEphemeralEvent(
        content: String,
        kind: EventKind,
        expiresIn: TimeInterval,
        using identity: String
    ) async throws -> NostrEvent {
        guard expiresIn.isFinite, expiresIn > 0 else {
            throw NostrError.validationError(
                field: "expiresIn",
                reason: "An event expires a positive number of seconds from now"
            )
        }
        let keyPair = try await keyStore.retrieve(identity: identity)
        
        let now = Date()
        return try keyPair.signEvent(NostrEvent(
            pubkey: keyPair.publicKey,
            createdAt: now,
            kind: kind.rawValue,
            tags: [NIP40.expirationTag(at: now.addingTimeInterval(expiresIn))],
            content: content
        ))
    }
    
    /// Returns a fixed list of public relays.
    ///
    /// Nothing about these relays is private, and nothing says the recipient
    /// reads them. A gift wrap belongs on the relays the recipient lists for
    /// private messages (kind 10050, NIP-17); any other event on the relays
    /// they read (kind 10002, NIP-65).
    @available(*, deprecated, message: "A fixed list of public relays, not the recipient's: send a gift wrap to the relays of the recipient's kind 10050 list (NIP-17), and other events to their NIP-65 read relays.")
    public func suggestPrivacyRelays(
        for event: NostrEvent,
        to recipientPublicKey: PublicKey
    ) async -> [String] {
        if event.kind == EventKind.giftWrap {
            return [
                "wss://relay.nostr.band",
                "wss://nos.lol"
            ]
        }
        
        return [
            "wss://relay.snort.social",
            "wss://nostr.wine",
            "wss://relay.damus.io"
        ]
    }
    
    // MARK: - Private Methods
    
    private func customEncrypt(
        message: String,
        to recipientPublicKey: PublicKey,
        from senderKeyPair: KeyPair
    ) async throws -> String {
        // Custom encryption implementation
        // This could use a different algorithm or protocol
        // For now, we'll use NIP-44 as the base
        return try NIP44.encrypt(
            plaintext: message,
            senderPrivateKey: senderKeyPair.privateKey,
            recipientPublicKey: recipientPublicKey
        )
    }
    
    private func customDecrypt(
        content: String,
        from senderPublicKey: PublicKey,
        to recipientKeyPair: KeyPair
    ) async throws -> String {
        // Custom decryption implementation
        return try NIP44.decrypt(
            payload: content,
            recipientPrivateKey: recipientKeyPair.privateKey,
            senderPublicKey: senderPublicKey
        )
    }
    
    private func removeExpiredSessions() {
        let now = Date()
        sessions = sessions.filter { _, session in
            session.expiresAt > now
        }
    }
}
