import Testing
import Foundation
import CoreNostr
@testable import NostrKit

@MainActor
@Suite("WalletConnectManager: requests, answers and their absence")
struct WalletConnectRequestTests {

    typealias RequestFailure = WalletConnectManager.RequestFailure
    typealias Reply = TestWalletService.Reply

    /// The "1 cup coffee" invoice of the BOLT 11 specification: 2500 µBTC,
    /// expiring a minute after it was made.
    static let coffeeInvoice = "lnbc2500u1pvjluezsp5zyg3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zygspp5qqqsyqcyq5rqwzqfqqqsyqcyq5rqwzqfqqqsyqcyq5rqwzqfqypqdq5xysxxatsyp3k7enxv4jsxqzpu9qrsgquk0rl77nj30yxdy8j9vdx85fkpmdla2087ne0xh8nhedh8w27kyke0lp53ut353s06fv3qfegext0eh0ymjpf39tuven09sam30g4vgpfna3rh"
    static let coffeePaymentHash = "0001020304050607080900010203040506070809000102030405060708090102"

    /// When the latest request `wallet` received expires, in seconds since
    /// 1970, as its `expiration` tag says.
    private func expiration(ofTheLatestRequestTo wallet: TestWalletService) async -> TimeInterval? {
        await wallet.requestEvents.last?.tags
            .first { $0.first == "expiration" }?
            .dropFirst().first
            .flatMap(TimeInterval.init)
    }

    // MARK: - When no answer comes

    @Test("a wallet that says nothing is reported as that, when the time is up")
    func silenceTimesOut() async throws {
        let harness = try await WalletHarness.connected()
        harness.manager.requestTimeout = 0.3
        await harness.wallet.silence(.payInvoice)

        let clock = ContinuousClock()
        let started = clock.now
        await #expect(throws: RequestFailure.timedOut) {
            try await harness.manager.payInvoice("lnbc10u1p0placeholder")
        }

