import Foundation
import CoreNostr
import Security
import CryptoKit
import LocalAuthentication
import OSLog

private let logger = Logger(subsystem: "NostrKit", category: "EnhancedSecureKeyStore")

/// Enhanced secure key storage with Secure Enclave support
///
/// Identities, and what each may be used for, are kept in the Keychain, so a
/// store created in a later launch of the app finds what an earlier one
/// stored.
public actor EnhancedSecureKeyStore {
    
    // MARK: - Types
    
    /// Key storage method
    public enum StorageMethod: Codable, Sendable {
        /// The private key is a Keychain item on this device.
        case keychain
        
        /// The private key is encrypted under a key that lives in the Secure
        /// Enclave and cannot leave it, and the result is kept in the
        /// Keychain. Reading the key back takes the enclave, and whatever
        /// ``BiometricOptions`` it was told to demand.
        ///
        /// The enclave cannot hold the private key itself: it stores P-256
        /// keys, and Nostr's are secp256k1.
        case secureEnclave
        
        /// The private key is a Keychain item that iCloud Keychain syncs to
        /// the person's other devices. Synced items cannot be tied to
        /// biometrics by the system, so ``BiometricOptions`` are not applied
        /// to it.
        case iCloudKeychain
    }
    
    /// Biometric authentication options
    public struct BiometricOptions: Codable, Sendable {
        public let required: Bool
        public let fallbackToPasscode: Bool
        public let localizedReason: String
        
        public init(
            required: Bool = true,
            fallbackToPasscode: Bool = true,
            localizedReason: String = "Authenticate to access your Nostr keys"
        ) {
            self.required = required
            self.fallbackToPasscode = fallbackToPasscode
            self.localizedReason = localizedReason
        }
        
        public static let `default` = BiometricOptions()
        public static let none = BiometricOptions(required: false)
    }
    
    /// Enhanced key permissions with granular control
    public struct EnhancedPermissions: Codable, Sendable {
        public let canSign: Bool
        public let canDecrypt: Bool
        public let canDerive: Bool
        public let canExport: Bool
        public let storageMethod: StorageMethod
        public let biometricOptions: BiometricOptions?
        public let validFrom: Date
        public let validUntil: Date?
        public let usageLimit: Int?
        private(set) var usageCount: Int = 0
        
        public init(
            canSign: Bool = true,
            canDecrypt: Bool = true,
            canDerive: Bool = false,
            canExport: Bool = false,
            storageMethod: StorageMethod = .keychain,
            biometricOptions: BiometricOptions? = .default,
            validFrom: Date = Date(),
            validUntil: Date? = nil,
            usageLimit: Int? = nil
        ) {
            self.canSign = canSign
            self.canDecrypt = canDecrypt
            self.canDerive = canDerive
            self.canExport = canExport
            self.storageMethod = storageMethod
            self.biometricOptions = biometricOptions
            self.validFrom = validFrom
            self.validUntil = validUntil
            self.usageLimit = usageLimit
        }
        
        public var isValid: Bool {
            let now = Date()
            guard now >= validFrom else { return false }
            if let validUntil = validUntil, now > validUntil { return false }
            if let limit = usageLimit, usageCount >= limit { return false }
            return true
        }
        
        mutating func incrementUsage() {
            usageCount += 1
        }
    }
    
    /// Where the keys come from that protect identities stored with
    /// ``StorageMethod/secureEnclave``.
    ///
    /// The store asks the Secure Enclave. Tests supply keys held in memory:
    /// the enclave is not to be had from a test runner, and what is being
    /// tested is what the store does with the key, which is the same.
    struct WrappingKeys: Sendable {
        /// Creates the key for an identity and keeps it under `tag`.
        var create: @Sendable (_ tag: String, _ biometrics: BiometricOptions?) throws -> SecKey
        
        /// The key kept under `tag`, if there is one.
        var find: @Sendable (_ tag: String) -> SecKey?
        
        /// Discards the key kept under `tag`.
        var delete: @Sendable (_ tag: String) -> Void
    }
    
    public enum KeyStoreError: LocalizedError {
        case identityNotFound(String)
        case identityAlreadyExists(String)
        case secureEnclaveNotAvailable
        case biometricAuthenticationFailed
        case permissionDenied(String)
        case keyGenerationFailed
        case keychainError(OSStatus)
        case invalidPermissions
        case usageLimitExceeded
        case keyExpired
        
        public var errorDescription: String? {
            switch self {
            case .identityNotFound(let id):
                return "Identity '\(id)' not found"
            case .identityAlreadyExists(let id):
                return "Identity '\(id)' already exists"
            case .secureEnclaveNotAvailable:
                return "Secure Enclave is not available on this device"
            case .biometricAuthenticationFailed:
                return "Biometric authentication failed"
            case .permissionDenied(let reason):
                return "Permission denied: \(reason)"
            case .keyGenerationFailed:
                return "Failed to generate key in Secure Enclave"
            case .keychainError(let status):
                return "Keychain error: \(status)"
            case .invalidPermissions:
                return "Invalid or expired permissions"
            case .usageLimitExceeded:
                return "Usage limit exceeded for this key"
            case .keyExpired:
                return "Key has expired"
            }
        }
    }
    
    // MARK: - Properties
    
    /// How a private key is encrypted under its wrapping key: ECIES, with
    /// AES-GCM for the data.
    private static let wrappingAlgorithm = SecKeyAlgorithm.eciesEncryptionCofactorVariableIVX963SHA256AESGCM
    
    private static let defaultService = "com.nostrkit.enhanced"
    
    /// What each identity may be used for, as far as it has been read from
    /// the Keychain in this launch.
    private var permissions: [String: EnhancedPermissions] = [:]
    private let service: String
    private let keychain: KeychainWrapper
    
    /// The Keychain service private keys are stored under.
    private let privateKeyService: String
    
    /// What the tags of wrapping keys start with.
    private let wrappingKeyTagPrefix: String
    private let wrappingKeys: WrappingKeys
    
    // MARK: - Initialization
    
    /// Creates a key store.
    ///
    /// - Parameter service: The Keychain service the store keeps its items
    ///   under. A store sees the identities stored under its own service and
    ///   no others.
    public init(service: String = "com.nostrkit.enhanced") {
        self.init(service: service, wrappingKeys: .secureEnclave)
    }
    
    init(service: String, wrappingKeys: WrappingKeys) {
        self.service = service
        self.keychain = KeychainWrapper(service: service)
        self.wrappingKeys = wrappingKeys
        
        // The names the store has always used for its default service.
        let isDefault = service == Self.defaultService
        self.privateKeyService = isDefault ? "com.nostrkit.keys" : "\(service).keys"
        self.wrappingKeyTagPrefix = isDefault ? "com.nostrkit.se" : "\(service).se"
        
        logger.info("Initializing Enhanced Secure Key Store")
    }
    
    // MARK: - Key Generation
    
    /// Generates a new key pair with specified storage method
    ///
    /// - Parameters:
    ///   - identity: The name the key pair is stored under
    ///   - storageMethod: Where the private key is kept, if `permissions` is
    ///     not given
    ///   - permissions: What the key may be used for, and where it is kept
    /// - Returns: The new key pair, which is also what
    ///   ``retrieve(identity:purpose:)`` returns for the identity from now on
    public func generateKeyPair(
        identity: String,
        storageMethod: StorageMethod = .keychain,
        permissions: EnhancedPermissions? = nil
    ) async throws -> KeyPair {
        let keyPair = try CoreNostr.createKeyPair()
        
        // Store with permissions
        let finalPermissions = permissions ?? EnhancedPermissions(storageMethod: storageMethod)
        try await store(
            keyPair,
            identity: identity,
            permissions: finalPermissions
        )
        
        logger.info("Generated key pair for identity: \(identity) using \(String(describing: finalPermissions.storageMethod))")
        
        return keyPair
    }
    
    // MARK: - Storage
    
    /// Stores a key pair with enhanced permissions
    ///
    /// - Throws: ``KeyStoreError/identityAlreadyExists(_:)`` if something is
    ///   stored under `identity` already;
    ///   ``KeyStoreError/secureEnclaveNotAvailable`` if the permissions ask
    ///   for the Secure Enclave on a device without one. Nothing is stored
    ///   in either case.
    public func store(
        _ keyPair: KeyPair,
        identity: String,
        permissions: EnhancedPermissions = EnhancedPermissions()
    ) async throws {
        // Check if identity exists
        if await exists(identity: identity) {
            throw KeyStoreError.identityAlreadyExists(identity)
        }
        
        do {
            // Store based on method
            switch permissions.storageMethod {
            case .keychain:
                try await storeInKeychain(keyPair, identity: identity, biometrics: permissions.biometricOptions)
            case .secureEnclave:
                try await storeSealed(keyPair, identity: identity, biometrics: permissions.biometricOptions)
            case .iCloudKeychain:
                try await storeInICloudKeychain(keyPair, identity: identity)
            }
            
            // Store metadata
            let metadata = [
                "created": ISO8601DateFormatter().string(from: Date()),
                "method": String(describing: permissions.storageMethod)
            ]
            
            try await keychain.save(
                try JSONEncoder().encode(metadata),
                forKey: "metadata.\(identity)"
            )
            
            // Store permissions. They are what makes the identity one the
            // store knows, so they go in last.
            try await persist(permissions, for: identity)
        } catch {
            // Part of an identity is of no use, and would be in the way of
            // storing it again.
            try? await delete(identity: identity)
            throw error
        }
        
        logger.info("Stored key pair for identity: \(identity)")
    }
    
    private func storeInKeychain(
        _ keyPair: KeyPair,
        identity: String,
        biometrics: BiometricOptions?
    ) async throws {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "private.\(identity)",
            kSecAttrService as String: privateKeyService,
            kSecValueData as String: Data(keyPair.privateKey.utf8)
        ]

        // Add biometric protection if required
        if let biometrics = biometrics, biometrics.required {
            guard let access = SecAccessControlCreateWithFlags(
                nil,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                biometrics.fallbackToPasscode ? [.biometryCurrentSet, .or, .devicePasscode] : [.biometryCurrentSet],
                nil
            ) else {
                throw KeyStoreError.keyGenerationFailed
            }

            query[kSecAttrAccessControl as String] = access
            
            // Add authentication context
            let context = LAContext()
            context.localizedReason = biometrics.localizedReason
            query[kSecUseAuthenticationContext as String] = context
        } else {
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeyStoreError.keychainError(status)
        }
        
        // Store public key without protection
        try await keychain.save(Data(keyPair.publicKey.utf8), forKey: "public.\(identity)")
    }
    
    /// Stores a private key encrypted under a key of its own in the Secure
    /// Enclave.
    private func storeSealed(
        _ keyPair: KeyPair,
        identity: String,
        biometrics: BiometricOptions?
    ) async throws {
        let wrappingKey = try wrappingKeys.create(wrappingKeyTag(for: identity), biometrics)
        
        guard let publicKey = SecKeyCopyPublicKey(wrappingKey),
              let sealed = SecKeyCreateEncryptedData(
                publicKey,
                Self.wrappingAlgorithm,
                Data(keyPair.privateKey.utf8) as CFData,
                nil
              ) else {
            throw KeyStoreError.keyGenerationFailed
        }
        
        try await keychain.save(sealed as Data, forKey: "sealed.\(identity)")
        try await keychain.save(Data(keyPair.publicKey.utf8), forKey: "public.\(identity)")
        
        logger.info("Stored Secure Enclave protected key for: \(identity)")
    }
    
    private func storeInICloudKeychain(
        _ keyPair: KeyPair,
        identity: String
    ) async throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "icloud.\(identity)",
            kSecAttrService as String: privateKeyService,
            kSecValueData as String: Data(keyPair.privateKey.utf8),
            kSecAttrSynchronizable as String: true,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeyStoreError.keychainError(status)
        }
        
        try await keychain.save(Data(keyPair.publicKey.utf8), forKey: "public.\(identity)")
        
        logger.info("Stored key in iCloud Keychain for: \(identity)")
    }
    
    // MARK: - Retrieval
    
    /// Retrieves a key pair with permission checking
    ///
    /// - Throws: ``KeyStoreError/identityNotFound(_:)`` if nothing is stored
    ///   under `identity`; ``KeyStoreError/keyExpired``,
    ///   ``KeyStoreError/usageLimitExceeded`` or
    ///   ``KeyStoreError/invalidPermissions`` if the key may not be used
    ///   now; ``KeyStoreError/permissionDenied(_:)`` if it may not be used
    ///   for `purpose`.
    public func retrieve(
        identity: String,
        purpose: KeyUsagePurpose = .general
    ) async throws -> KeyPair {
        
        // Check permissions
        guard var perms = await permissions(for: identity) else {
            throw KeyStoreError.identityNotFound(identity)
        }
        
        guard perms.isValid else {
            if let validUntil = perms.validUntil, Date() > validUntil {
                throw KeyStoreError.keyExpired
            }
            if let limit = perms.usageLimit, perms.usageCount >= limit {
                throw KeyStoreError.usageLimitExceeded
            }
            throw KeyStoreError.invalidPermissions
        }
        
        // Check specific permission
        switch purpose {
        case .signing:
            guard perms.canSign else {
                throw KeyStoreError.permissionDenied("Signing not allowed")
            }
        case .decryption:
            guard perms.canDecrypt else {
                throw KeyStoreError.permissionDenied("Decryption not allowed")
            }
        case .derivation:
            guard perms.canDerive else {
                throw KeyStoreError.permissionDenied("Derivation not allowed")
            }
        case .export:
            guard perms.canExport else {
                throw KeyStoreError.permissionDenied("Export not allowed")
            }
        case .general:
            break
        }
        
        // Retrieve based on storage method
        let keyPair: KeyPair
        
        switch perms.storageMethod {
        case .keychain:
            keyPair = try await retrieveFromKeychain(identity: identity, biometrics: perms.biometricOptions)
        case .secureEnclave:
            keyPair = try await retrieveSealed(identity: identity)
        case .iCloudKeychain:
            keyPair = try await retrieveFromICloudKeychain(identity: identity)
        }
        
        // Count the use, now that the key was handed out, and remember the
        // count: a limit on uses is not one if quitting the app resets it.
        perms.incrementUsage()
        try await persist(perms, for: identity)
        
        logger.info("Retrieved key for identity: \(identity), purpose: \(String(describing: purpose))")
        
        return keyPair
    }
    
    private func retrieveFromKeychain(
        identity: String,
        biometrics: BiometricOptions?
    ) async throws -> KeyPair {
        
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "private.\(identity)",
            kSecAttrService as String: privateKeyService,
            kSecReturnData as String: true
        ]
        
        // Add authentication context if biometrics required
        if let biometrics = biometrics, biometrics.required {
            let context = LAContext()
            context.localizedReason = biometrics.localizedReason
            
            // Pre-evaluate policy
            var error: NSError?
            let canEvaluate = context.canEvaluatePolicy(
                biometrics.fallbackToPasscode ? .deviceOwnerAuthentication : .deviceOwnerAuthenticationWithBiometrics,
                error: &error
            )
            
            guard canEvaluate else {
                throw KeyStoreError.biometricAuthenticationFailed
            }
            
            query[kSecUseAuthenticationContext as String] = context
        }
        
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        
        guard status == errSecSuccess, let data = result as? Data else {
            throw status == errSecItemNotFound
                ? KeyStoreError.identityNotFound(identity)
                : KeyStoreError.keychainError(status)
        }
        
        return try KeyPair(privateKey: String(decoding: data, as: UTF8.self))
    }
    
    /// Reads back a private key stored with ``storeSealed(_:identity:biometrics:)``.
    private func retrieveSealed(identity: String) async throws -> KeyPair {
        guard let sealed = try? await keychain.load(key: "sealed.\(identity)"),
              let wrappingKey = wrappingKeys.find(wrappingKeyTag(for: identity)) else {
            throw KeyStoreError.identityNotFound(identity)
        }
        
        // This is where the enclave asks for a fingerprint, a face or a
        // passcode, if the key was made to need one. A refusal, and a key
        // the enclave has since invalidated, both end here.
        guard let opened = SecKeyCreateDecryptedData(wrappingKey, Self.wrappingAlgorithm, sealed as CFData, nil) else {
            throw KeyStoreError.biometricAuthenticationFailed
        }
        
        return try KeyPair(privateKey: String(decoding: opened as Data, as: UTF8.self))
    }
    
    private func retrieveFromICloudKeychain(identity: String) async throws -> KeyPair {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "icloud.\(identity)",
            kSecAttrService as String: privateKeyService,
            kSecAttrSynchronizable as String: true,
            kSecReturnData as String: true
        ]
        
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        
        guard status == errSecSuccess, let data = result as? Data else {
            throw status == errSecItemNotFound
                ? KeyStoreError.identityNotFound(identity)
                : KeyStoreError.keychainError(status)
        }
        
        return try KeyPair(privateKey: String(decoding: data, as: UTF8.self))
    }
    
    // MARK: - Permissions
    
    /// What an identity may be used for, or `nil` if the store has no such
    /// identity.
    private func permissions(for identity: String) async -> EnhancedPermissions? {
        if let known = permissions[identity] {
            return known
        }
        
        guard let data = try? await keychain.load(key: "permissions.\(identity)"),
              let stored = try? JSONDecoder().decode(EnhancedPermissions.self, from: data) else {
            return nil
        }
        
        permissions[identity] = stored
        return stored
    }
    
    private func persist(_ permissions: EnhancedPermissions, for identity: String) async throws {
        try await keychain.save(try JSONEncoder().encode(permissions), forKey: "permissions.\(identity)")
        self.permissions[identity] = permissions
    }
    
    private func wrappingKeyTag(for identity: String) -> String {
        "\(wrappingKeyTagPrefix).\(identity)"
    }
    
    /// The Keychain service the store was created with, for tests that look
    /// at what it leaves there.
    var keychainServiceForTesting: String {
        service
    }
    
    // MARK: - Management
    
    /// Checks if an identity exists
    public func exists(identity: String) async -> Bool {
        if await permissions(for: identity) != nil {
            return true
        }
        
        return await keychain.exists(key: "metadata.\(identity)")
    }
    
    /// Lists all stored identities
    public func listIdentities() async -> [String] {
        let prefix = "permissions."
        let stored = await keychain.allKeys()
            .filter { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
        
        return Set(stored).union(permissions.keys).sorted()
    }
    
    /// Deletes an identity
    public func delete(identity: String) async throws {
        permissions.removeValue(forKey: identity)
        
        // Delete the private key, wherever it was kept
        for (account, synchronizable) in [("private.\(identity)", false), ("icloud.\(identity)", true)] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: account,
                kSecAttrService as String: privateKeyService,
                kSecAttrSynchronizable as String: synchronizable
            ]
            SecItemDelete(query as CFDictionary)
        }
        wrappingKeys.delete(wrappingKeyTag(for: identity))
        
        for key in ["sealed", "public", "metadata", "permissions"] {
            try? await keychain.delete(key: "\(key).\(identity)")
        }
        
        logger.info("Deleted identity: \(identity)")
    }
    
    /// Exports permissions for backup
    public func exportPermissions() async -> Data? {
        var all: [String: EnhancedPermissions] = [:]
        for identity in await listIdentities() {
            all[identity] = await permissions(for: identity)
        }
        return try? JSONEncoder().encode(all)
    }
    
    /// Imports permissions from backup
    ///
    /// The permissions of the identities named in `data` are replaced. Other
    /// identities keep theirs.
    public func importPermissions(_ data: Data) async throws {
        let imported = try JSONDecoder().decode([String: EnhancedPermissions].self, from: data)
        for (identity, permissions) in imported {
            try await persist(permissions, for: identity)
        }
    }
}

