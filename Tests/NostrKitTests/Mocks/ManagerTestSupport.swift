//
//  ManagerTestSupport.swift
//  NostrKitTests
//
//  What the tests of the managers share: a signer that can be made slow or
//  made to fail, and a relay that behaves like one.
//

import Foundation
import CoreNostr
@testable import NostrKit

/// A signer for tests of what is built on `NostrSigner`.
///
/// It signs and encrypts with a key it holds — as slowly as it is told to,
/// or not at all — and keeps count of what it was asked. That is what a
/// signer in another app looks like from here: it answers when it answers,
/// and each question costs its user a moment.
actor TestSigner: NostrSigner {

    /// What a signer that was told to fail throws.
    struct Refusal: Error, Equatable {}

    private let signer: KeyPairSigner
    private let key: PublicKey

    private var signingDelay: Duration = .zero
    private var isRefusing = false
    private var whileSigning: (@Sendable (_ request: Int) async -> Void)?

    /// Every template the signer was asked to sign, in order, whether or not
    /// it did.
    private(set) var signingRequests: [UnsignedEvent] = []

    /// How many times the signer was asked to decrypt something.
    private(set) var decryptionCount = 0

    /// How many times the signer was asked to encrypt something.
    private(set) var encryptionCount = 0

    /// The most signatures the signer was ever working on at the same time.
    private(set) var mostSignaturesAtOnce = 0

    private var signaturesInProgress = 0

    init(_ keyPair: KeyPair) {
        signer = KeyPairSigner(keyPair)
        key = keyPair.publicKey
    }

    /// Makes every signature take this long from now on.
    func setSigningDelay(_ delay: Duration) {
        signingDelay = delay
    }

    /// Makes the signer turn down everything it is asked from now on, or
    /// stop doing so.
    func setRefusing(_ refusing: Bool) {
        isRefusing = refusing
    }

    /// Has `body` run each time a signature is asked for, before the signer
    /// answers: the place to let something happen behind its back. `body`
    /// is told how many signatures have been asked for, this one included.
    func whileSigning(_ body: (@Sendable (_ request: Int) async -> Void)?) {
        whileSigning = body
    }

    // MARK: NostrSigner

    /// A signer says who it is even when it will sign nothing.
    func publicKey() async throws -> PublicKey {
        key
    }

    func sign(_ template: UnsignedEvent) async throws -> NostrEvent {
        signingRequests.append(template)
        if isRefusing { throw Refusal() }

        signaturesInProgress += 1
        mostSignaturesAtOnce = max(mostSignaturesAtOnce, signaturesInProgress)
        defer { signaturesInProgress -= 1 }

        await whileSigning?(signingRequests.count)
        try await Task.sleep(for: signingDelay)
        return try await signer.sign(template)
    }

    func nip44Encrypt(_ plaintext: String, to peer: PublicKey) async throws -> String {
        encryptionCount += 1
        if isRefusing { throw Refusal() }
        return try await signer.nip44Encrypt(plaintext, to: peer)
    }

    func nip44Decrypt(_ payload: String, from peer: PublicKey) async throws -> String {
        decryptionCount += 1
        if isRefusing { throw Refusal() }
        return try await signer.nip44Decrypt(payload, from: peer)
    }

    func nip04Encrypt(_ plaintext: String, to peer: PublicKey) async throws -> String {
        encryptionCount += 1
        if isRefusing { throw Refusal() }
        return try await signer.nip04Encrypt(plaintext, to: peer)
    }

    func nip04Decrypt(_ ciphertext: String, from peer: PublicKey) async throws -> String {
        decryptionCount += 1
        if isRefusing { throw Refusal() }
        return try await signer.nip04Decrypt(ciphertext, from: peer)
    }
}

/// Runs `body` with a pool connected, over a real WebSocket, to a relay on
/// the loopback interface that keeps what it is sent and answers each
/// request from what it has, filter by filter — the way a real relay does.
///
/// - Parameters:
///   - stored: What the relay has to begin with. More can be put there
///     while `body` runs, with `BrokerRelay.store(_:)`: another app
///     publishing on the side.
///   - body: Given the pool and the relay
func withStoringRelay<Value>(
    holding stored: [NostrEvent] = [],
    _ body: (NostrKit.RelayPool, BrokerRelay) async throws -> Value
) async throws -> Value {
    let relay = try BrokerRelay(storesEvents: true)
    let url = try await relay.start()
    relay.store(stored)

    let pool = NostrKit.RelayPool(configuration: NostrKit.RelayPool.Configuration(autoReconnect: false))

    let outcome: Result<Value, any Error>
    do {
        try await pool.addRelay(url: url)
        try await pool.connect(to: url)
        outcome = .success(try await body(pool, relay))
    } catch {
        outcome = .failure(error)
    }

    await pool.disconnectAll()
    relay.stop()
    return try outcome.get()
}

/// What `task` returns, with the caller's cancellation passed on to it.
///
/// A task made with `Task { }` does not hear of the cancellation of whoever
/// waits for it. A test that has run out of time would wait on regardless —
/// for good, if the task is one that only ends when something else does.
func value<Success: Sendable>(of task: Task<Success, any Error>) async throws -> Success {
    try await withTaskCancellationHandler {
        try await task.value
    } onCancel: {
        task.cancel()
    }
}
