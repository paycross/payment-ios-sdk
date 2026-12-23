import XCTest
@testable import PayCrossCore

final class PaymentDoubtTests: XCTestCase {

    func testCancelAndExpiryFollowTheDoubt() {
        let restart = SessionLifetime.expired
        let table: [(Bool, String?, String?, PaymentResult, PaymentResult)] = [
            (false, nil, nil, .cancelled(transactionID: nil), restart),
            (false, nil, "old", .cancelled(transactionID: "old"), restart),
            (true, nil, "old",
             .pending(transactionID: nil, reason: .serverVerify),
             .pending(transactionID: nil, reason: .serverVerify)),
            (false, "t1", nil,
             .pending(transactionID: "t1", reason: .serverVerify),
             .pending(transactionID: "t1", reason: .serverVerify))
        ]

        for (unanswered, id, lastID, cancel, expiry) in table {
            let doubt = PaymentDoubt(unansweredKeys: unanswered ? ["k1"] : [], transactionID: id)
            XCTAssertEqual(doubt.cancelResult(lastTransactionID: lastID), cancel, "\(doubt)")
            XCTAssertEqual(doubt.expiryResult, expiry, "\(doubt)")
        }
    }

    func testAnUnansweredPayOutlivesALaterDeclineOrCancel() {
        let unanswered = PaymentDoubt(unansweredKeys: ["k1"])
        let pending = PaymentResult.pending(transactionID: nil, reason: .serverVerify)
        let success = PaymentResult.succeeded(
            transactionID: "t2", status: "success",
            amount: Amount(minorUnits: 100, currencyCode: "EUR"), savedCardToken: nil
        )
        let declined = PaymentResult.failed(transactionID: "t2", recovery: .restart)

        XCTAssertEqual(unanswered.verdict(on: declined), pending)
        XCTAssertEqual(unanswered.verdict(on: .cancelled(transactionID: "t2")), pending)
        XCTAssertEqual(unanswered.verdict(on: success), success)
        XCTAssertEqual(PaymentDoubt(transactionID: "t2").verdict(on: declined), declined)
    }
}
