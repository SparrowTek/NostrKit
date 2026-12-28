# Getting Started with Remote Signing

Integrate secure key management into your iOS app using the NIP-46 Nostr Remote Signing protocol.

## Overview

NIP-46 Remote Signing (also known as "Nostr Connect" or "Bunker") allows your app to perform cryptographic operations without ever touching private keys. Users keep their keys in a secure signer application (like Amber, nsec.app, or a self-hosted bunker), and your app requests signatures through encrypted Nostr events.

### Why Use Remote Signing?

- **Security**: Private keys never leave the signer application
- **User Control**: Users manage their own keys across multiple apps
- **Trust Minimization**: Your app doesn't need to be trusted with key material
- **Portability**: Users can use the same identity across many apps

### What You'll Learn

- How NIP-46 works under the hood
- Setting up `RemoteSignerManager`
- Connecting via bunker:// and nostrconnect:// flows
- Signing events and encrypting content
- Best practices for production apps

## Understanding NIP-46

NIP-46 uses encrypted Nostr events (kind 24133) to communicate between your app (the client) and a remote signer (the bunker). All messages are encrypted with NIP-44.

### Connection Flows

There are two ways to establish a connection:

#### 1. Bunker-Initiated (bunker://)

The user provides a `bunker://` URI from their signer app:

```
bunker://<signer-pubkey>?relay=<relay-url>&secret=<shared-secret>
```

This flow is best when:
- The user has an existing signer app
- The signer app generates the connection credentials
- You want the simplest integration

#### 2. Client-Initiated (nostrconnect://)

Your app creates a `nostrconnect://` URI for the user to scan:

```
nostrconnect://<client-pubkey>?relay=<relay-url>&secret=<secret>&name=<app-name>
```

This flow is best when:
- You want to display a QR code for easy scanning
- You want to specify permissions upfront
- The user might not have credentials ready

### Supported Operations

| Method | Description |
|--------|-------------|
| `connect` | Establish connection with the signer |
| `sign_event` | Sign a Nostr event |
| `get_public_key` | Get the user's public key |
| `ping` | Check if signer is responsive |
| `nip04_encrypt` | Encrypt using NIP-04 (legacy) |
| `nip04_decrypt` | Decrypt using NIP-04 (legacy) |
| `nip44_encrypt` | Encrypt using NIP-44 (recommended) |
| `nip44_decrypt` | Decrypt using NIP-44 (recommended) |

## Setting Up RemoteSignerManager

### Basic Setup

`RemoteSignerManager` is an `@Observable` class that lives on the main actor. Create one for the lifetime of your app and put it in the environment:

```swift
import SwiftUI
import NostrKit

@main
struct MyApp: App {
    @State private var signerManager = RemoteSignerManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(signerManager)
                // Takes up the pairing saved in the Keychain, if there is one.
                .task { _ = try? await signerManager.resume() }
                // Sockets do not survive the background.
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    await signerManager.refreshConnections()
                }
        }
    }
}
```

Views read it with `@Environment(RemoteSignerManager.self)`.

### Configuration Options

```swift
// 30 requests a minute at most, which is the default
let signerManager = RemoteSignerManager()

// A higher limit
let busy = RemoteSignerManager(maxRequestsPerMinute: 60)

// A manager holds one pairing. For several accounts, make one manager each:
// the namespace keeps their Keychain entries apart.
let work = RemoteSignerManager(storageNamespace: "work")
```

## Connecting via Bunker URI

### Parse and Connect

When a user provides a `bunker://` URI:

