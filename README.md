# NostrKit

A Swift package for building NOSTR apps on Apple platforms: relay connections, subscriptions, caching, key storage, remote signing (NIP-46) and wallet connections (NIP-47).

## Overview

NostrKit is the part of the stack that talks to the network and to the system. The protocol itself (events, keys, signatures, encryption, the NIP models) lives in [CoreNostr](https://github.com/SparrowTek/CoreNostr), which NostrKit re-exports: `import NostrKit` is all an app needs.

- 🌐 **Relays**: a pool of WebSocket connections (`URLSession`) that reconnects, re-subscribes and answers NIP-42 challenges
- 📡 **Subscriptions**: events verified, deduplicated across relays, and held to the filters that asked for them
- 💾 **Caching**: an event cache in memory, optionally on disk
- 🔐 **Keys**: Keychain storage with permissions, biometric protection and password-protected backups
- ✍️ **Remote signing**: a NIP-46 client (`RemoteSignerManager`) and a signer (`BunkerSigner`)
- ⚡ **Lightning**: a NIP-47 wallet client (`WalletConnectManager`) and zaps (NIP-57)
- 👥 **Social**: profiles, contact lists, NIP-51 lists, reactions, reposts, articles, communities, statuses

> **One import.** CoreNostr still ships an older `RelayPool` of its own. In a file that imports both modules, `RelayPool()` quietly means that one. Import only `NostrKit`, or write `NostrKit.RelayPool`.

## Key Features

### Relay Infrastructure
- **RelayPool**: many relays behind one interface, each marked for reading, writing or both
- **Auto-reconnection**: exponential backoff; subscriptions are taken up again on the relays they were on
- **Health scoring**: relays that fail are scored down and reported
- **Scoped requests**: a subscription or a fetch can be aimed at chosen relays
- **Relay discovery**: NIP-65 relay lists of a user and of their follows

### Event Management
- **EventCache**: verified events in memory, optionally persisted to disk
- **SubscriptionManager**: managed subscriptions with caching, renewal and inactivity timeouts
- **Deduplication**: an event arrives once, however many relays send it
- **QueryBuilder**: a fluent way to write filters
- **NostrEventStream**: an `@Observable` event list for SwiftUI

### Social Features
- **Profiles**: fetch, update field by field, NIP-05 verification
- **Lists**: follows, mutes (public and private), bookmarks, pins and the other NIP-51 lists
- **Content**: notes, replies (NIP-10), reactions (NIP-25), reposts (NIP-18), articles (NIP-23)
- **Zaps**: requests, invoices checked against the amount asked, receipts checked against the recipient's service (NIP-57)
- **Communities**: join and post (NIP-72)
- **Statuses**: NIP-38

### Security & Storage
- **SecureKeyStore**: keys in the Keychain, per identity, with permissions and optional biometric protection
- **Backups**: every identity in one password-protected file (AES-256-GCM, PBKDF2)
- **Signers**: everything that writes takes a `NostrSigner`, so a key held by another app works like one held here
- **Encryption**: NIP-44, NIP-04 for old messages, gift wraps (NIP-59)
- **Privacy manifest**: the package declares the one required-reason API it uses

## Installation

Add NostrKit to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/SparrowTek/NostrKit.git", from: "6.0.0")
]
```

## Quick Start

```swift
import NostrKit

// A pool of relays
let pool = RelayPool()
try await pool.addRelay(url: "wss://relay.damus.io")
try await pool.addRelay(url: "wss://nos.lol")
await pool.connectAll()

// Sign a note and publish it
let keyPair = try KeyPair.generate()
let note = try CoreNostr.createTextNote(keyPair: keyPair, content: "Hello from NostrKit! 🚀")
let results = await pool.publish(note)
print("Accepted by \(results.filter { $0.success }.count) of \(results.count) relays")

// What the relays have stored…
let notes = Filter(kinds: [EventKind.textNote.rawValue], limit: 20)
let stored = try await pool.fetchEvents(matching: [notes])
print("\(stored.count) notes")

// …and what comes in from now on
let subscription = try await pool.subscribe(filters: [notes])
for await event in await subscription.events {
    print("New event: \(event.content)")
}
```

## Core Components

### RelayPool - Multi-Relay Management

```swift
let pool = RelayPool(configuration: RelayPool.Configuration(
    maxConnections: 10,
    initialReconnectDelay: 1,
    maxReconnectDelay: 300,
    backoffMultiplier: 2,
    autoReconnect: true
))

