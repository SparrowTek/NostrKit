//
//  EncryptionManagerTests.swift
//  NostrKitTests
//
//  The parts of `EncryptionManager` that are its own design rather than a
//  NIP's: messages sent from one-time keys, and groups that share a key.
//

import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@Suite("Encryption manager: one-time keys and group keys")
struct EncryptionManagerTests {

    private let sender: KeyPair
    private let recipient: KeyPair

    init() throws {
        sender = try KeyPair.generate()
        recipient = try KeyPair.generate()
    }

    /// Runs `body` with a manager whose key store holds the two identities
    /// under "sender" and "recipient".
    private func withManager(
        sessionDuration: TimeInterval = 3600,
        _ body: (EncryptionManager) async throws -> Void
    ) async throws {
        try await withIsolatedKeyStore { keyStore in
            try await keyStore.store(sender, for: "sender", permissions: .full)
            try await keyStore.store(recipient, for: "recipient", permissions: .full)
            try await body(EncryptionManager(keyStore: keyStore, sessionDuration: sessionDuration))
        }
    }

    /// Runs `body` with managers that have no identities: a group needs
    /// none.
    private func withManagers(_ body: (EncryptionManager, EncryptionManager) async throws -> Void) async throws {
        try await withIsolatedKeyStore { first in
            try await withIsolatedKeyStore { second in
                try await body(EncryptionManager(keyStore: first), EncryptionManager(keyStore: second))
            }
        }
    }

    private func isValidationError(_ error: any Error, field: String) -> Bool {
        guard case .validationError(let named, _)? = error as? NostrError else { return false }
        return named == field
    }

    private func isNotFound(_ error: any Error) -> Bool {
        guard case .notFound? = error as? NostrError else { return false }
        return true
    }

    private func isEncryptionError(_ error: any Error) -> Bool {
        guard case .encryptionError? = error as? NostrError else { return false }
        return true
    }

    // MARK: - One-time keys