```swift
struct ConnectSignerView: View {
    @Environment(RemoteSignerManager.self) private var signerManager

    @State private var bunkerURI = ""
    @State private var isConnecting = false
    @State private var message: String?

    var body: some View {
        VStack(spacing: 20) {
            TextField("Paste bunker:// URI", text: $bunkerURI)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()

            Button("Connect Signer") { isConnecting = true }
                .buttonStyle(.borderedProminent)
                .disabled(bunkerURI.isEmpty || isConnecting)

            if isConnecting {
                ProgressView("Connecting to signer…")
            }
            if let message {
                Text(message)
                    .foregroundStyle(.red)
                    .font(.caption)
            }
        }
        .padding()
        // The button starts the work; the task does it, and is cancelled
        // with the view.
        .task(id: isConnecting) {
            guard isConnecting else { return }
            defer { isConnecting = false }
            message = await connect()
        }
    }

    /// Returns what to tell the person if it did not work.
    private func connect() async -> String? {
        do {
            try await signerManager.connect(bunkerURI: bunkerURI, alias: "My Signer")
            return nil
        } catch NIP46.NIP46Error.timeout {
            return "Connection timed out. Is your signer online?"
        } catch {
            return error.localizedDescription
        }
    }
}
```

## Connecting via NostrConnect URI

### Generate QR Code

For the client-initiated flow, generate a URI, display it, and wait for the signer for as long as it is on screen:

```swift
import CoreImage.CIFilterBuiltins

struct QRConnectView: View {
    @Environment(RemoteSignerManager.self) private var signerManager
    @Environment(\.openURL) private var openURL

    @State private var connectURI: NIP46.NostrConnectURI?
    @State private var message: String?

    var body: some View {
        VStack(spacing: 20) {
            if let connectURI {
                QRCodeView(string: connectURI.toString())
                    .frame(width: 250, height: 250)

                Text("Scan with your signer app")
                    .font(.headline)

                // A signer on this device takes the URI directly
                if let url = URL(string: connectURI.toString()) {
                    Button("Open in Signer App") { openURL(url) }
                        .buttonStyle(.bordered)
                }
                ShareLink(item: connectURI.toString())

                ProgressView("Waiting for signer…")
            } else {
                Button("Generate Connection") { generate() }
                    .buttonStyle(.borderedProminent)
            }

            if let message {
                Text(message)
                    .foregroundStyle(.red)
            }
        }
        .padding()
        .task(id: connectURI) {
            guard let connectURI else { return }
            do {
                try await signerManager.waitForConnection(
                    uri: connectURI,
                    timeout: 300, // 5 minutes
                    alias: "My Signer"
                )
            } catch {
                // Nothing to report when the view went away
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
                self.connectURI = nil
            }
        }
    }

    private func generate() {
        do {
            connectURI = try signerManager.createNostrConnectURI(
                relays: ["wss://relay.damus.io", "wss://relay.nostr.band"],
                permissions: [
                    NIP46.Permission(method: .signEvent),
                    NIP46.Permission(method: .getPublicKey),
                    NIP46.Permission(method: .nip44Encrypt),
                    NIP46.Permission(method: .nip44Decrypt)
                ],
                name: "My Nostr App",
                url: "https://myapp.example.com"
            )
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }
}

struct QRCodeView: View {
    let string: String

    var body: some View {
        if let image = Self.qrCode(for: string) {
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        }
    }

    private static func qrCode(for string: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"

        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
```

## Monitoring Connection State

Track the connection status in your UI:

```swift
struct ConnectionStatusView: View {
    @Environment(RemoteSignerManager.self) private var signerManager

    var body: some View {
        HStack {
            Circle()
                .fill(statusColor)
                .frame(width: 12, height: 12)

            Text(statusText)
                .font(.subheadline)

            Spacer()

            if let pubkey = signerManager.userPublicKey {
                Text(pubkey.prefix(8) + "…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
    }

    private var statusColor: Color {
        switch signerManager.connectionState {
        case .connected: .green
        case .connecting, .waitingForSigner: .orange
        case .disconnected: .gray
        case .authRequired: .yellow
        case .failed: .red
        }
    }

    private var statusText: String {
        switch signerManager.connectionState {
        case .connected: "Connected"
        case .connecting: "Connecting…"
        case .waitingForSigner: "Waiting for signer…"
        case .disconnected: "Disconnected"
        case .authRequired: "Authentication required"
        case .failed(let message): "Error: \(message)"
        }
    }
}
```