// What a relay is for: reading, writing, or both
try await pool.addRelay(
    url: "wss://relay.damus.io",
    metadata: RelayPool.RelayMetadata(read: true, write: true, isPrimary: true)
)
try await pool.addRelay(url: "wss://relay.nostr.band")
await pool.connectAll()

// Publishing says what each relay answered
let results = await pool.publish(event)                    // once every relay has answered
let first = await pool.publish(event, until: .firstAcceptance) // once one relay has taken it
try await pool.publish(event: event)                       // throws unless a relay accepted

// A question for some relays only: a search where search is offered,
// someone's notes on the relays they write to
let found = try await pool.fetchEvents(
    matching: [Filter(kinds: [EventKind.textNote.rawValue], search: "nostr")],
    from: ["wss://relay.nostr.band"]
)

// NIP-42: answer the relays that ask who is there
await pool.setAuthenticator(keyPair: keyPair)

// Connections as they come and go
for await states in await pool.relayStates() {
    let connected = states.filter { $0.value == .connected }.keys
    print("Connected to \(connected.sorted())")
}
```

A subscription delivers what its filters ask for, once per event, whichever relays send it. Events that fail verification never arrive (`Configuration.verifiesEvents`), and neither does anything a relay sends that the filters did not ask for.

### SecureKeyStore - Key Management

```swift
let keyStore = SecureKeyStore()

// Store a key pair in the Keychain. `.full` may sign, decrypt and derive;
// permissions with `requiresBiometrics: true` put the key behind Face ID or
// Touch ID.
try await keyStore.store(
    keyPair,
    for: "main",
    name: "My Nostr Identity",
    permissions: .full
)

let restored = try await keyStore.retrieve(identity: "main")
let identities = try await keyStore.listIdentities()

// Every identity in one password-protected backup, and back again
let backup = try await keyStore.createBackup(password: password)
let count = try await keyStore.restoreBackup(from: backup, password: password)
```

### ProfileManager - User Profiles

Everything the managers write comes in two forms. One takes a `NostrSigner`
and works the same whether the key is held by the app (`KeyPairSigner`) or by
a signer somewhere else (`RemoteSignerManager`, NIP-46). The other takes the
name of an identity in the manager's `SecureKeyStore` (`using: "main"`).

```swift
let profileManager = ProfileManager(
    relayPool: relayPool,
    eventCache: eventCache
)
let signer: any NostrSigner = KeyPairSigner(keyPair) // or a RemoteSignerManager

// Fetch and verify a profile. A name counts as verified only if its domain
// answers and names this key; a domain that cannot be asked throws.
let profile = try await profileManager.fetchProfile(pubkey: pubkey)
if let nip05 = profile.nip05 {
    let verification = try await profileManager.verifyNIP05(
        identifier: nip05,
        pubkey: pubkey
    )
    print(verification.verified)
}

// Update your profile. Only the fields you name change: the rest of the
// profile stays as it is on the relays. An empty string removes a field.
try await profileManager.updateProfile(
    name: "Alice",
    about: "Building on NOSTR",
    picture: "https://example.com/avatar.jpg",
    nip05: "alice@example.com",
    signer: signer
)

// Follow and unfollow. Each reads the contact list from the relays first,
// and changes that one contact.
try await profileManager.follow(pubkey, signer: signer)
try await profileManager.unfollow(pubkey, signer: signer)

// Lists (NIP-51): one item at a time, in public or — encrypted to yourself —
// in private. Everything else on the list stays as it is.
try await profileManager.mute(spammerPubkey, privately: true, signer: signer)
try await profileManager.add(.event(noteId, relay: nil), to: .bookmark, signer: signer)
try await profileManager.remove(.hashtag("politics"), from: .interests, signer: signer)
```

### ContentManager - Content Publishing

```swift
let contentManager = ContentManager(
    relayPool: relayPool,
    eventCache: eventCache
)

// Publish an article (NIP-23). Publishing again under the same identifier
// replaces it; `isDraft: true` publishes a draft (kind 30024) instead.
let article = try await contentManager.publishArticle(
    title: "Understanding NOSTR",
    content: markdownContent,
    summary: "A comprehensive guide to NOSTR",
    tags: ["nostr", "tutorial", "decentralized"],
    identifier: "understanding-nostr",
    signer: signer
)

