# Getting Started with Nostr Wallet Connect

Integrate Lightning payments into your iOS app using the NIP-47 Nostr Wallet Connect protocol.

## Overview

Nostr Wallet Connect (NWC) enables your app to interact with Lightning wallets without managing private keys or running Lightning nodes. This guide walks you through setting up wallet connections and making your first payment.

### What You'll Learn

- How NWC works under the hood
- Setting up `WalletConnectManager`
- Connecting to a Lightning wallet
- Making payments and checking balances
- What the manager does when a connection drops, and what is left to your app
- Best practices for production apps

## Understanding NWC

NWC uses encrypted Nostr events to communicate between your app and a Lightning wallet service. The protocol consists of:

- **Connection URI**: Contains the wallet's public key, relay URL, and a shared secret
- **Encrypted Events**: All communication uses NIP-44 encryption (or NIP-04 for legacy wallets)
- **Request/Response**: Async communication through Nostr relays

```
nostr+walletconnect://[wallet-pubkey]?relay=[relay-url]&secret=[shared-secret]
```

The connection URI is a credential: whoever holds it can spend from the wallet, within whatever budget the wallet gave the connection. `WalletConnectManager` keeps it in the Keychain. Do not log it, and do not store it anywhere else.

### Supported Operations

| Method | Description |
|--------|-------------|
| `pay_invoice` | Pay a Lightning invoice |
| `make_invoice` | Create an invoice to receive payments |
| `lookup_invoice` | Check the status of an invoice or a payment |
| `get_balance` | Query wallet balance |
| `get_budget` | Query what the connection may still spend |
| `list_transactions` | Get transaction history |
| `get_info` | Get wallet/node information |
| `pay_keysend` | Send payment directly to a node |
| `multi_pay_invoice`, `multi_pay_keysend` | Batch payments. No longer part of NIP-47; only older wallets offer them |

A wallet says which of these it supports, and which notifications it sends, in its info event. The manager reads that when you connect: see <doc:#Checking-Wallet-Capabilities>.

## Setting Up WalletConnectManager

### Basic Setup

`WalletConnectManager` is an `@Observable` class that lives on the main actor. Create one for the lifetime of your app, put it in the environment, and call ``WalletConnectManager/resume()`` at launch:

```swift
import SwiftUI
import NostrKit

@main
struct MyApp: App {
    @State private var walletManager = WalletConnectManager()
    @State private var wasInBackground = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(walletManager)
                // Reads the saved connections and takes up the wallet that
                // was in use. `false` means there was none.
                .task { _ = try? await walletManager.resume() }
                // Sockets do not survive the background.
                .task(id: scenePhase) {
                    switch scenePhase {
                    case .background:
                        wasInBackground = true
                    case .active where wasInBackground:
                        wasInBackground = false
                        await walletManager.refreshConnections()
                    default:
                        break
                    }
                }
        }
    }
}
```

``WalletConnectManager/resume()`` throws when the Keychain cannot be read — while the device is locked, say — or when the wallet's relays cannot be reached. Neither means the wallet is gone: ``WalletConnectManager/refreshConnections()`` tries again the next time the app comes to the front, and any request your app makes sets the session up itself if there is none.

``WalletConnectManager/refreshConnections()`` closes the sockets and opens new ones, which is the only way to be sure of them after a suspension. An answer that arrives in the moment between is lost, so call it when the app has been in the background, not every time it becomes active.

### Configuration Options

```swift
// Limit to 30 requests per minute (default)
let walletManager = WalletConnectManager(maxRequestsPerMinute: 30)

// How long a request waits for the wallet's answer (60 seconds by default).
// Requests carry the same time as their expiration, so a wallet does not
// act on one your app has stopped waiting for.
walletManager.requestTimeout = 30
```

## Connecting to a Wallet

### Parse and Connect

Connect using a NWC URI from your wallet provider:

```swift
struct ConnectWalletView: View {
    @Environment(WalletConnectManager.self) private var walletManager
    @State private var connectionURI = ""
    @State private var submittedURI: String?
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 20) {
            TextField("Paste NWC URI", text: $connectionURI)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            Button("Connect Wallet") {
                submittedURI = connectionURI
            }
            .buttonStyle(.borderedProminent)
            .disabled(connectionURI.isEmpty || walletManager.isLoading)

            if walletManager.isLoading {
                ProgressView("Connecting...")
            }

            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
            }
        }
        .padding()
        .task(id: submittedURI) {
            guard let submittedURI else { return }
            await connect(to: submittedURI)
            self.submittedURI = nil
        }
    }

    private func connect(to uri: String) async {
        errorMessage = nil
        do {
            try await walletManager.connect(uri: uri, alias: "My Lightning Wallet")
            connectionURI = ""
        } catch is CancellationError {
            // Overtaken by another change of wallet: nothing to report.
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
```

