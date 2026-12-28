//
//  BunkerResponder.swift
//  NostrKit
//
//  NIP-46: Nostr Remote Signing — answering without relays and without a user at hand.
//

import Foundation
import CoreNostr

/// Answers a client's NIP-46 requests one at a time, with nothing but the key
/// and what the user has already allowed.
///
/// ``BunkerSigner`` is a signer that is up and running: it listens on relays
/// and can put a request to the user. This is for a process that is there
/// for a single request and gone again, such as an app extension the system
/// launches because a client on the same device wants a signature (see
/// ``NIP46LocalTransport``). It is given the sessions the signer app keeps:
///
/// ```swift
/// let responder = BunkerResponder(signerKeyPair: keyPair, sessions: sessions)
/// guard let answer = responder.answer(to: request) else {
///     // Not for this process to answer: the client asks the app, over relays.
///     return nil
/// }
/// ```
///
/// It never says no. A client it does not know, an operation the user has not
/// allowed, anything that changes the connection itself: all of that goes
/// without an answer, and is left to the signer app, which can ask its user.
public struct BunkerResponder: Sendable {
    private let signerKeyPair: KeyPair
    private let userKeyPair: KeyPair
    private let sessions: [BunkerClientSession]
    private let maxEventAge: TimeInterval

    /// - Parameters:
    ///   - signerKeyPair: The identity the clients are paired with
    ///   - userKeyPair: The identity events are signed as, if it is not the
    ///     same one
    ///   - sessions: The clients the user has let in, with what each of them
    ///     may do
    ///   - maxEventAge: How many seconds the date of a request may be off.
    ///     Client and signer share a clock here, so it need not be many
    public init(
        signerKeyPair: KeyPair,
        userKeyPair: KeyPair? = nil,
        sessions: [BunkerClientSession],
        maxEventAge: TimeInterval = 60
    ) {
        self.signerKeyPair = signerKeyPair
        self.userKeyPair = userKeyPair ?? signerKeyPair
        self.sessions = sessions
        self.maxEventAge = maxEventAge
    }

    /// Carries out `event`, a request of kind 24133, if the client that signed
    /// it may have it carried out.
    ///
    /// An operation that is allowed and fails is answered with the failure:
    /// asking the signer app again would not end differently.
    ///
    /// - Parameters:
    ///   - event: The request as the client sent it
    ///   - date: When it arrived
    /// - Returns: The response, signed, and encrypted to that client; `nil`
    ///   if this is not a request to answer here
    public func answer(to event: NostrEvent, at date: Date = Date()) -> NostrEvent? {
        guard let session = sessions.first(where: { $0.clientPubkey == event.pubkey }),
              let request = request(in: event, at: date),
              let method = NIP46.Method(rawValue: request.method),
              let response = response(to: request, method: method, for: session) else { return nil }

        return try? envelope(for: response, to: session.clientPubkey, at: date)
    }

    /// The request in `event`, if it is authentic, recent and legible.
    private func request(in event: NostrEvent, at date: Date) -> NIP46.Request? {
        guard event.kind == EventKind.remoteSigningRequest.rawValue,
              abs(date.timeIntervalSince1970 - TimeInterval(event.createdAt)) <= maxEventAge,
              (try? KeyPair.verifyEvent(event)) == true,
              let plaintext = try? signerKeyPair.decryptNIP44(payload: event.content, from: event.pubkey) else {
            return nil
        }
        return try? JSONDecoder().decode(NIP46.Request.self, from: Data(plaintext.utf8))
    }

    private func response(
        to request: NIP46.Request,
        method: NIP46.Method,
        for session: BunkerClientSession
    ) -> NIP46.Response? {
        switch method {
        case .ping:
            return .success(id: request.id, result: "pong")

        case .getPublicKey:
            return .success(id: request.id, result: userKeyPair.publicKey)

        case .connect, .switchRelays, .logout:
            // These are about the connection, which is the signer app's to
            // keep.
            return nil

        case .signEvent, .nip04Encrypt, .nip04Decrypt, .nip44Encrypt, .nip44Decrypt:
            let operation: BunkerOperation
            do {
                operation = try BunkerOperation(method: method, params: request.params)
            } catch {
                return .failure(id: request.id, error: error.message)
            }

            guard session.hasPermission(for: method, eventKind: operation.eventKind) else { return nil }

            do {
                return .success(id: request.id, result: try result(of: operation))
            } catch {
                return .failure(id: request.id, error: "operation failed")
            }
        }
    }