`connectionState` says whether there is a pairing. Whether anything can reach the signer right now is ``RemoteSignerManager/hasRelayConnection``: it is `false` while every relay of the pairing is down, and the manager dials them again on its own.

## Signing Events

### Sign a Text Note

```swift
func postNote(_ content: String) async throws -> NostrEvent {
    // Create an unsigned event
    let unsignedEvent = NIP46.UnsignedEvent(
        kind: 1,  // Text note
        content: content,
        tags: []
    )
    
    // Request signature from remote signer
    let signedEvent = try await signerManager.signEvent(unsignedEvent)
    
    // signedEvent now has id, pubkey, and sig populated
    return signedEvent
}
```

### Sign with Tags

```swift
func replyToNote(content: String, replyTo: NostrEvent) async throws -> NostrEvent {
    let unsignedEvent = NIP46.UnsignedEvent(
        kind: 1,
        content: content,
        tags: [
            ["e", replyTo.id, "", "reply"],
            ["p", replyTo.pubkey]
        ]
    )
    
    return try await signerManager.signEvent(unsignedEvent)
}
```

### Sign Different Event Kinds

```swift
// Reaction
func reactToNote(_ noteId: String, notePubkey: String) async throws -> NostrEvent {
    let event = NIP46.UnsignedEvent(
        kind: 7,
        content: "+",
        tags: [
            ["e", noteId],
            ["p", notePubkey]
        ]
    )
    return try await signerManager.signEvent(event)
}

// Profile metadata
func updateProfile(name: String, about: String) async throws -> NostrEvent {
    let content = """
    {"name":"\(name)","about":"\(about)"}
    """
    let event = NIP46.UnsignedEvent(
        kind: 0,
        content: content,
        tags: []
    )
    return try await signerManager.signEvent(event)
}
```

### As a Signer for Everything Else

`RemoteSignerManager` is a ``NostrSigner``. Whatever in NostrKit writes takes one, so a key held by another app works like a key held by yours:

```swift
let signer: any NostrSigner = signerManager

let note = try await signer.sign(UnsignedEvent(kind: 1, content: "Signed elsewhere"))
try await contentManager.react(to: eventId, with: "+", signer: signer)
try await profileManager.follow(pubkey, signer: signer)
```

## Encryption Operations

### Encrypt a Direct Message (NIP-44)

```swift
func encryptMessage(_ plaintext: String, to recipientPubkey: String) async throws -> String {
    // Use NIP-44 encryption via the remote signer
    let ciphertext = try await signerManager.nip44Encrypt(
        plaintext: plaintext,
        recipientPubkey: recipientPubkey
    )
    return ciphertext
}
```

### Decrypt a Direct Message

```swift
func decryptMessage(_ ciphertext: String, from senderPubkey: String) async throws -> String {
    let plaintext = try await signerManager.nip44Decrypt(
        ciphertext: ciphertext,
        senderPubkey: senderPubkey
    )
    return plaintext
}
```

### What They Are For

The signer encrypts and decrypts with the user's key, so your app can read and write what is meant for that user alone: the private part of a NIP-51 list, a draft, a private message. The managers use it that way — ``ProfileManager/mute(_:privately:signer:)`` encrypts the entry to the user's own key.

Use NIP-44. NIP-04 is there to read old kind 4 messages and should not be used for new ones; private messages today are gift wraps (NIP-17), which are built from a NIP-44 encryption and a signature.

## Getting User Information

### Get Public Key

```swift
func getUserPubkey() async throws -> String {
    // This is also available as signerManager.userPublicKey
    // after connection, but can be refreshed:
    let pubkey = try await signerManager.getPublicKey()
    return pubkey
}
```

### Check Connectivity

```swift
func checkSignerOnline() async throws -> Bool {
    return try await signerManager.ping()
}
```