        #expect(clock.now - started < .seconds(3))
        #expect(await harness.wallet.count(of: .payInvoice) == 1)
        #expect(RequestFailure.timedOut.isOutcomeUnknown)
        #expect(!harness.manager.isLoading)
        #expect(await harness.bus.subscriptionCount == 2, "The wait's subscription is closed: the wallet's and the notifications' remain")
    }

    @Test("silence over a connection that dropped is reported as a lost connection")
    func silenceAfterAnOutage() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        manager.requestTimeout = 2
        await harness.wallet.silence(.payInvoice)

        let paying = Task { try await manager.payInvoice("lnbc10u1p0placeholder") }
        #expect(await eventually { await harness.wallet.count(of: .payInvoice) == 1 })
        await harness.loseRelay()
        await harness.regainRelay()

        await #expect(throws: RequestFailure.connectionLost) {
            try await paying.value
        }
        #expect(RequestFailure.connectionLost.isOutcomeUnknown)
    }

    @Test("a request no relay took has not happened")
    func refusedByEveryRelay() async throws {
        let harness = try await WalletHarness.connected()
        await harness.bus.setPublishShouldFail(true)

        await #expect(throws: RequestFailure.notSent) {
            try await harness.manager.payInvoice("lnbc10u1p0placeholder")
        }

        #expect(!RequestFailure.notSent.isOutcomeUnknown)
        #expect(await harness.wallet.requests.isEmpty)
        #expect(await harness.bus.subscriptionCount == 2)
    }

    @Test("a request made while no relay is connected waits for one")
    func requestDuringAnOutage() async throws {
        let harness = try await WalletHarness.connected()
        await harness.loseRelay()

        #expect(try await harness.manager.getBalance() == 21_000)
        #expect(await eventually { await harness.manager.hasRelayConnection })
    }

    @Test("a request for which no relay comes back is not sent")
    func noRelayComesBack() async throws {
        let harness = try await WalletHarness.connected()
        harness.manager.requestTimeout = 0.3
        await harness.loseRelay()
        await harness.bus.holdConnections()

        await #expect(throws: RequestFailure.notSent) {
            try await harness.manager.payInvoice("lnbc10u1p0placeholder")
        }

        await harness.bus.releaseConnections()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await harness.wallet.requests.isEmpty)
    }

    @Test("a request called off before a relay was there to send it is never sent")
    func cancelledBeforeSending() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        await harness.loseRelay()
        await harness.bus.holdConnections()

        let paying = Task { try await manager.payInvoice("lnbc10u1p0placeholder") }
        try await Task.sleep(for: .milliseconds(150))
        paying.cancel()

        await #expect(throws: CancellationError.self) {
            try await paying.value
        }
        await harness.bus.releaseConnections()
        try await Task.sleep(for: .milliseconds(150))
        #expect(await harness.wallet.requests.isEmpty)
    }

    @Test("a request called off while waiting ends as a cancellation, not as a failure of the wallet")
    func cancelledWhileWaiting() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        await harness.wallet.silence(.payInvoice)

        let paying = Task { try await manager.payInvoice("lnbc10u1p0placeholder") }
        #expect(await eventually { await harness.wallet.count(of: .payInvoice) == 1 })
        paying.cancel()

        await #expect(throws: CancellationError.self) {
            try await paying.value
        }
        #expect(!manager.isLoading)
    }

    @Test("the request's expiration is the time it is waited for", arguments: [20.0, 300.0])
    func expirationFollowsTheTimeout(timeout: TimeInterval) async throws {
        let harness = try await WalletHarness.connected()
        harness.manager.requestTimeout = timeout

        _ = try await harness.manager.getBalance()

        let expiration = try #require(await expiration(ofTheLatestRequestTo: harness.wallet))
        #expect(abs(expiration - Date().timeIntervalSince1970 - timeout) < 10)
    }

    @Test("a timeout that is no time at all counts as the usual one", arguments: [0, -5, TimeInterval.nan])
    func unusableTimeout(timeout: TimeInterval) async throws {
        let harness = try await WalletHarness.connected()
        harness.manager.requestTimeout = timeout

        #expect(try await harness.manager.getBalance() == 21_000)

        let expiration = try #require(await expiration(ofTheLatestRequestTo: harness.wallet))
        #expect(abs(expiration - Date().timeIntervalSince1970 - 60) < 10)
    }

    // MARK: - Answers

    @Test("a result the wallet labelled wrongly, or not at all, is still the result", arguments: [
        #"{"result":{"balance":5000}}"#,
        #"{"result_type":"pay_invoice","result":{"balance":5000}}"#,
        #"{"result_type":"get_balance","error":null,"result":{"balance":5000}}"#
    ])
    func mislabelledResult(content: String) async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.getBalance) { _ in [.raw(content)] }

        #expect(try await harness.manager.getBalance() == 5_000)
        #expect(harness.manager.balance == 5_000)
    }

    @Test("the wallet's refusal is thrown as it was given")
    func refusal() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.payInvoice) { _ in
            [.error(.payInvoice, code: "INSUFFICIENT_BALANCE", message: "not enough")]
        }

        let error = await #expect(throws: NWCError.self) {
            try await harness.manager.payInvoice("lnbc10u1p0placeholder")
        }
        #expect(error?.code == .insufficientBalance)
        #expect(error?.message == "not enough")
    }

    @Test("an answer with neither a result nor an error is not a success")
    func emptyAnswer() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.getBalance) { _ in [.raw(#"{"result_type":"get_balance"}"#)] }

        await #expect(throws: NWCError.self) {
            try await harness.manager.getBalance()
        }
        #expect(harness.manager.balance == nil)
    }

    @Test("a method the wallet says it cannot do is not asked for")
    func unsupportedMethod() async throws {
        let harness = try await WalletHarness.connected(methods: [.getBalance])

        let error = await #expect(throws: NWCError.self) {
            try await harness.manager.payInvoice("lnbc10u1p0placeholder")
        }
        #expect(error?.code == .notImplemented)
        #expect(await harness.wallet.requests.isEmpty)
    }

    @Test("the app's requests show as loading, and the manager's own do not")
    func loading() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        await harness.wallet.delayAnswers(by: .milliseconds(200))

        let asking = Task { try await manager.getBalance() }
        #expect(await eventually { await manager.isLoading })
        _ = try await asking.value
        #expect(!manager.isLoading)

        // A notification has the manager read the wallet's state again.
        try await harness.wallet.notify("payment_received")
        #expect(await eventually { await harness.wallet.count(of: .getBalance) == 2 })
        #expect(!manager.isLoading)
    }

    // MARK: - Paying

    @Test("a payment's hash is read from the invoice when the wallet leaves it out")
    func paymentHashFromTheInvoice() async throws {
        let harness = try await WalletHarness.connected()

        let payment = try await harness.manager.payInvoice(Self.coffeeInvoice)

        #expect(payment.preimage == TestWalletService.preimage)
        #expect(payment.feesPaid == 21)
        #expect(payment.paymentHash == Self.coffeePaymentHash)
        #expect(harness.manager.activeConnection?.lastUsedAt != nil)
        #expect(harness.manager.connections.first?.lastUsedAt != nil)
    }

    @Test("the wallet's own word on the payment hash comes first")
    func paymentHashFromTheWallet() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.payInvoice) { _ in
            [.result(.payInvoice, #"{"preimage":"aa","payment_hash":"from-the-wallet"}"#)]
        }

        let payment = try await harness.manager.payInvoice(Self.coffeeInvoice, amount: 1_000)

        #expect(payment.paymentHash == "from-the-wallet")
        #expect(payment.feesPaid == nil)
        let parameters = try #require(await harness.wallet.latestParameters(of: .payInvoice))
        #expect(parameters["invoice"]?.value as? String == Self.coffeeInvoice)
        #expect(parameters["amount"]?.value as? Int == 1_000)
        #expect(parameters["metadata"] == nil)
    }

    @Test("metadata goes with a payment, unless it is more than a wallet keeps")
    func metadata() async throws {
        let harness = try await WalletHarness.connected()

        _ = try await harness.manager.payInvoice(
            Self.coffeeInvoice,
            metadata: ["comment": AnyCodable("Thanks!"), "payer_data": AnyCodable(["name": "Plume"])]
        )
        let sent = try #require(await harness.wallet.latestParameters(of: .payInvoice)?["metadata"]?.value as? [String: Any])
        #expect(sent["comment"] as? String == "Thanks!")
        #expect((sent["payer_data"] as? [String: Any])?["name"] as? String == "Plume")

        // 4096 characters is the most a wallet keeps; more is dropped by
        // the wallet anyway.
        _ = try await harness.manager.payInvoice(
            Self.coffeeInvoice,
            metadata: ["comment": AnyCodable(String(repeating: "x", count: 5_000))]
        )
        let parameters = try #require(await harness.wallet.latestParameters(of: .payInvoice))
        #expect(parameters["metadata"] == nil)
        #expect(parameters["invoice"] != nil)
    }

    @Test("a keysend carries its records, and its answer is read like a payment's")
    func keysend() async throws {
        let harness = try await WalletHarness.connected()

        let payment = try await harness.manager.payKeysend(
            amount: 5_000,
            pubkey: "03aa",
            tlvRecords: [.init(type: 5_482_373_484, value: "00ff")]
        )

        #expect(payment.preimage == TestWalletService.preimage)
        let parameters = try #require(await harness.wallet.latestParameters(of: .payKeysend))
        #expect(parameters["amount"]?.value as? Int == 5_000)
        #expect(parameters["pubkey"]?.value as? String == "03aa")
        let records = try #require(parameters["tlv_records"]?.value as? [[String: Any]])
        #expect(records.count == 1)
        #expect(records.first?["type"] as? Int == 5_482_373_484)
        #expect(records.first?["value"] as? String == "00ff")
    }

    // MARK: - Budget

    @Test("a budget is read with its period")
    func budget() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.getBudget) { _ in
            [.result(.getBudget, #"{"used_budget":10000,"total_budget":100000,"renews_at":1700000000,"renewal_period":"monthly"}"#)]
        }

        let budget = try #require(try await harness.manager.getBudget())

        #expect(budget == NWCBudget(
            used: 10_000,
            total: 100_000,
            renewsAt: Date(timeIntervalSince1970: 1_700_000_000),
            renewalPeriod: .monthly
        ))
        #expect(budget.remaining == 90_000)
    }

    @Test("a connection without a budget has none, which is not a budget of nothing", arguments: [
        #"{"result_type":"get_budget","result":{}}"#,
        #"{"result_type":"get_budget","result":{"used_budget":0,"total_budget":null}}"#
    ])
    func noBudget(content: String) async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.getBudget) { _ in [.raw(content)] }

        #expect(try await harness.manager.getBudget() == nil)
    }

    @Test("a budget of nothing is a budget")
    func emptyBudget() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.getBudget) { _ in
            [.result(.getBudget, #"{"used_budget":0,"total_budget":0,"renewal_period":"never"}"#)]
        }

        let budget = try #require(try await harness.manager.getBudget())
        #expect(budget.total == 0)
        #expect(budget.remaining == 0)
        #expect(budget.renewsAt == nil)
        #expect(budget.renewalPeriod == .never)
    }

    @Test("an empty result that is not labelled as a budget's is not taken for the absence of one")
    func unlabelledEmptyBudget() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.getBudget) { _ in [.raw(#"{"result_type":"get_balance","result":{}}"#)] }

        await #expect(throws: NWCError.self) {
            try await harness.manager.getBudget()
        }
    }

    @Test("a budget speaks for itself, whatever its label")
    func unlabelledBudget() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.getBudget) { _ in [.raw(#"{"result":{"used_budget":1000,"total_budget":2000}}"#)] }

        let budget = try #require(try await harness.manager.getBudget())
        #expect(budget.used == 1_000)
        #expect(budget.total == 2_000)
        #expect(budget.renewalPeriod == .never)
    }

    // MARK: - Invoices

    @Test("an invoice the wallet returns bare is read for what the wallet left out")
    func invoiceOnly() async throws {
        let harness = try await WalletHarness.connected()
        let coffee = Self.coffeeInvoice
        await harness.wallet.answer(.makeInvoice) { _ in [.result(.makeInvoice, #"{"invoice":"\#(coffee)"}"#)] }

        let created = try await harness.manager.createInvoice(amount: 250_000_000, description: "1 cup coffee", expiry: 60)

        let decoded = try Bolt11Invoice(coffee)
        #expect(created.type == .incoming)
        #expect(created.invoice == coffee)
        #expect(created.paymentHash == Self.coffeePaymentHash)
        #expect(created.amount == 250_000_000)
        #expect(created.description == "1 cup coffee")
        #expect(created.createdAt == decoded.createdAt.timeIntervalSince1970)
        #expect(created.expiresAt == decoded.createdAt.timeIntervalSince1970 + 60)
        #expect(created.preimage == nil)
        #expect(created.settledAt == nil)

        let parameters = try #require(await harness.wallet.latestParameters(of: .makeInvoice))
        #expect(parameters["amount"]?.value as? Int == 250_000_000)
        #expect(parameters["description"]?.value as? String == "1 cup coffee")
        #expect(parameters["expiry"]?.value as? Int == 60)
        #expect(parameters["description_hash"] == nil)
    }

    @Test("what the wallet says about an invoice it made comes before what the invoice says")
    func invoiceInFull() async throws {
        let harness = try await WalletHarness.connected()
        let coffee = Self.coffeeInvoice
        await harness.wallet.answer(.makeInvoice) { _ in
            [.result(.makeInvoice, #"""
            {"type":"incoming","state":"pending","invoice":"\#(coffee)","description":"From the wallet",
             "payment_hash":"wallet-hash","amount":123000,"fees_paid":0,"created_at":1700000000,
             "expires_at":1700003600,"metadata":{"comment":"hi"}}
            """#)]
        }

        let created = try await harness.manager.createInvoice(
            amount: 123_000,
            descriptionHash: "00ff",
            metadata: ["comment": AnyCodable("hi")]
        )

        #expect(created.state == .pending)
        #expect(created.description == "From the wallet")
        #expect(created.paymentHash == "wallet-hash")
        #expect(created.amount == 123_000)
        #expect(created.createdAt == 1_700_000_000)
        #expect(created.expiresAt == 1_700_003_600)
        #expect(created.metadata?["comment"]?.value as? String == "hi")

        let parameters = try #require(await harness.wallet.latestParameters(of: .makeInvoice))
        #expect(parameters["description_hash"]?.value as? String == "00ff")
        #expect(parameters["description"] == nil)
        #expect((parameters["metadata"]?.value as? [String: Any])?["comment"] as? String == "hi")
    }

    @Test("makeInvoice returns the invoice alone")
    func makeInvoice() async throws {
        let harness = try await WalletHarness.connected()
        let coffee = Self.coffeeInvoice
        await harness.wallet.answer(.makeInvoice) { _ in [.result(.makeInvoice, #"{"invoice":"\#(coffee)"}"#)] }

        #expect(try await harness.manager.makeInvoice(amount: 250_000_000) == coffee)
    }

    @Test("an answer without an invoice is not an invoice")
    func invoiceMissing() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.makeInvoice) { _ in [.result(.makeInvoice, #"{"payment_hash":"abc"}"#)] }

        await #expect(throws: NWCError.self) {
            try await harness.manager.createInvoice(amount: 1_000)
        }
    }

    @Test("looking an invoice up reads what the wallet recorded with it")
    func lookup() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.lookupInvoice) { _ in
            [.result(.lookupInvoice, #"""
            {"type":"incoming","state":"settled","payment_hash":"abc","amount":21000,"created_at":1700000000,
             "settled_at":1700000060,"preimage":"ff","metadata":{"comment":"zap","nostr":{"kind":9734}}}
            """#)]
        }

        let found = try await harness.manager.lookupInvoice(paymentHash: "abc")

        #expect(found.state == .settled)
        #expect(found.amount == 21_000)
        #expect(found.settledAt == Date(timeIntervalSince1970: 1_700_000_060))
        #expect(found.metadata?["comment"]?.value as? String == "zap")
        #expect((found.metadata?["nostr"]?.value as? [String: Any])?["kind"] as? Int == 9_734)
        #expect(await harness.wallet.latestParameters(of: .lookupInvoice)?["payment_hash"]?.value as? String == "abc")
    }

    @Test("the wallet's own account of itself lists the extensions it supports")
    func info() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.getInfo) { _ in
            [.result(.getInfo, #"""
            {"alias":"Hub","color":"#ff9900","pubkey":"02aa","network":"mainnet","block_height":900000,
             "block_hash":"00aa","methods":["pay_invoice","get_budget","something_new"],
             "notifications":["payment_received","hold_invoice_accepted"],"extensions":["02","13"]}
            """#)]
        }

        let info = try await harness.manager.getInfo()

        #expect(info.alias == "Hub")
        #expect(info.network == "mainnet")
        #expect(info.blockHeight == 900_000)
        #expect(info.methods == [.payInvoice, .getBudget])
        #expect(info.notifications == [.paymentReceived])
        #expect(info.extensions == ["02", "13"])
    }

    // MARK: - Transactions

    @Test("the query of a transaction list is sent as asked")
    func transactionQuery() async throws {
        let harness = try await WalletHarness.connected()

        let listed = try await harness.manager.listTransactions(
            from: Date(timeIntervalSince1970: 1_700_000_000.9),
            until: Date(timeIntervalSince1970: 1_700_086_400),
            limit: 4,
            offset: 8,
            unpaid: true,
            type: .incoming
        )

        #expect(listed.count == 4)
        #expect(harness.manager.recentTransactions == listed)
        let parameters = try #require(await harness.wallet.latestParameters(of: .listTransactions))
        #expect(parameters["from"]?.value as? Int == 1_700_000_000)
        #expect(parameters["until"]?.value as? Int == 1_700_086_400)
        #expect(parameters["limit"]?.value as? Int == 4)
        #expect(parameters["offset"]?.value as? Int == 8)
        #expect(parameters["unpaid"]?.value as? Bool == true)
        #expect(parameters["type"]?.value as? String == "incoming")
    }

    // MARK: - Batches

    private func invoices(_ identifiers: String...) -> [WalletConnectManager.BatchInvoice] {
        identifiers.map { .init(id: $0, invoice: "lnbc-\($0)") }
    }

    @Test("a batch's results come back in the order the payments were given")
    func batchInOrder() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.multiPayInvoice) { _ in
            [
                .result(.multiPayInvoice, #"{"preimage":"p-c"}"#, identifier: "c"),
                .result(.multiPayInvoice, #"{"preimage":"p-a","fees_paid":3}"#, identifier: "a"),
                .error(.multiPayInvoice, code: "PAYMENT_FAILED", message: "no route", identifier: "b")
            ]
        }

        let results = try await harness.manager.multiPayInvoice(invoices("a", "b", "c"))

        #expect(results.map(\.id) == ["a", "b", "c"])
        #expect(results[0].result?.preimage == "p-a")
        #expect(results[0].result?.feesPaid == 3)
        #expect(results[1].error?.code == .paymentFailed)
        #expect(results[1].failure == nil)
        #expect(!results[1].isSuccess)
        #expect(!results[1].isOutcomeUnknown)
        #expect(results[2].result?.preimage == "p-c")

        let sent = try #require(await harness.wallet.latestParameters(of: .multiPayInvoice)?["invoices"]?.value as? [[String: Any]])
        #expect(sent.map { $0["id"] as? String } == ["a", "b", "c"])
        #expect(sent.map { $0["invoice"] as? String } == ["lnbc-a", "lnbc-b", "lnbc-c"])
    }

    @Test("a payment the wallet said nothing about is reported as that, beside the ones it answered for")
    func batchWithAnUnansweredPayment() async throws {
        let harness = try await WalletHarness.connected()
        harness.manager.requestTimeout = 0.3
        await harness.wallet.answer(.multiPayInvoice) { _ in
            [.result(.multiPayInvoice, #"{"preimage":"p-a"}"#, identifier: "a")]
        }

        let clock = ContinuousClock()
        let started = clock.now
        let results = try await harness.manager.multiPayInvoice(invoices("a", "b"))

        #expect(clock.now - started < .seconds(3), "The collecting ends at the deadline")
        #expect(results.map(\.id) == ["a", "b"])
        #expect(results[0].isSuccess)
        #expect(results[1].result == nil && results[1].error == nil)
        #expect(results[1].failure == .timedOut)
        #expect(results[1].isOutcomeUnknown)
    }

    @Test("a batch the wallet refuses as a whole fails as a whole")
    func batchRefused() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.multiPayInvoice) { _ in
            [.error(.multiPayInvoice, code: "QUOTA_EXCEEDED", message: "over budget")]
        }

        let error = await #expect(throws: NWCError.self) {
            try await harness.manager.multiPayInvoice(invoices("a", "b"))
        }
        #expect(error?.code == .quotaExceeded)
    }

    @Test("a refusal that comes after some payments were made keeps those, and stands for the rest")
    func batchRefusedPartway() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.multiPayInvoice) { _ in
            [
                .result(.multiPayInvoice, #"{"preimage":"p-a"}"#, identifier: "a"),
                .error(.multiPayInvoice, code: "QUOTA_EXCEEDED", message: "over budget")
            ]
        }

        let results = try await harness.manager.multiPayInvoice(invoices("a", "b", "c"))

        #expect(results.map(\.id) == ["a", "b", "c"])
        #expect(results[0].result?.preimage == "p-a")
        #expect(results[1].error?.code == .quotaExceeded)
        #expect(results[2].error?.code == .quotaExceeded)
        #expect(results.allSatisfy { !$0.isOutcomeUnknown })
    }

    @Test("an answer that names no payment belongs to the only payment there is")
    func batchOfOne() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.multiPayInvoice) { _ in [.result(.multiPayInvoice, #"{"preimage":"p-only"}"#)] }

        let results = try await harness.manager.multiPayInvoice(invoices("only"))

        #expect(results.map(\.id) == ["only"])
        #expect(results.first?.result?.preimage == "p-only")
    }

    @Test("an answer that names no payment is not guessed at when there are several")
    func batchAnswerThatNamesNoPayment() async throws {
        let harness = try await WalletHarness.connected()
        harness.manager.requestTimeout = 0.3
        await harness.wallet.answer(.multiPayInvoice) { _ in [.result(.multiPayInvoice, #"{"preimage":"whose"}"#)] }

        let results = try await harness.manager.multiPayInvoice(invoices("a", "b"))

        #expect(results.allSatisfy { $0.failure == .timedOut })
    }

    @Test("payments given no identifier go out under their payment hash, or their place")
    func batchIdentifiers() async throws {
        let harness = try await WalletHarness.connected()
        let hash = Self.coffeePaymentHash
        await harness.wallet.answer(.multiPayInvoice) { _ in
            [
                .result(.multiPayInvoice, #"{"preimage":"p-1"}"#, identifier: "invoice-1"),
                .result(.multiPayInvoice, #"{"preimage":"p-0"}"#, identifier: hash)
            ]
        }

        let results = try await harness.manager.multiPayInvoice([
            .init(invoice: Self.coffeeInvoice),
            .init(invoice: "not-an-invoice", amount: 2_000)
        ])

        #expect(results.map(\.id) == [hash, "invoice-1"])
        #expect(results.map(\.result?.preimage) == ["p-0", "p-1"])
        let sent = try #require(await harness.wallet.latestParameters(of: .multiPayInvoice)?["invoices"]?.value as? [[String: Any]])
        #expect(sent.map { $0["id"] as? String } == [hash, "invoice-1"])
        #expect(sent[0]["amount"] == nil)
        #expect(sent[1]["amount"] as? Int == 2_000)
    }

    @Test("two payments under one identifier are each answered for")
    func batchWithARepeatedIdentifier() async throws {
        let harness = try await WalletHarness.connected()
        await harness.wallet.answer(.multiPayKeysend) { _ in
            [
                .result(.multiPayKeysend, #"{"preimage":"first"}"#, identifier: "03aa"),
                .error(.multiPayKeysend, code: "PAYMENT_FAILED", identifier: "03aa")
            ]
        }

        let results = try await harness.manager.multiPayKeysend([
            .init(pubkey: "03aa", amount: 1_000),
            .init(pubkey: "03aa", amount: 2_000)
        ])

        #expect(results.map(\.id) == ["03aa", "03aa"])
        #expect(results[0].result?.preimage == "first")
        #expect(results[1].error?.code == .paymentFailed)
        let sent = try #require(await harness.wallet.latestParameters(of: .multiPayKeysend)?["keysends"]?.value as? [[String: Any]])
        #expect(sent.map { $0["amount"] as? Int } == [1_000, 2_000])
    }

    @Test("a batch cut short by a lost connection says so for what was not answered")
    func batchDuringAnOutage() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        manager.requestTimeout = 2
        await harness.wallet.answer(.multiPayInvoice) { _ in
            [.result(.multiPayInvoice, #"{"preimage":"p-a"}"#, identifier: "a")]
        }

        let batch = invoices("a", "b")
        let paying = Task { try await manager.multiPayInvoice(batch) }
        // The request, and the one answer there is going to be.
        #expect(await eventually { await harness.bus.published.count == 2 })
        await harness.loseRelay()

        let results = try await paying.value
        #expect(results[0].isSuccess)
        #expect(results[1].failure == .connectionLost)
    }

    @Test("an empty batch asks the wallet nothing, and a wallet without batches is not asked")
    func batchEdges() async throws {
        let harness = try await WalletHarness.connected()
        #expect(try await harness.manager.multiPayInvoice([]).isEmpty)
        #expect(try await harness.manager.multiPayKeysend([]).isEmpty)
        #expect(await harness.wallet.requests.isEmpty)

        let single = try await WalletHarness.connected(methods: [.payInvoice])
        let error = await #expect(throws: NWCError.self) {
            try await single.manager.multiPayInvoice(invoices("a"))
        }
        #expect(error?.code == .notImplemented)
    }

    // MARK: - Notifications

    @Test("a burst of notifications is delivered in full for the price of a refresh or two")
    func notificationBurst() async throws {
        let harness = try await WalletHarness.connected()
        let manager = harness.manager
        // Slow enough for all six to have arrived while the first of them
        // is still being dealt with.
        await harness.wallet.delayAnswers(by: .milliseconds(400))

        let events = manager.events
        let listening = Task { await collect(events, expecting: 6) }
        for index in 0..<6 {
            try await harness.wallet.notify("payment_received", #"{"type":"incoming","amount":\#(index + 1)}"#)
        }

        let delivered = await listening.value
        #expect(delivered.map(\.payment.amount) == [1, 2, 3, 4, 5, 6])
        #expect(manager.balance == 21_000)
        #expect(manager.recentTransactions.count == 10)

        let refreshes = await harness.wallet.count(of: .getBalance)
        #expect((1...2).contains(refreshes), "Six notifications cost \(refreshes) refreshes")
        #expect(await harness.wallet.count(of: .listTransactions) == refreshes)
    }

    @Test("a notification of a kind this library has no name for is passed over")
    func unknownNotification() async throws {
        let harness = try await WalletHarness.connected()
        let events = harness.manager.events
        let listening = Task { await collect(events, expecting: 1) }

        try await harness.wallet.notify("hold_invoice_accepted", #"{"type":"incoming","payment_hash":"held"}"#)
        try await harness.wallet.notify("payment_sent", #"{"type":"outgoing","amount":500,"fees_paid":2}"#)

        let delivered = await listening.value
        #expect(delivered.count == 1)
        guard case .paymentSent(let payment) = delivered.first else {
            Issue.record("Expected a sent payment, got \(delivered)")
            return
        }
        #expect(payment.type == .outgoing)
        #expect(payment.amount == 500)
        #expect(payment.feesPaid == 2)
        #expect(await harness.wallet.count(of: .getBalance) == 1, "Only the notification that was understood refreshes anything")
    }

    @Test("a notification carries everything the wallet said about the payment")
    func notificationInFull() async throws {
        let harness = try await WalletHarness.connected()
        let events = harness.manager.events
        let listening = Task { await collect(events, expecting: 1) }

        try await harness.wallet.notify("payment_received", #"""
        {"type":"incoming","state":"settled","invoice":"lnbc1","description":"zap","description_hash":"00ff",
         "preimage":"ab","payment_hash":"cd","amount":21000,"fees_paid":0,"created_at":1700000000,
         "expires_at":1700003600,"settled_at":1700000060,"metadata":{"comment":"gm","payer_data":{"name":"a"}}}
        """#)

        let payment = try #require(await listening.value.first?.payment)
        #expect(payment.state == .settled)
        #expect(payment.descriptionHash == "00ff")
        #expect(payment.expiresAt == Date(timeIntervalSince1970: 1_700_003_600))
        #expect(payment.settledAt == Date(timeIntervalSince1970: 1_700_000_060))
        #expect(payment.metadata?["comment"]?.value as? String == "gm")
        #expect((payment.metadata?["payer_data"]?.value as? [String: Any])?["name"] as? String == "a")
    }

    @Test("a notification delivered twice is one notification")
    func repeatedNotification() async throws {
        let harness = try await WalletHarness.connected()
        let events = harness.manager.events
        let listening = Task { await collect(events, expecting: 2) }

        // The same event from two relays, or from one relay twice.
        let notification = try NostrEvent.nwcNotification(
            type: .paymentReceived,
            notification: ["type": AnyCodable("incoming"), "amount": AnyCodable(Int64(1_000))],
            clientPubkey: harness.wallet.client.publicKey,
            walletSecret: harness.wallet.keyPair.privateKey,
            encryption: .nip44
        )
        await harness.bus.injectIncoming(notification)
        await harness.bus.injectIncoming(notification)

        // Another, behind both: when it has come out, both were dealt with.
        try await harness.wallet.notify("payment_received", #"{"type":"incoming","amount":2000}"#)

        #expect(await listening.value.map(\.payment.amount) == [1_000, 2_000])
    }

    // MARK: - What the wallet says it can do

    @Test("of several info events, the latest is the one that stands", arguments: [true, false])
    func newestInfoEvent(newestFirst: Bool) async throws {
        let harness = try await WalletHarness(methods: nil)
        let older = try harness.wallet.infoEvent(
            methods: [.payInvoice, .getBalance, .listTransactions],
            createdAt: Date(timeIntervalSinceNow: -86_400)
        )
        let newer = try harness.wallet.infoEvent(methods: [.payInvoice, .getBudget], notifications: [])
        for event in newestFirst ? [newer, older] : [older, newer] {
            await harness.bus.store(event)
        }

        try await harness.manager.connect(uri: harness.wallet.pairingCode())

        let capabilities = try #require(harness.manager.activeConnection?.capabilities)
        #expect(capabilities.methods == [.payInvoice, .getBudget])
        #expect(capabilities.notifications.isEmpty)
        #expect(!harness.manager.supportsNotifications)
    }

    @Test("an info event that the wallet did not sign says nothing about the wallet")
    func forgedInfoEvent() async throws {
        let harness = try await WalletHarness(methods: nil)
        let genuine = try harness.wallet.infoEvent(methods: [.payInvoice, .getBalance], createdAt: Date(timeIntervalSinceNow: -86_400))
        // Newer, with the wallet's key on it, and no signature to go with it.
        let forged = NostrEvent(
            pubkey: harness.wallet.walletPubkey,
            createdAt: Date(),
            kind: EventKind.nwcInfo.rawValue,
            tags: [["encryption", "nip04"]],
            content: "pay_invoice"
        )
        await harness.bus.store(forged)
        await harness.bus.store(genuine)

        try await harness.manager.connect(uri: harness.wallet.pairingCode())

        let capabilities = try #require(harness.manager.activeConnection?.capabilities)
        #expect(capabilities.methods == [.payInvoice, .getBalance])
        #expect(capabilities.encryptionSchemes == [.nip44])
    }

    @Test("a wallet that has published nothing about itself is connected without waiting out the time allowed for it")
    func noInfoEvent() async throws {
        let harness = try await WalletHarness(methods: nil)

        let clock = ContinuousClock()
        let started = clock.now
        try await harness.manager.connect(uri: harness.wallet.pairingCode())

        #expect(clock.now - started < .seconds(2))
        #expect(harness.manager.activeConnection?.capabilities == nil)
        #expect(await harness.bus.storedEventsRequestCount == 1)
        // Unknown is not unable: the request is made, and the wallet answers.
        #expect(try await harness.manager.getBalance() == 21_000)
    }
}
