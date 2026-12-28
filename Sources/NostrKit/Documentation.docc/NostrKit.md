# ``NostrKit``

Connect to relays, keep keys in the Keychain, and read and write Nostr from an app.

## Overview

A Nostr app does two kinds of work. One is the protocol: events, keys, signatures, filters and the NIPs. That is CoreNostr, which NostrKit re-exports. The other is everything that touches the system, and that is NostrKit:

- **Relays.** ``RelayPool-1nia6`` keeps WebSocket connections up, sends subscriptions again after a drop, answers authentication challenges, checks every event's signature, and delivers each event once however many relays send it.
- **Keys.** ``SecureKeyStore`` keeps key pairs in the Keychain, behind Face ID or Touch ID if you ask for it.
- **Signers and wallets.** ``RemoteSignerManager`` asks a signer app to sign (NIP-46), ``BunkerSigner`` is the signer's side of that, and ``WalletConnectManager`` pays and receives through a Lightning wallet (NIP-47).
- **Profiles, content and social.** ``ProfileManager``, ``ContentManager`` and ``SocialManager`` read and write the kinds of event an app is made of: profiles and follow lists, notes, replies, reactions and articles, zaps and notifications.
- **Storage.** ``EventCache`` keeps verified events in memory and on disk.
- **SwiftUI.** ``NostrEventStream`` is a list of events that a view can show.

NostrKit needs iOS 18, macOS 15 or Mac Catalyst 18, and Swift 6.2. tvOS and watchOS are not supported.

> Important: Import `NostrKit`, and only `NostrKit`. CoreNostr still ships an older `RelayPool` and `ConnectionState` of its own. In a file that imports both modules `RelayPool()` quietly makes CoreNostr's, and the two names stop compiling as types unless you write `NostrKit.RelayPool` and `NostrKit.ConnectionState`.

### Adding NostrKit to a Project

In Xcode, choose **File > Add Package Dependencies** and enter `https://github.com/SparrowTek/NostrKit.git`. In a package manifest:

```swift
dependencies: [
    .package(url: "https://github.com/SparrowTek/NostrKit.git", from: "6.0.0")
]
```

### Reading

Add relays to a pool, connect, and ask. A fetch returns what the relays have stored; a subscription stays open and delivers what arrives.

```swift
import NostrKit

let pool = RelayPool()
try await pool.addRelay(url: "wss://relay.damus.io")
try await pool.addRelay(url: "wss://nos.lol")
await pool.connectAll()

let stored = try await pool.fetchEvents(
    matching: [Filter(kinds: [EventKind.textNote.rawValue], limit: 20)]
)
print("\(stored.count) notes")

let live = try await pool.subscribe(
    filters: [Filter(kinds: [EventKind.textNote.rawValue], since: Date())],
    id: "live"
)
for await event in await live.events {
    print(event.content)
}
```

<doc:ManagingRelays> goes through roles, connection state, authentication and choosing relays.

### Writing

Whatever writes takes a ``NostrSigner``. A signer can be a key from the Keychain or another app that holds the key, and the rest of your code does not need to know which.

```swift
let keyStore = SecureKeyStore()
try await keyStore.store(try KeyPair.generate(), for: "main", name: "Personal")

let signer: any NostrSigner = KeyPairSigner(try await keyStore.retrieve(identity: "main"))
let note = try await signer.sign(
    UnsignedEvent(kind: EventKind.textNote.rawValue, content: "Hello, Nostr")
)

for result in await pool.publish(note) where !result.success {
    print("\(result.relay) refused: \(result.message ?? "no reason given")")
}
```

<doc:KeyManagement> is about where keys live, and <doc:GettingStartedWithRemoteSigning> about leaving them in a signer app.

### In a View

```swift
import SwiftUI

struct FeedView: View {
    let pool: RelayPool
    @State private var feed: NostrEventStream?

    var body: some View {
        List(feed?.events ?? [], id: \.id) { event in
            Text(event.content)
        }
        .task {
            let feed = feed ?? NostrEventStream(relayPool: pool)
            self.feed = feed
            await feed.subscribe(
                to: Filter(kinds: [EventKind.textNote.rawValue], limit: 50),
                id: "feed"
            )
        }
    }
}
```

<doc:SwiftUIIntegration> has the rest: connection state, errors, writing from a view, and previews.

## Topics

### Essentials

- <doc:ManagingRelays>
- <doc:KeyManagement>
- <doc:SwiftUIIntegration>
- <doc:PerformanceOptimization>

### Relays

- ``RelayPool-1nia6``
- ``PoolSubscription``
- ``RelayPoolDelegate``
- ``RelayInformation``
- ``RelayError``
- ``RelayDiscovery-class``

### One Relay at a Time

- ``RelayService``
- ``RelayServiceError``
- ``ResilientRelayService``
- ``RelayServiceProtocol``
- ``ResilienceConfiguration``
- ``ResilienceStatistics``
- ``BackoffManager``
- ``HeartbeatManager``
- ``SubscriptionStateManager``
- ``WebSocketStream``

### Events and Subscriptions

- ``SubscriptionManager``
- ``QueryBuilder``
- ``RelativeTime``
- ``EventCache``

### SwiftUI

- ``NostrEventStream``
- ``EventQueryBuilder``

### Keys

- ``SecureKeyStore``
- ``EnhancedSecureKeyStore``
- ``KeyUsagePurpose``
- ``EncryptionManager``

### Remote Signing

- <doc:GettingStartedWithRemoteSigning>
- ``RemoteSignerManager``
- ``BunkerSigner``
- ``BunkerResponder``
- ``NIP46LocalTransport``
- ``BunkerConfiguration``
- ``BunkerClientSession``
- ``BunkerSessionStore``
- ``InMemoryBunkerSessionStore``
- ``BunkerIssuedSecret``
- ``BunkerApprovalRequest``
- ``BunkerSignerEvent``
- ``BunkerSignerError``
- ``NIP46KeyProvider``
- ``KeyPairKeyProvider``
- ``NIP46EncryptionScheme``

### Wallets and Payments

- <doc:GettingStartedWithNWC>
- <doc:HandlingPaymentErrors>
- ``WalletConnectManager``
- ``NWCEvent``
- ``NWCPaymentNotification``
- ``WalletSubscription``
- ``LNURLTransport``
- ``URLSessionLNURLTransport``

### Profiles, Content and Social

- ``ProfileManager``
- ``ContentManager``
- ``SocialManager``

### Errors

- ``NostrKitError``
- ``ContextualError``
- ``ErrorContext``
- ``ErrorReporter``
- ``ConsoleErrorReporter``

### Logging

- ``NostrKitLogger``
- ``LoggingConfiguration``
- ``LogCategory``
- ``LogMetadata``
- ``LogHandler``
- ``FileLogHandler``
- ``AnalyticsLogHandler``
