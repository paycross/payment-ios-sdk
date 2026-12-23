import Foundation

package struct PaymentDoubt: Sendable, Equatable {
    package var unansweredPay: Bool
    package var transactionID: String?

    package init(unansweredPay: Bool = false, transactionID: String? = nil) {
        self.unansweredPay = unansweredPay
        self.transactionID = transactionID
    }

    package var mayHavePaid: Bool { unansweredPay || transactionID != nil }

    package func cancelResult(lastTransactionID: String?) -> PaymentResult {
        mayHavePaid ? pending : .cancelled(transactionID: lastTransactionID)
    }

    package var expiryResult: PaymentResult {
        mayHavePaid ? pending : SessionLifetime.expired
    }

    // WHY: a later decline or cancel says nothing about a Pay that was never answered.
    package func verdict(on result: PaymentResult) -> PaymentResult {
        switch result {
        case .failed, .cancelled:
            return unansweredPay ? pending : result
        case .succeeded, .pending:
            return result
        }
    }

    private var pending: PaymentResult {
        .pending(transactionID: transactionID, reason: .serverVerify)
    }
}

// WHY: in process memory only, so a sheet reopened for the same session still sees the doubt.
package final class PaymentLedger: @unchecked Sendable {
    package static let shared = PaymentLedger()

    private let lock = NSLock()
    private var doubts: [String: PaymentDoubt] = [:]

    package init() {}

    package func doubt(for sessionID: String) -> PaymentDoubt {
        lock.lock()
        defer { lock.unlock() }
        return doubts[sessionID] ?? PaymentDoubt()
    }

    package func update(_ sessionID: String, _ change: (inout PaymentDoubt) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        change(&doubts[sessionID, default: PaymentDoubt()])
    }
}
