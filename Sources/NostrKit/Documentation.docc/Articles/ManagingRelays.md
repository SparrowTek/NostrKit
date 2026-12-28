# Managing Relays

Connect to relays, know what state they are in, and ask the right ones.

## Overview

Nostr has no server. Notes live on relays, each person chooses their own, and an app that wants to read or write has to be connected to the right ones. ``RelayPool-1nia6`` holds those connections: it dials, reconnects, sends subscriptions again after a drop, answers authentication challenges, and removes the duplicates that come from asking several relays the same thing.

> Important: CoreNostr, which NostrKit re-exports, still ships an older `RelayPool` of its own. In a file that imports both modules, `RelayPool()` quietly means that one. Import only `NostrKit`, or write `NostrKit.RelayPool`.

## Building a Pool

```swift
let pool = RelayPool()

try await pool.addRelay(url: "wss://relay.damus.io")
try await pool.addRelay(url: "wss://nos.lol")
await pool.connectAll()
```

`addRelay` only registers a relay; `connectAll()` dials every relay that is not connected, and returns when each has connected or failed. A relay that fails is retried in the background, with a delay that grows from ``RelayPool/Configuration/initialReconnectDelay`` to ``RelayPool/Configuration/maxReconnectDelay``. So is a relay that accepts connections only to drop them within seconds: it is not dialed again at full pace for as long as the app runs.

### What a Relay Is For

A relay can be for reading, for writing, or both. Subscriptions go to the relays marked for reading; published events go to those marked for writing.

```swift
// The user's own relays (NIP-65): read from one, write to the other
try await pool.addRelay(
    url: "wss://inbox.example.com",
    metadata: RelayPool.RelayMetadata(read: true, write: false)
)
try await pool.addRelay(
    url: "wss://outbox.example.com",
    metadata: RelayPool.RelayMetadata(read: false, write: true)
)

// One that leaves the pool again
await pool.removeRelay(url: "wss://nos.lol")
```

### Configuration

```swift
let configured = RelayPool(configuration: RelayPool.Configuration(
    maxConnections: 8,
    initialReconnectDelay: 1,
    maxReconnectDelay: 120,
    backoffMultiplier: 2,
    minHealthScore: 0.5,
    autoReconnect: true,
    verifiesEvents: true
))
```

Leave `verifiesEvents` on. With it, an event whose id or signature is wrong never reaches your app, whichever relay sent it.

## Watching Connections

``RelayPool/relayStates()`` gives the state of every relay now, and again each time one changes.

```swift
for await states in await pool.relayStates() {
    let connected = states.filter { $0.value == .connected }.keys.sorted()
    let waiting = states.filter { $0.value == .reconnecting }.keys.sorted()
    print("connected: \(connected), reconnecting: \(waiting)")
}
```

The loop ends when its task is cancelled, so run it in a task that belongs to whatever shows the state.

For a single look, read the pool's relays:

```swift
for relay in await pool.connectedRelays {
    print("\(relay.url): health \(relay.healthScore), \(relay.stats.eventsReceived) events")
    if let limit = relay.info?.limitation?.maxSubscriptions {
        print("  at most \(limit) subscriptions")
    }
}
```

`healthScore` runs from 0 to 1. It falls when a relay drops, times out or refuses, and recovers as it behaves. ``RelayPool/healthyRelays`` are the connected ones above ``RelayPool/Configuration/minHealthScore``; it is there for you to prefer relays when you have a choice, and publishing does not consult it.

A delegate hears the same things as they happen:

```swift
actor RelayMonitor: RelayPoolDelegate {
    func relayPool(_ pool: RelayPool, didConnectTo relay: String) async {
        print("connected to \(relay)")
    }

    func relayPool(_ pool: RelayPool, didDisconnectFrom relay: String) async {
        print("lost \(relay)")
    }

    func relayPool(_ pool: RelayPool, relay: String, becameUnhealthyWithScore score: Double) async {
        print("\(relay) is struggling: \(score)")
    }

    func relayPool(_ pool: RelayPool, subscription: String, receivedEOSEFromAllRelays: Bool) async {
        print("\(subscription) has caught up")
    }
}

// The pool holds its delegate weakly: keep `monitor` alive
let monitor = RelayMonitor()
await pool.setDelegate(monitor)
```

## Publishing

An event goes to every connected relay that accepts writes. What differs is how long you wait to hear back.

```swift
// Every relay has answered, or run out of time to
let results = await pool.publish(event)
for result in results where !result.success {
    print("\(result.relay) refused: \(result.message ?? "no reason given")")
}

// One relay has accepted: enough for request and response traffic
let quick = await pool.publish(event, until: .firstAcceptance)

// Only to some relays, for example the inbox relays of the person addressed
let direct = await pool.publish(event, to: ["wss://inbox.example.com"])

// When all you want to know is whether it went anywhere
try await pool.publish(event: event)
```