## Handling Auth Challenges

Some signers (especially web-based ones) ask the user to authenticate in a browser before they answer a request. The request stays open while that happens: `connectionState` becomes `.authRequired(url)`, and the call that made the request returns once the user has authenticated and the signer has sent its answer. There is nothing to retry, and no error to catch.

Show the URL while the state lasts:

```swift
struct SignerAuthView: View {
    @Environment(RemoteSignerManager.self) private var signerManager
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack {
            if case .authRequired(let url) = signerManager.connectionState {
                Text("Authentication Required")
                    .font(.headline)
                
                Text("Your signer requires you to authenticate in a browser.")
                    .multilineTextAlignment(.center)
                    .padding()
                
                Button("Open Authentication") {
                    openURL(url)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
    }
}
```

The user has five minutes from the challenge to authenticate, after which the request fails with `.timeout` and the state goes back to what it was. Change that with `signerManager.requestTimeouts.authentication`. Only `http` and `https` URLs are passed on.

## Disconnecting and Logging Out

```swift
// Go offline. The pairing stays in the Keychain.
await signerManager.disconnect()

// Bring it back, later in this launch or at the next one.
try await signerManager.reconnect()

// End the pairing. The signer is told, and the connection and the client
// key made for it are deleted from the Keychain.
try await signerManager.logout()
```

After `logout()` there is nothing for `reconnect()` to restore. Connecting again takes a new `bunker://` or `nostrconnect://` URI, and gets a new client key.

`logout()` waits up to five seconds for the signer to acknowledge it. Once the user has disconnected the app in the signer, a `BunkerSigner` answers whatever the app asks for with `NIP46Error.unauthorized`. There is nothing left to tell it then: forget the pairing with `logout(tellingSigner: false)`.

## Reconnection

A relay that drops is dialed again by itself, the subscription the signer's answers arrive on is put back on it, and requests that are waiting go on waiting. Nothing has to be done for that.

Should the whole transport be lost — the stream of the signer's responses ends — the manager fails what was waiting with `.signerDisconnected` and connects again from the start, up to 10 times, waiting 1 second before the first attempt and twice as long before each one after, with some jitter and never more than 5 minutes.

```swift
// On by default
signerManager.setAutoReconnect(enabled: true)

// Stop attempts that are scheduled
signerManager.cancelReconnection()

// Connect again now. This asks the signer for a `ping`, so it fails while the
// signer is asleep.
try await signerManager.reconnect()
```

An attempt that was scheduled when the connection dropped stands down if the app has brought the connection back in the meantime — with `reconnect()`, `resume()` or `refreshConnections()` — so a working connection is never taken down again by its own recovery.

## A Signer That Sleeps

A signer that is an app on a phone is suspended a few seconds after it leaves the screen. It is not answering most of the time, and that is its ordinary state, not an error. Three things let a client live with it.

### Resume at launch, without asking

`reconnect()` proves the signer is there with a `ping`, and fails when it is asleep. At launch, use `resume()` instead:

```swift
// Brings the saved pairing up: opens its relays and listens for answers.
// Nothing is sent to the signer, so it works while the signer sleeps.
let hasPairing = try await signerManager.resume()
```

It returns `false` when no pairing is saved, and does nothing when the connection is already up.

### Refresh when the app comes back to the front

iOS lets an app's sockets die while it is suspended, and they do not say so. When the scene becomes active again:

```swift
// Reopens the relay connections, subscribes again,
// and sends once more what is still waiting for an answer.
await signerManager.refreshConnections()
```

### Repeat what was not heard

Requests are ephemeral events: a relay hands them to whoever is listening and usually keeps nothing. A request published while the signer slept is gone. With retransmission on, a request that is still waiting is published again at every interval, as a new event with the same request id:

