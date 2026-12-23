import XCTest
@testable import PayCrossCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private actor ScriptedTransport: HTTPTransport {
    struct Reply {
        var status: Int = 200
        var json: String
    }

    private var submitReplies: [Reply]
    private var statusReplies: [Reply]
    private(set) var submitCount = 0
    private(set) var statusCount = 0
    private(set) var idempotencyKeys: [String] = []

    init(submit: [Reply] = [], status: [Reply] = []) {
        self.submitReplies = submit
        self.statusReplies = status
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        let reply: Reply

        if path.contains("submit-card") {
            submitCount += 1
            if let key = request.value(forHTTPHeaderField: "Idempotency-Key") {
                idempotencyKeys.append(key)
            }
            reply = submitReplies.isEmpty ? Reply(json: "{}") : submitReplies.removeFirst()
        } else {
            statusCount += 1
            if statusReplies.count > 1 {
                reply = statusReplies.removeFirst()
            } else {
                reply = statusReplies.first ?? Reply(json: #"{"transaction_id":"t","status":"pending"}"#)
            }
        }

        let response = HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: nil
        )!
        return (Data(reply.json.utf8), response)
    }
}

private actor VirtualScheduler: FlowScheduler {
    private var consumed: Duration = .zero
    private(set) var sleeps: [Duration] = []

    func sleep(for duration: Duration) async throws {
        sleeps.append(duration)
        consumed += duration
    }

    func elapsed() async -> Duration { consumed }
}

private actor SettlingScheduler: FlowScheduler {
    private var consumed: Duration = .zero
    private(set) var sleeps: [Duration] = []

    func sleep(for duration: Duration) async throws {
        sleeps.append(duration)
        consumed += duration
        for _ in 0..<100 { await Task.yield() }
    }

    func elapsed() async -> Duration { consumed }
}

private actor CancellingScheduler: FlowScheduler {
    private var consumed: Duration = .zero
    private var sleeps = 0
    private let cancelsOnSleep: Int
    private var run: Task<FlowOutcome, Never>?

    init(cancelsOnSleep: Int) { self.cancelsOnSleep = cancelsOnSleep }

    func runUntilCancelled(
        _ body: @escaping @Sendable () async -> FlowOutcome
    ) async -> FlowOutcome {
        let task = Task(operation: body)
        run = task
        return await task.value
    }

    func sleep(for duration: Duration) async throws {
        sleeps += 1
        if sleeps == cancelsOnSleep { run?.cancel() }
        try Task.checkCancellation()
        consumed += duration
    }

    func elapsed() async -> Duration { consumed }
}

private actor RecordingPresenter: ThreeDSPresenting {
    private let outcome: ThreeDSOutcome
    private(set) var presented: [ThreeDSStep] = []
    private(set) var dismissals = 0

    init(outcome: ThreeDSOutcome = .completed) {
        self.outcome = outcome
    }

    func present(_ step: ThreeDSStep) async -> ThreeDSOutcome {
        presented.append(step)
        return outcome
    }

    func dismiss() async { dismissals += 1 }
}

private struct NeverResolvingPresenter: ThreeDSPresenting {
    func present(_ step: ThreeDSStep) async -> ThreeDSOutcome {
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
        return .completed
    }

    func dismiss() async {}
}

private actor AttemptRecorder {
    private(set) var attempts: [FailedPaymentAttempt] = []

    func record(_ attempt: FailedPaymentAttempt) { attempts.append(attempt) }
}

final class PaymentFlowRunnerTests: XCTestCase {

    private let baseURL = URL(string: "https://checkout.test-pay-cross.com/api")!

    private func makeRunner(
        transport: any HTTPTransport,
        scheduler: any FlowScheduler,
        presenter: any ThreeDSPresenting,
        messages: FlowMessages = .english,
        ledger: PaymentLedger? = nil,
        onFailedAttempt: @escaping @Sendable (FailedPaymentAttempt) async -> Void = { _ in }
    ) -> PaymentFlowRunner {
        PaymentFlowRunner(
            client: PayCrossAPIClient(baseURL: baseURL, transport: transport, userAgent: "test"),
            presenter: presenter,
            scheduler: scheduler,
            claims: SessionClaims(
                sessionID: "s", merchantID: "m", customerID: "c", brandingID: nil,
                amount: Amount(minorUnits: 1000, currencyCode: "EUR"), expiresAt: nil
            ),
            messages: messages,
            ledger: ledger,
            onFailedAttempt: onFailedAttempt
        )
    }

    // MARK: - Failed attempts