Connecting a wallet whose public key is already saved updates that connection — a wallet service may issue a new secret or new relays for the same wallet — rather than adding a second one. If connecting fails while another wallet is in use, that wallet stays in use.

### Connection State

``WalletConnectManager/connectionState`` describes the session with the wallet: whether one has been set up and requests can be made. It is not the state of a socket. Relays drop and are dialed again underneath a session that stays `.connected`; ``WalletConnectManager/connectedRelays`` and ``WalletConnectManager/hasRelayConnection`` say how that stands at the moment.

```swift
struct ConnectionStatusView: View {
    @Environment(WalletConnectManager.self) private var walletManager

    var body: some View {
        Label(statusText, systemImage: "circle.fill")
            .foregroundStyle(statusColor)
            .font(.subheadline)
    }

    private var statusColor: Color {
        switch walletManager.connectionState {
        case .connected: walletManager.hasRelayConnection ? .green : .orange
        case .connecting: .orange
        case .disconnected: .gray
        case .failed: .red
        }
    }

    private var statusText: String {
        switch walletManager.connectionState {
        case .connected: walletManager.hasRelayConnection ? "Connected" : "Reconnecting..."
        case .connecting: "Connecting..."
        case .disconnected: "Disconnected"
        case .failed(let error): "Error: \(error.localizedDescription)"
        }
    }
}
```

## Making Payments

### Pay an Invoice

```swift
func pay(_ invoice: String) async {
    do {
        let result = try await walletManager.payInvoice(invoice)
        showSuccess(preimage: result.preimage, feesPaid: result.feesPaid)
    } catch let error as NWCError {
        // The wallet said no, and why.
        showFailure(error.message)
    } catch let failure as WalletConnectManager.RequestFailure where failure.isOutcomeUnknown {
        // The wallet said nothing. The payment may have been made.
        showPending(invoice)
    } catch {
        // Not sent, or cancelled: nothing happened.
        showFailure(error.localizedDescription)
    }
}
```

The middle case is the one that matters. A request that got no answer may still have been carried out, and paying again could pay twice. <doc:HandlingPaymentErrors> shows how to find out what happened.

### Check Balance

```swift
let balanceMillisats = try await walletManager.getBalance()
let balanceSats = balanceMillisats / 1000
```

The balance is also kept in ``WalletConnectManager/balance``, which your views can observe.

### Check the Budget

A wallet can limit what a connection may spend: so much per day, week, month or year. That allowance is separate from the balance, which the connection may not even be allowed to see.

```swift
if walletManager.supportsMethod(.getBudget),
   let budget = try await walletManager.getBudget() {
    print("\(budget.remaining / 1000) of \(budget.total / 1000) sats left")
    if let renewsAt = budget.renewsAt {
        print("Renews \(renewsAt.formatted())")
    }
}
```

`nil` means the wallet has set no budget for the connection.

### Create an Invoice

```swift
let created = try await walletManager.createInvoice(
    amount: 21_000, // millisats
    description: "Coffee",
    expiry: 3600
)
if let invoice = created.invoice {
    showQRCode(for: invoice)
}

// Later: has it been paid?
if let paymentHash = created.paymentHash {
    let invoice = try await walletManager.lookupInvoice(paymentHash: paymentHash)
    if invoice.state == .settled {
        showPaid()
    }
}
```

``WalletConnectManager/makeInvoice(amount:description:expiry:)`` returns the invoice string alone, if that is all you need.

### Send Keysend

Send a payment without an invoice:

```swift
let result = try await walletManager.payKeysend(
    amount: 1_000_000, // millisats
    pubkey: nodePubkey
)
```

## Receiving Notifications

Wallets that support notifications announce payments as they happen. The manager brings ``WalletConnectManager/balance`` and ``WalletConnectManager/recentTransactions`` up to date first, then delivers the event:

```swift
struct WalletView: View {
    @Environment(WalletConnectManager.self) private var walletManager
    @State private var lastPayment: NWCPaymentNotification?

    var body: some View {
        BalanceView(millisats: walletManager.balance)
            .task {
                for await event in walletManager.events {
                    if case .paymentReceived(let payment) = event {
                        lastPayment = payment
                    }
                }
            }
    }
}
```

