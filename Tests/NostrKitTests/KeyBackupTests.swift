//
//  KeyBackupTests.swift
//  NostrKitTests
//
//  Backing up the keys in a `SecureKeyStore` and getting them back: into
//  another store, in another launch, with the wrong password, from a file
//  that was damaged or made to do harm.
//

import Testing
import Foundation
import CryptoKit
import CoreNostr
@testable import NostrKit

@Suite("Key backups")
struct KeyBackupTests {

    /// Few enough rounds of key derivation for a test to make many backups.
    private let iterations = 1_000
    private let password = "correct horse battery staple"

    /// Runs `body` with two empty key stores: one to back up, and one to
    /// restore into, as on a new device.
    private func withTwoKeyStores(
        _ body: (_ original: SecureKeyStore, _ restored: SecureKeyStore) async throws -> Void
    ) async throws {
        try await withIsolatedKeyStore { original in
            try await withIsolatedKeyStore { restored in
                try await body(original, restored)
            }
        }
    }

    /// `backup` as a JSON object a test can alter.
    private func object(_ backup: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: backup) as? [String: Any])
    }

    /// `backup` with `change` applied to its first identity, and its
    /// checksum left as it was.
    private func altering(
        _ backup: Data,
        _ change: (inout [String: Any]) -> Void
    ) throws -> Data {
        var root = try object(backup)
        var identities = try #require(root["identities"] as? [[String: Any]])
        change(&identities[0])
        root["identities"] = identities
        return try JSONSerialization.data(withJSONObject: root)
    }

    // MARK: - Round trip

    @Test("a backup restores every identity as it was: key, name, metadata and permissions")
    func roundTrip() async throws {
        try await withTwoKeyStores { original, restored in
            let main = try KeyPair.generate()
            let work = try KeyPair.generate()
            let expiry = Date(timeIntervalSince1970: 2_000_000_000.25)
            try await original.store(main, for: "main", name: "Main", metadata: ["color": "blue", "order": "1"])
            try await original.store(
                work,
                for: "work",
                name: "Work",
                permissions: SecureKeyStore.KeyPermissions(
                    canSign: true, canDecrypt: false, canDerive: false, requiresBiometrics: false, expiresAt: expiry
                )
            )

            let backup = try await original.createBackup(password: password, iterations: iterations)
            let count = try await restored.restoreBackup(from: backup, password: password)

            #expect(count == 2)
            #expect(try await restored.retrieve(identity: "main").privateKey == main.privateKey)
            #expect(try await restored.retrieve(identity: "work").privateKey == work.privateKey)

            let identities = try await restored.listIdentities()
            let restoredMain = try #require(identities.first { $0.id == "main" })
            #expect(restoredMain.name == "Main")
            #expect(restoredMain.metadata == ["color": "blue", "order": "1"])

            // What the work key may be used for came along with it.
            let event = NostrEvent(pubkey: work.publicKey, kind: 1, content: "signed with a restored key")
            var signable = event
            #expect(try await restored.signEvent(&signable, with: "work").pubkey == work.publicKey)
            await #expect(throws: SecureKeyStore.KeyStoreError.self) {
                try await restored.decrypt(message: "anything", from: main.publicKey, using: "work")
            }
        }
    }

    @Test("a backup does not contain the private keys in the clear")
    func backupIsEncrypted() async throws {
        try await withIsolatedKeyStore { store in
            let keyPair = try KeyPair.generate()
            try await store.store(keyPair, for: "main")

            let backup = try await store.createBackup(password: password, iterations: iterations)
            let text = String(decoding: backup, as: UTF8.self)

            #expect(!text.contains(keyPair.privateKey))
            #expect(text.contains(keyPair.publicKey))
            #expect(try object(backup)["version"] as? Int == 2)
        }
    }

    @Test("a backup restores however its JSON is laid out")
    func restoreDoesNotDependOnJSONLayout() async throws {
        try await withTwoKeyStores { original, restored in
            let keyPair = try KeyPair.generate()
            try await original.store(keyPair, for: "main", metadata: ["a": "1", "b": "2", "c": "3", "d": "4"])
            let backup = try await original.createBackup(password: password, iterations: iterations)

            // The same backup written out by something else: keys in another
            // order, spread over lines. A file that went through a sync
            // service or a text editor looks like this; so does one read by
            // a later launch of the app that made it.
            let rewritten = try JSONSerialization.data(
                withJSONObject: try object(backup),
                options: [.sortedKeys, .prettyPrinted]
            )
            #expect(rewritten != backup)

            #expect(try await restored.restoreBackup(from: rewritten, password: password) == 1)
            #expect(try await restored.retrieve(identity: "main").privateKey == keyPair.privateKey)
        }
    }

    // MARK: - Existing identities

    @Test("restoring leaves an identity that is already there alone, unless told to overwrite it")
    func overwrite() async throws {
        try await withTwoKeyStores { original, other in
            let backedUp = try KeyPair.generate()
            let existing = try KeyPair.generate()
            try await original.store(backedUp, for: "main", name: "From the backup")
            try await other.store(existing, for: "main", name: "Already here")
            let backup = try await original.createBackup(password: password, iterations: iterations)

            #expect(try await other.restoreBackup(from: backup, password: password) == 0)
            #expect(try await other.retrieve(identity: "main").privateKey == existing.privateKey)

            #expect(try await other.restoreBackup(from: backup, password: password, overwrite: true) == 1)
            #expect(try await other.retrieve(identity: "main").privateKey == backedUp.privateKey)
            #expect(try await other.listIdentities().map(\.name) == ["From the backup"])
        }
    }

    // MARK: - Wrong passwords and damaged backups

    @Test("the wrong password restores nothing")
    func wrongPassword() async throws {
        try await withTwoKeyStores { original, restored in
            try await original.store(try KeyPair.generate(), for: "main")
            try await original.store(try KeyPair.generate(), for: "work")
            let backup = try await original.createBackup(password: password, iterations: iterations)

            await #expect(throws: SecureKeyStore.KeyStoreError.self) {
                try await restored.restoreBackup(from: backup, password: "not the password")
            }
            #expect(try await restored.listIdentities().isEmpty)
        }
    }

    @Test("a backup whose contents were altered is refused, and restores nothing")
    func alteredBackup() async throws {
        try await withTwoKeyStores { original, restored in
            let keyPair = try KeyPair.generate()
            let other = try KeyPair.generate()
            try await original.store(keyPair, for: "main", permissions: .readOnly)
            let backup = try await original.createBackup(password: password, iterations: iterations)

            let altered: [(String, Data)] = [
                // Someone else's key, said to be this identity's.
                ("public key", try altering(backup) { $0["publicKey"] = other.publicKey }),
                // The key, given more rights than it was backed up with.
                ("permissions", try altering(backup) { identity in
                    identity["permissions"] = [
                        "canSign": true, "canDecrypt": true, "canDerive": true, "requiresBiometrics": false
                    ]
                }),
                ("salt", try altering(backup) { $0["salt"] = Data(repeating: 7, count: 32).base64EncodedString() }),
                ("iterations", try altering(backup) { $0["iterations"] = 999 }),
                ("ciphertext", try altering(backup) { identity in
                    var bytes = Data(base64Encoded: identity["encryptedPrivateKey"] as? String ?? "") ?? Data()
                    bytes[bytes.count - 1] ^= 0x01
                    identity["encryptedPrivateKey"] = bytes.base64EncodedString()
                })
            ]

            for (what, data) in altered {
                await #expect(throws: SecureKeyStore.KeyStoreError.self, "altered \(what)") {
                    try await restored.restoreBackup(from: data, password: password)
                }
            }
            #expect(try await restored.listIdentities().isEmpty)

            // The backup itself is still good.
            #expect(try await restored.restoreBackup(from: backup, password: password) == 1)
        }
    }

    @Test(
        "a backup that asks for an absurd amount of key derivation is refused without doing it",
        arguments: [-1, 0, 10_000_001, Int(UInt32.max), Int.max, Int.min]
    )
    func hostileIterationCount(_ iterations: Int) async throws {
        try await withTwoKeyStores { original, restored in
            try await original.store(try KeyPair.generate(), for: "main")
            let backup = try await original.createBackup(password: password, iterations: self.iterations)

            // Altered, and its checksum made to agree, as someone out to do
            // damage would. A negative count used to crash; a huge one
            // would keep a phone busy for hours.
            var root = try object(backup)
            var identities = try #require(root["identities"] as? [[String: Any]])
            identities[0]["iterations"] = iterations
            root["identities"] = identities
            let decoded = try JSONDecoder().decode(
                SecureKeyStore.KeyBackup.self,
                from: JSONSerialization.data(withJSONObject: root)
            )
            root["checksum"] = SecureKeyStore.checksum(of: decoded.identities)
            let hostile = try JSONSerialization.data(withJSONObject: root)

            let clock = ContinuousClock()
            let elapsed = await clock.measure {
                await #expect(throws: SecureKeyStore.KeyStoreError.self) {
                    try await restored.restoreBackup(from: hostile, password: password)
                }
            }
            #expect(elapsed < .seconds(2))
        }
    }

    @Test("data that is not a backup, or is one from a version not known here, is refused")
    func notABackup() async throws {
        try await withTwoKeyStores { original, restored in
            try await original.store(try KeyPair.generate(), for: "main")
            let backup = try await original.createBackup(password: password, iterations: iterations)
            var fromTheFuture = try object(backup)
            fromTheFuture["version"] = 3

            for data in [
                Data(),
                Data("not json".utf8),
                Data("{}".utf8),
                try JSONSerialization.data(withJSONObject: fromTheFuture)
            ] {
                await #expect(throws: SecureKeyStore.KeyStoreError.self) {
                    try await restored.restoreBackup(from: data, password: password)
                }
            }
            #expect(try await restored.listIdentities().isEmpty)
        }
    }

    // MARK: - Backups made before

    /// A backup in the first format, as an earlier version of this library
    /// wrote it: AES-CBC, and a checksum over JSON that no later launch can
    /// reproduce.
    private func legacyBackup(of keyPair: KeyPair, identity: String, password: String) throws -> Data {
        let salt = Data(repeating: 0x5A, count: 32)
        let iv = Data(repeating: 0x1F, count: 16)
        let key = try SecureKeyStore.backupKey(from: password, salt: salt, iterations: iterations)
        let ciphertext = try NostrCrypto.aesEncrypt(
            plaintext: Data(keyPair.privateKey.utf8),
            key: key.withUnsafeBytes { Data($0) },
            iv: iv
        )
        let backup: [String: Any] = [
            "version": 1,
            "createdAt": 786_000_000.5,
            "checksum": String(repeating: "0", count: 64),
            "identities": [[
                "identity": [
                    "id": identity,
                    "name": "Made long ago",
                    "createdAt": 700_000_000.0,
                    "lastUsedAt": 700_000_100.0,
                    "metadata": ["source": "old app"]
                ],
                "encryptedPrivateKey": (iv + ciphertext).base64EncodedString(),
                "publicKey": keyPair.publicKey,
                "salt": salt.base64EncodedString(),
                "iterations": iterations
            ]]
        ]
        return try JSONSerialization.data(withJSONObject: backup)
    }

    @Test("a backup in the first format still restores, though its checksum can no longer be matched")
    func legacyBackupRestores() async throws {
        try await withIsolatedKeyStore { store in
            let keyPair = try KeyPair.generate()
            let backup = try legacyBackup(of: keyPair, identity: "old", password: password)

            #expect(try await store.restoreBackup(from: backup, password: password) == 1)
            #expect(try await store.retrieve(identity: "old").privateKey == keyPair.privateKey)
            #expect(try await store.listIdentities().first?.name == "Made long ago")
        }
    }

    @Test("a backup in the first format is refused with the wrong password")
    func legacyBackupWithTheWrongPassword() async throws {
        try await withIsolatedKeyStore { store in
            let backup = try legacyBackup(of: try KeyPair.generate(), identity: "old", password: password)

            await #expect(throws: SecureKeyStore.KeyStoreError.self) {
                try await store.restoreBackup(from: backup, password: "not the password")
            }
            #expect(try await store.listIdentities().isEmpty)
        }
    }
}
