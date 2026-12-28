# Performance

Ask relays for less, ask them once, and keep the main actor free.

## Overview

A Nostr app spends its time and the device's battery in four places: sockets that are open, bytes that arrive, signatures that are checked, and work done on the main actor. Almost everything that makes an app feel quick is a way of doing less of one of them.

## Ask for Less

A relay sends everything a filter matches. Say how much you want.

```swift
// The 50 most recent notes of the people followed, and nothing older than a day
let recent = Filter(
    authors: followed,
    kinds: [EventKind.textNote.rawValue],
    since: Date().addingTimeInterval(-24 * 60 * 60),
    limit: 50
)
let page = try await pool.fetchEvents(matching: [recent])
```

For older content, page backwards from the oldest event you have rather than raising the limit:

```swift
func nextPage(before oldest: NostrEvent) async throws -> [NostrEvent] {
    let older = Filter(
        authors: followed,
        kinds: [EventKind.textNote.rawValue],
        until: Date(timeIntervalSince1970: TimeInterval(oldest.createdAt - 1)),
        limit: 50
    )
    return try await pool.fetchEvents(matching: [older])
}
```

### Fetch What Is Stored, Subscribe to What Is New

``RelayPool/fetchEvents(matching:timeout:)`` returns as soon as the relays have sent what they have, and closes the request. A subscription stays open, and every open subscription is work for each relay it is on. Keep subscriptions for what has to arrive as it happens.

### Do Not Wait for the Slowest Relay

Asked the same question, five relays answer at five speeds, and mostly with the same events. Give the stragglers a moment and move on:

```swift
// Once the first relay has sent everything, the others get half a second more
let quick = try await pool.fetchEvents(matching: [recent], timeout: 5, patience: 0.5)
```

### Ask the Relays That Know

A request to every relay in the pool is answered by every relay. If only some can answer, name them:

```swift
let found = try await pool.fetchEvents(
    matching: [Filter(kinds: [EventKind.textNote.rawValue], limit: 20, search: "swift concurrency")],
    from: ["wss://relay.nostr.band"]
)
```

## Ask Once

An event never changes: it is safe to keep. ``EventCache`` holds verified events in memory and, if you give it a directory, on disk.

```swift
let caches = try FileManager.default.url(
    for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true
)
let cache = EventCache(configuration: .persistent(
    directory: caches.appending(path: "events"),
    maxMemoryEvents: 5_000,
    maxDiskSize: 100_000_000
))
```

Look in the cache first, show what is there, and ask the relays only for what is newer:

```swift
func notes(by author: PublicKey) async throws -> [NostrEvent] {
    let wanted = Filter(authors: [author], kinds: [EventKind.textNote.rawValue], limit: 50)
    let cached = await cache.query(filter: wanted)

    var newer = wanted
    if let newest = cached.map(\.createdAt).max() {
        newer.since = newest + 1
    }
    let fetched = try await pool.fetchEvents(matching: [newer])
    try await cache.storeMany(fetched)

    return (fetched + cached).sorted { $0.createdAt > $1.createdAt }
}
```

``SubscriptionManager`` does the storing for you when it is given a cache:

```swift
let subscriptions = SubscriptionManager(relayPool: pool, cache: cache)
let feed = try await subscriptions.subscribe(filters: [recent], options: .realtime)
```

## Keep Few Subscriptions Open

- Close a subscription when the screen that reads it goes away: ``RelayPool/closeSubscription(id:)``, or ``NostrEventStream/unsubscribe(id:)``.
- Give a subscription a stable id (`"feed"`, `"notifications"`). Subscribing again under the same id replaces the old one instead of adding to it.
- Put related questions into one subscription with several filters rather than several subscriptions.
- With ``SubscriptionManager``, say how long a subscription is for:

```swift
// Answers once and closes
let lookup = try await subscriptions.subscribe(filters: [recent], options: .oneTime)

// Stays open, with your own limits
let quiet = try await subscriptions.subscribe(
    filters: [recent],
    options: SubscriptionManager.SubscriptionOptions(
        autoRenew: false,
        inactivityTimeout: 120,
        maxBufferSize: 200
    )
)
```

## Publishing

``RelayPool/publish(_:)`` waits until every relay has answered or run out of time, which is right when you report the outcome per relay. When you only need the event to be on its way, wait for the first acceptance; the other relays still get it.

```swift
let results = await pool.publish(event, until: .firstAcceptance)
```

## Signatures

Every event is checked before it reaches your app: its id is the hash of its contents and its signature is its author's. Each relay's connection does this itself, off the main actor, before it hands the event on. There is nothing to gain from checking again, and a lot to lose from turning ``RelayPool/Configuration/verifiesEvents`` off.

## The Main Actor

``NostrEventStream`` keeps a bounded list (`bufferSize`, 1,000 events by default) and changes it only when something new arrived, so a view that shows it is redrawn only then. Give a list stable identity and let SwiftUI build rows lazily:

```swift
struct NotesList: View {
    let stream: NostrEventStream

    var body: some View {
        List(stream.events, id: \.id) { event in
            Text(event.content)
                .lineLimit(6)
        }
    }
}
```

Parsing content, resolving mentions or measuring text for thousands of events belongs off the main actor, and is best done once per event and kept. An actor of your own is a simple place for it:

```swift
actor NoteFormatter {
    private var formatted: [EventID: AttributedString] = [:]

    func text(for event: NostrEvent) -> AttributedString {
        if let known = formatted[event.id] { return known }
        let text = AttributedString(event.content)
        formatted[event.id] = text
        return text
    }
}
```

## The Background

The system closes WebSockets shortly after an app leaves the foreground. Nothing arrives until it returns, and nothing is spent. On return, call ``RelayPool/disconnectAll()`` and then ``RelayPool/startConnecting(to:)``; the pool sends its subscriptions again and relays answer with what they have stored, so use `since` to ask only for what was missed.

## Measuring

```swift
let cacheStatistics = await cache.statistics()
print("cache: \(cacheStatistics.totalEvents) events, \(cacheStatistics.cacheHits) hits, \(cacheStatistics.cacheMisses) misses")

let subscriptionStatistics = await subscriptions.statistics()
print("\(subscriptionStatistics.activeSubscriptions) subscriptions, \(subscriptionStatistics.duplicatesFiltered) duplicates dropped")

for relay in await pool.connectedRelays {
    print("\(relay.url): \(relay.stats.eventsReceived) events, health \(relay.healthScore)")
}
```

If the duplicate count is close to the event count, you are asking too many relays the same thing.

## See Also

- <doc:ManagingRelays>
- <doc:SwiftUIIntegration>
- ``EventCache``
- ``SubscriptionManager``
