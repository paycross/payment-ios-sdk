import Foundation

package enum SessionResolution: Sendable, Equatable {
    case showForm(SessionData?)
    case resume(transactionID: String)
    case awaitTransaction
    case finish(PaymentResult)
}

/// Decides whether a fetched session shows a form, resumes a transaction, or finishes. A completed session never shows a form again.
package enum SessionResolver {

    package static func resolve(
        _ response: SessionResponse?,
        claims: SessionClaims,
        localTransactionID: String? = nil
    ) -> SessionResolution {
        let latestID = response?.latestTransactionID.nonEmpty
        // WHY: a finished session's own transaction decides it; a remembered id may be an older attempt.
        let finishedID = latestID ?? localTransactionID

        switch response?.status {
        case SessionLifecycle.expired:
            return .finish(.failed(transactionID: finishedID, recovery: .restart))

        case SessionLifecycle.completed:
            // WHY: a completed session without a transaction id is not a success yet; the id can still arrive.
            guard let finishedID else { return .awaitTransaction }
            return .resume(transactionID: finishedID)

        default:
            if let resumeID = localTransactionID ?? latestID { return .resume(transactionID: resumeID) }
            return .showForm(response?.data)
        }
    }
}

private extension Optional where Wrapped == String {
    /// Returns nil for an empty string.
    var nonEmpty: String? {
        guard let self, !self.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return self
    }
}
