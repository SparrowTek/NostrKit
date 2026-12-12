# SwiftUI Integration

Show what relays send in a view, and write from one.

## Overview

NostrKit has two kinds of types, and they meet SwiftUI differently.

- **Actors** do the work: ``RelayPool-1nia6``, ``EventCache``, ``ProfileManager``, ``ContentManager``, ``SocialManager``. A view does not observe them; it calls them from `.task`.
- **`@Observable` classes on the main actor** hold what a view shows: ``NostrEventStream``, ``RemoteSignerManager``, ``WalletConnectManager``. A view reads their properties and is redrawn when they change.

## One Pool for the App

Create the pool once, connect it when the app comes to the front, and hand it to what needs it.

```swift
import SwiftUI
import NostrKit

@main
struct NotesApp: App {
    @State private var feed: NostrEventStream
    @Environment(\.scenePhase) private var scenePhase
    private let pool: RelayPool

    init() {
        let pool = RelayPool()
        self.pool = pool
        _feed = State(initialValue: NostrEventStream(relayPool: pool))
    }

    var body: some Scene {
        WindowGroup {
            FeedView()
                .environment(feed)
                // Sockets do not survive the background: dial each time the
                // app becomes active. Relays already in the pool are kept.
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    for url in ["wss://relay.damus.io", "wss://nos.lol"] {
                        _ = try? await pool.addRelay(url: url)
                    }
                    await pool.connectAll()
                }
        }
    }
}
```

An actor cannot go into the environment with `.environment(_:)`, which takes observable objects. Pass the pool to initialisers, or give it an environment key of its own:

```swift
extension EnvironmentValues {
    @Entry var relayPool = RelayPool()
}
```

## A Feed

``NostrEventStream`` is a list of events for a view to show. It keeps each event once, in the order it arrived, up to a limit; it says whether it is still loading; and it closes its subscriptions when it goes away.

```swift
struct FeedView: View {
    @Environment(NostrEventStream.self) private var feed

    var body: some View {
        List(feed.events, id: \.id) { event in
            NoteRow(event: event)
        }
        .overlay {
            if feed.events.isEmpty {
                if feed.isLoading {
                    ProgressView()
                } else {
                    ContentUnavailableView("No notes yet", systemImage: "text.bubble")
                }
            }
        }
        .task {
            await feed.subscribe(
                to: Filter(kinds: [EventKind.textNote.rawValue], limit: 50),
                id: "feed"
            )
        }
    }
}

struct NoteRow: View {
    let event: NostrEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(event.content)
            Text(Date(timeIntervalSince1970: TimeInterval(event.createdAt)), style: .relative)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
```

``NostrEventStream/isLoading`` is `true` from the moment a subscription is asked for until what the relays had stored has arrived. One slow relay does not hold it: a few seconds after the first relay has sent everything, loading is over.

Events are appended as they arrive, which is not the order they were written in. Sort for display:

```swift
extension NostrEventStream {
    var newestFirst: [NostrEvent] {
        events.sorted { $0.createdAt > $1.createdAt }
    }
}
```

### A Stream per Screen

A stream that belongs to one screen is the simplest to get right: when the view's state lets go of it, it closes what it had open. Create it in `.task`, where it is made once, rather than in the view's initialiser, which runs every time the parent is redrawn.

Subscriptions have names. Subscribing again under a name replaces what was there, which is how a screen changes what it shows:

```swift
struct TopicView: View {
    let pool: RelayPool

    @State private var stream: NostrEventStream?
    @State private var topic = "nostr"

    var body: some View {
        List(stream?.events ?? [], id: \.id) { event in
            NoteRow(event: event)
        }
        .searchable(text: $topic)
        .task(id: topic) {
            let stream = stream ?? NostrEventStream(relayPool: pool)
            self.stream = stream

            stream.clearEvents()
            await stream.subscribe(
                to: QueryBuilder().textNotes().hashtags(topic).limit(50).build(),
                id: "topic"
            )
        }
    }
}
```

A stream shared by several screens stays subscribed until it is told otherwise: call ``NostrEventStream/unsubscribe(id:)`` from whatever decides that the screen is done, not from the view that is going away, whose tasks are cancelled with it.

### Connection State and Errors

