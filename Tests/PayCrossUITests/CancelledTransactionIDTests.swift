#if os(iOS)
import XCTest
import UIKit
@testable import PayCross
@testable import PayCrossCore

@MainActor
final class CancelledTransactionIDTests: XCTestCase {

    private var originalUserAgentProvider: UserAgentProvider!

    override func setUp() async throws {
        try await super.setUp()
        originalUserAgentProvider = DeviceInfo.userAgentProvider
        DeviceInfo.userAgentProvider = { "Mozilla/5.0 (iPhone) StubAgent/1.0" }
    }

    override func tearDown() async throws {
        DeviceInfo.userAgentProvider = originalUserAgentProvider
        try await super.tearDown()
    }

    private func makeModel(
        transport: any HTTPTransport,
        isPreparing: Bool = false,
        ledger: PaymentLedger = PaymentLedger()
    ) -> PaymentSheetModel {
        PaymentSheetModel(
            sessionToken: "header.payload.signature",
            claims: SessionClaims(
                sessionID: "sess_1", merchantID: "m1", customerID: "c1",
                brandingID: nil,
                amount: Amount(minorUnits: 2599, currencyCode: "EUR"),
                expiresAt: nil
            ),
            configuration: Configuration(
                environment: .sandbox,
                testCardPrefill: nil,
                applePayMerchantIdentifier: nil
            ),
            walletAuthorizer: nil,
            deviceCanPay: { false },
            sessionData: nil,
            isPreparing: isPreparing,
            transport: transport,
            ledger: ledger
        )
    }

    private func typeACard(into model: PaymentSheetModel) {
        CardFormReducer.reduce(state: &model.form, event: .nameChanged("A Person"))
        CardFormReducer.reduce(state: &model.form, event: .panChanged("4111111111111111"))
        CardFormReducer.reduce(state: &model.form, event: .expiryChanged("1230"))
        CardFormReducer.reduce(state: &model.form, event: .cvvChanged("123"))
    }

    private actor ResultBox {
        private(set) var value: PaymentResult?
        func set(_ result: PaymentResult) { value = result }
    }

    private func result(
        of model: PaymentSheetModel,
        after act: () async -> Void
    ) async -> PaymentResult? {
        let box = ResultBox()
        let waiting = expectation(description: "the sheet is waiting for a result")
        let reported = expectation(description: "the sheet reported a result")

        Task { @MainActor in
            waiting.fulfill()
            await box.set(await model.awaitResult())
            reported.fulfill()
        }
        await fulfillment(of: [waiting], timeout: 5)

        await act()

        await fulfillment(of: [reported], timeout: 5)
        return await box.value
    }