    private func result(of operation: BunkerOperation) throws -> String {
        switch operation {
        case .signEvent(let unsignedEvent):
            try userKeyPair.signEvent(unsignedEvent.event(by: userKeyPair.publicKey)).nip46Result()
        case .nip04Encrypt(let plaintext, let peer):
            try userKeyPair.encrypt(message: plaintext, to: peer)
        case .nip04Decrypt(let ciphertext, let peer):
            try userKeyPair.decrypt(message: ciphertext, from: peer)
        case .nip44Encrypt(let plaintext, let peer):
            try userKeyPair.encryptNIP44(message: plaintext, to: peer)
        case .nip44Decrypt(let ciphertext, let peer):
            try userKeyPair.decryptNIP44(payload: ciphertext, from: peer)
        }
    }

    private func envelope(for response: NIP46.Response, to clientPubkey: String, at date: Date) throws -> NostrEvent {
        let json = String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
        return try signerKeyPair.signEvent(NostrEvent(
            pubkey: signerKeyPair.publicKey,
            createdAt: date,
            kind: EventKind.remoteSigningRequest.rawValue,
            tags: [["p", clientPubkey]],
            content: try signerKeyPair.encryptNIP44(message: json, to: clientPubkey)
        ))
    }
}

// MARK: - Operations

/// Something a client asks to have done with the user's key.
///
/// The parameters are checked STRICTLY when a request is turned into one of
/// these, before anything touches the key: a signer that fills in defaults
/// for malformed requests can be tricked into signing something the user
/// never saw.
enum BunkerOperation: Sendable {
    case signEvent(NIP46.UnsignedEvent)
    case nip04Encrypt(plaintext: String, peer: String)
    case nip04Decrypt(ciphertext: String, peer: String)
    case nip44Encrypt(plaintext: String, peer: String)
    case nip44Decrypt(ciphertext: String, peer: String)

    /// Why a request is not one of these, in the words the client is answered with.
    struct InvalidRequest: Error, Equatable {
        let message: String
    }

    init(method: NIP46.Method, params: [String]) throws(InvalidRequest) {
        switch method {
        case .signEvent:
            guard let json = params.first,
                  let event = try? JSONDecoder().decode(NIP46.UnsignedEvent.self, from: Data(json.utf8)) else {
                throw InvalidRequest(message: "invalid sign_event params: expected {kind, content, tags, created_at}")
            }
            self = .signEvent(event)

        case .nip04Encrypt, .nip04Decrypt, .nip44Encrypt, .nip44Decrypt:
            guard params.count >= 2, Validation.isValidPublicKey(params[0]) else {
                throw InvalidRequest(message: "invalid params: expected [pubkey, payload]")
            }
            let (peer, payload) = (params[0], params[1])
            self = switch method {
            case .nip04Encrypt: .nip04Encrypt(plaintext: payload, peer: peer)
            case .nip04Decrypt: .nip04Decrypt(ciphertext: payload, peer: peer)
            case .nip44Encrypt: .nip44Encrypt(plaintext: payload, peer: peer)
            default: .nip44Decrypt(ciphertext: payload, peer: peer)
            }

        case .connect, .getPublicKey, .ping, .switchRelays, .logout:
            throw InvalidRequest(message: "unsupported method: \(method.rawValue)")
        }
    }

    /// The kind of the event to sign, which a permission can be limited to.
    var eventKind: Int? {
        guard case .signEvent(let event) = self else { return nil }
        return event.kind
    }

    /// The event to sign, when that is what is asked for.
    var unsignedEvent: NIP46.UnsignedEvent? {
        guard case .signEvent(let event) = self else { return nil }
        return event
    }
}

extension NIP46.UnsignedEvent {
    /// The event a client described, as `pubkey` would publish it, still to be signed.
    func event(by pubkey: String) -> NostrEvent {
        NostrEvent(
            pubkey: pubkey,
            createdAt: Date(timeIntervalSince1970: TimeInterval(created_at)),
            kind: kind,
            tags: tags,
            content: content
        )
    }
}

extension NostrEvent {
    /// The event as a `sign_event` response carries it.
    func nip46Result() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}