```swift
struct ConnectionBadge: View {
    @Environment(NostrEventStream.self) private var feed

    var body: some View {
        switch feed.connectionState {
        case .connected:
            Label("Online", systemImage: "wifi")
        case .connecting, .reconnecting:
            Label("Connecting…", systemImage: "arrow.triangle.2.circlepath")
        case .disconnected, .failed:
            Label("Offline", systemImage: "wifi.slash")
        }
    }
}

struct RelayList: View {
    @Environment(NostrEventStream.self) private var feed

    var body: some View {
        List(feed.relayStates.sorted { $0.key < $1.key }, id: \.key) { relay in
            LabeledContent(relay.key, value: relay.value.rawValue)
        }
    }
}
```

``NostrEventStream/error`` holds what went wrong last: a subscription that could not be made, or an event no relay accepted. Show it, and clear it when it has been seen:

```swift
struct ErrorBanner: View {
    @Environment(NostrEventStream.self) private var feed

    var body: some View {
        if let error = feed.error {
            Button(error.localizedDescription, systemImage: "exclamationmark.triangle") {
                feed.clearError()
            }
        }
    }
}
```

## Writing from a View

Sign with a ``NostrSigner`` and publish. Work that a button starts belongs in a `.task` that the button triggers, so that it is cancelled with the view:

```swift
struct ComposeView: View {
    @Environment(NostrEventStream.self) private var feed
    let signer: any NostrSigner

    @State private var text = ""
    @State private var isSending = false
    @State private var failure: String?

    var body: some View {
        Form {
            TextField("What's happening?", text: $text, axis: .vertical)
            Button("Post") { isSending = true }
                .disabled(text.isEmpty || isSending)
            if let failure {
                Text(failure).foregroundStyle(.red)
            }
        }
        .task(id: isSending) {
            guard isSending else { return }
            defer { isSending = false }
            do {
                let note = try await signer.sign(
                    UnsignedEvent(kind: EventKind.textNote.rawValue, content: text)
                )
                let results = await feed.publish(note)
                if results.contains(where: { $0.success }) {
                    text = ""
                    failure = nil
                } else {
                    failure = "No relay accepted the note."
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
```

The managers do the same for the things they know about, and take the same signer:

```swift
struct LikeButton: View {
    let event: NostrEvent
    let content: ContentManager
    let signer: any NostrSigner

    @State private var isLiking = false
    @State private var isLiked = false

    var body: some View {
        Button(isLiked ? "Liked" : "Like", systemImage: isLiked ? "heart.fill" : "heart") {
            isLiking = true
        }
        .disabled(isLiking || isLiked)
        .task(id: isLiking) {
            guard isLiking else { return }
            defer { isLiking = false }
            isLiked = (try? await content.react(to: event.id, with: "+", signer: signer)) != nil
        }
    }
}
```

## The Signer and the Wallet

``RemoteSignerManager`` and ``WalletConnectManager`` are observable, so they go into the environment as they are. Both keep their pairing in the Keychain; `resume()` takes it up again, and `refreshConnections()` reopens the sockets after the background.

```swift
struct SignedInRoot: View {
    @State private var signer = RemoteSignerManager()
    @State private var wallet = WalletConnectManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        AccountView()
            .environment(signer)
            .environment(wallet)
            .task {
                _ = try? await signer.resume()
                _ = try? await wallet.resume()
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await signer.refreshConnections()
                await wallet.refreshConnections()
            }
    }
}

struct AccountView: View {
    @Environment(RemoteSignerManager.self) private var signer
    @Environment(WalletConnectManager.self) private var wallet

    var body: some View {
        Form {
            LabeledContent("Signer", value: signer.hasRelayConnection ? "Reachable" : "Out of reach")
            LabeledContent("Wallet", value: wallet.hasRelayConnection ? "Reachable" : "Out of reach")
        }
    }
}
```

<doc:GettingStartedWithRemoteSigning> and <doc:GettingStartedWithNWC> go through pairing, signing and paying.

## Previews

A preview should not need a relay. Build views out of pieces that take values, and preview those with an event you make on the spot:

```swift
#Preview {
    List {
        NoteRow(event: NostrEvent(
            pubkey: String(repeating: "a", count: 64),
            kind: EventKind.textNote.rawValue,
            content: "A note that exists only in this preview."
        ))
    }
}
```

## See Also

- ``NostrEventStream``
- <doc:ManagingRelays>
- <doc:PerformanceOptimization>
