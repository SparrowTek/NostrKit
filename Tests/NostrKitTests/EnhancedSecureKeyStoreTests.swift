//
//  EnhancedSecureKeyStoreTests.swift
//  NostrKitTests
//
//  The key store with storage methods and permissions: that what is stored
//  is what comes back, in this launch and the next, and that a key is only
//  handed out when its permissions say so.
//
//  The Secure Enclave is not available to a test runner, so the keys that
//  wrap enclave-protected identities are held in memory here. What the store
//  does with such a key is the same either way.
//

import Testing
import Foundation
import Security
import Synchronization
import CoreNostr
@testable import NostrKit

/// Wrapping keys held in memory, standing in for the Secure Enclave.
private final class InMemoryWrappingKeys: Sendable {
    /// A `SecKey` is immutable and safe to use from any thread; the type is
    /// just not marked as such.
    private struct Key: @unchecked Sendable {
        let key: SecKey
    }

    private let keys = Mutex<[String: Key]>([:])

    var count: Int {
        keys.withLock { $0.count }
    }

    func removeAll() {
        keys.withLock { $0.removeAll() }
    }

    var provider: EnhancedSecureKeyStore.WrappingKeys {
        EnhancedSecureKeyStore.WrappingKeys(
            create: { [self] tag, _ in
                let attributes: [String: Any] = [
                    kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                    kSecAttrKeySizeInBits as String: 256
                ]
                guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else {
                    throw EnhancedSecureKeyStore.KeyStoreError.keyGenerationFailed
                }
                keys.withLock { $0[tag] = Key(key: key) }
                return key
            },
            find: { [self] tag in
                keys.withLock { $0[tag] }?.key
            },
            delete: { [self] tag in
                keys.withLock { $0[tag] = nil }
            }
        )
    }
}

@Suite("Enhanced secure key store")
struct EnhancedSecureKeyStoreTests {

    /// Permissions for a key that needs no fingerprint, which nobody is
    /// there to give.
    private func permissions(
        _ method: EnhancedSecureKeyStore.StorageMethod = .keychain,
        canSign: Bool = true,
        validFrom: Date = Date().addingTimeInterval(-60),
        validUntil: Date? = nil,
        usageLimit: Int? = nil
    ) -> EnhancedSecureKeyStore.EnhancedPermissions {
        EnhancedSecureKeyStore.EnhancedPermissions(
            canSign: canSign,
            storageMethod: method,
            biometricOptions: EnhancedSecureKeyStore.BiometricOptions.none,
            validFrom: validFrom,
            validUntil: validUntil,
            usageLimit: usageLimit
        )
    }

    /// Runs `body` with a way to open key stores over one Keychain service
    /// that no other test uses — each call is a store as a new launch of the
    /// app would create it — and removes what they stored afterwards.
    private func withKeyStores(
        _ body: (_ open: @Sendable () -> EnhancedSecureKeyStore, _ enclave: InMemoryWrappingKeys) async throws -> Void
    ) async throws {
        let service = "com.nostrkit.tests.\(UUID().uuidString)"
        let enclave = InMemoryWrappingKeys()
        let open: @Sendable () -> EnhancedSecureKeyStore = {
            EnhancedSecureKeyStore(service: service, wrappingKeys: enclave.provider)
        }

        try await KeychainAccess.with {
            let outcome: Result<Void, any Error>
            do {
                outcome = .success(try await body(open, enclave))
            } catch {
                outcome = .failure(error)
            }

            let store = open()
            for identity in await store.listIdentities() {
                try? await store.delete(identity: identity)
            }
            try outcome.get()
        }
    }

    // MARK: - What is stored is what comes back

    @Test(
        "a generated key is the key that is retrieved, in this launch and the next",
        arguments: [EnhancedSecureKeyStore.StorageMethod.keychain, .secureEnclave]
    )
    func generatedKeyIsRetrieved(method: EnhancedSecureKeyStore.StorageMethod) async throws {
        try await withKeyStores { open, _ in
            let store = open()
            let generated = try await store.generateKeyPair(identity: "main", permissions: permissions(method))

            // The same key, every time it is asked for.
            #expect(try await store.retrieve(identity: "main").privateKey == generated.privateKey)
            #expect(try await store.retrieve(identity: "main").privateKey == generated.privateKey)

            // The app is quit and started again.
            let relaunched = open()
            #expect(await relaunched.exists(identity: "main"))
            #expect(await relaunched.listIdentities() == ["main"])
            #expect(try await relaunched.retrieve(identity: "main").privateKey == generated.privateKey)
        }
    }

    @Test("a key that is given to the store is the key that is retrieved")
    func storedKeyIsRetrieved() async throws {
        try await withKeyStores { open, _ in
            let keyPair = try KeyPair.generate()
            let other = try KeyPair.generate()
            try await open().store(keyPair, identity: "imported", permissions: permissions(.secureEnclave))
            try await open().store(other, identity: "other", permissions: permissions(.keychain))

            #expect(try await open().retrieve(identity: "imported").privateKey == keyPair.privateKey)
            #expect(try await open().retrieve(identity: "other").privateKey == other.privateKey)
            #expect(await open().listIdentities() == ["imported", "other"])
        }
    }