    func testCancellingAPaymentInFlightIsIgnored() async {
        let transport = StubTransport(replies: [
            .init(body: Data(#"{"success":true,"transaction_id":"txn_live"}"#.utf8)),
            .init(body: Data(#"{"transaction_id":"txn_live","status":"pending"}"#.utf8))
        ])
        let model = makeModel(transport: transport)
        typeACard(into: model)
        let reported = expectation(description: "the sheet must not report a result")
        reported.isInverted = true

        Task { @MainActor in
            _ = await model.awaitResult()
            reported.fulfill()
        }

        model.pay()
        await transport.hasBeenAsked(for: 2)
        XCTAssertNotNil(
            model.lastTransactionID, "the flow never reported a transaction id"
        )
        model.cancel()

        XCTAssertTrue(model.isLoading, "a payment that may still complete must not be cancelled from the sheet")
        await fulfillment(of: [reported], timeout: 1)
    }

    func testCancellingBeforePayingNamesNothing() async {
        let model = makeModel(transport: StubTransport(status: 500))

        let outcome = await result(of: model) { model.cancel() }

        XCTAssertEqual(outcome, .cancelled(transactionID: nil))
    }

    private actor HangingPresenter: ThreeDSPresenting {
        private var dismissed = false
        private var waiting: CheckedContinuation<ThreeDSOutcome, Never>?

        func present(_ step: ThreeDSStep) async -> ThreeDSOutcome {
            if dismissed { return .failed }
            return await withCheckedContinuation { waiting = $0 }
        }

        func dismiss() async {
            dismissed = true
            waiting?.resume(returning: .failed)
            waiting = nil
        }
    }

    private actor SteppedScheduler: FlowScheduler {
        private var sleepers: [CheckedContinuation<Void, Never>] = []

        func sleep(for duration: Duration) async {
            await withCheckedContinuation { sleepers.append($0) }
        }

        func elapsed() async -> Duration { .zero }

        func step() {
            for sleeper in sleepers { sleeper.resume() }
            sleepers.removeAll()
        }
    }

    func testCancellingAChallengeThatWasApprovedReportsTheSuccess() async {
        let success = Data(#"{"transaction_id":"txn_live","status":"success","amount":2599,"currency":"EUR"}"#.utf8)
        let transport = StubTransport(replies: [
            .init(body: Data(#"{"success":true,"transaction_id":"txn_live"}"#.utf8)),
            .init(body: Data(#"{"transaction_id":"txn_live","status":"threeds_challenge","action":{"url":"about:blank","method":"GET"}}"#.utf8)),
            .init(body: success), .init(body: success), .init(body: success), .init(body: success)
        ])
        let model = makeModel(transport: transport)
        model.threeDSPresenter = HangingPresenter()
        let scheduler = SteppedScheduler()
        model.scheduler = scheduler
        typeACard(into: model)

        model.pay()
        await transport.hasBeenAsked(for: 2)
        let outcome = await result(of: model) { model.cancelFromChallenge() }

        XCTAssertEqual(
            outcome,
            .succeeded(
                transactionID: "txn_live", status: "success",
                amount: Amount(minorUnits: 2599, currencyCode: "EUR"), savedCardToken: nil
            )
        )
        await scheduler.step()
    }

    func testCancellingAfterAnUnansweredPayIsPending() async throws {
        let transport = StubTransport(replies: [.init(failure: URLError(.networkConnectionLost))])
        let model = makeModel(transport: transport)
        typeACard(into: model)

        model.pay()
        await transport.hasBeenAsked(for: 1)
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline, model.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }
        let outcome = await result(of: model) { model.cancel() }

        XCTAssertEqual(outcome, .pending(transactionID: nil, reason: .serverVerify))
    }

    func testCancellingAChallengeWithNoStatusIsPending() async {
        let transport = StubTransport(replies: [
            .init(body: Data(#"{"success":true,"transaction_id":"txn_live"}"#.utf8)),
            .init(body: Data(#"{"transaction_id":"txn_live","status":"threeds_challenge","action":{"url":"about:blank","method":"GET"}}"#.utf8)),
            .init(failure: URLError(.timedOut)), .init(failure: URLError(.timedOut))
        ])
        let model = makeModel(transport: transport)
        model.threeDSPresenter = HangingPresenter()
        let scheduler = SteppedScheduler()
        model.scheduler = scheduler
        typeACard(into: model)

        model.pay()
        await transport.hasBeenAsked(for: 2)
        let outcome = await result(of: model) { model.cancelFromChallenge() }

        XCTAssertEqual(outcome, .pending(transactionID: "txn_live", reason: .serverVerify))
        await scheduler.step()
    }

    @MainActor
    private final class Attempts {
        var all: [FailedPaymentAttempt] = []
    }

    private func cancelADeclinedChallenge(
        ledger: PaymentLedger,
        attempts: Attempts = Attempts()
    ) async -> PaymentResult? {
        let declined = Data(#"{"transaction_id":"txn_live","status":"failed","recovery":"do_not_retry"}"#.utf8)
        let transport = StubTransport(replies: [
            .init(body: Data(#"{"success":true,"transaction_id":"txn_live"}"#.utf8)),
            .init(body: Data(#"{"transaction_id":"txn_live","status":"threeds_challenge","action":{"url":"about:blank","method":"GET"}}"#.utf8)),
            .init(body: declined)
        ])
        let model = makeModel(transport: transport, ledger: ledger)
        model.onFailedAttempt = { attempts.all.append($0) }
        model.threeDSPresenter = HangingPresenter()
        let scheduler = SteppedScheduler()
        model.scheduler = scheduler
        typeACard(into: model)

        model.pay()
        await transport.hasBeenAsked(for: 2)
        let outcome = await result(of: model) { model.cancelFromChallenge() }
        await scheduler.step()
        return outcome
    }

    func testCancellingADeclinedChallengeReportsTheAttemptOnceBeforeTheResult() async {
        let attempts = Attempts()

        _ = await cancelADeclinedChallenge(ledger: PaymentLedger(), attempts: attempts)

        XCTAssertEqual(
            attempts.all,
            [FailedPaymentAttempt(transactionID: "txn_live", recovery: Recovery(apiValue: "do_not_retry"))]
        )
    }

    func testADeclineReadByThePollAndTheCancelIsReportedOnce() async throws {
        let declined = Data(#"{"transaction_id":"txn_live","status":"failed","recovery":"change_method"}"#.utf8)
        let transport = StubTransport(replies: [
            .init(body: Data(#"{"success":true,"transaction_id":"txn_live"}"#.utf8)),
            .init(body: Data(#"{"transaction_id":"txn_live","status":"threeds_challenge","action":{"url":"about:blank","method":"GET"}}"#.utf8)),
            .init(body: declined), .init(body: declined)
        ])
        let model = makeModel(transport: transport)
        let attempts = Attempts()
        model.onFailedAttempt = { attempts.all.append($0) }
        model.threeDSPresenter = HangingPresenter()
        let scheduler = SteppedScheduler()
        model.scheduler = scheduler
        typeACard(into: model)

        model.pay()
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline, model.isLoading {
            await scheduler.step()
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = await result(of: model) { model.cancelFromChallenge() }

        XCTAssertEqual(
            attempts.all,
            [FailedPaymentAttempt(transactionID: "txn_live", recovery: .changeMethod)]
        )
    }

    private final class CapturingPresenter: UIViewController {
        private(set) var host: PaymentHostController?

        override var presentedViewController: UIViewController? { host }

        override func present(
            _ viewControllerToPresent: UIViewController,
            animated flag: Bool,
            completion: (() -> Void)? = nil
        ) {
            host = viewControllerToPresent as? PaymentHostController
            completion?()
        }

        override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
            host = nil
            completion?()
        }
    }

    func testPresentingTheSheetHandsOnTheFailedAttemptClosure() async throws {
        defer { SheetLanguage.reset() }
        PayCrossAPI.configure(environment: .custom(baseURL: URL(string: "https://127.0.0.1:9")!))
        let payload = #"{"sub":"sess_callback","merchant":"m1","customer":"c1","amount":2599,"currency":"EUR","exp":4000000000}"#
        let token = [#"{"alg":"RS256","typ":"JWT"}"#, payload, "not-a-real-signature"]
            .map {
                Data($0.utf8).base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "=", with: "")
            }
            .joined(separator: ".")
        let attempts = Attempts()
        let sheet = PaymentSheet(sessionToken: token)
        sheet.onFailedAttempt = { attempts.all.append($0) }
        let presenter = CapturingPresenter()

        let presenting = Task { @MainActor in await sheet.present(from: presenter) }
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline, presenter.host == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let model = try XCTUnwrap(presenter.host).rootView.model
        let attempt = FailedPaymentAttempt(transactionID: "txn_live", recovery: .retry)
        model.onFailedAttempt?(attempt)
        model.cancel()
        _ = await presenting.value

        XCTAssertEqual(attempts.all, [attempt])
    }

    func testAReopenedSheetWhoseStatusReadFailsIsPendingAtOnce() async {
        defer { SheetLanguage.reset() }
        let ledger = PaymentLedger()
        ledger.update("sess_1") { $0.transactionID = "txn_known" }
        let transport = StubTransport(replies: [
            .init(body: openSession), .init(failure: URLError(.timedOut))
        ])
        let model = makeModel(transport: transport, isPreparing: true, ledger: ledger)

        var loading: Task<Void, Never>?
        let outcome = await result(of: model) { loading = Task { @MainActor in await model.load() } }
        loading?.cancel()

        XCTAssertEqual(outcome, .pending(transactionID: "txn_known", reason: .serverVerify))
    }

    func testCancellingADeclinedChallengeLeavesNothingInDoubt() async {
        let ledger = PaymentLedger()

        let outcome = await cancelADeclinedChallenge(ledger: ledger)

        XCTAssertEqual(
            outcome,
            .failed(transactionID: "txn_live", recovery: Recovery(apiValue: "do_not_retry"))
        )
        XCTAssertEqual(ledger.doubt(for: "sess_1"), PaymentDoubt())
    }

    func testCancellingADeclinedChallengeAfterAnUnansweredPayIsPending() async {
        let ledger = PaymentLedger()
        ledger.update("sess_1") { $0.unansweredKeys = ["earlier"] }

        let outcome = await cancelADeclinedChallenge(ledger: ledger)

        XCTAssertEqual(outcome, .pending(transactionID: nil, reason: .serverVerify))
    }

    func testAKnownTransactionIsResumedWhenTheSessionCannotBeRead() async {
        defer { SheetLanguage.reset() }
        let ledger = PaymentLedger()
        ledger.update("sess_1") { $0.transactionID = "txn_known" }
        let success = Data(#"{"transaction_id":"txn_known","status":"success","amount":2599,"currency":"EUR"}"#.utf8)
        let transport = StubTransport(replies: [
            .init(failure: URLError(.timedOut)), .init(body: success), .init(body: success)
        ])
        let model = makeModel(transport: transport, isPreparing: true, ledger: ledger)

        var loading: Task<Void, Never>?
        let outcome = await result(of: model) { loading = Task { @MainActor in await model.load() } }
        loading?.cancel()

        XCTAssertEqual(
            outcome,
            .succeeded(
                transactionID: "txn_known", status: "success",
                amount: Amount(minorUnits: 2599, currencyCode: "EUR"), savedCardToken: nil
            )
        )
    }

    func testTheSameCardResentAfterAGatewayErrorKeepsItsKeyAndCanFail() async throws {
        let transport = StubTransport(replies: [
            .init(status: 502),
            .init(body: Data(#"{"success":true,"transaction_id":"txn_live"}"#.utf8)),
            .init(body: Data(#"{"transaction_id":"txn_live","status":"failed","recovery":"do_not_retry"}"#.utf8))
        ])
        let model = makeModel(transport: transport)
        typeACard(into: model)

        model.pay()
        await transport.hasBeenAsked(for: 1)
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline, model.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }
        typeACard(into: model)
        let outcome = await result(of: model) { model.pay() }

        let keys = await transport.sent.prefix(2).map { $0.value(forHTTPHeaderField: "Idempotency-Key") }
        XCTAssertEqual(keys.first, keys.last)
        XCTAssertEqual(
            outcome,
            .failed(transactionID: "txn_live", recovery: Recovery(apiValue: "do_not_retry"))
        )
    }

    private let openSession = Data(#"{"session_id":"sess_1","status":"open"}"#.utf8)

    func testAReopenedSheetShowsTheFormOverAWaitingChallenge() async throws {
        defer { SheetLanguage.reset() }
        let ledger = PaymentLedger()
        ledger.update("sess_1") { $0.transactionID = "txn_known" }
        let waiting = Data(#"{"transaction_id":"txn_known","status":"threeds_challenge","action":{"url":"about:blank","method":"GET"}}"#.utf8)
        let transport = StubTransport(replies: [.init(body: openSession), .init(body: waiting)])
        let model = makeModel(transport: transport, isPreparing: true, ledger: ledger)

        let loading = Task { @MainActor in await model.load() }
        await transport.hasBeenAsked(for: 2)
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline, model.isPreparing {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(model.isLoading, "the form must be usable")
        let outcome = await result(of: model) { model.cancel() }
        loading.cancel()

        XCTAssertEqual(outcome, .pending(transactionID: "txn_known", reason: .serverVerify))
    }

    func testAReopenedSheetStillResumesAProcessingTransaction() async {
        defer { SheetLanguage.reset() }
        let ledger = PaymentLedger()
        ledger.update("sess_1") { $0.transactionID = "txn_known" }
        let processing = Data(#"{"transaction_id":"txn_known","status":"processing"}"#.utf8)
        let success = Data(#"{"transaction_id":"txn_known","status":"success","amount":2599,"currency":"EUR"}"#.utf8)
        let transport = StubTransport(replies: [
            .init(body: openSession), .init(body: processing), .init(body: success)
        ])
        let model = makeModel(transport: transport, isPreparing: true, ledger: ledger)

        var loading: Task<Void, Never>?
        let outcome = await result(of: model) { loading = Task { @MainActor in await model.load() } }
        loading?.cancel()

        XCTAssertEqual(
            outcome,
            .succeeded(
                transactionID: "txn_known", status: "success",
                amount: Amount(minorUnits: 2599, currencyCode: "EUR"), savedCardToken: nil
            )
        )
    }

    func testAReopenedSheetThatCanReadNothingIsPendingAtOnce() async {
        defer { SheetLanguage.reset() }
        let ledger = PaymentLedger()
        ledger.update("sess_1") { $0.transactionID = "txn_known" }
        let transport = StubTransport(replies: [
            .init(failure: URLError(.timedOut)), .init(failure: URLError(.timedOut))
        ])
        let model = makeModel(transport: transport, isPreparing: true, ledger: ledger)

        var loading: Task<Void, Never>?
        let outcome = await result(of: model) { loading = Task { @MainActor in await model.load() } }
        loading?.cancel()

        XCTAssertEqual(outcome, .pending(transactionID: "txn_known", reason: .serverVerify))
    }

    func testCancellingWhileACompletedSessionHasNoTransactionIsPending() async {
        defer { SheetLanguage.reset() }
        let completed = Data(#"{"session_id":"sess_1","status":"completed"}"#.utf8)
        let transport = StubTransport(replies: [.init(body: completed), .init(body: completed)])
        let model = makeModel(transport: transport, isPreparing: true)

        let loading = Task { @MainActor in await model.load() }
        await transport.hasBeenAsked(for: 2)
        let outcome = await result(of: model) { model.cancel() }
        loading.cancel()

        XCTAssertEqual(outcome, .pending(transactionID: nil, reason: .serverVerify))
    }
}
#endif
