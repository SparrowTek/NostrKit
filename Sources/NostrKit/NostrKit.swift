/// NostrKit: what a Nostr app needs from the system.
///
/// CoreNostr is the protocol (events, keys, signatures, filters and the NIPs),
/// written to be shared by every platform. NostrKit adds what is not: WebSocket
/// connections to relays (`RelayPool`), the Keychain (`SecureKeyStore`), a cache on disk
/// (`EventCache`), remote signers and wallets (`RemoteSignerManager`,
/// `WalletConnectManager`), and what a SwiftUI view shows (`NostrEventStream`).
///
/// ```swift
/// import NostrKit
///
/// let pool = RelayPool()
/// try await pool.addRelay(url: "wss://relay.damus.io")
/// await pool.connectAll()
///
/// let keyPair = try KeyPair.generate()
/// let note = try CoreNostr.createTextNote(keyPair: keyPair, content: "Hello")
/// let results = await pool.publish(note)
/// ```
///
/// CoreNostr is re-exported below, so `import NostrKit` is the only import an
/// app needs, and the only one it should write. CoreNostr still has an older
/// `RelayPool` and `ConnectionState` of its own. In a file that imports both
/// modules `RelayPool()` makes CoreNostr's, and the two names no longer compile
/// as types unless they are written `NostrKit.RelayPool` and
/// `NostrKit.ConnectionState`.

@_exported import CoreNostr