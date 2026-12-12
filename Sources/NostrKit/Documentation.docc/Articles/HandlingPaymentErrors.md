# Handling Payment Errors

Tell a payment that failed from one whose outcome is not known, and never pay twice.

## Overview

A request to a wallet can end in three ways that are not success, and they call for different things:

- **The wallet said no.** It answered with an error: not enough funds, no route, not allowed. The call throws an ``NWCError``. Nothing was paid.
- **The wallet said nothing.** No answer arrived. The call throws a ``WalletConnectManager/RequestFailure``, and unless that is ``WalletConnectManager/RequestFailure/notSent``, the wallet may have carried the request out all the same.
- **The call was cancelled.** It throws `CancellationError`. A request that had not gone out by then is not sent; one that had may have been carried out.

The second is where money is lost. A payment that timed out is not a payment that failed, and an app that offers "Try Again" on a timeout will, sooner or later, pay an invoice twice.

## When the Wallet Says No

### NWCError

```swift
public struct NWCError: Error {
    public let code: NWCErrorCode
    public let message: String
}
```

| Code | Cause | What to do |
|------|-------|------------|
| `insufficientBalance` | The wallet lacks the funds | Say so; offer a way to add funds |
| `quotaExceeded` | The connection's budget is used up | Show the budget and when it renews: ``WalletConnectManager/getBudget()`` |
| `paymentFailed` | No route, invoice expired or already paid | Show the wallet's message; a new invoice may be needed |
| `rateLimited` | Too many requests, by the wallet's count or the manager's own | Wait before asking again |
| `restricted`, `unauthorized` | The connection may not do this, or is no longer valid | Have the user check the connection in the wallet, or pair again |
| `notImplemented` | The wallet does not support the method | Hide the feature: ``WalletConnectManager/supportsMethod(_:)`` |
| `notFound` | No such invoice or payment | For a lookup after a silence: the payment was not made |
| `unsupportedEncryption` | The wallet and the library share no encryption scheme | Nothing to retry |
| `internalError`, `other`, `unknown` | The wallet's own trouble | Show the message |

The manager throws `NWCError` itself in a few cases: `unauthorized` when no wallet is in use, `notImplemented` when the wallet has said it cannot do what is asked, `rateLimited` when your app exceeds the manager's own limit, and `other` for an answer it cannot make sense of.

## When the Wallet Says Nothing

### RequestFailure

| Case | What happened | `isOutcomeUnknown` |
|------|---------------|--------------------|
| ``WalletConnectManager/RequestFailure/notSent`` | No relay took the request. The wallet has not seen it | `false` — safe to ask again |
| ``WalletConnectManager/RequestFailure/timedOut`` | The request went out and no answer came within ``WalletConnectManager/requestTimeout`` | `true` |
| ``WalletConnectManager/RequestFailure/connectionLost`` | The relays dropped while the answer was awaited, or the wallet was disconnected or switched. The answer may have passed meanwhile: relays do not keep answers for later | `true` |

Requests carry their timeout as an expiration, so a wallet that honours it will not start on a payment after your app has stopped waiting. That narrows the window; it does not close it. A payment the wallet began in time can still succeed after the answer was missed.

### Handling All Three

```swift
enum PaymentOutcome {
    case paid(WalletConnectManager.PaymentResult)
    case refused(NWCError)
    case notAttempted
    case unknown
}

func pay(_ invoice: String) async -> PaymentOutcome {
    do {
        return .paid(try await walletManager.payInvoice(invoice))
    } catch let error as NWCError {
        return .refused(error)
    } catch WalletConnectManager.RequestFailure.notSent {
        return .notAttempted
    } catch is WalletConnectManager.RequestFailure {
        return .unknown
    } catch {
        // Cancelled. Whether the request had gone out is not known here.
        return .unknown
    }
}
```

## Never Pay Twice

### Find Out What Happened

A payment is identified by its payment hash, which the invoice states. Ask the wallet about it:

```swift
enum PaymentStatus {
    case paid(preimage: String?)
    case notPaid
    case inFlight
    case stillUnknown
}

func status(of invoice: String) async -> PaymentStatus {
    do {
        let paymentHash = try Bolt11Invoice(invoice).paymentHash
        let payment = try await walletManager.lookupInvoice(paymentHash: paymentHash)

        switch payment.state {
        case .settled:
            return .paid(preimage: payment.preimage)
        case .failed, .expired:
            return .notPaid
        case .pending:
            return .inFlight
        default:
            // Older wallets leave the state out. A preimage is proof of payment.
            return payment.preimage == nil ? .stillUnknown : .paid(preimage: payment.preimage)
        }
    } catch let error as NWCError where error.code == .notFound {
        // The wallet has no record of it: the request never reached it.
        return .notPaid
    } catch {
        return .stillUnknown
    }
}
```

