import Foundation
import CoreNostr
import CryptoKit
import Security
import CommonCrypto

/// Keeps Nostr key pairs in the Keychain, under names you choose.
///
/// A key pair is stored as an *identity*: the key itself, which the system
/// releases only while the device is unlocked and never copies to another
/// device, and beside it a name, dates and the ``KeyPermissions`` that say
/// what the key may be used for. A key stored with `requiresBiometrics` is a
/// Keychain item that the system hands over only after Face ID or Touch ID.
///
/// The store also derives further identities from one it holds
/// (``deriveIdentity(from:path:name:)``), and writes and reads
/// password-protected backups (``createBackup(password:)``,
/// ``restoreBackup(from:password:overwrite:)``).
///
/// ## Example
/// ```swift
/// let keyStore = SecureKeyStore()
///
/// try await keyStore.store(keyPair, for: "main", name: "Personal")
///
/// // Asks for Face ID or Touch ID first, whatever the key was stored with
/// let stored = try await keyStore.retrieve(identity: "main", authenticationRequired: true)
///
/// // A further identity, which a backup of "main" brings back with it
/// let workIdentity = try await keyStore.deriveIdentity(from: "main", path: "work", name: "Work")
/// ```
public actor SecureKeyStore {
    
    // MARK: - Types
    
    /// Represents a stored identity with metadata
    public struct StoredIdentity: Codable, Sendable {
        public let id: String
        public let name: String
        public let createdAt: Date
        public let lastUsedAt: Date
        public let derivationPath: String?
        public let parentIdentity: String?
        public var metadata: [String: String]
        
        public init(
            id: String,
            name: String,
            createdAt: Date = Date(),
            lastUsedAt: Date = Date(),
            derivationPath: String? = nil,
            parentIdentity: String? = nil,
            metadata: [String: String] = [:]
        ) {
            self.id = id
            self.name = name
            self.createdAt = createdAt
            self.lastUsedAt = lastUsedAt
            self.derivationPath = derivationPath
            self.parentIdentity = parentIdentity
            self.metadata = metadata
        }
    }
    
    /// Key access permissions
    public struct KeyPermissions: Codable, Sendable {
        public let canSign: Bool
        public let canDecrypt: Bool
        public let canDerive: Bool
        public let requiresBiometrics: Bool
        public let expiresAt: Date?
        
        public static let full = KeyPermissions(
            canSign: true,
            canDecrypt: true,
            canDerive: true,
            requiresBiometrics: false,
            expiresAt: nil
        )
        
        public static let signOnly = KeyPermissions(
            canSign: true,
            canDecrypt: false,
            canDerive: false,
            requiresBiometrics: true,
            expiresAt: nil
        )
        
        public static let readOnly = KeyPermissions(
            canSign: false,
            canDecrypt: true,
            canDerive: false,
            requiresBiometrics: false,
            expiresAt: nil
        )
        
        public init(
            canSign: Bool,
            canDecrypt: Bool,
            canDerive: Bool,
            requiresBiometrics: Bool,
            expiresAt: Date? = nil
        ) {
            self.canSign = canSign
            self.canDecrypt = canDecrypt
            self.canDerive = canDerive
            self.requiresBiometrics = requiresBiometrics
            self.expiresAt = expiresAt
        }
    }
    
    /// Key backup format
    ///
    /// Two versions exist. Version 2 is what ``createBackup(password:)``
    /// writes: each private key encrypted with AES-256-GCM under a key
    /// derived from the password, bound to its identity and permissions, and
    /// a checksum taken over the fields themselves. Version 1 used AES-CBC
    /// with nothing to authenticate it, and a checksum over the backup's
    /// JSON, which is not laid out the same way from one launch of an app to
    /// the next; it is still read, without that checksum.
    public struct KeyBackup: Codable, Sendable {
        public let version: Int
        public let identities: [BackupIdentity]
        public let createdAt: Date
        public let checksum: String
        
        public struct BackupIdentity: Codable, Sendable {
            public let identity: StoredIdentity
            public let encryptedPrivateKey: String
            public let publicKey: String
            public let salt: String
            public let iterations: Int
            
            /// What the key may be used for. Absent from version 1 backups,
            /// whose keys are restored with full permissions.
            public let permissions: KeyPermissions?
        }
    }
    
    /// Errors specific to key storage
    public enum KeyStoreError: Error, LocalizedError {
        case identityNotFound(String)
        case identityAlreadyExists(String)
        case keychainError(Error)
        case authenticationFailed
        case permissionDenied(String)
        case backupCorrupted
        case invalidDerivationPath
        case biometricsNotAvailable
        
        public var errorDescription: String? {
            switch self {
            case .identityNotFound(let id):
                return "Identity '\(id)' not found in keystore"
            case .identityAlreadyExists(let id):
                return "Identity '\(id)' already exists"
            case .keychainError(let error):
                return "Keychain error: \(error.localizedDescription)"
            case .authenticationFailed:
                return "Authentication failed"
            case .permissionDenied(let action):
                return "Permission denied for action: \(action)"
            case .backupCorrupted:
                return "Backup data is corrupted or invalid"
            case .invalidDerivationPath:
                return "Invalid derivation path"
            case .biometricsNotAvailable:
                return "Biometric authentication is not available"
            }
        }
    }
    
    // MARK: - Properties
    
    private let keychain: KeychainWrapper
    private let identityPrefix = "nostrkit.identity"
    private let metadataPrefix = "nostrkit.metadata"
    private let permissionsPrefix = "nostrkit.permissions"
    
    // MARK: - Initialization
    
    /// Creates a new secure key store
    ///
    /// - Parameter service: The Keychain service the store keeps its items
    ///   under. A store sees the identities stored under its own service and
    ///   no others, so two stores given different services are independent.
    public init(service: String = "com.nostrkit.keystore") {
        self.keychain = KeychainWrapper(service: service)
    }
    
    // MARK: - Key Storage
    
    /// Stores a key pair for an identity
    /// - Parameters:
    ///   - keyPair: The key pair to store
    ///   - identity: The identity identifier
    ///   - name: Human-readable name for the identity
    ///   - permissions: Access permissions for this key
    ///   - metadata: Additional metadata to store
    public func store(
        _ keyPair: KeyPair,
        for identity: String,
        name: String? = nil,
        permissions: KeyPermissions = .full,
        metadata: [String: String] = [:]
    ) async throws {
        // Check if identity already exists
        let privateKeyKey = "\(identityPrefix).\(identity).private"
        if await keychain.exists(key: privateKeyKey) {
            throw KeyStoreError.identityAlreadyExists(identity)
        }
        
        let storedIdentity = StoredIdentity(
            id: identity,
            name: name ?? identity,
            metadata: metadata
        )
        
        do {
            try await write(keyPair, as: storedIdentity, permissions: permissions)
        } catch {
            // Half an identity is worse than none: it could not be listed,
            // and could not be stored again because its key "already
            // exists".
            try? await delete(identity: identity)
            throw error
        }
    }
    
    /// Writes an identity's keys, record and permissions, in place of
    /// whatever is stored under its id.
    private func write(
        _ keyPair: KeyPair,
        as storedIdentity: StoredIdentity,
        permissions: KeyPermissions
    ) async throws {
        let identity = storedIdentity.id
        
        // Store private key with appropriate security
        try await keychain.save(
            keyPair.privateKey,
            forKey: "\(identityPrefix).\(identity).private",
            requiresBiometrics: permissions.requiresBiometrics
        )
        
        // Store public key (less sensitive, can be accessed more easily)
        try await keychain.save(
            keyPair.publicKey,
            forKey: "\(identityPrefix).\(identity).public"
        )
        
        // Store identity metadata
        let metadataData = try JSONEncoder().encode(storedIdentity)
        try await keychain.save(metadataData, forKey: "\(metadataPrefix).\(identity)")
        
        // Store permissions
        let permissionsData = try JSONEncoder().encode(permissions)
        try await keychain.save(permissionsData, forKey: "\(permissionsPrefix).\(identity)")
    }
    
    /// Retrieves a key pair for an identity
    /// - Parameters:
    ///   - identity: The identity identifier
    ///   - authenticationRequired: Whether to require authentication
    /// - Returns: The key pair if found
    public func retrieve(
        identity: String,
        authenticationRequired: Bool = false
    ) async throws -> KeyPair {
        // Check permissions
        let permissions = try await getPermissions(for: identity)
        
        if let expiresAt = permissions.expiresAt, expiresAt < Date() {
            throw KeyStoreError.permissionDenied("Key access has expired")
        }
        
        // Retrieve private key
        let privateKeyKey = "\(identityPrefix).\(identity).private"
        let nsec: String
        
        // If biometrics are required, authenticate and load
        if permissions.requiresBiometrics || authenticationRequired {
            do {
                nsec = try await keychain.loadStringWithBiometrics(
                    key: privateKeyKey,
                    reason: "Authenticate to access your Nostr identity"
                )
            } catch {
                if let keychainError = error as? KeychainWrapper.KeychainError {
                    switch keychainError {
                    case .noData:
                        throw KeyStoreError.identityNotFound(identity)
                    default:
                        throw KeyStoreError.biometricsNotAvailable
                    }
                }
                throw KeyStoreError.identityNotFound(identity)
            }
        } else {
            do {
                nsec = try await keychain.loadString(key: privateKeyKey)
            } catch {
                throw KeyStoreError.identityNotFound(identity)
            }
        }
        
        // Update last used timestamp
        await updateLastUsed(for: identity)
        
        return try KeyPair(privateKey: nsec)
    }
    
    /// The public key of an identity.
    ///
    /// The public key is stored apart from the private one and is not
    /// protected the way that is, so reading it asks for no fingerprint or
    /// face, and is no use of the key that ``KeyPermissions`` would have a
    /// say in.
    ///
    /// - Parameter identity: The identity identifier
    /// - Throws: ``KeyStoreError/identityNotFound(_:)`` if there is no such
    ///   identity
    public func publicKey(for identity: String) async throws -> PublicKey {
        guard let publicKey = try? await keychain.loadString(key: "\(identityPrefix).\(identity).public") else {
            throw KeyStoreError.identityNotFound(identity)
        }
        return publicKey
    }
    
    /// Deletes an identity from the keystore
    /// - Parameter identity: The identity to delete
    public func delete(identity: String) async throws {
        let privateKeyKey = "\(identityPrefix).\(identity).private"
        let publicKeyKey = "\(identityPrefix).\(identity).public"
        let metadataKey = "\(metadataPrefix).\(identity)"
        let permissionsKey = "\(permissionsPrefix).\(identity)"
        
        try await keychain.delete(key: privateKeyKey)
        try await keychain.delete(key: publicKeyKey)
        try await keychain.delete(key: metadataKey)
        try await keychain.delete(key: permissionsKey)
    }
    
    /// Lists all stored identities
    /// - Returns: Array of stored identities
    public func listIdentities() async throws -> [StoredIdentity] {
        var identities: [StoredIdentity] = []
        
        // Get all keys
        let allKeys = await keychain.allKeys()
        
        // Find identity metadata keys
        let metadataKeys = allKeys.filter { $0.hasPrefix(metadataPrefix) }
        
        for key in metadataKeys {
            if let data = try? await keychain.load(key: key),
               let identity = try? JSONDecoder().decode(StoredIdentity.self, from: data) {
                identities.append(identity)
            }
        }
        
        return identities.sorted { $0.lastUsedAt > $1.lastUsedAt }
    }
    
    // MARK: - Key Derivation

    /// Derives a new identity from an existing one using HMAC-SHA256 over the
    /// parent private key and the path string.
    ///
    /// - Note: This is a *simplified* derivation — it is **not** BIP32. It
    ///   produces a deterministic child key from `(parentPrivateKey, path)`
    ///   without a chain code, so it can't reconstruct a parent from a child
    ///   (which is a feature, not a bug) but it also doesn't interoperate with
    ///   external BIP32 / NIP-06 tooling. For NIP-06-compatible derivation
    ///   from a mnemonic, use `NIP06.deriveKeyPair(from:passphrase:account:)`
    ///   in CoreNostr.
    ///
    /// The parent identity must have `canDerive: true` in its permissions. The
    /// child identity ID is `"\(parentIdentity):\(path)"`, so paths must be
    /// unique under a given parent.
    ///
    /// - Parameters:
    ///   - parentIdentity: The parent identity to derive from
    ///   - path: The derivation path component (e.g., `"work"`, `"gaming/alt"`)
    ///   - name: Display name for the new identity
    /// - Returns: The identity ID of the derived key (for use with
    ///   ``retrieve(identity:authenticationRequired:)``)
    /// - Throws: ``KeyStoreError/permissionDenied(_:)`` if derivation is
    ///   disallowed, or keychain errors on store failure
    @discardableResult
    public func deriveIdentity(
        from parentIdentity: String,
        path: String,
        name: String? = nil
    ) async throws -> String {
        // Retrieve parent key
        let parentKey = try await retrieve(identity: parentIdentity)
        
        // Check derivation permissions
        let permissions = try await getPermissions(for: parentIdentity)
        guard permissions.canDerive else {
            throw KeyStoreError.permissionDenied("Key derivation not allowed")
        }
        
        // Generate deterministic child identity ID
        let childIdentity = "\(parentIdentity):\(path)"
        
        // Derive child key using BIP32-style derivation
        // For simplicity, we'll use HMAC-based derivation
        let pathData = Data(path.utf8)
        let privateKeyData = Data(hex: parentKey.privateKey)
        let derivedPrivateKey = try NostrCrypto.hmacSHA256(
            key: privateKeyData,
            message: pathData
        )
        
        let derivedKeyPair = try KeyPair(privateKey: derivedPrivateKey.hex)
        
        // Store derived key with metadata
        try await store(
            derivedKeyPair,
            for: childIdentity,
            name: name ?? "\(parentIdentity) - \(path)",
            permissions: permissions, // Inherit permissions
            metadata: [
                "derivation_path": path,
                "parent_identity": parentIdentity
            ]
        )
        
        // Update parent identity metadata
        if let parentMetadata = try await getIdentity(parentIdentity) {
            var updatedMetadata = parentMetadata
            updatedMetadata.metadata["derived_children"] = 
                (parentMetadata.metadata["derived_children"] ?? "") + ",\(childIdentity)"
            
            let metadataKey = "\(metadataPrefix).\(parentIdentity)"
            let metadataData = try JSONEncoder().encode(updatedMetadata)
            try await keychain.save(metadataData, forKey: metadataKey)
        }
        
        return childIdentity
    }
    
    // MARK: - Key Backup & Recovery
    
    /// The version of the backup format ``createBackup(password:)`` writes.
    private static let backupVersion = 2
    
    /// How many rounds of PBKDF2-HMAC-SHA256 turn the password into a key.
    private static let backupKeyIterations = 600_000
    
    /// The rounds a backup may ask for. The number is read from the backup
    /// itself, and a file that asked for none, or for a few billion, is not
    /// one to do as it says.
    private static let acceptedBackupKeyIterations = 1...10_000_000
    
    /// Creates a backup of all identities
    ///
    /// Each private key is encrypted under a key derived from `password`.
    /// The names, metadata and permissions of the identities are not secret
    /// and are stored as they are.
    ///
    /// - Parameter password: Password to encrypt the backup
    /// - Returns: Encrypted backup data
    public func createBackup(password: String) async throws -> Data {
        try await createBackup(password: password, iterations: Self.backupKeyIterations)
    }
    
    /// - Parameter iterations: The key-derivation rounds. The public entry
    ///   point uses ``backupKeyIterations``; tests ask for far fewer.
    func createBackup(password: String, iterations: Int) async throws -> Data {
        var backupIdentities: [KeyBackup.BackupIdentity] = []
        
        for identity in try await listIdentities() {
            let keyPair = try await retrieve(identity: identity.id)
            let permissions = try await getPermissions(for: identity.id)
            
            // Generate salt for this identity
            let salt = try NostrCrypto.randomBytes(count: 32)
            
            // Derive encryption key from password
            let key = try Self.backupKey(from: password, salt: salt, iterations: iterations)
            
            // Encrypt private key. What is authenticated along with it ties
            // the ciphertext to this identity: it cannot be moved to another
            // one, or given other permissions, and still open.
            let sealed = try AES.GCM.seal(
                Data(keyPair.privateKey.utf8),
                using: key,
                authenticating: Self.backupAssociatedData(
                    identity: identity.id,
                    publicKey: keyPair.publicKey,
                    permissions: permissions
                )
            )
            guard let encrypted = sealed.combined else {
                throw NostrError.encryptionError(operation: .encrypt, reason: "Could not seal the private key")
            }
            
            backupIdentities.append(
                KeyBackup.BackupIdentity(
                    identity: identity,
                    encryptedPrivateKey: encrypted.base64EncodedString(),
                    publicKey: keyPair.publicKey,
                    salt: salt.base64EncodedString(),
                    iterations: iterations,
                    permissions: permissions
                )
            )
        }
        
        let backup = KeyBackup(
            version: Self.backupVersion,
            identities: backupIdentities,
            createdAt: Date(),
            checksum: Self.checksum(of: backupIdentities)
        )
        
        return try JSONEncoder().encode(backup)
    }
    
    /// Restores identities from a backup
    ///
    /// Every key in the backup is recovered before any is stored, so a wrong
    /// password or a damaged backup leaves the store as it was.
    ///
    /// - Parameters:
    ///   - backupData: The backup data
    ///   - password: Password to decrypt the backup
    ///   - overwrite: Whether to overwrite existing identities. If `false`,
    ///     an identity whose id is already in the store is left alone.
    /// - Returns: Number of identities restored
    /// - Throws: ``KeyStoreError/authenticationFailed`` if `password` does
    ///   not open the backup; ``KeyStoreError/backupCorrupted`` if the data
    ///   is not a backup this version can read, or has been damaged.
    @discardableResult
    public func restoreBackup(
        from backupData: Data,
        password: String,
        overwrite: Bool = false
    ) async throws -> Int {
        guard let backup = try? JSONDecoder().decode(KeyBackup.self, from: backupData) else {
            throw KeyStoreError.backupCorrupted
        }
        
        switch backup.version {
        case 1:
            // Its checksum was taken over JSON as the encoder happened to
            // lay it out when the backup was made. There is no telling that
            // layout now, so there is nothing to compare with; the keys are
            // checked one by one below instead.
            break
        case Self.backupVersion:
            guard backup.checksum == Self.checksum(of: backup.identities) else {
                throw KeyStoreError.backupCorrupted
            }
        default:
            throw KeyStoreError.backupCorrupted
        }
        
        var recovered: [(keyPair: KeyPair, backup: KeyBackup.BackupIdentity)] = []
        
        for backupIdentity in backup.identities {
            // Check if identity exists
            let exists = (try? await getIdentity(backupIdentity.identity.id)) != nil
            
            if exists && !overwrite {
                continue
            }
            
            let keyPair = try Self.keyPair(in: backupIdentity, version: backup.version, password: password)
            recovered.append((keyPair, backupIdentity))
        }
        
        for (keyPair, backupIdentity) in recovered {
            try await write(
                keyPair,
                as: backupIdentity.identity,
                permissions: backupIdentity.permissions ?? .full
            )
        }
        
        return recovered.count
    }
    
    /// Recovers the key pair of one identity in a backup.
    private static func keyPair(
        in backupIdentity: KeyBackup.BackupIdentity,
        version: Int,
        password: String
    ) throws -> KeyPair {
        guard let salt = Data(base64Encoded: backupIdentity.salt), !salt.isEmpty,
              let encrypted = Data(base64Encoded: backupIdentity.encryptedPrivateKey),
              acceptedBackupKeyIterations.contains(backupIdentity.iterations) else {
            throw KeyStoreError.backupCorrupted
        }
        
        let key = try backupKey(from: password, salt: salt, iterations: backupIdentity.iterations)
        
        let privateKey: Data
        do {
            if version == 1 {
                // A 16-byte initialization vector, then AES-CBC ciphertext.
                privateKey = try NostrCrypto.aesDecrypt(
                    ciphertext: Data(encrypted.dropFirst(16)),
                    key: key.withUnsafeBytes { Data($0) },
                    iv: Data(encrypted.prefix(16))
                )
            } else {
                privateKey = try AES.GCM.open(
                    AES.GCM.SealedBox(combined: encrypted),
                    using: key,
                    authenticating: backupAssociatedData(
                        identity: backupIdentity.identity.id,
                        publicKey: backupIdentity.publicKey,
                        permissions: backupIdentity.permissions ?? .full
                    )
                )
            }
        } catch {
            // Decryption fails the same way for a wrong password and for a
            // ciphertext that was altered. The password is by far the more
            // likely, and the one the person can do something about.
            throw KeyStoreError.authenticationFailed
        }
        
        // The key that came out has to be the one the backup says it holds.
        // For a version 1 backup this is the only check there is: nothing
        // authenticates AES-CBC, and a wrong password now and then decrypts
        // to something well-formed.
        guard let keyPair = try? KeyPair(privateKey: String(decoding: privateKey, as: UTF8.self)),
              keyPair.publicKey == backupIdentity.publicKey else {
            throw version == 1 ? KeyStoreError.authenticationFailed : KeyStoreError.backupCorrupted
        }
        return keyPair
    }
    
    /// The checksum of a backup's identities, which tells a damaged backup
    /// from a sound one before any work is done on it.
    ///
    /// It is taken over the fields themselves, one to a line, and not over
    /// their JSON. How JSON comes out — the order of an object's keys above
    /// all — differs from one launch of an app to the next, and a checksum
    /// that depends on it cannot be reproduced when the backup is read back.
    static func checksum(of identities: [KeyBackup.BackupIdentity]) -> String {
        let fields = identities.flatMap {
            [$0.identity.id, $0.publicKey, $0.encryptedPrivateKey, $0.salt, String($0.iterations)]
        }
        let lines = ["nostrkit-backup-\(backupVersion)"] + fields
        return NostrCrypto.sha256(Data(lines.joined(separator: "\n").utf8)).hex
    }
    
    /// What is authenticated together with an identity's encrypted key: who
    /// it belongs to, and what it may be used for.
    private static func backupAssociatedData(
        identity: String,
        publicKey: PublicKey,
        permissions: KeyPermissions
    ) -> Data {
        let fields = [
            identity,
            publicKey,
            String(permissions.canSign),
            String(permissions.canDecrypt),
            String(permissions.canDerive),
            String(permissions.requiresBiometrics),
            // The date's exact bits, as they survive a trip through JSON.
            permissions.expiresAt.map { String($0.timeIntervalSinceReferenceDate.bitPattern) } ?? "never"
        ]
        return Data(fields.joined(separator: "\n").utf8)
    }
    
    // MARK: - Permissions
    
    /// Updates permissions for an identity
    /// - Parameters:
    ///   - identity: The identity to update
    ///   - permissions: New permissions
    public func updatePermissions(
        for identity: String,
        permissions: KeyPermissions
    ) async throws {
        // Verify identity exists
        _ = try await getIdentity(identity)
        
        let permissionsKey = "\(permissionsPrefix).\(identity)"
        let permissionsData = try JSONEncoder().encode(permissions)
        try await keychain.save(permissionsData, forKey: permissionsKey)
    }
    
    /// Checks if biometric authentication is available
    /// - Returns: Whether biometrics can be used
    public func isBiometricAuthenticationAvailable() async -> Bool {
        await keychain.canUseBiometrics()
    }
    
    // MARK: - Private Methods
    
    private func getIdentity(_ identity: String) async throws -> StoredIdentity? {
        let metadataKey = "\(metadataPrefix).\(identity)"
        guard let data = try? await keychain.load(key: metadataKey) else {
            return nil
        }
        
        return try JSONDecoder().decode(StoredIdentity.self, from: data)
    }
    
    private func getPermissions(for identity: String) async throws -> KeyPermissions {
        let permissionsKey = "\(permissionsPrefix).\(identity)"
        guard let data = try? await keychain.load(key: permissionsKey) else {
            throw KeyStoreError.identityNotFound(identity)
        }
        
        return try JSONDecoder().decode(KeyPermissions.self, from: data)
    }
    
    private func updateLastUsed(for identity: String) async {
        guard var storedIdentity = try? await getIdentity(identity) else { return }
        
        storedIdentity = StoredIdentity(
            id: storedIdentity.id,
            name: storedIdentity.name,
            createdAt: storedIdentity.createdAt,
            lastUsedAt: Date(),
            derivationPath: storedIdentity.derivationPath,
            parentIdentity: storedIdentity.parentIdentity,
            metadata: storedIdentity.metadata
        )
        
        let metadataKey = "\(metadataPrefix).\(identity)"
        if let data = try? JSONEncoder().encode(storedIdentity) {
            try? await keychain.save(data, forKey: metadataKey)
        }
    }
    
    /// Derives the key a backup's private keys are encrypted under, with
    /// PBKDF2-HMAC-SHA256.
    ///
    /// - Throws: ``KeyStoreError/backupCorrupted`` for a number of rounds
    ///   outside what a backup may ask for.
    static func backupKey(from password: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        guard acceptedBackupKeyIterations.contains(iterations), let rounds = UInt32(exactly: iterations) else {
            throw KeyStoreError.backupCorrupted
        }
        
        let passwordData = Data(password.utf8)
        var derivedKey = Data(count: 32)
        
        let result = derivedKey.withUnsafeMutableBytes { derivedKeyBytes in
            passwordData.withUnsafeBytes { passwordBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.baseAddress,
                        passwordData.count,
                        saltBytes.baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        rounds,
                        derivedKeyBytes.baseAddress,
                        32
                    )
                }
            }
        }
        
        guard result == kCCSuccess else {
            throw NostrError.cryptographyError(operation: .keyDerivation, reason: "PBKDF2 failed")
        }
        
        return SymmetricKey(data: derivedKey)
    }
}

