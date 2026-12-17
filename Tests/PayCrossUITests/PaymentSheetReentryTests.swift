#if os(iOS)
import XCTest
import SwiftUI
import UIKit
@testable import PayCross
@testable import PayCrossCore

@MainActor
final class PaymentSheetReentryTests: XCTestCase {

    private let host = ViewHost()

    private var root: UIViewController?

    override func setUp() async throws {
        try await super.setUp()
        UIView.setAnimationsEnabled(false)
        PayCrossAPI.configure(environment: .custom(baseURL: URL(string: "https://127.0.0.1:9")!))
    }

    override func tearDown() {
        root?.dismiss(animated: false, completion: nil)
        root = nil
        host.release()
        UIView.setAnimationsEnabled(true)
        SheetLanguage.reset()
        super.tearDown()
    }

    private func makeRoot() throws -> UIViewController {
        let root = try XCTUnwrap(host(Color.clear).rootViewController)
        self.root = root
        return root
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

    private func awaitPresentedHost(on root: UIViewController) async throws -> PaymentHostController {
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline {
            if let host = root.presentedViewController as? PaymentHostController {
                return host
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(
            root.presentedViewController as? PaymentHostController,
            "no PaymentHostController was presented within 5 seconds"
        )
    }

    private func awaitPresentationEnded(_ sheet: PaymentHostController) async throws {
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline, sheet.isBeingPresented {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func awaitDismissed(_ root: UIViewController) async throws {
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline, root.presentedViewController != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(root.presentedViewController)
    }

    func testASecondSheetForAnOpenSessionIsRefused() async throws {
        let root = try makeRoot()
        let token = try sessionToken("sess_reentry")
        let first = Task { @MainActor in await PaymentSheet(sessionToken: token).present(from: root) }
        let host = try await awaitPresentedHost(on: root)

        let second = await PaymentSheet(sessionToken: token).present(from: root)

        XCTAssertEqual(second, .failed(transactionID: nil, recovery: .contactSupport))
        XCTAssertTrue(root.presentedViewController === host)

        try await awaitPresentationEnded(host)
        XCTAssertFalse(host.isBeingPresented)

        host.rootView.model.cancel()
        let outcome = await first.value
        XCTAssertEqual(outcome, .cancelled(transactionID: nil))
    }

    func testASessionCanBePresentedAgainAfterItsSheetCloses() async throws {
        let root = try makeRoot()
        let token = try sessionToken("sess_reopen")
        let firstResolved = expectation(description: "first sheet resolved")
        let firstTask = Task<PaymentResult, Never> { @MainActor in
            let result = await PaymentSheet(sessionToken: token).present(from: root)
            firstResolved.fulfill()
            return result
        }
        let firstHost = try await awaitPresentedHost(on: root)
        firstHost.rootView.model.cancel()
        let outcome = await XCTWaiter.fulfillment(of: [firstResolved], timeout: 5)
        guard outcome == .completed else {
            XCTFail("present did not return within 5 seconds of cancelling the sheet")
            return
        }
        let first = await firstTask.value
        XCTAssertEqual(first, .cancelled(transactionID: nil))
        try await awaitDismissed(root)

        let secondTask = Task { @MainActor in await PaymentSheet(sessionToken: token).present(from: root) }
        let secondHost = try await awaitPresentedHost(on: root)
        secondHost.rootView.model.cancel()
        let second = await secondTask.value
        XCTAssertEqual(second, .cancelled(transactionID: nil))
    }
}
#endif