// Create a reply with proper threading (NIP-10)
let reply = try await contentManager.reply(
    to: parentEventId,
    content: "Great post! Here's my thoughts...",
    mentions: [authorPubkey],
    signer: signer
)

// React to content (NIP-25), and read the tally back
try await contentManager.react(to: eventId, with: "⚡", signer: signer)
let reactions = try await contentManager.fetchReactions(
    for: eventId,
    currentUser: try await signer.publicKey()
)

// Repost (NIP-18). With a comment it becomes a quote.
try await contentManager.repost(eventId, signer: signer)
try await contentManager.repost(eventId, comment: "Worth reading!", signer: signer)
```

### SocialManager - Social Features

```swift
let socialManager = SocialManager(
    relayPool: relayPool,
    profileManager: profileManager,
    eventCache: eventCache
)

// Zap (NIP-57). The recipient's Lightning service is asked whether it issues
// zap receipts and takes the amount; the request is signed, and the invoice
// that pays it is returned only if it is for the amount asked.
let request = try await socialManager.createZapRequest(
    to: recipientPubkey,
    amount: 21_000, // millisats
    comment: "Great post! ⚡",
    signer: signer
)
let invoice = try await socialManager.fetchZapInvoice(for: request)
try await walletManager.payInvoice(invoice.string)

// Zaps received. Only receipts issued by the recipient's own Lightning
// service count; anyone can publish a receipt.
let zaps = try await socialManager.fetchZaps(for: eventId)
let total = try await socialManager.getTotalZapAmount(for: eventId)

// Communities (NIP-72) are named by their address: 34550:<author>:<identifier>
let communityId = "34550:\(ownerPubkey):swift"
try await socialManager.joinCommunity(communityId, signer: signer)
try await socialManager.postToCommunity(
    content: "Hi everyone.",
    communityId: communityId,
    signer: signer
)

// Check notifications
let notifications = try await socialManager.fetchNotifications(
    pubkey: try await signer.publicKey(),
    since: lastChecked
)

// Status (NIP-38)
try await socialManager.updateStatus(.general, content: "Working", signer: signer)
```

### EventCache - Event Caching

```swift
// In memory…
let cache = EventCache(configuration: .memory(maxEvents: 10_000))
// …or on disk as well
let persistent = EventCache(configuration: .persistent(directory: cacheDirectory))

// Only authentic events are kept. `false` means it was there already.
let isNew = try await cache.store(event)

// Query with a filter, as you would ask a relay
let cached = await cache.query(
    filter: Filter(authors: [pubkey], kinds: [EventKind.textNote.rawValue])
)
let one = await cache.event(id: eventId)

let stats = await cache.statistics()
print("\(stats.totalEvents) events, \(stats.cacheHits) hits, \(stats.cacheMisses) misses")
```

### SubscriptionManager - Event Subscriptions

```swift
let subscriptions = SubscriptionManager(relayPool: pool, cache: cache)

// A subscription that is deduplicated, cached, and renewed when it goes quiet
let feed = try await subscriptions.subscribe(
    filters: [Filter(kinds: [EventKind.textNote.rawValue], limit: 20)],
    options: .realtime
)
for await event in feed.events {
    print("New event: \(event.content)")
}

// Close it when the screen goes away
await subscriptions.closeSubscription(feed.id)

// A question with an answer: returns when the relays have sent what they have
let lastHour = try await subscriptions.query(
    QueryBuilder().textNotes().lastHour().limit(50)
)
```

## Advanced Usage

### Query Builder

```swift
// One filter, written fluently
let filter = QueryBuilder()
    .authors([alice, bob])
    .kinds(.textNote, .longFormContent)
    .since(.oneDay)
    .hashtags("nostr", "bitcoin")
    .referencingUsers(mentionedPubkey)
    .limit(100)
    .build()

let subscription = try await pool.subscribe(filters: [filter])

// Common questions are ready-made
let replies = try await pool.subscribe(query: .thread(rootEvent: note))
let mentions = try await pool.subscribe(query: .mentioning(pubkey))
```

### SwiftUI

`NostrEventStream` is an `@Observable` list of events for a view to show. It closes its subscriptions when it goes away.

```swift
struct FeedView: View {
    @State private var stream: NostrEventStream