Only `.notPaid` makes it safe to pay again. For `.inFlight` and `.stillUnknown`, show the payment as pending and check again later — when the app next comes to the front, or when a `payment_sent` notification arrives on ``WalletConnectManager/events``.

Wallets that do not support `lookup_invoice` leave ``WalletConnectManager/listTransactions(from:until:limit:offset:unpaid:type:)``: look for the payment hash among the outgoing transactions. With neither, there is no way to know from the app, and the honest thing is to say so and send the user to their wallet.

### Retry Only What Did Not Happen

```swift
func payOnce(_ invoice: String) async throws -> WalletConnectManager.PaymentResult {
    do {
        return try await walletManager.payInvoice(invoice)
    } catch WalletConnectManager.RequestFailure.notSent {
        // Nothing left the device. One more attempt is safe.
        return try await walletManager.payInvoice(invoice)
    }
}
```

Do not retry in a loop on `paymentFailed` either. The wallet has already tried the routes it knows, and an invoice that failed for being expired or paid will fail the same way again.

## Batch Payments

``WalletConnectManager/multiPayInvoice(_:)`` and ``WalletConnectManager/multiPayKeysend(_:)`` return one ``WalletConnectManager/BatchPaymentResult`` for each payment, in the order the payments were given. Each has exactly one of three things:

```swift
for result in try await walletManager.multiPayInvoice(invoices) {
    if let payment = result.result {
        markPaid(result.id, preimage: payment.preimage)
    } else if let error = result.error {
        markFailed(result.id, reason: error.message)
    } else if result.isOutcomeUnknown {
        // The wallet said nothing about this one. Look it up.
        markPending(result.id)
    }
}
```

The call throws only when nothing was paid: the wallet refused the whole request, or no relay took it. If it is cancelled, payments may have been made by then.

## Checking Before Paying

Most refusals can be seen coming. None of these checks replaces handling the errors — the wallet has the last word — but they turn a failure into a message the user can act on.

```swift
enum PaymentProblem: Error {
    case invoiceExpired
    case notSupported
    case amountNeeded
    case insufficientBalance(needed: Int64, available: Int64)
    case overBudget(needed: Int64, remaining: Int64, renewsAt: Date?)
}

@MainActor
func check(_ invoiceString: String) async throws {
    let invoice = try Bolt11Invoice(invoiceString)

    guard !invoice.isExpired() else {
        throw PaymentProblem.invoiceExpired
    }
    guard walletManager.supportsMethod(.payInvoice) else {
        throw PaymentProblem.notSupported
    }
    guard let amount = invoice.amountMillisats else {
        // An invoice without an amount needs one from the user.
        throw PaymentProblem.amountNeeded
    }

    if let balance = walletManager.balance, amount > balance {
        throw PaymentProblem.insufficientBalance(needed: amount, available: balance)
    }
    if walletManager.supportsMethod(.getBudget),
       let budget = try? await walletManager.getBudget(),
       amount > budget.remaining {
        throw PaymentProblem.overBudget(needed: amount, remaining: budget.remaining, renewsAt: budget.renewsAt)
    }
}
```

There is no need to check ``WalletConnectManager/connectionState`` here. A request sets the session up if there is none and waits for a relay if none is connected; if the wallet cannot be reached it throws ``WalletConnectManager/RequestFailure/notSent``, which is the one failure that is always safe.

## Telling the User

Say what happened in the user's terms, and never more than is known:

```swift
extension PaymentOutcome {
    var message: String {
        switch self {
        case .paid:
            "Paid."
        case .refused(let error):
            switch error.code {
            case .insufficientBalance: "Your wallet doesn't have enough funds."
            case .quotaExceeded: "This payment is over the budget you gave this app in your wallet."
            case .rateLimited: "Too many requests. Try again in a minute."
            case .restricted, .unauthorized: "Your wallet did not allow this. Check the connection in your wallet."
            default: error.message
            }
        case .notAttempted:
            "Your wallet could not be reached. Nothing was paid."
        case .unknown:
            "Your wallet has not confirmed this payment yet. It may still go through."
        }
    }
}
```

"Payment failed" for a payment that may have succeeded is the message to avoid.

## Logging

An invoice says who is paid and how much, a preimage is proof of payment, and a connection URI is a credential. Keep all three out of logs. What helps when diagnosing a failure is the error code, the kind of failure, and how long the request waited:

```swift
logger.info("pay_invoice refused: \(error.code.rawValue, privacy: .public)")
logger.info("pay_invoice unanswered after \(duration.formatted(), privacy: .public)")
```

## See Also

- <doc:GettingStartedWithNWC>
- ``WalletConnectManager``
- ``NWCError``
- ``NWCErrorCode``
- ``Bolt11Invoice``