Check ``WalletConnectManager/supportsNotifications`` and fall back to asking for the balance yourself for wallets that send none.

## Checking Wallet Capabilities

Not all wallets support all methods. Check before offering a feature:

```swift
if walletManager.supportsMethod(.makeInvoice) {
    // Show receive UI
}

if walletManager.supportsMethod(.getBudget) {
    // Show what is left of the budget
}

if walletManager.supportsNotifications {
    // The wallet announces incoming and outgoing payments
}
```

When a wallet has published nothing about what it can do, ``WalletConnectManager/supportsMethod(_:)`` answers `true`: the request is made, and the wallet answers with `notImplemented` if it cannot.

## Managing Multiple Wallets

```swift
// Connect more than one wallet. The latest becomes the one in use.
try await walletManager.connect(uri: firstURI, alias: "Everyday")
try await walletManager.connect(uri: secondURI, alias: "Savings")

// Switch the wallet in use
if let everyday = walletManager.connections.first(where: { $0.alias == "Everyday" }) {
    try await walletManager.switchConnection(to: everyday)
}

// Stop using the wallet, and keep it saved
await walletManager.disconnect()

// Remove a wallet for good
await walletManager.removeConnection(connection)
```

``WalletConnectManager/balance`` and ``WalletConnectManager/recentTransactions`` always belong to the wallet in use: they are cleared when it changes, and requests that were still waiting on the previous wallet end with ``WalletConnectManager/RequestFailure/connectionLost``.

## When the Connection Drops

Most of this needs nothing from your app:

- A relay that drops is dialed again, at growing intervals, for as long as the wallet is in use. The session stays `.connected` throughout; ``WalletConnectManager/hasRelayConnection`` is `false` in the meantime.
- Subscriptions are sent again when a relay is back, so notifications keep arriving.
- Notifications sent while no relay was connected are gone — relays do not keep them. So when a relay is back, the manager reads the balance and the transactions again, if your app had loaded either.
- A request made while no relay is connected waits for one, for up to ten seconds, instead of failing on the spot.

What is left to your app:

- Call ``WalletConnectManager/refreshConnections()`` when the app returns to the foreground. iOS suspends an app in the background, and its sockets die without anyone being told.
- Show ``WalletConnectManager/hasRelayConnection``, so that a wallet that is not answering has an explanation.
- Treat a request that got no answer as one that may have been carried out. See <doc:HandlingPaymentErrors>.

``WalletConnectManager/reconnect()`` sets the session up again when you ask for it. ``WalletConnectManager/handleConnectionLost()`` does the same with retries, and is rarely needed: the manager never calls it, because a relay that drops does not end the session.

## Best Practices

### 1. Don't Gate Requests on the Connection State

A request sets the session up if there is none, waits for a relay if none is connected, and throws ``WalletConnectManager/RequestFailure/notSent`` if the wallet cannot be reached. Checking ``WalletConnectManager/connectionState`` first only adds a way to be wrong.

### 2. Never Pay Twice

``WalletConnectManager/RequestFailure/isOutcomeUnknown`` is `true` when the wallet may have acted without saying so. Look the payment up before offering to pay again:

```swift
let paymentHash = try Bolt11Invoice(invoice).paymentHash
let payment = try await walletManager.lookupInvoice(paymentHash: paymentHash)
```

### 3. Read the Invoice Before Paying It

```swift
let invoice = try Bolt11Invoice(invoiceString)

guard !invoice.isExpired() else {
    throw MyError.invoiceExpired
}
if let amount = invoice.amountMillisats, let balance = walletManager.balance, amount > balance {
    throw MyError.insufficientBalance
}
```

When the invoice answers a request your app made — a zap, an LNURL payment — check that its amount is the amount you asked for before handing it to the wallet.

### 4. Ask Before Large Payments

Confirm with the user above an amount of your choosing, and show what the payment is for: the invoice's `memo`, and the amount in the unit the user thinks in.

## Where to Get NWC URIs

Wallets that offer Nostr Wallet Connect include Alby Hub, Coinos, LNbits and Primal. The connection URI is made in the wallet, usually under a name like "Connections" or "Nostr Wallet Connect", where the user also sets the connection's budget and permissions.

## Next Steps

- Learn about <doc:HandlingPaymentErrors> for robust error handling
- Explore ``WalletConnectManager`` API reference
- See the NIP-47 specification for protocol details

## See Also

- ``WalletConnectManager``
- ``NWCConnectionURI``
- ``NWCError``
- ``NWCBudget``
- ``Bolt11Invoice``
