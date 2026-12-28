//
//  NIP46LocalTransport.swift
//  NostrKit
//
//  NIP-46: Nostr Remote Signing — a way to a signer on the same device.
//

import Foundation
import CoreNostr

/// A way to a remote signer that does not lead through relays.
///
/// A signer that is an app on the same device is asleep whenever it is not
/// on screen, and no relay can wake it. Where the system has a way to reach
/// such an app all the same — on Apple platforms a CryptoTokenKit token
/// extension, which is launched when somebody asks it for a signature — an
/// app wraps it in this protocol and gives it to
/// ``RemoteSignerManager/localTransport``.
///
/// What it carries is what a relay carries: a request the client signed and
/// encrypted to the signer, and the signer's answer to it. It therefore has
/// to be trusted no further than a relay is. The manager checks who an answer
/// comes from, and takes one it cannot verify for no answer.
///
/// On the signer's side, ``BunkerResponder`` makes the answers.
public protocol NIP46LocalTransport: Sendable {
    /// Hands `request` to the signer.
    ///
    /// The manager puts every request here first and is not in a hurry to go
    /// elsewhere: an implementation whose way to the signer can get stuck
    /// gives up by itself after a time.
    ///
    /// - Parameter request: The request as a relay would be given it: a
    ///   signed event of kind 24133
    /// - Returns: The event the signer answered with; `nil` if there is no
    ///   signer to be reached this way, or it leaves the request to be made
    ///   over relays
    func answer(to request: NostrEvent) async -> NostrEvent?
}