    private func attempts(
        over transport: any HTTPTransport,
        ledger: PaymentLedger? = nil,
        idempotencyKey: String? = nil
    ) async -> (FlowOutcome, [FailedPaymentAttempt]) {
        let recorder = AttemptRecorder()
        let runner = makeRunner(
            transport: transport,
            scheduler: VirtualScheduler(),
            presenter: RecordingPresenter(),
            ledger: ledger,
            onFailedAttempt: { await recorder.record($0) }
        )
        let outcome = await runner.run(sampleRequest, idempotencyKey: idempotencyKey)
        return (outcome, await recorder.attempts)
    }

    private func accepted(recovery: String) -> ScriptedTransport {
        ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [.init(json: #"{"transaction_id":"t1","status":"failed","recovery":"\#(recovery)"}"#)]
        )
    }

    func testARetryableDeclineIsReportedAndTheFormReArms() async {
        let (outcome, reported) = await attempts(over: accepted(recovery: "change_method"))

        XCTAssertEqual(reported, [FailedPaymentAttempt(transactionID: "t1", recovery: .changeMethod)])
        XCTAssertEqual(outcome, .reArmForm(message: FlowMessages.english.paymentFailed))
    }

    func testAFinalDeclineIsReportedBeforeTheRunEnds() async {
        let (outcome, reported) = await attempts(over: accepted(recovery: "do_not_retry"))

        XCTAssertEqual(reported, [FailedPaymentAttempt(transactionID: "t1", recovery: .doNotRetry)])
        XCTAssertEqual(outcome, .finished(.failed(transactionID: "t1", recovery: .doNotRetry)))
    }

    func testARefusedPayIsReportedWithoutAnId() async {
        let refusals: [ScriptedTransport.Reply] = [
            .init(status: 422, json: "{}"),
            .init(status: 401, json: "{}"),
            .init(json: #"{"success":false}"#)
        ]
        for reply in refusals {
            let (_, reported) = await attempts(over: ScriptedTransport(submit: [reply]))

            XCTAssertEqual(reported, [FailedPaymentAttempt(transactionID: nil, recovery: .retry)], "\(reply)")
        }
    }

    func testAPayThatNeverLeftIsReportedOnlyWhenNothingEarlierIsOpen() async {
        let offline = DroppingTransport(code: .notConnectedToInternet)

        let (_, first) = await attempts(over: offline)
        XCTAssertEqual(first, [FailedPaymentAttempt(transactionID: nil, recovery: .retry)])

        let ledger = PaymentLedger()
        ledger.update("s") { $0.unansweredKeys = ["k1"] }
        let (_, resent) = await attempts(over: offline, ledger: ledger, idempotencyKey: "k1")
        XCTAssertEqual(resent, [])

        let (_, retried) = await attempts(over: RetryThenOfflineTransport())
        XCTAssertEqual(retried, [])
    }

    func testARefusalGivenBeforeTheKeyLookupKeepsAnUnansweredPayInDoubt() async {
        for status in [401, 403, 429] {
            let ledger = PaymentLedger()
            _ = await attempts(
                over: DroppingTransport(code: .timedOut), ledger: ledger, idempotencyKey: "k1"
            )

            let (_, reported) = await attempts(
                over: ScriptedTransport(submit: [.init(status: status, json: "{}")]),
                ledger: ledger,
                idempotencyKey: "k1"
            )

            XCTAssertEqual(reported, [], "\(status)")
            XCTAssertEqual(
                ledger.doubt(for: "s").cancelResult(lastTransactionID: nil),
                .pending(transactionID: nil, reason: .serverVerify),
                "\(status)"
            )
        }
    }

    func testAnUnclearPayReportsNothing() async {
        let retry = ScriptedTransport.Reply(json: #"{"success":false,"retry_after":1}"#)
        let unclear: [[ScriptedTransport.Reply]] = [
            [.init(status: 500, json: "{}")],
            [.init(status: 409, json: "{}")],
            [.init(json: "not json")],
            [.init(json: #"{"success":true}"#)],
            Array(repeating: retry, count: 5)
        ]
        for replies in unclear {
            let (_, reported) = await attempts(over: ScriptedTransport(submit: replies))

            XCTAssertEqual(reported, [], "\(replies)")
        }

        let (_, dropped) = await attempts(over: DroppingTransport(code: .timedOut))
        XCTAssertEqual(dropped, [])
    }

    func testAVerifyBeforeRetryStatusReportsNothing() async {
        let (outcome, reported) = await attempts(over: accepted(recovery: "verify_before_retry"))

        XCTAssertEqual(reported, [])
        XCTAssertEqual(outcome, .finished(.pending(transactionID: "t1", reason: .serverVerify)))
    }

    func testADeclineBehindAnUnansweredPayIsStillReported() async {
        let ledger = PaymentLedger()
        ledger.update("s") { $0.unansweredKeys = ["earlier"] }

        let (outcome, reported) = await attempts(over: accepted(recovery: "do_not_retry"), ledger: ledger)

        XCTAssertEqual(outcome, .finished(.pending(transactionID: nil, reason: .serverVerify)))
        XCTAssertEqual(reported, [FailedPaymentAttempt(transactionID: "t1", recovery: .doNotRetry)])
    }

    // MARK: - The sheet's own words

    private var frenchMessages: FlowMessages {
        FlowMessages(
            paymentFailed: "Le paiement a échoué. Veuillez réessayer.",
            networkError: "Erreur réseau. Veuillez réessayer.",
            submissionFailed: "Échec de l'envoi du paiement"
        )
    }

    func testSubmitFailureSpeaksTheLanguageTheSheetResolved() async {
        let replies = Array(
            repeating: ScriptedTransport.Reply(json: #"{"success":false,"retry_after":1}"#),
            count: 10
        )
        let runner = makeRunner(
            transport: ScriptedTransport(submit: replies),
            scheduler: VirtualScheduler(),
            presenter: RecordingPresenter(),
            messages: frenchMessages
        )

        let outcome = await runner.run(sampleRequest)

        XCTAssertEqual(outcome, .reArmForm(message: "Échec de l'envoi du paiement"))
    }

    func testARetryableDeclineSpeaksTheLanguageTheSheetResolved() async {
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [.init(json: #"{"transaction_id":"t1","status":"failed","recovery":"retry"}"#)]
        )
        let runner = makeRunner(
            transport: transport,
            scheduler: VirtualScheduler(),
            presenter: RecordingPresenter(),
            messages: frenchMessages
        )

        let outcome = await runner.run(sampleRequest)

        XCTAssertEqual(outcome, .reArmForm(message: "Le paiement a échoué. Veuillez réessayer."))
    }

    private var sampleRequest: SubmitCardRequest {
        SubmitCardRequest(
            session: "jwt",
            card: .newCard(
                cardholderName: "A PERSON", pan: "4111111111111111",
                expireMonth: "12", expireYear: "2030", cvv: "123"
            ),
            browserInfo: BrowserInfo(
                userAgent: "ua", ipAddress: "192.0.2.1", screenWidth: 390,
                screenHeight: 844, timezoneOffset: 0, language: "en"
            )
        )
    }

    func testHappyPathSubmitsThenPollsToSuccess() async {
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [
                .init(json: #"{"transaction_id":"t1","status":"pending"}"#),
                .init(json: #"{"transaction_id":"t1","status":"success","amount":1000,"currency":"EUR"}"#)
            ]
        )
        let scheduler = VirtualScheduler()
        let runner = makeRunner(transport: transport, scheduler: scheduler, presenter: RecordingPresenter())

        let outcome = await runner.run(sampleRequest)

        XCTAssertEqual(outcome, .finished(.succeeded(
            transactionID: "t1", status: "success",
            amount: Amount(minorUnits: 1000, currencyCode: "EUR"),
            savedCardToken: nil
        )))
        let statusCount = await transport.statusCount
        XCTAssertEqual(statusCount, 2)
    }

    func testRetryAfterLoopReusesOneIdempotencyKey() async {
        let transport = ScriptedTransport(
            submit: [
                .init(json: #"{"success":false,"retry_after":3}"#),
                .init(json: #"{"success":false,"retry_after":2}"#),
                .init(json: #"{"success":true,"transaction_id":"t1"}"#)
            ],
            status: [.init(json: #"{"transaction_id":"t1","status":"success","amount":1,"currency":"EUR"}"#)]
        )
        let scheduler = VirtualScheduler()
        let runner = makeRunner(transport: transport, scheduler: scheduler, presenter: RecordingPresenter())

        _ = await runner.run(sampleRequest)

        let keys = await transport.idempotencyKeys
        XCTAssertEqual(keys.count, 3)
        XCTAssertEqual(Set(keys).count, 1, "a retry must not mint a new idempotency key")

        let sleeps = await scheduler.sleeps
        XCTAssertEqual(sleeps.first, .seconds(3), "must honour the server's retry_after")
    }

    func testCallerSuppliedKeyIsSentOnEveryAttempt() async {
        let transport = ScriptedTransport(
            submit: [
                .init(json: #"{"success":false,"retry_after":3}"#),
                .init(json: #"{"success":true,"transaction_id":"t1"}"#)
            ],
            status: [.init(json: #"{"transaction_id":"t1","status":"success","amount":1,"currency":"EUR"}"#)]
        )
        let scheduler = VirtualScheduler()
        let runner = makeRunner(transport: transport, scheduler: scheduler, presenter: RecordingPresenter())

        _ = await runner.run(sampleRequest, idempotencyKey: "key-kept")

        let keys = await transport.idempotencyKeys
        XCTAssertEqual(keys, ["key-kept", "key-kept"], "every attempt must reuse the key the caller passed")
    }

    func testSubmitGivesUpAfterMaxAttempts() async {
        let replies = Array(
            repeating: ScriptedTransport.Reply(json: #"{"success":false,"retry_after":1}"#),
            count: 10
        )
        let transport = ScriptedTransport(submit: replies)
        let runner = makeRunner(
            transport: transport, scheduler: VirtualScheduler(), presenter: RecordingPresenter()
        )

        let outcome = await runner.run(sampleRequest)

        XCTAssertEqual(outcome, .reArmForm(message: "Payment submission failed"))
        let submitCount = await transport.submitCount
        XCTAssertEqual(submitCount, FlowLimits.maxSubmitAttempts)
    }

    func testSubmitErrorReArmsTheFormWithTheServerMessage() async {
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":false,"error":"Card declined"}"#)]
        )
        let runner = makeRunner(
            transport: transport, scheduler: VirtualScheduler(), presenter: RecordingPresenter()
        )

        let outcome = await runner.run(sampleRequest)

        XCTAssertEqual(outcome, .reArmForm(message: "Card declined"))
        let submitCount = await transport.submitCount
        XCTAssertEqual(submitCount, 1, "a plain rejection is not retried")
    }

    // MARK: - 3DS

    func testChallengeIsPresentedThenPollingContinuesToSuccess() async {
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [
                .init(json: """
                {"transaction_id":"t1","status":"threeds_challenge",
                 "action":{"url":"https://acs/ch","method":"GET"}}
                """),
                .init(json: #"{"transaction_id":"t1","status":"success","amount":1,"currency":"EUR"}"#)
            ]
        )
        let presenter = RecordingPresenter(outcome: .completed)
        let runner = makeRunner(
            transport: transport, scheduler: VirtualScheduler(), presenter: presenter
        )

        let outcome = await runner.run(sampleRequest)

        let presented = await presenter.presented
        XCTAssertEqual(presented.count, 1)
        XCTAssertTrue(presented[0].isChallenge)
        guard case .finished(.succeeded) = outcome else {
            return XCTFail("expected success, got \(outcome)")
        }
    }

    func testRepeatedIdenticalChallengeIsPresentedOnlyOnce() async {
        let challenge = """
        {"transaction_id":"t1","status":"threeds_challenge",
         "action":{"url":"https://acs/ch","method":"POST","data":{"b":"2","a":"1"}}}
        """
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [
                .init(json: challenge),
                .init(json: challenge),
                .init(json: challenge),
                .init(json: #"{"transaction_id":"t1","status":"success","amount":1,"currency":"EUR"}"#)
            ]
        )
        let presenter = RecordingPresenter(outcome: .completed)
        let runner = makeRunner(
            transport: transport, scheduler: VirtualScheduler(), presenter: presenter
        )

        _ = await runner.run(sampleRequest)

        let presented = await presenter.presented
        XCTAssertEqual(presented.count, 1, "the same action must be presented once")
    }

    func testPollingContinuesWhileAChallengeIsOnScreen() async {
        let challenge = """
        {"transaction_id":"t1","status":"threeds_challenge",
         "action":{"url":"https://acs/ch","method":"GET"}}
        """
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [
                .init(json: challenge),
                .init(json: challenge),
                .init(json: #"{"transaction_id":"t1","status":"success","amount":1,"currency":"EUR"}"#)
            ]
        )
        let runner = makeRunner(
            transport: transport,
            scheduler: VirtualScheduler(),
            presenter: NeverResolvingPresenter()
        )

        let outcome = await runner.run(sampleRequest)

        guard case .finished(.succeeded) = outcome else {
            return XCTFail("polling stalled behind the challenge; got \(outcome)")
        }
    }

    func testFailedChallengeIsPolledAtOnce() async {
        let challenge = """
        {"transaction_id":"t1","status":"threeds_challenge",
         "action":{"url":"https://acs/ch","method":"GET"}}
        """
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [
                .init(json: challenge),
                .init(json: #"{"transaction_id":"t1","status":"pending"}"#),
                .init(json: #"{"transaction_id":"t1","status":"success","amount":1,"currency":"EUR"}"#)
            ]
        )
        let scheduler = SettlingScheduler()
        let runner = makeRunner(
            transport: transport,
            scheduler: scheduler,
            presenter: RecordingPresenter(outcome: .failed)
        )

        let outcome = await runner.run(sampleRequest)

        guard case .finished(.succeeded) = outcome else {
            return XCTFail("a failed challenge must not stall polling; got \(outcome)")
        }
        let sleeps = await scheduler.sleeps
        XCTAssertEqual(
            sleeps, [.milliseconds(1000)],
            "a failed challenge must not leave the poll waiting out the deadline"
        )
    }

    // MARK: - Declines

    func testRetryableDeclineReArmsTheFormAndStopsPolling() async {
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [.init(json: #"{"transaction_id":"t1","status":"failed","recovery":"retry"}"#)]
        )
        let scheduler = VirtualScheduler()
        let runner = makeRunner(
            transport: transport, scheduler: scheduler, presenter: RecordingPresenter()
        )

        let outcome = await runner.run(sampleRequest)

        XCTAssertEqual(outcome, .reArmForm(message: "Payment failed. Please try again."))
        let statusCount = await transport.statusCount
        XCTAssertEqual(statusCount, 1)
        let elapsed = await scheduler.elapsed()
        XCTAssertLessThan(elapsed, FlowLimits.pollDeadline)
    }

    func testNonRetryableDeclineFinishes() async {
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [.init(json: #"{"transaction_id":"t1","status":"failed","recovery":"do_not_retry"}"#)]
        )
        let runner = makeRunner(
            transport: transport, scheduler: VirtualScheduler(), presenter: RecordingPresenter()
        )

        let outcome = await runner.run(sampleRequest)
        XCTAssertEqual(outcome, .finished(.failed(transactionID: "t1", recovery: .doNotRetry)))
    }

    func testRetryAfterDoesNotEatThePollBudget() async {
        let transport = ScriptedTransport(
            submit: [
                .init(json: #"{"success":false,"retry_after":120}"#),
                .init(json: #"{"success":false,"retry_after":120}"#),
                .init(json: #"{"success":false,"retry_after":120}"#),
                .init(json: #"{"success":false,"retry_after":120}"#),
                .init(json: #"{"success":true,"transaction_id":"t1"}"#)
            ],
            status: [.init(json: #"{"transaction_id":"t1","status":"pending"}"#)]
        )
        let scheduler = VirtualScheduler()
        let runner = makeRunner(
            transport: transport, scheduler: scheduler, presenter: RecordingPresenter()
        )

        _ = await runner.run(sampleRequest)

        let statusCount = await transport.statusCount
        XCTAssertEqual(statusCount, 248, "the poll loop lost its budget to retry_after")
    }

    func testResumePollsWithoutSubmitting() async {
        let transport = ScriptedTransport(
            status: [.init(json: #"{"transaction_id":"t1","status":"success","amount":1,"currency":"EUR"}"#)]
        )
        let runner = makeRunner(
            transport: transport, scheduler: VirtualScheduler(), presenter: RecordingPresenter()
        )

        let outcome = await runner.resume(transactionID: "t1")

        let submitCount = await transport.submitCount
        XCTAssertEqual(submitCount, 0, "resuming must never create a second transaction")
        guard case .finished(.succeeded) = outcome else {
            return XCTFail("expected success, got \(outcome)")
        }
    }

    // MARK: - Deadline and transients

    func testPollingGivesUpAtTheDeadline() async {
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [.init(json: #"{"transaction_id":"t1","status":"pending"}"#)]
        )
        let scheduler = VirtualScheduler()
        let runner = makeRunner(
            transport: transport, scheduler: scheduler, presenter: RecordingPresenter()
        )

        let outcome = await runner.run(sampleRequest)

        XCTAssertEqual(outcome, .finished(.pending(transactionID: "t1", reason: .pollTimeout)))
        let statusCount = await transport.statusCount
        XCTAssertEqual(statusCount, 248)
    }

    func testTransientStatusErrorsKeepPolling() async {
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [
                .init(status: 404, json: #"{"error":"not found"}"#),
                .init(status: 500, json: #"{"error":"boom"}"#),
                .init(json: #"{"transaction_id":"t1","status":"success","amount":1,"currency":"EUR"}"#)
            ]
        )
        let runner = makeRunner(
            transport: transport, scheduler: VirtualScheduler(), presenter: RecordingPresenter()
        )

        let outcome = await runner.run(sampleRequest)
        guard case .finished(.succeeded) = outcome else {
            return XCTFail("transient errors must not end the payment, got \(outcome)")
        }
    }

    func testResolvedThreeDSStepIsDismissedBeforeTheFlowEnds() async {
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [
                .init(json: """
                {"transaction_id":"t1","status":"threeds_challenge",
                 "action":{"url":"https://acs/ch","method":"GET"}}
                """),
                .init(json: #"{"transaction_id":"t1","status":"pending"}"#)
            ]
        )
        let presenter = RecordingPresenter(outcome: .completed)
        let runner = makeRunner(
            transport: transport, scheduler: VirtualScheduler(), presenter: presenter
        )

        let outcome = await runner.run(sampleRequest)

        XCTAssertEqual(outcome, .finished(.pending(transactionID: "t1", reason: .pollTimeout)))
        for _ in 0..<100 { await Task.yield() }
        let dismissals = await presenter.dismissals
        XCTAssertEqual(dismissals, 1, "an answered 3DS step must be torn down when it resolves")
    }

    func testCancellingDuringRetryAfterIsIgnored() async {
        let transport = ScriptedTransport(
            submit: [
                .init(json: #"{"success":false,"retry_after":30}"#),
                .init(json: #"{"success":true,"transaction_id":"t1"}"#)
            ],
            status: [.init(json: #"{"transaction_id":"t1","status":"success","amount":1,"currency":"EUR"}"#)]
        )
        let scheduler = CancellingScheduler(cancelsOnSleep: 1)
        let runner = makeRunner(
            transport: transport, scheduler: scheduler, presenter: RecordingPresenter()
        )

        let request = sampleRequest
        let outcome = await scheduler.runUntilCancelled { await runner.run(request) }

        guard case .finished(.succeeded) = outcome else {
            return XCTFail("a cancel once the submit was sent must not end the payment; got \(outcome)")
        }
        let submits = await transport.submitCount
        XCTAssertEqual(
            submits, 2,
            "a cancel once the submit was sent must not stop the retry"
        )
    }

    func testCancelDoesNotStopPollingBeforeTheDeadline() async {
        let transport = ScriptedTransport(
            submit: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [.init(json: #"{"transaction_id":"t1","status":"pending"}"#)]
        )
        let presenter = RecordingPresenter()
        let scheduler = CancellingScheduler(cancelsOnSleep: 2)
        let runner = makeRunner(
            transport: transport, scheduler: scheduler, presenter: presenter
        )

        let request = sampleRequest
        let outcome = await scheduler.runUntilCancelled { await runner.run(request) }

        XCTAssertEqual(
            outcome, .finished(.pending(transactionID: "t1", reason: .pollTimeout)),
            "a payment that may still complete must not be reported as cancelled"
        )

        let polls = await transport.statusCount
        XCTAssertEqual(
            polls, 248,
            "a cancel request must not stop polling before the deadline"
        )

        let dismissals = await presenter.dismissals
        XCTAssertEqual(
            dismissals, 1,
            "stopped() must call dismiss() unconditionally - it cannot know whether a step is on screen"
        )
    }

    // MARK: - Doubt

    private func doubt(
        after submit: [ScriptedTransport.Reply],
        status: [ScriptedTransport.Reply] = [],
        ledger: PaymentLedger = PaymentLedger()
    ) async -> PaymentDoubt {
        let runner = makeRunner(
            transport: ScriptedTransport(submit: submit, status: status),
            scheduler: VirtualScheduler(),
            presenter: RecordingPresenter(),
            ledger: ledger
        )
        _ = await runner.run(sampleRequest)
        return ledger.doubt(for: "s")
    }

    func testOnlyProofClearsASentPay() async {
        let retry = ScriptedTransport.Reply(json: #"{"success":false,"retry_after":1}"#)
        let unproven: [[ScriptedTransport.Reply]] = [
            [.init(status: 500, json: "{}")],
            [.init(json: "not json")],
            [.init(json: #"{"success":true}"#)],
            [.init(status: 409, json: "{}")],
            Array(repeating: retry, count: 5)
        ]
        for replies in unproven {
            let result = await doubt(after: replies)
            XCTAssertTrue(result.unansweredPay, "\(replies)")
        }

        let proven: [[ScriptedTransport.Reply]] = [
            [.init(status: 422, json: "{}")],
            [.init(status: 401, json: "{}")],
            [.init(json: #"{"success":false}"#)]
        ]
        for replies in proven {
            let result = await doubt(after: replies)
            XCTAssertFalse(result.unansweredPay, "\(replies)")
        }
    }

    private func doubt(
        over transport: any HTTPTransport,
        ledger: PaymentLedger = PaymentLedger()
    ) async -> PaymentDoubt {
        let runner = PaymentFlowRunner(
            client: PayCrossAPIClient(baseURL: baseURL, transport: transport, userAgent: "test"),
            presenter: RecordingPresenter(),
            scheduler: VirtualScheduler(),
            claims: SessionClaims(
                sessionID: "s", merchantID: "m", customerID: "c", brandingID: nil,
                amount: Amount(minorUnits: 1000, currencyCode: "EUR"), expiresAt: nil
            ),
            ledger: ledger
        )
        _ = await runner.run(sampleRequest)
        return ledger.doubt(for: "s")
    }

    func testATransportFailureLeavesThePayUnanswered() async {
        for code in [URLError.Code.networkConnectionLost, .timedOut] {
            let result = await doubt(over: DroppingTransport(code: code))
            XCTAssertTrue(result.unansweredPay, "\(code)")
        }
    }

    func testAPayThatNeverLeftTheDeviceLeavesNoDoubt() async {
        let codes: [URLError.Code] = [
            .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed
        ]
        for code in codes {
            let result = await doubt(over: DroppingTransport(code: code))
            XCTAssertEqual(result, PaymentDoubt(), "\(code)")
        }
    }

    func testGoingOfflineAfterARetryAfterKeepsTheDoubt() async {
        let result = await doubt(over: RetryThenOfflineTransport())

        XCTAssertTrue(result.unansweredPay)
    }

    func testALateDeclineKeepsANewerTransaction() async {
        let ledger = PaymentLedger()
        let runner = makeRunner(
            transport: SupersededTransport(ledger: ledger),
            scheduler: VirtualScheduler(),
            presenter: RecordingPresenter(),
            ledger: ledger
        )

        _ = await runner.resume(transactionID: "t1")

        XCTAssertEqual(ledger.doubt(for: "s"), PaymentDoubt(transactionID: "t2"))
    }

    func testAFinalDeclineAfterAnUnansweredPayIsPending() async {
        let ledger = PaymentLedger()
        ledger.update("s") { $0.unansweredKeys = ["earlier"] }
        let runner = makeRunner(
            transport: ScriptedTransport(
                submit: [.init(json: #"{"success":true,"transaction_id":"t2"}"#)],
                status: [.init(json: #"{"transaction_id":"t2","status":"failed","recovery":"restart"}"#)]
            ),
            scheduler: VirtualScheduler(),
            presenter: RecordingPresenter(),
            ledger: ledger
        )

        let outcome = await runner.run(sampleRequest)

        XCTAssertEqual(outcome, .finished(.pending(transactionID: nil, reason: .serverVerify)))
    }

    func testOnlyASuccessEndsAnUnansweredPay() async {
        let ledger = PaymentLedger()
        ledger.update("s") { $0.unansweredKeys = ["earlier"] }

        let result = await doubt(
            after: [.init(json: #"{"success":true,"transaction_id":"t2"}"#)],
            status: [.init(json: #"{"transaction_id":"t2","status":"success","amount":1000,"currency":"EUR"}"#)],
            ledger: ledger
        )

        XCTAssertEqual(result, PaymentDoubt(transactionID: "t2"))
    }

    func testARefusalKeepsAnEarlierUnansweredPay() async {
        let ledger = PaymentLedger()
        _ = await doubt(after: [.init(status: 500, json: "{}")], ledger: ledger)

        let refused = await doubt(after: [.init(json: #"{"success":false}"#)], ledger: ledger)
        XCTAssertTrue(refused.unansweredPay)

        let declined = await doubt(
            after: [.init(json: #"{"success":true,"transaction_id":"t1"}"#)],
            status: [.init(json: #"{"transaction_id":"t1","status":"failed","recovery":"change_method"}"#)],
            ledger: ledger
        )
        XCTAssertTrue(declined.unansweredPay)
        XCTAssertNil(declined.transactionID)
    }

    func testAnAcceptedPayKeepsAnEarlierTransactionInDoubt() async {
        let ledger = PaymentLedger()
        ledger.update("s") { $0.transactionID = "t1" }

        let result = await doubt(
            after: [.init(json: #"{"success":true,"transaction_id":"t2"}"#)],
            status: [.init(json: #"{"transaction_id":"t2","status":"failed","recovery":"change_method"}"#)],
            ledger: ledger
        )

        XCTAssertTrue(result.unansweredPay)
        XCTAssertNil(result.transactionID)
    }

    private func resend(
        _ key: String,
        after firstKey: String = "k1",
        submit: ScriptedTransport.Reply,
        status: [ScriptedTransport.Reply] = []
    ) async -> (FlowOutcome, PaymentDoubt) {
        let ledger = PaymentLedger()
        let lost = makeRunner(
            transport: ScriptedTransport(submit: [.init(status: 500, json: "{}")]),
            scheduler: VirtualScheduler(),
            presenter: RecordingPresenter(),
            ledger: ledger
        )
        _ = await lost.run(sampleRequest, idempotencyKey: firstKey)
        let runner = makeRunner(
            transport: ScriptedTransport(submit: [submit], status: status),
            scheduler: VirtualScheduler(),
            presenter: RecordingPresenter(),
            ledger: ledger
        )
        let outcome = await runner.run(sampleRequest, idempotencyKey: key)
        return (outcome, ledger.doubt(for: "s"))
    }

    func testTheSameRequestResentAndDeclinedSettlesThePay() async {
        let accepted = ScriptedTransport.Reply(json: #"{"success":true,"transaction_id":"t1"}"#)
        let final = ScriptedTransport.Reply(json: #"{"transaction_id":"t1","status":"failed","recovery":"do_not_retry"}"#)
        let retryable = ScriptedTransport.Reply(json: #"{"transaction_id":"t1","status":"failed","recovery":"change_method"}"#)

        let (declined, _) = await resend("k1", submit: accepted, status: [final])
        XCTAssertEqual(
            declined,
            .finished(.failed(transactionID: "t1", recovery: Recovery(apiValue: "do_not_retry")))
        )

        let (_, retried) = await resend("k1", submit: accepted, status: [retryable])
        XCTAssertEqual(
            retried.cancelResult(lastTransactionID: "t1"), .cancelled(transactionID: "t1")
        )

        let (_, refused) = await resend("k1", submit: .init(json: #"{"success":false}"#))
        XCTAssertEqual(refused, PaymentDoubt())

        let (other, _) = await resend("k2", submit: accepted, status: [final])
        XCTAssertEqual(other, .finished(.pending(transactionID: nil, reason: .serverVerify)))
    }

    func testAGatewayErrorOrAStillRunningPayKeepsTheKey() async {
        let table: [(Int, String, Bool)] = [
            (502, "{}", false),
            (504, "{}", false),
            (409, #"{"success":false,"retry_after":2}"#, false),
            (409, #"{"success":false,"error":"already used"}"#, true),
            (500, "{}", true)
        ]
        for (status, json, responded) in table {
            let runner = makeRunner(
                transport: ScriptedTransport(submit: [.init(status: status, json: json)]),
                scheduler: VirtualScheduler(),
                presenter: RecordingPresenter()
            )
            _ = await runner.run(sampleRequest)
            let actual = await runner.serverResponded
            XCTAssertEqual(actual, responded, "\(status) \(json)")
        }
    }

    func testTheDoubtFollowsTheTransactionsVerdict() async {
        let accepted = [ScriptedTransport.Reply(json: #"{"success":true,"transaction_id":"t1"}"#)]

        let declined = await doubt(
            after: accepted,
            status: [.init(json: #"{"transaction_id":"t1","status":"failed","recovery":"do_not_retry"}"#)]
        )
        XCTAssertEqual(declined, PaymentDoubt())

        let unverified = await doubt(
            after: accepted,
            status: [.init(json: #"{"transaction_id":"t1","status":"failed","recovery":"verify_before_retry"}"#)]
        )
        XCTAssertEqual(unverified, PaymentDoubt(transactionID: "t1"))

        let ledger = PaymentLedger()
        let runner = makeRunner(
            transport: ScriptedTransport(status: [.init(json: #"{"transaction_id":"t2","status":"processing"}"#)]),
            scheduler: VirtualScheduler(),
            presenter: RecordingPresenter(),
            ledger: ledger
        )
        _ = await runner.resume(transactionID: "t2")
        XCTAssertEqual(ledger.doubt(for: "s"), PaymentDoubt(transactionID: "t2"))
    }
}

private struct DroppingTransport: HTTPTransport {
    let code: URLError.Code

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(code)
    }
}

private actor RetryThenOfflineTransport: HTTPTransport {
    private var sent = false

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if sent { throw URLError(.notConnectedToInternet) }
        sent = true
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
        )!
        return (Data(#"{"success":false,"retry_after":1}"#.utf8), response)
    }
}

// WHY: stands for a reopened sheet recording its own transaction while this poll is in flight.
private struct SupersededTransport: HTTPTransport {
    let ledger: PaymentLedger

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        ledger.update("s") { $0.transactionID = "t2" }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
        )!
        let json = #"{"transaction_id":"t1","status":"failed","recovery":"do_not_retry"}"#
        return (Data(json.utf8), response)
    }
}