    init(pool: RelayPool) {
        _stream = State(initialValue: NostrEventStream(relayPool: pool))
    }

    var body: some View {
        List(stream.events, id: \.id) { event in
            Text(event.content)
        }
        .overlay {
            if stream.isLoading { ProgressView() }
        }
        .task {
            await stream.subscribe(
                to: Filter(kinds: [EventKind.textNote.rawValue], limit: 50),
                id: "feed"
            )
        }
    }
}
```

### Network Resilience

`RelayPool` reconnects on its own. For one relay outside a pool there is `ResilientRelayService`: from `connect()` to `disconnect()` it dials again whenever the connection is lost, waiting longer after each failure, asks the relay again for what it was asked for, and goes on delivering on the same `messages` stream. A heartbeat catches a relay that keeps its socket open and has stopped answering.

```swift
let relay = ResilientRelayService(
    url: "wss://relay.example.com",
    config: ResilienceConfiguration(
        initialDelay: 1,
        maxDelay: 60,
        backoffMultiplier: 2,
        jitterFactor: 0.3,
        maxAttempts: 10,
        heartbeatInterval: 30,
        heartbeatTimeout: 10,
        autoResubscribe: true
    )
)
try await relay.connect()
try await relay.subscribe(id: "feed", filters: [filter])

switch await relay.state {
case .connected(let since):
    print("Connected since \(since)")
case .reconnecting(let attempt, let nextRetry):
    print("Reconnecting (attempt \(attempt)), next try at \(nextRetry)")
case .failed(let reason):
    print("Gave up: \(reason)")
case .connecting, .disconnected:
    break
}

let statistics = await relay.statistics
print("\(statistics.successfulReconnections) reconnections")
```

### Remote Signing and Wallets

Both managers are `@Observable`, live on the main actor, keep their pairing in the Keychain and take it up again with `resume()`.

```swift
// NIP-46: a signer in another app holds the key
let signer = RemoteSignerManager()
try await signer.connect(bunkerURI: bunkerURI)
let signed = try await signer.sign(UnsignedEvent(kind: 1, content: "Signed elsewhere"))

// NIP-47: a wallet somewhere else pays
let wallet = WalletConnectManager()
try await wallet.connect(uri: walletConnectURI)
let payment = try await wallet.payInvoice(invoice)
print("Paid, preimage \(payment.preimage)")
```

A signer that is an app on the same device can answer while it is closed. `RemoteSignerManager.localTransport` takes a way to it that does not lead through relays, and `BunkerResponder` answers on the signer's side with nothing but the key and the permissions granted so far.

The articles in the documentation catalog go through both in full: *Getting Started with Remote Signing*, *Getting Started with Nostr Wallet Connect* and *Handling Payment Errors*.

### Encryption Manager

```swift
let encryptionManager = EncryptionManager(keyStore: keyStore)

// Encrypt a direct message (NIP-44), as the identity "main"
let encrypted = try await encryptionManager.encrypt(
    message: "Secret message",
    to: recipientPubkey,
    from: "main",
    method: .nip44
)

// Decrypt a received message
let decrypted = try await encryptionManager.decrypt(
    content: EncryptionManager.EncryptedContent(content: payload, method: .nip44),
    from: senderPubkey,
    to: "main"
)

// Gift-wrap an event (NIP-59) and publish the wrap
let wrapped = try await encryptionManager.giftWrap(
    event: event,
    to: recipientPubkey,
    from: "main"
)
try await pool.publish(event: wrapped.giftWrapEvent)

// Open one that was sent to you. The result is an unsigned event whose
// author is the key that sealed it.
let rumor = try await encryptionManager.unwrapGift(received, using: "main")
```

The manager also has a group scheme of its own (it is not a NIP): members share an AES-256 key that the creator hands to each of them, for example inside a gift wrap.

```swift
try await encryptionManager.createGroup(id: "book club", members: [alice, bob])
let key = try await encryptionManager.groupKey(for: "book club")   // hand this to the members
let message = try await encryptionManager.encryptForGroup(message: "Chapter one by Friday", groupId: "book club")