    @Test("each message of a session is sent from a key of its own, and the recipient opens it with that key")
    func oneTimeKeys() async throws {
        try await withManager { manager in
            let session = try await manager.createSession(with: recipient.publicKey, using: "sender", ephemeralKeyCount: 2)

            let first = try await manager.encryptWithSession(message: "one", sessionId: session)
            let second = try await manager.encryptWithSession(message: "two", sessionId: session)

            let firstKey = try #require(first.ephemeralKey)
            let secondKey = try #require(second.ephemeralKey)
            #expect(firstKey != secondKey)
            #expect(firstKey != sender.publicKey)
            #expect(secondKey != sender.publicKey)
            #expect(first.method == .nip44)
            #expect(first.sessionId == session)

            // What reaches the recipient is the payload and the one-time
            // key; who the sender is plays no part in opening it.
            let received = EncryptionManager.EncryptedContent(content: first.content, method: .nip44, ephemeralKey: firstKey)
            let opened = try await manager.decrypt(content: received, from: try KeyPair.generate().publicKey, to: "recipient")
            #expect(opened == "one")

            // It is ordinary NIP-44 between the one-time key and the
            // recipient.
            let again = try NIP44.decrypt(payload: second.content, recipientPrivateKey: recipient.privateKey, senderPublicKey: secondKey)
            #expect(again == "two")

            // The sender's own key does not open it.
            #expect(throws: (any Error).self) {
                try NIP44.decrypt(payload: first.content, recipientPrivateKey: recipient.privateKey, senderPublicKey: sender.publicKey)
            }
        }
    }

    @Test("a session allows the messages it was opened for, and none once it is ended")
    func sessionLimits() async throws {
        try await withManager { manager in
            let session = try await manager.createSession(with: recipient.publicKey, using: "sender", ephemeralKeyCount: 1)
            _ = try await manager.encryptWithSession(message: "the only one", sessionId: session)

            await #expect { try await manager.encryptWithSession(message: "one too many", sessionId: session) } throws: {
                isValidationError($0, field: "ephemeralKeys")
            }

            await manager.endSession(session)
            await #expect { try await manager.encryptWithSession(message: "after the end", sessionId: session) } throws: {
                isNotFound($0)
            }
            await #expect { try await manager.encryptWithSession(message: "never opened", sessionId: "no such session") } throws: {
                isNotFound($0)
            }
        }
    }

    @Test("a session is not opened for a key that is none, or for no messages")
    func sessionsThatAreNotOpened() async throws {
        try await withManager { manager in
            await #expect { try await manager.createSession(with: "not a key", using: "sender") } throws: { _ in true }
            await #expect { try await manager.createSession(with: recipient.publicKey, using: "sender", ephemeralKeyCount: 0) } throws: {
                isValidationError($0, field: "ephemeralKeyCount")
            }
        }
    }

    @Test("a session that has run out of time encrypts nothing more")
    func expiredSession() async throws {
        try await withManager(sessionDuration: -1) { manager in
            let session = try await manager.createSession(with: recipient.publicKey, using: "sender")

            await #expect { try await manager.encryptWithSession(message: "too late", sessionId: session) } throws: {
                isValidationError($0, field: "session")
            }
            // It is gone with that.
            await #expect { try await manager.encryptWithSession(message: "too late", sessionId: session) } throws: {
                isNotFound($0)
            }
        }
    }

    @Test("content that was received can be described and decrypted, by either method")
    func receivedContent() async throws {
        try await withManager { manager in
            for method in [EncryptionManager.EncryptionMethod.nip44, .nip04, .custom] {
                let sent = try await manager.encrypt(message: "over the wire", to: recipient.publicKey, from: "sender", method: method)
                #expect(sent.ephemeralKey == nil)

                let received = EncryptionManager.EncryptedContent(content: sent.content, method: method)
                let opened = try await manager.decrypt(content: received, from: sender.publicKey, to: "recipient")
                #expect(opened == "over the wire")
            }
        }
    }

    // MARK: - Groups

    @Test("a member who is handed the group's key reads and writes its messages; one who is not, does neither")
    func groupKeyHandOver() async throws {
        try await withManagers { creator, member in
            try await creator.createGroup(id: "book club", members: [sender.publicKey, recipient.publicKey])
            let fromCreator = try await creator.encryptForGroup(message: "chapter one by Friday", groupId: "book club")

            // Without the key the group does not exist for the member.
            await #expect { try await member.decryptFromGroup(encryptedMessage: fromCreator, groupId: "book club") } throws: {
                isNotFound($0)
            }
            await #expect { try await member.encryptForGroup(message: "hello?", groupId: "book club") } throws: {
                isNotFound($0)
            }

            // The key crosses as data: here JSON, in an app inside a gift wrap.
            let handedOver = try JSONEncoder().encode(await creator.groupKey(for: "book club"))
            try await member.importGroupKey(JSONDecoder().decode(EncryptionManager.GroupKey.self, from: handedOver))

            #expect(try await member.decryptFromGroup(encryptedMessage: fromCreator, groupId: "book club") == "chapter one by Friday")
            let fromMember = try await member.encryptForGroup(message: "done already", groupId: "book club")
            #expect(try await creator.decryptFromGroup(encryptedMessage: fromMember, groupId: "book club") == "done already")

            // The same words are never the same message twice.
            let repeated = try await creator.encryptForGroup(message: "chapter one by Friday", groupId: "book club")
            #expect(repeated != fromCreator)
        }
    }

    @Test("after a rotation the old key still opens what was written under it, and the new messages need the new key")
    func groupKeyRotation() async throws {
        try await withManagers { creator, member in
            try await creator.createGroup(id: "team", members: [sender.publicKey])
            try await member.importGroupKey(await creator.groupKey(for: "team"))
            let before = try await creator.encryptForGroup(message: "before", groupId: "team")

            let version = try await creator.rotateGroupKey(groupId: "team")
            #expect(version == 2)
            #expect(try await creator.groupKey(for: "team").version == 2)
            #expect(try await creator.groupKey(for: "team", version: 1).version == 1)
            #expect(try await creator.groupKey(for: "team").key != creator.groupKey(for: "team", version: 1).key)
            let after = try await creator.encryptForGroup(message: "after", groupId: "team")

            // The creator opens both.
            #expect(try await creator.decryptFromGroup(encryptedMessage: before, groupId: "team") == "before")
            #expect(try await creator.decryptFromGroup(encryptedMessage: after, groupId: "team") == "after")

            // The member who was not handed the new key reads only the old.
            #expect(try await member.decryptFromGroup(encryptedMessage: before, groupId: "team") == "before")
            await #expect { try await member.decryptFromGroup(encryptedMessage: after, groupId: "team") } throws: {
                isNotFound($0)
            }

            // Handed the new key, the member reads both, and writes under
            // the new one.
            try await member.importGroupKey(await creator.groupKey(for: "team"))
            #expect(try await member.decryptFromGroup(encryptedMessage: after, groupId: "team") == "after")
            #expect(try await member.decryptFromGroup(encryptedMessage: before, groupId: "team") == "before")
            let reply = try await member.encryptForGroup(message: "got it", groupId: "team")
            #expect(try await creator.decryptFromGroup(encryptedMessage: reply, groupId: "team") == "got it")
        }
    }

    @Test("a message opens as a message of its group, under its key, unaltered — or not at all")
    func groupMessagesAreBound() async throws {
        try await withManagers { creator, other in
            try await creator.createGroup(id: "first", members: [])
            let key = try await creator.groupKey(for: "first")
            let message = try await creator.encryptForGroup(message: "for the first group", groupId: "first")

            // The same key bytes under another group's name do not open it.
            try await other.importGroupKey(EncryptionManager.GroupKey(
                groupId: "second", key: key.key, createdAt: key.createdAt, members: [], version: 1
            ))
            await #expect { try await other.decryptFromGroup(encryptedMessage: message, groupId: "second") } throws: {
                isEncryptionError($0)
            }

            // Nor does another key under the right name.
            try await other.createGroup(id: "first", members: [])
            await #expect { try await other.decryptFromGroup(encryptedMessage: message, groupId: "first") } throws: {
                isEncryptionError($0)
            }

            // One byte changed anywhere, and it does not open.
            var bytes = try #require(Data(base64Encoded: message))
            let last = bytes.count - 1
            bytes[last] ^= 0x01
            await #expect { try await creator.decryptFromGroup(encryptedMessage: bytes.base64EncodedString(), groupId: "first") } throws: {
                isEncryptionError($0)
            }

            // What is no group message is told apart from one that fails.
            await #expect { try await creator.decryptFromGroup(encryptedMessage: "not base64!", groupId: "first") } throws: { _ in true }
            await #expect { try await creator.decryptFromGroup(encryptedMessage: Data("short".utf8).base64EncodedString(), groupId: "first") } throws: {
                isValidationError($0, field: "encryptedMessage")
            }
        }
    }

    @Test("a group's key is not replaced by accident")
    func groupKeyRules() async throws {
        try await withManagers { manager, _ in
            try await manager.createGroup(id: "club", members: [])
            let key = try await manager.groupKey(for: "club")
            #expect(key.key.count == 32)
            #expect(key.version == 1)

            // A second key for the group would take the first one's place.
            await #expect { try await manager.createGroup(id: "club", members: []) } throws: {
                isValidationError($0, field: "groupId")
            }
            await #expect { try await manager.createGroup(id: "", members: []) } throws: {
                isValidationError($0, field: "groupId")
            }
            #expect(try await manager.groupKey(for: "club") == key)

            // The same key again changes nothing; another one for the same
            // version is refused.
            try await manager.importGroupKey(key)
            let other = EncryptionManager.GroupKey(groupId: "club", key: Data(repeating: 7, count: 32), createdAt: Date(), members: [], version: 1)
            await #expect { try await manager.importGroupKey(other) } throws: {
                isValidationError($0, field: "version")
            }

            // What is not a usable key is refused.
            let short = EncryptionManager.GroupKey(groupId: "new", key: Data(repeating: 7, count: 16), createdAt: Date(), members: [], version: 1)
            await #expect { try await manager.importGroupKey(short) } throws: {
                isValidationError($0, field: "key")
            }
            let unversioned = EncryptionManager.GroupKey(groupId: "new", key: Data(repeating: 7, count: 32), createdAt: Date(), members: [], version: 0)
            await #expect { try await manager.importGroupKey(unversioned) } throws: {
                isValidationError($0, field: "version")
            }

            await #expect { try await manager.groupKey(for: "club", version: 9) } throws: { isNotFound($0) }
            await #expect { try await manager.rotateGroupKey(groupId: "nobody's") } throws: { isNotFound($0) }

            await manager.removeGroup(id: "club")
            await #expect { try await manager.groupKey(for: "club") } throws: { isNotFound($0) }
        }
    }

    // MARK: - Expiring events

    @Test("an event that is to expire carries the time, is signed, and is refused a time that is none")
    func expiringEvent() async throws {
        try await withManager { manager in
            let before = Int64(Date().timeIntervalSince1970)
            let event = try await manager.createEphemeralEvent(content: "gone in an hour", kind: .textNote, expiresIn: 3600, using: "sender")

            #expect(event.pubkey == sender.publicKey)
            #expect(try KeyPair.verifyEvent(event))
            let expiration = try #require(NIP40.expirationTimestamp(from: event))
            #expect((before + 3600...before + 3605).contains(expiration))

            for interval in [0, -60, TimeInterval.infinity, TimeInterval.nan] {
                await #expect { try await manager.createEphemeralEvent(content: "", kind: .textNote, expiresIn: interval, using: "sender") } throws: {
                    isValidationError($0, field: "expiresIn")
                }
            }
        }
    }
}