// MARK: - Convenience Extensions

extension SecureKeyStore {
    
    /// Signs an event using a stored identity
    /// - Parameters:
    ///   - event: The event to sign
    ///   - identity: The identity to use for signing
    /// - Returns: The signed event
    public func signEvent(
        _ event: inout NostrEvent,
        with identity: String
    ) async throws -> NostrEvent {
        let permissions = try await getPermissions(for: identity)
        guard permissions.canSign else {
            throw KeyStoreError.permissionDenied("Signing not allowed for this identity")
        }
        
        let keyPair = try await retrieve(identity: identity)
        return try keyPair.signEvent(event)
    }
    
    /// Decrypts a message using a stored identity
    /// - Parameters:
    ///   - message: The encrypted message
    ///   - senderPubkey: The sender's public key
    ///   - identity: The identity to use for decryption
    /// - Returns: The decrypted message
    public func decrypt(
        message: String,
        from senderPubkey: PublicKey,
        using identity: String
    ) async throws -> String {
        let permissions = try await getPermissions(for: identity)
        guard permissions.canDecrypt else {
            throw KeyStoreError.permissionDenied("Decryption not allowed for this identity")
        }
        
        let keyPair = try await retrieve(identity: identity)
        return try keyPair.decrypt(message: message, from: senderPubkey)
    }
}

// MARK: - Import CommonCrypto for PBKDF2

import CommonCrypto