```swift
signerManager.retransmission = .every(5)   // off by default

// A request may now wait for a signer that has to be woken by hand.
signerManager.requestTimeouts = .init(approval: 300, automatic: 300, authentication: 300)

// One call can still have a deadline of its own.
let event = try await signerManager.signEvent(template, timeout: 5)
```

A signer that already handled the id answers with what it answered before (``BunkerSigner`` keeps its answers for ten minutes) and signs nothing twice; one that was asleep sees the request for the first time. `connect`, whose secret can be used once, and `logout` are never repeated.

`pendingRequestCount` and `lastResponseAt` tell an app whether the signer is keeping something waiting, so that it can offer to open the signer app.

## A Signer on the Same Device

All of the above still has the person open the signer whenever something is to be signed. No relay can wake a suspended app. The system can: on iOS, an app that asks for a signature with another app's CryptoTokenKit token has the system launch that app's token extension, whether or not the app itself is running.

NostrKit leaves the platform's part to the two apps and does the rest.

### On the client's side

Wrap the way to the signer in a ``NIP46LocalTransport`` and hand it to the manager:

```swift
struct TokenTransport: NIP46LocalTransport {
    func answer(to request: NostrEvent) async -> NostrEvent? {
        // Hand the encoded event to the signer's token, and decode what comes back.
        // Return nil if there is no token, or it has no answer.
        nil
    }
}

signerManager.localTransport = TokenTransport()
```

Every request is then offered to it first, and goes over the relays only if it comes back without an answer. It is the same request either way: signed by the client, encrypted to the signer. An answer that is not from the signer, or is to something else, counts as none. Pairing, `reconnect()` and `logout()` always go over the relays.

The transport is waited for, so one that can get stuck has to give up by itself.

There may be a signer on the device that is not the one the app is paired with. `isReachableLocally()` tells: it asks for a sign of life this way, and never over the relays.

### On the signer's side

The process that is launched has no relays and nobody to ask. ``BunkerResponder`` answers with the key and what the user has allowed so far, which the signer app has to leave where the extension can read it:

```swift
let responder = BunkerResponder(signerKeyPair: keyPair, sessions: sessions)
let answer = responder.answer(to: request)
```

It does what a session's `grantedPermissions` cover, and stays silent about the rest: an unknown client, an operation that was not allowed, a request to connect or log out. The client then sends the request over the relays, where the signer app finds it when it is opened, and can ask.

Some events are never signed without asking, here or by a ``BunkerSigner``, whatever a client was allowed: ``BunkerClientSession/kindsAlwaysAskedAbout`` lists them. A request to vanish (NIP-62) is one. It has relays delete everything its author published.

> Important: Read the sessions anew for every request. What the user takes back from a client must not be there for the next one.

## Error Handling

### NIP-46 Errors

```swift
func handleSigningError(_ error: Error) {
    guard let nip46Error = error as? NIP46.NIP46Error else {
        // Generic error handling
        return
    }
    
    switch nip46Error {
    case .invalidURI:
        showAlert("Invalid bunker URI format")
        
    case .connectionFailed(let reason):
        showAlert("Connection failed: \(reason)")
        
    case .signingFailed(let reason):
        showAlert("Signing failed: \(reason)")
        
    case .encryptionFailed(let reason):
        showAlert("Encryption failed: \(reason)")
        
    case .decryptionFailed(let reason):
        showAlert("Decryption failed: \(reason)")
        
    case .timeout:
        // The signer is not there, or nobody decided in time.
        showAlert("Nobody has answered. Open your signer and try again.")
        
    case .declined:
        showAlert("The request was declined in your signer")
        
    case .unauthorized:
        // Disconnected at the signer, or a link that is no good any more.
        showAlert("Your signer is not connected to this app. Connect again.")
        
    case .methodNotSupported(let method):
        showAlert("Your signer doesn't support: \(method)")
        
    case .invalidResponse:
        showAlert("Invalid response from signer")
        
    case .authRequired:
        // Not thrown by RemoteSignerManager, which keeps the request open
        // and reports the URL through `connectionState` instead.
        break
        
    case .secretMismatch:
        showAlert("Connection secret mismatch")
        
    case .signerDisconnected:
        showAlert("Signer is disconnected")
        
    case .serializationFailed:
        showAlert("Failed to serialize request")
    }
}
```