## Asking

A subscription stays open and delivers events as relays send them. A fetch returns what relays have stored and closes.

```swift
let notes = Filter(kinds: [EventKind.textNote.rawValue], limit: 50)

// Stays open
let subscription = try await pool.subscribe(filters: [notes], id: "feed")
for await event in await subscription.events {
    print(event.content)
}
```

```swift
// Returns when the relays have sent what they have, or after 5 seconds
let stored = try await pool.fetchEvents(matching: [notes], timeout: 5)

// Does not let one slow relay hold up the answer: once the first relay has
// sent everything, the others get one more second
let prompt = try await pool.fetchEvents(matching: [notes], timeout: 5, patience: 1)
```

Whichever you use, an event arrives once however many relays send it, and only if it matches the filters you asked with.

A relay that is being dialed counts as one that has not answered yet, so a fetch right after launch does not take the first relay to be up for all of them. A relay that could not be reached the last time is not waited for.

If you keep relays in several pools, by what they are for, one question can go to all of them. The first relay to finish, in any of the pools, starts the patience for the others:

```swift
let everywhere = try await RelayPool.fetchEvents(
    matching: [notes],
    from: [ownRelays, otherRelays],
    timeout: 5,
    patience: 1
)
```

A subscription keeps its place through a reconnect: the pool sends it again to a relay that comes back. Close the ones you no longer read, with ``RelayPool/closeSubscription(id:)``. Using an id a second time replaces the subscription that had it.

### Asking Chosen Relays

Some questions belong on particular relays: a search on relays that offer search, someone's notes on the relays that person writes to. Name the relays, and the request goes to them and to no others.

```swift
let search = try await pool.fetchEvents(
    matching: [Filter(kinds: [EventKind.textNote.rawValue], limit: 20, search: "swift")],
    from: ["wss://relay.nostr.band"]
)

let theirNotes = try await pool.subscribe(
    filters: [Filter(authors: [pubkey], kinds: [EventKind.textNote.rawValue])],
    id: "profile",
    relays: ["wss://outbox.example.com"]
)
```

The relays must be in the pool, written as they were added.

## Finding the Right Relays

People publish the relays they read from and write to (NIP-65). ``RelayDiscovery-class`` reads those lists; the pool can act on them.

```swift
let discovery = RelayDiscovery()

// One person's relays
let theirs = try await discovery.discoverRelaysForUser(pubkey: pubkey, using: pool)
for relay in theirs {
    print("\(relay.url) read: \(relay.metadata.read) write: \(relay.metadata.write)")
}

// The relays the people you follow use, the most common first
let popular = try await discovery.discoverRelaysFromFollows(userPubkey: myPubkey, using: pool)
try await pool.addDiscoveredRelays(popular, limit: 5)
await pool.connectAll()
```

Or in one step, starting from a few well-known relays if the pool is empty:

```swift
try await pool.discoverAndConnectUserRelays(for: myPubkey)
```

## Relays That Want to Know Who You Are

Some relays answer only after the client has proved who it is (NIP-42). Give the pool an authenticator and it answers every challenge, and asks again for whatever a relay refused before the handshake.

```swift
// With a key the app holds
await pool.setAuthenticator(keyPair: keyPair)
```

With a signer, have it sign the answer:

```swift
await pool.setAuthenticator { challenge in
    let template = try CoreNostr.authenticationTemplate(challenge: challenge)
    let event = try await signer.sign(template)
    guard let response = AuthResponse(event: event, challenge: challenge) else {
        throw AuthenticationError.signingFailed
    }
    return response
}
```

A challenge goes stale within minutes. If the signer is another app that may be asleep, give the request a short deadline of your own rather than letting it wait.

## Coming Back from the Background

The system closes WebSockets soon after an app leaves the foreground, and the app may not be told: a socket can look open and be dead. When the app returns, hang up and dial again; the pool sends its subscriptions to each relay as it connects.

``RelayPool/startConnecting(to:)`` returns as soon as the relays are being dialed. What you fetch next waits for them, and a relay that is down holds up nothing.

```swift
struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    let pool: RelayPool

    var body: some View {
        Text("…")
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await pool.disconnectAll()
                await pool.startConnecting()
            }
    }
}
```

## One Relay on Its Own

Outside a pool, ``ResilientRelayService`` keeps a single connection up, with backoff, a heartbeat and re-subscription after a reconnect:

```swift
let relay = ResilientRelayService(url: "wss://relay.example.com", config: .aggressive)
try await relay.connect()
try await relay.subscribe(id: "feed", filters: [notes])

for await message in await relay.messages {
    if case .event(_, let event) = message {
        print(event.content)
    }
}
```

## See Also

- ``RelayPool-1nia6``
- ``PoolSubscription``
- ``RelayDiscovery-class``
- ``ResilientRelayService``
- <doc:PerformanceOptimization>