// MARK: - Secure Enclave Keys

extension EnhancedSecureKeyStore.WrappingKeys {
    
    /// Keys generated in the Secure Enclave, which never leave it.
    static let secureEnclave = Self(
        create: { tag, biometrics in
            guard SecureEnclave.isAvailable else {
                throw EnhancedSecureKeyStore.KeyStoreError.secureEnclaveNotAvailable
            }
            
            // What the enclave demands before it uses the key
            var flags: SecAccessControlCreateFlags = [.privateKeyUsage]
            if let biometrics, biometrics.required {
                flags.formUnion(
                    biometrics.fallbackToPasscode ? [.biometryCurrentSet, .or, .devicePasscode] : [.biometryCurrentSet]
                )
            }
            guard let access = SecAccessControlCreateWithFlags(
                nil,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                flags,
                nil
            ) else {
                throw EnhancedSecureKeyStore.KeyStoreError.keyGenerationFailed
            }
            
            // Key generation attributes
            let attributes: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeySizeInBits as String: 256,
                kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
                kSecPrivateKeyAttrs as String: [
                    kSecAttrIsPermanent as String: true,
                    kSecAttrApplicationTag as String: Data(tag.utf8),
                    kSecAttrAccessControl as String: access
                ]
            ]
            
            guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else {
                logger.error("Secure Enclave key generation failed")
                throw EnhancedSecureKeyStore.KeyStoreError.keyGenerationFailed
            }
            return privateKey
        },
        find: { tag in
            let query: [String: Any] = [
                kSecClass as String: kSecClassKey,
                kSecAttrApplicationTag as String: Data(tag.utf8),
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecReturnRef as String: true
            ]
            
            var result: CFTypeRef?
            // SecItemCopyMatching returns an untyped CFTypeRef. Verify it's a
            // SecKey via CFTypeID before using it, so a type mismatch becomes
            // "not found" instead of a runtime trap.
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let key = result, CFGetTypeID(key) == SecKeyGetTypeID() else {
                return nil
            }
            return unsafeDowncast(key, to: SecKey.self)
        },
        delete: { tag in
            let query: [String: Any] = [
                kSecClass as String: kSecClassKey,
                kSecAttrApplicationTag as String: Data(tag.utf8),
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom
            ]
            SecItemDelete(query as CFDictionary)
        }
    )
}

// MARK: - Supporting Types

public enum KeyUsagePurpose: Sendable {
    case signing
    case decryption
    case derivation
    case export
    case general
}

// MARK: - SecureEnclave Helper

struct SecureEnclave {
    /// Whether this device has a Secure Enclave that can be used.
    static var isAvailable: Bool {
        CryptoKit.SecureEnclave.isAvailable
    }
}