What a signer says when it does not carry something out is up to the signer: NIP-46 has a field for it, and no codes. `RemoteSignerManager` knows the words of a ``BunkerSigner``, and with those it tells a request somebody turned down (`.declined`) from one nobody got round to (`.timeout`, or `.signerDisconnected` when the signer was stopped first). The first is an answer. The others are none, and the request can be made again. Any other signer's words come with `.signingFailed`, `.encryptionFailed` or `.decryptionFailed`.

## Best Practices

### 1. Always Check Connection State

```swift
guard case .connected = signerManager.connectionState else {
    throw MyError.signerNotConnected
}
```

### 2. Cache the User's Public Key

```swift
// After successful connection, the public key is cached:
if let pubkey = signerManager.userPublicKey {
    // Use cached value for display
}

// Only call getPublicKey() when you need to refresh
```

### 3. Handle Timeouts Gracefully

A request the user may have to approve on their signer (signing, encrypting, decrypting) waits 90 seconds by default; `connect`, `get_public_key` and `ping` wait 30. Both are settable through `signerManager.requestTimeouts`. Cancelling the task that made a request ends the request with a `CancellationError`.

```swift
func signWithTimeout(_ event: NIP46.UnsignedEvent) async throws -> NostrEvent {
    do {
        return try await signerManager.signEvent(event)
    } catch NIP46.NIP46Error.timeout {
        // The signer might be offline, or its user busy with something else
        showAlert("Your signer isn't responding. Please check it's running.")
        throw MyError.signerOffline
    }
}
```

### 4. Request Minimal Permissions

When using client-initiated flow, only request permissions you need:

```swift
// Good - only request what you need
let uri = try signerManager.createNostrConnectURI(
    relays: ["wss://relay.example.com"],
    permissions: [
        NIP46.Permission(method: .signEvent, kind: 1), // Only kind 1
        NIP46.Permission(method: .getPublicKey)
    ],
    name: "Simple Note App"
)

// Avoid requesting all permissions if you don't need them
```

### 5. Provide Clear User Feedback

A signature can take as long as the person takes to approve it. Say so while it lasts:

```swift
struct SigningButton: View {
    let onSign: () async throws -> Void

    @State private var isSigning = false
    @State private var message: String?

    var body: some View {
        Button {
            isSigning = true
        } label: {
            if isSigning {
                HStack {
                    ProgressView()
                    Text("Waiting for signer…")
                }
            } else {
                Text("Sign & Post")
            }
        }
        .disabled(isSigning)
        .task(id: isSigning) {
            guard isSigning else { return }
            defer { isSigning = false }
            do {
                try await onSign()
                message = nil
            } catch {
                message = error.localizedDescription
            }
        }

        if let message {
            Text(message)
                .foregroundStyle(.red)
                .font(.caption)
        }
    }
}
```

## Compatible Signers

Users can use these signer applications with NIP-46:

| Signer | Platform | URL |
|--------|----------|-----|
| Amber | Android | [github.com/greenart7c3/Amber](https://github.com/greenart7c3/Amber) |
| nsec.app | Web | [nsec.app](https://nsec.app) |
| Nostr Connect | Self-hosted | Various implementations |
| Keystache | macOS | [keystache.com](https://keystache.com) |

## Next Steps

- Explore ``RemoteSignerManager`` API reference
- Learn about <doc:GettingStartedWithNWC> for Lightning payments
- See the NIP-46 specification for protocol details

## See Also

- ``RemoteSignerManager``
- ``NIP46``
- ``NIP46/BunkerURI``
- ``NIP46/NostrConnectURI``
- ``NIP46/UnsignedEvent``
- ``NIP46/NIP46Error``