// On a member's device
try await encryptionManager.importGroupKey(key)
let text = try await encryptionManager.decryptFromGroup(encryptedMessage: message, groupId: "book club")
```

## Architecture

### Design Principles

1. **Protocol Separation**: Clean separation between protocol (CoreNostr) and platform (NostrKit)
2. **Actor-based Concurrency**: Thread-safe by design using Swift actors
3. **Progressive Enhancement**: Start simple, add complexity as needed
4. **Resilience First**: Built for unreliable networks and failing relays
5. **Type Safety**: Leverage Swift's type system for correctness

### Component Architecture

```
┌─────────────────────────────────────────┐
│           Your NOSTR App                │
├─────────────────────────────────────────┤
│              NostrKit                   │
│  ┌───────────┬────────────┬──────────┐ │
│  │RelayPool  │ProfileMgr  │SocialMgr │ │
│  ├───────────┼────────────┼──────────┤ │
│  │EventCache │SecureStore │Encryption│ │
│  └───────────┴────────────┴──────────┘ │
├─────────────────────────────────────────┤
│             CoreNostr                   │
│    (Protocol Implementation)            │
└─────────────────────────────────────────┘
```

## Testing

```bash
swift test
```

The suite is written with Swift Testing. The pool, the remote signer and the wallet client are tested over real WebSockets against relays that run inside the test process on `127.0.0.1`; nothing leaves the machine. Key store tests use Keychain services of their own and remove what they add.

## Best Practices

### Connection Management
- Start with 3-5 relays for redundancy
- Mark relays for reading and writing as the user's NIP-65 list says
- Ask the relays that can answer: `subscribe(filters:id:relays:)` and `fetchEvents(matching:from:timeout:)`
- Sockets do not survive the background: when the app returns, `connectAll()` again (the signer and wallet managers have `refreshConnections()`)

### Event Handling
- Events from relays are verified before they reach you; leave `verifiesEvents` on
- Use `fetchEvents` for what relays have stored and `subscribe` for what comes in
- Close subscriptions you no longer read
- Keep what you fetched in an `EventCache`

### Security
- Never write private keys to logs or the UI
- Keep keys in `SecureKeyStore`, or better, with a remote signer
- Write with a `NostrSigner`, so that the same code works for both
- Treat a wallet connection URI as money: it is a credential

### Performance
- Narrow filters and limits keep relays and radios quiet
- One pool can serve many screens; subscriptions are cheap, sockets are not
- Page backwards with `until` rather than raising `limit`

## Troubleshooting

### Common Issues

**`RelayPool` has no member `connectAll`, or `addRelay` wants a `URL`**
- The file imports both `NostrKit` and `CoreNostr`, and `RelayPool` is CoreNostr's older class. Import only `NostrKit`, or write `NostrKit.RelayPool`.

**Relay connection failures**
- Verify the WebSocket URL (`wss://`)
- Read `RelayPool.Relay.lastError` and the states from `relayStates()`
- A relay may want NIP-42 authentication: `setAuthenticator`
- A relay may be rate limiting

**A subscription stays empty**
- No relay marked for reading is connected
- The relay wants authentication first
- The filter asks for something the relay does not index (a search, for example)

**Nothing after returning from the background**
- The sockets are gone. Call `connectAll()`; subscriptions are sent again by the pool.

## Requirements

- iOS 18.0+ / macOS 15.0+ / Mac Catalyst 18.0+
- Swift 6.2+
- Xcode 26.0+

tvOS and watchOS are not supported: the key stores are built on LocalAuthentication's biometrics, and watchOS does not let an ordinary app open the WebSocket connections relays use. [CoreNostr](https://github.com/SparrowTek/CoreNostr) alone builds for both.

## Dependencies

- **CoreNostr**: the protocol implementation, re-exported by NostrKit

and from the system: `URLSession` (WebSockets), Security and LocalAuthentication (Keychain, biometrics), CryptoKit.

See [Package.swift](Package.swift).

## Contributing

Contributions are welcome! Please:
1. Follow existing code patterns and Swift conventions
2. Add tests for new functionality
3. Update documentation as needed
4. Ensure all tests pass before submitting PRs

## License

MIT License - see [LICENSE](LICENSE) file for details.

## Resources

- [NOSTR Protocol](https://github.com/nostr-protocol/nostr)
- [NIP Repository](https://github.com/nostr-protocol/nips)
- [CoreNostr](https://github.com/SparrowTek/CoreNostr) - Platform-agnostic protocol implementation
- [Awesome NOSTR](https://github.com/aljazceru/awesome-nostr) - Curated list of NOSTR resources