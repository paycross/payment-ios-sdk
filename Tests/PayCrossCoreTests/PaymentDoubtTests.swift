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
            let doubt = PaymentDoubt(unansweredPay: unanswered, transactionID: id)
            XCTAssertEqual(doubt.cancelResult(lastTransactionID: lastID), cancel, "\(doubt)")
            XCTAssertEqual(doubt.expiryResult, expiry, "\(doubt)")
        }
    }
}
