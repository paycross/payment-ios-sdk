#if os(iOS)
import XCTest
import UIKit
@testable import PayCross
@testable import PayCrossCore

@MainActor
private final class RecordingPresenter: UIViewController {

    private(set) var presentCount = 0
    private(set) var dismissCount = 0
    private var presented: UIViewController?
    private var pendingCompletion: (() -> Void)?

    override var presentedViewController: UIViewController? {
        presented
    }

    override func present(
        _ viewControllerToPresent: UIViewController,
        animated flag: Bool,
        completion: (() -> Void)? = nil
    ) {
        presentCount += 1
        presented = viewControllerToPresent
        pendingCompletion = completion
    }

    override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        dismissCount += 1
        presented = nil
        completion?()
    }

    func finishPresentation() {
        let completion = pendingCompletion
        pendingCompletion = nil
        completion?()
    }
}

private struct NoSheetPresented: Error {}

@MainActor
final class PaymentSheetReentryTests: XCTestCase {

    private var results: [PaymentResult] = []

    override func setUp() async throws {
        try await super.setUp()
        PayCrossAPI.configure(environment: .custom(baseURL: URL(string: "https://127.0.0.1:9")!))
    }

    override func tearDown() {
        SheetLanguage.reset()
        super.tearDown()
    }

    private func makeToken(_ payload: [String: Any]) throws -> String {
        let header = Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8)
        let body = try JSONSerialization.data(withJSONObject: payload)
        return [base64URL(header), base64URL(body), "not-a-real-signature"].joined(separator: ".")
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func sessionToken(_ session: String) throws -> String {
        try makeToken([
            "sub": session, "merchant": "merch_1", "customer": "cust_1",
            "amount": 2599, "currency": "EUR", "exp": 4_000_000_000
        ])
    }

    private func awaitPresentedHost(on presenter: RecordingPresenter) async throws -> PaymentHostController {
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline {
            if let host = presenter.presentedViewController as? PaymentHostController {
                return host
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NoSheetPresented()
    }

    private func awaitResults(_ count: Int) async throws {
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline, results.count < count {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testAnExpiredTokenIsPendingWithTheKnownTransaction() async throws {
        let presenter = RecordingPresenter()
        let session = "sess_expired_\(UUID().uuidString)"
        let token = try makeToken([
            "sub": session, "merchant": "merch_1", "customer": "cust_1",
            "amount": 2599, "currency": "EUR", "exp": 1_000_000_000
        ])

        let unknown = await PaymentSheet(sessionToken: token).present(from: presenter)
        PaymentLedger.shared.update(session) { $0.transactionID = "txn_earlier" }
        defer { PaymentLedger.shared.update(session) { $0 = PaymentDoubt() } }
        let known = await PaymentSheet(sessionToken: token).present(from: presenter)

        XCTAssertEqual(unknown, .pending(transactionID: nil, reason: .serverVerify))
        XCTAssertEqual(known, .pending(transactionID: "txn_earlier", reason: .serverVerify))
        XCTAssertEqual(presenter.presentCount, 0)
    }

    func testAReopenedSheetStillKnowsTheUnansweredPay() async throws {
        let presenter = RecordingPresenter()
        let session = "sess_doubt_\(UUID().uuidString)"
        let token = try sessionToken(session)
        PaymentLedger.shared.update(session) { $0.unansweredKeys = ["earlier"] }
        defer { PaymentLedger.shared.update(session) { $0 = PaymentDoubt() } }
        Task { @MainActor in
            let result = await PaymentSheet(sessionToken: token).present(from: presenter)
            self.results.append(result)
        }
        let sheet = try await awaitPresentedHost(on: presenter)
        presenter.finishPresentation()

        sheet.rootView.model.cancel()
        try await awaitResults(1)

        XCTAssertEqual(results, [.pending(transactionID: nil, reason: .serverVerify)])
    }

    func testASecondSheetForAnOpenSessionIsRefused() async throws {
        let presenter = RecordingPresenter()
        let token = try sessionToken("sess_reentry")
        Task { @MainActor in
            let result = await PaymentSheet(sessionToken: token).present(from: presenter)
            self.results.append(result)
        }
        let sheet = try await awaitPresentedHost(on: presenter)
        presenter.finishPresentation()

        let second = await PaymentSheet(sessionToken: token).present(from: presenter)

        XCTAssertEqual(second, .failed(transactionID: nil, recovery: .contactSupport))
        XCTAssertEqual(presenter.presentCount, 1)
        XCTAssertTrue(presenter.presentedViewController === sheet)

        sheet.rootView.model.cancel()
        try await awaitResults(1)
        XCTAssertEqual(results, [.cancelled(transactionID: nil)])
    }

    func testCancelDuringPresentationDismissesOnceThePresentationFinishes() async throws {
        let presenter = RecordingPresenter()
        let token = try sessionToken("sess_cancel_early")
        Task { @MainActor in
            let result = await PaymentSheet(sessionToken: token).present(from: presenter)
            self.results.append(result)
        }
        let sheet = try await awaitPresentedHost(on: presenter)

        sheet.rootView.model.cancel()
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(presenter.dismissCount, 0)

        presenter.finishPresentation()
        try await awaitResults(1)
        XCTAssertEqual(results, [.cancelled(transactionID: nil)])
        XCTAssertEqual(presenter.dismissCount, 1)
        XCTAssertNil(presenter.presentedViewController)
    }

    func testASessionCanBePresentedAgainAfterItsSheetCloses() async throws {
        let presenter = RecordingPresenter()
        let token = try sessionToken("sess_reopen")
        Task { @MainActor in
            let result = await PaymentSheet(sessionToken: token).present(from: presenter)
            self.results.append(result)
        }
        let firstSheet = try await awaitPresentedHost(on: presenter)
        presenter.finishPresentation()
        firstSheet.rootView.model.cancel()
        try await awaitResults(1)
        XCTAssertEqual(results, [.cancelled(transactionID: nil)])
        XCTAssertNil(presenter.presentedViewController)

        Task { @MainActor in
            let result = await PaymentSheet(sessionToken: token).present(from: presenter)
            self.results.append(result)
        }
        let secondSheet = try await awaitPresentedHost(on: presenter)
        presenter.finishPresentation()
        secondSheet.rootView.model.cancel()
        try await awaitResults(2)
        XCTAssertEqual(results, [.cancelled(transactionID: nil), .cancelled(transactionID: nil)])
    }
}
#endif