    @Test("an enclave-protected key is not in the Keychain in a form that can be read without the enclave")
    func sealedKeyNeedsItsWrappingKey() async throws {
        try await withKeyStores { open, enclave in
            let store = open()
            let keyPair = try await store.generateKeyPair(identity: "main", permissions: permissions(.secureEnclave))
            #expect(enclave.count == 1)

            // Everything this store keeps in the Keychain, looked at as an
            // attacker with a copy of the Keychain would.
            let service = await store.keychainServiceForTesting
            let keychain = KeychainWrapper(service: service)
            for key in await keychain.allKeys() {
                let data = try await keychain.load(key: key)
                #expect(!String(decoding: data, as: UTF8.self).contains(keyPair.privateKey), "\(key)")
            }
            #expect(await KeychainWrapper(service: "\(service).keys").allKeys().isEmpty)

            // Without the key in the enclave there is no getting it back.
            enclave.removeAll()
            await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self) {
                try await open().retrieve(identity: "main")
            }
        }
    }

    @Test("without a Secure Enclave, asking for one fails and stores nothing")
    func enclaveNotAvailable() async throws {
        let service = "com.nostrkit.tests.\(UUID().uuidString)"
        let unavailable = EnhancedSecureKeyStore.WrappingKeys(
            create: { _, _ in throw EnhancedSecureKeyStore.KeyStoreError.secureEnclaveNotAvailable },
            find: { _ in nil },
            delete: { _ in }
        )
        let store = EnhancedSecureKeyStore(service: service, wrappingKeys: unavailable)

        try await KeychainAccess.with {
            // No key is handed out that the store could not give back later.
            await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self) {
                try await store.generateKeyPair(identity: "main", permissions: permissions(.secureEnclave))
            }
            #expect(await store.exists(identity: "main") == false)
            #expect(await store.listIdentities().isEmpty)
            #expect(await KeychainWrapper(service: service).allKeys().isEmpty)
        }
    }

    // MARK: - Existing identities

    @Test("storing under a name that is taken fails, and the key that has it stays")
    func duplicateIdentity() async throws {
        try await withKeyStores { open, _ in
            let store = open()
            let original = try await store.generateKeyPair(identity: "main", permissions: permissions())

            await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self) {
                try await store.generateKeyPair(identity: "main", permissions: permissions())
            }
            await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self) {
                try await open().store(try KeyPair.generate(), identity: "main", permissions: permissions(.secureEnclave))
            }

            #expect(try await open().retrieve(identity: "main").privateKey == original.privateKey)
        }
    }

    @Test(
        "deleting an identity removes all of it, and its name can be used again",
        arguments: [EnhancedSecureKeyStore.StorageMethod.keychain, .secureEnclave]
    )
    func delete(method: EnhancedSecureKeyStore.StorageMethod) async throws {
        try await withKeyStores { open, enclave in
            let store = open()
            let first = try await store.generateKeyPair(identity: "main", permissions: permissions(method))
            let service = await store.keychainServiceForTesting

            try await store.delete(identity: "main")

            #expect(await store.exists(identity: "main") == false)
            #expect(await open().listIdentities().isEmpty)
            #expect(await KeychainWrapper(service: service).allKeys().isEmpty)
            #expect(await KeychainWrapper(service: "\(service).keys").allKeys().isEmpty)
            #expect(enclave.count == 0)
            await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self) {
                try await open().retrieve(identity: "main")
            }

            let second = try await open().generateKeyPair(identity: "main", permissions: permissions(method))
            #expect(second.privateKey != first.privateKey)
            #expect(try await open().retrieve(identity: "main").privateKey == second.privateKey)
        }
    }

    // MARK: - Permissions

    @Test("a key is handed out only for what its permissions allow")
    func purposes() async throws {
        try await withKeyStores { open, _ in
            let store = open()
            _ = try await store.generateKeyPair(identity: "reader", permissions: permissions(canSign: false))

            _ = try await store.retrieve(identity: "reader", purpose: .decryption)
            _ = try await store.retrieve(identity: "reader")
            await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self) {
                try await store.retrieve(identity: "reader", purpose: .signing)
            }
            // Not asked for when the key was made, so not allowed.
            await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self) {
                try await store.retrieve(identity: "reader", purpose: .export)
            }
            await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self) {
                try await store.retrieve(identity: "nobody")
            }
        }
    }

    @Test("a limit on uses holds across launches")
    func usageLimit() async throws {
        try await withKeyStores { open, _ in
            _ = try await open().generateKeyPair(identity: "limited", permissions: permissions(usageLimit: 2))

            _ = try await open().retrieve(identity: "limited")
            // A use that was refused is not a use.
            await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self) {
                try await open().retrieve(identity: "limited", purpose: .export)
            }
            _ = try await open().retrieve(identity: "limited")

            // Quitting the app does not hand out more.
            await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self) {
                try await open().retrieve(identity: "limited")
            }
        }
    }

    @Test("a key is not handed out before or after the time it is valid for")
    func validity() async throws {
        try await withKeyStores { open, _ in
            let store = open()
            _ = try await store.generateKeyPair(
                identity: "expired",
                permissions: permissions(validUntil: Date().addingTimeInterval(-1))
            )
            _ = try await store.generateKeyPair(
                identity: "not yet",
                permissions: permissions(validFrom: Date().addingTimeInterval(3_600))
            )

            for identity in ["expired", "not yet"] {
                await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self, "\(identity)") {
                    try await open().retrieve(identity: identity)
                }
            }
        }
    }

    @Test("exported permissions can be put back, in place of the ones an identity has")
    func exportAndImportPermissions() async throws {
        try await withKeyStores { open, _ in
            let store = open()
            let keyPair = try await store.generateKeyPair(identity: "main", permissions: permissions())
            let export = try #require(await store.exportPermissions())

            // The permissions are narrowed, and then restored from the export.
            let narrowed = try JSONEncoder().encode(["main": permissions(canSign: false)])
            try await store.importPermissions(narrowed)
            await #expect(throws: EnhancedSecureKeyStore.KeyStoreError.self) {
                try await open().retrieve(identity: "main", purpose: .signing)
            }

            try await open().importPermissions(export)
            #expect(try await open().retrieve(identity: "main", purpose: .signing).privateKey == keyPair.privateKey)
        }
    }
}
