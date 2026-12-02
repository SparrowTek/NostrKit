//
//  IsolatedKeyStore.swift
//  NostrKitTests
//
//  Key stores for tests that touch the real Keychain.
//

import Foundation
@testable import NostrKit

/// Lets a few tests at a time use the Keychain.
///
/// A Keychain call blocks the thread it is made on until the system's
/// security daemon has answered, and the daemon answers one caller at a time.
/// Tests run in parallel, on a pool with one thread per core; a few dozen of
/// them storing keys at once leaves that pool with no thread to spare, and
/// every test that measures time — a timeout, a wait for something to happen
/// — goes wrong along with them.
enum KeychainAccess {
    /// Whether the current task is already inside ``with(_:)``, so that a
    /// test that uses two key stores does not wait for itself.
    @TaskLocal private static var isHeld = false

    private static let gate = Gate(limit: 2)

    /// Runs `body` while holding one of the few places at the Keychain.
    static func with<Value>(_ body: () async throws -> Value) async throws -> Value {
        guard !isHeld else { return try await body() }

        await gate.enter()
        let outcome: Result<Value, any Error>
        do {
            outcome = .success(try await $isHeld.withValue(true) { try await body() })
        } catch {
            outcome = .failure(error)
        }
        await gate.leave()
        return try outcome.get()
    }

    private actor Gate {
        private var free: Int
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(limit: Int) {
            free = limit
        }

        func enter() async {
            guard free == 0 else {
                free -= 1
                return
            }
            await withCheckedContinuation { waiting.append($0) }
        }

        func leave() {
            if waiting.isEmpty {
                free += 1
            } else {
                // The place goes straight to whoever has waited longest.
                waiting.removeFirst().resume()
            }
        }
    }
}

/// Runs `body` with a key store that has a Keychain service of its own, and
/// removes everything stored in it afterwards, whether `body` returned or
/// threw.
///
/// Listing identities reads every item under a store's service. With the
/// service every store shares by default, that includes whatever an
/// interrupted run left behind — and if another test runner created it,
/// macOS stops to ask a person for permission, which hangs an unattended run
/// for good.
func withIsolatedKeyStore<Value>(
    _ body: (SecureKeyStore) async throws -> Value
) async throws -> Value {
    try await KeychainAccess.with {
        let keyStore = SecureKeyStore(service: "com.nostrkit.tests.\(UUID().uuidString)")

        let outcome: Result<Value, any Error>
        do {
            outcome = .success(try await body(keyStore))
        } catch {
            outcome = .failure(error)
        }

        for identity in (try? await keyStore.listIdentities()) ?? [] {
            try? await keyStore.delete(identity: identity.id)
        }
        return try outcome.get()
    }
}
