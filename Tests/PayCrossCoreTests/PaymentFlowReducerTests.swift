import XCTest
@testable import PayCrossCore

final class PaymentFlowReducerTests: XCTestCase {

    private func claims(
        amount: Int64 = 1000,
        currency: String = "EUR",
        expiresAt: Int64? = nil
    ) -> SessionClaims {
        SessionClaims(
            sessionID: "sess_1",
            merchantID: "merch_1",
            customerID: "cust_1",
            brandingID: nil,
            amount: Amount(minorUnits: amount, currencyCode: currency),
            expiresAt: expiresAt
        )
    }

    private let noon = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - Success

    func testSuccessFinishesWithTransactionDetails() {
        var state = PaymentFlowState(claims: claims())
        let effects = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "txn_1", status: "success", amount: 2500, currency: "USD")
            )
        )

        XCTAssertEqual(
            state.result,
            .succeeded(
                transactionID: "txn_1",
                status: "success",
                amount: Amount(minorUnits: 2500, currencyCode: "USD"),
                savedCardToken: nil
            )
        )
        XCTAssertTrue(effects.contains(.stopPolling))
        XCTAssertFalse(state.isPolling)
    }

    func testAuthorizedIsAlsoTerminalSuccess() {
        var state = PaymentFlowState(claims: claims())
        _ = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(StatusResponse(transactionID: "txn_1", status: "authorized"))
        )
        guard case .succeeded(_, let status, _, _) = state.result else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(status, "authorized")
    }

    func testAmountAndCurrencyFallBackIndependently() {
        var state = PaymentFlowState(claims: claims(amount: 1000, currency: "EUR"))
        _ = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "t", status: "success", amount: 4200, currency: nil)
            )
        )
        XCTAssertEqual(state.result, .succeeded(
            transactionID: "t",
            status: "success",
            amount: Amount(minorUnits: 4200, currencyCode: "EUR"),
            savedCardToken: nil
        ))
    }

    func testMissingAmountAndNoClaimsDefaultsToZeroAndEmptyCurrency() {
        var state = PaymentFlowState(claims: nil)
        _ = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(StatusResponse(transactionID: "t", status: "success"))
        )
        XCTAssertEqual(state.result, .succeeded(
            transactionID: "t",
            status: "success",
            amount: Amount(minorUnits: 0, currencyCode: ""),
            savedCardToken: nil
        ))
    }

    func testATerminalStatusCarriesTheSavedCardTokenThrough() {
        var state = PaymentFlowState(claims: claims())
        _ = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(
                    transactionID: "txn_1", status: "success",
                    amount: 2500, currency: "USD", savedToken: "tok_abc"
                )
            )
        )

        XCTAssertEqual(state.result, .succeeded(
            transactionID: "txn_1",
            status: "success",
            amount: Amount(minorUnits: 2500, currencyCode: "USD"),
            savedCardToken: "tok_abc"
        ))
    }

    func testASuccessWithNoSavedTokenReportsNil() {
        var state = PaymentFlowState(claims: claims())
        _ = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(StatusResponse(transactionID: "txn_1", status: "authorized"))
        )

        guard case .succeeded(_, _, _, let token) = state.result else {
            return XCTFail("expected success")
        }
        XCTAssertNil(token)
    }

    // MARK: - Failure

    func testRetryableDeclineStopsPollingWithoutFinishing() {
        var state = PaymentFlowState(claims: claims())
        state.transactionID = "txn_1"
        state.handledThreeDSKeys.insert("stale")

        let effects = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "txn_1", status: "failed", recovery: "retry")
            )
        )

        XCTAssertTrue(effects.contains(.stopPolling), "a dead transaction must not keep being polled")
        XCTAssertNil(state.result, "a retryable decline re-arms the form, it does not end the sheet")
        XCTAssertNil(state.transactionID)
        XCTAssertTrue(state.handledThreeDSKeys.isEmpty, "re-arming clears handled 3DS actions")
        XCTAssertEqual(state.inlineError, "Payment failed. Please try again.")
    }

    func testTheReArmBannerUsesTheMessagesItWasGiven() {
        var state = PaymentFlowState()
        _ = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "txn_1", status: "failed", recovery: "retry")
            ),
            messages: FlowMessages(paymentFailed: "Le paiement a échoué. Veuillez réessayer.")
        )
        XCTAssertEqual(state.inlineError, "Le paiement a échoué. Veuillez réessayer.")
    }

    func testRetryableDeclineOnAnExpiredSessionIsTerminal() {
        var state = PaymentFlowState(
            claims: claims(expiresAt: Int64(noon.timeIntervalSince1970) - 1)
        )
        state.transactionID = "txn_1"

        let effects = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "txn_1", status: "failed", recovery: "retry")
            ),
            now: noon
        )

        XCTAssertEqual(state.result, .failed(transactionID: nil, recovery: .restart))
        XCTAssertTrue(effects.contains(.finish(.failed(transactionID: nil, recovery: .restart))))
        XCTAssertNil(state.inlineError, "a dead session must not offer the form again")
    }

    func testRetryableDeclineStillReArmsWhileTheSessionIsOpen() {
        var state = PaymentFlowState(
            claims: claims(expiresAt: Int64(noon.timeIntervalSince1970) + 60)
        )

        _ = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "txn_1", status: "failed", recovery: "retry")
            ),
            now: noon
        )

        XCTAssertNil(state.result)
        XCTAssertEqual(state.inlineError, "Payment failed. Please try again.")
    }

    func testRetryableDeclineReArmsWhenTheSessionHasNoExpiry() {
        var state = PaymentFlowState(claims: claims(expiresAt: nil))

        _ = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "txn_1", status: "failed", recovery: "retry")
            ),
            now: noon
        )

        XCTAssertNil(state.result)
        XCTAssertEqual(state.inlineError, "Payment failed. Please try again.")
    }

    func testNonRetryableDeclineFinishes() {
        var state = PaymentFlowState(claims: claims())
        _ = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "txn_1", status: "failed", recovery: "do_not_retry")
            )
        )
        XCTAssertEqual(state.result, .failed(transactionID: "txn_1", recovery: .doNotRetry))
    }

    func testServerVerifyBeforeRetryIsPendingRatherThanADecline() {
        var state = PaymentFlowState(claims: claims())
        let effects = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(
                    transactionID: "txn_1", status: "failed", recovery: "verify_before_retry"
                )
            )
        )

        let expected = PaymentResult.pending(transactionID: "txn_1", reason: .serverVerify)
        XCTAssertEqual(state.result, expected)
        XCTAssertTrue(effects.contains(.stopPolling))
        XCTAssertTrue(
            effects.contains(.dismiss3DS),
            "a challenge answered just before this must not stay up over a finished payment"
        )
        XCTAssertTrue(effects.contains(.finish(expected)))
        XCTAssertNil(state.inlineError, "an unobserved outcome must not re-arm the form")
    }

    func testUnknownRecoveryFailsClosedAndFinishes() {
        var state = PaymentFlowState(claims: claims())
        _ = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "txn_1", status: "failed", recovery: "brand_new_value")
            )
        )
        XCTAssertEqual(
            state.result,
            .failed(transactionID: "txn_1", recovery: .unrecognized("brand_new_value"))
        )
    }

    // MARK: - 3DS

    func testFingerprintAndChallengeArePresented() {
        var state = PaymentFlowState(claims: claims())
        let action = ThreeDSAction(url: "https://acs.example/fp", method: "POST", data: ["a": "1"])

        let effects = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "t", status: "threeds_fingerprint", action: action)
            )
        )
        XCTAssertEqual(effects, [.present3DS(ThreeDSStep(action: action, isChallenge: false))])

        let challenge = ThreeDSAction(url: "https://acs.example/ch", method: "GET", data: nil)
        let challengeEffects = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "t", status: "threeds_challenge", action: challenge)
            )
        )
        XCTAssertEqual(challengeEffects, [.present3DS(ThreeDSStep(action: challenge, isChallenge: true))])
    }

    func testSameActionIsNotPresentedTwice() {
        var state = PaymentFlowState(claims: claims())
        let action = ThreeDSAction(url: "https://acs.example/ch", method: "POST", data: ["x": "1"])
        let status = StatusResponse(transactionID: "t", status: "threeds_challenge", action: action)

        let first = PaymentFlowReducer.reduce(state: &state, event: .statusReceived(status))
        let second = PaymentFlowReducer.reduce(state: &state, event: .statusReceived(status))

        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(second.isEmpty, "polling re-delivers the same action; it must not re-present")
    }

    func testDedupeKeyIsStableRegardlessOfDictionaryOrder() {
        let a = ThreeDSAction(url: "u", method: "POST", data: ["z": "1", "a": "2", "m": "3"])
        let b = ThreeDSAction(url: "u", method: "POST", data: ["a": "2", "m": "3", "z": "1"])

        XCTAssertEqual(
            PaymentFlowReducer.dedupeKey(status: "threeds_challenge", action: a),
            PaymentFlowReducer.dedupeKey(status: "threeds_challenge", action: b)
        )
    }

    func testDedupeKeyDistinguishesDifferentActions() {
        let a = ThreeDSAction(url: "u1", method: "POST", data: ["a": "1"])
        let b = ThreeDSAction(url: "u2", method: "POST", data: ["a": "1"])
        XCTAssertNotEqual(
            PaymentFlowReducer.dedupeKey(status: "threeds_challenge", action: a),
            PaymentFlowReducer.dedupeKey(status: "threeds_challenge", action: b)
        )
    }

    func testStatusWithoutActionIsIgnored() {
        var state = PaymentFlowState(claims: claims())
        let effects = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "t", status: "threeds_challenge", action: nil)
            )
        )
        XCTAssertTrue(effects.isEmpty)
        XCTAssertNil(state.pendingThreeDS)
    }

    func testThreeDSCompletionClearsThePendingStepButKeepsTheDedupeKey() {
        var state = PaymentFlowState(claims: claims())
        let action = ThreeDSAction(url: "u", method: "GET", data: nil)
        _ = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(
                StatusResponse(transactionID: "t", status: "threeds_challenge", action: action)
            )
        )
        let effects = PaymentFlowReducer.reduce(state: &state, event: .threeDSCompleted)

        XCTAssertNil(state.pendingThreeDS)
        XCTAssertEqual(state.handledThreeDSKeys.count, 1, "polling must not re-show the completed step")
        XCTAssertEqual(effects, [.dismiss3DS])
    }

    // MARK: - Unknown statuses and deadline

    func testUnknownStatusKeepsPolling() {
        var state = PaymentFlowState(claims: claims())
        let effects = PaymentFlowReducer.reduce(
            state: &state,
            event: .statusReceived(StatusResponse(transactionID: "t", status: "pending"))
        )
        XCTAssertTrue(effects.isEmpty)
        XCTAssertNil(state.result)
    }

    func testDeadlineReportsPendingRatherThanAFailure() {
        var state = PaymentFlowState(claims: claims())
        state.transactionID = "txn_1"
        let effects = PaymentFlowReducer.reduce(state: &state, event: .pollDeadlineReached)

        let expected = PaymentResult.pending(transactionID: "txn_1", reason: .pollTimeout)
        XCTAssertEqual(state.result, expected)
        XCTAssertTrue(effects.contains(.stopPolling))
        XCTAssertTrue(effects.contains(.finish(expected)))
    }

    func testLimitsMatchTheKotlin() {
        XCTAssertEqual(FlowLimits.maxSubmitAttempts, 5)
        XCTAssertEqual(FlowLimits.fastPollInterval, .milliseconds(1000))
        XCTAssertEqual(FlowLimits.fastPollWindow, .seconds(15))
        XCTAssertEqual(FlowLimits.pollInterval, .milliseconds(2000))
        XCTAssertEqual(FlowLimits.pollDeadline, .seconds(480))
    }

    func testResultAfterChallengeCancel() {
        func check(
            _ status: String,
            recovery: String? = nil,
            action: ThreeDSAction? = nil,
            expired: Bool = false,
            expected: PaymentResult,
            line: UInt = #line
        ) {
            let response = StatusResponse(
                transactionID: "txn_1",
                status: status,
                amount: 2500,
                currency: "USD",
                action: action,
                recovery: recovery
            )
            let result = PaymentFlowReducer.resultAfterChallengeCancel(
                response,
                claims: claims(expiresAt: expired ? 1 : nil)
            )
            XCTAssertEqual(result, expected, "\(status) \(recovery ?? "no recovery")", line: line)
        }

        let usd = Amount(minorUnits: 2500, currencyCode: "USD")
        check("success", expected: .succeeded(transactionID: "txn_1", status: "success", amount: usd, savedCardToken: nil))
        check("authorized", expected: .succeeded(transactionID: "txn_1", status: "authorized", amount: usd, savedCardToken: nil))
        check("failed", recovery: "retry", expected: .failed(transactionID: "txn_1", recovery: .retry))
        check("failed", expected: .failed(transactionID: "txn_1", recovery: .retry))
        check("failed", recovery: "do_not_retry", expected: .failed(transactionID: "txn_1", recovery: .doNotRetry))
        check("failed", recovery: "verify_before_retry", expected: .pending(transactionID: "txn_1", reason: .serverVerify))
        check("failed", recovery: "retry", expired: true, expected: .failed(transactionID: nil, recovery: .restart))
        check(
            "threeds_challenge",
            action: ThreeDSAction(url: "about:blank", method: "GET"),
            expected: .cancelled(transactionID: "txn_1")
        )
        check("processing", expected: .pending(transactionID: "txn_1", reason: .serverVerify))
    }

    func testFailedAttemptIsReadFromTheStatus() {
        let table: [(String, String?, FailedPaymentAttempt?)] = [
            ("failed", nil, FailedPaymentAttempt(transactionID: "txn_1", recovery: .retry)),
            ("failed", "do_not_retry", FailedPaymentAttempt(transactionID: "txn_1", recovery: .doNotRetry)),
            ("failed", "verify_before_retry", nil),
            ("success", nil, nil),
            ("threeds_challenge", nil, nil)
        ]
        for (status, recovery, expected) in table {
            let response = StatusResponse(transactionID: "txn_1", status: status, recovery: recovery)
            XCTAssertEqual(
                PaymentFlowReducer.failedAttempt(in: response), expected,
                "\(status) \(recovery ?? "no recovery")"
            )
        }
    }
}
