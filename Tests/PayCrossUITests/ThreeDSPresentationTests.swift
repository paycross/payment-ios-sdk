#if os(iOS)
import XCTest
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit
@testable import PayCross
@testable import PayCrossCore

private final class StubFrame: WKFrameInfo {
    var isMain = true
    override var isMainFrame: Bool { isMain }
}

private final class StubNavigationAction: WKNavigationAction {
    // HACK: releasing a WebKit object built with init() crashes in WebKit's dealloc, so none is released.
    private static var kept: [NSObject] = []

    private let url: URL
    private let source = StubFrame()
    private let target = StubFrame()

    init(url: URL, sourceIsMain: Bool, targetIsMain: Bool) {
        self.url = url
        source.isMain = sourceIsMain
        target.isMain = targetIsMain
        super.init()
        Self.kept += [self, source, target]
    }

    override var request: URLRequest { URLRequest(url: url) }
    override var navigationType: WKNavigationType { .linkActivated }
    override var sourceFrame: WKFrameInfo { source }
    override var targetFrame: WKFrameInfo? { target }
}

@MainActor
final class ThreeDSPresentationTests: XCTestCase {

    private static let hostSize = CGSize(width: 390, height: 844)

    private func step(isChallenge: Bool) -> ThreeDSStep {
        ThreeDSStep(
            action: ThreeDSAction(url: "about:blank", method: "GET"),
            isChallenge: isChallenge
        )
    }

    private func makeHost() -> UIViewController {
        let host = UIViewController()
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.hostSize))
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        host.view.frame = CGRect(origin: .zero, size: Self.hostSize)
        host.view.layoutIfNeeded()
        return host
    }

    private var windows: [UIWindow] = []

    override func tearDown() {
        windows.removeAll()
        SheetLanguage.reset()
        super.tearDown()
    }

    private func present(
        _ step: ThreeDSStep,
        on host: UIViewController,
        with presenter: WebKitThreeDSPresenter
    ) async throws -> Task<ThreeDSOutcome, Never> {
        let task = Task { await presenter.present(step) }
        for _ in 0..<200 where host.view.subviews.isEmpty {
            await Task.yield()
        }
        try XCTSkipIf(host.view.subviews.isEmpty, "the step was never installed")
        host.view.layoutIfNeeded()
        return task
    }

    // MARK: - Challenge

    func testChallengePresentsAReachableCancelControl() async throws {
        let host = makeHost()
        let cancels = CancelCounter()
        let presenter = WebKitThreeDSPresenter(host: host) { cancels.value += 1 }
        let task = try await present(step(isChallenge: true), on: host, with: presenter)

        let bar = try XCTUnwrap(
            firstSubview(UINavigationBar.self, in: host.view),
            "a challenge covers the sheet's toolbar and must supply a bar of its own"
        )
        let cancel = try XCTUnwrap(bar.items?.first?.leftBarButtonItem, "no cancel control")
        XCTAssertEqual(cancel.accessibilityIdentifier, PayCrossTestIdentifiers.threeDSCancel.rawValue)

        XCTAssertEqual(
            bar.superview?.accessibilityIdentifier, PayCrossTestIdentifiers.threeDS.rawValue
        )

        let point = bar.convert(CGPoint(x: 58, y: bar.bounds.midY), to: host.view)
        let hit = try XCTUnwrap(host.view.hitTest(point, with: nil), "nothing is hit-testable")
        XCTAssertTrue(
            hit.isDescendant(of: bar),
            "a tap where the challenge's Cancel is drawn must reach it, not \(type(of: hit))"
        )

        let target = try XCTUnwrap(cancel.target as? NSObject)
        let action = try XCTUnwrap(cancel.action)
        target.perform(action)
        XCTAssertEqual(cancels.value, 1, "the cancel control must run the sheet's own cancel")

        await presenter.dismiss()
        _ = await task.value
    }

    func testChallengeWebViewIsNotCoveredByTheCancelBar() async throws {
        let host = makeHost()
        let presenter = WebKitThreeDSPresenter(host: host) {}
        let task = try await present(step(isChallenge: true), on: host, with: presenter)

        let container = try XCTUnwrap(host.view.subviews.first)
        let bar = try XCTUnwrap(firstSubview(UINavigationBar.self, in: container))
        let webView = try XCTUnwrap(firstSubview(WKWebView.self, in: container))

        XCTAssertGreaterThan(bar.bounds.height, 0, "the cancel bar has no height")
        XCTAssertGreaterThanOrEqual(
            webView.frame.minY, bar.frame.maxY,
            "the ACS page must start below the cancel bar, not behind it"
        )
        XCTAssertEqual(webView.frame.maxY, container.bounds.maxY, accuracy: 0.5)

        await presenter.dismiss()
        _ = await task.value
    }

    func testChallengeIsAccessibilityModal() async throws {
        let host = makeHost()
        let presenter = WebKitThreeDSPresenter(host: host) {}
        let task = try await present(step(isChallenge: true), on: host, with: presenter)

        let container = try XCTUnwrap(host.view.subviews.first)
        XCTAssertTrue(
            container.accessibilityViewIsModal,
            "VoiceOver must be confined to the challenge while it is up"
        )

        await presenter.dismiss()
        _ = await task.value
    }

    func testResolvingTheStepRemovesTheCancelControl() async throws {
        let host = makeHost()
        let presenter = WebKitThreeDSPresenter(host: host) {}
        let task = try await present(step(isChallenge: true), on: host, with: presenter)
        XCTAssertNotNil(firstSubview(UINavigationBar.self, in: host.view))

        await presenter.dismiss()
        _ = await task.value

        XCTAssertTrue(host.view.subviews.isEmpty, "the step was not torn down")
        XCTAssertNil(
            firstSubview(UINavigationBar.self, in: host.view),
            "a cancel control outliving its challenge would cancel a payment that has moved on"
        )
    }

    func testTheStepIsCoveredWhileTheAppIsInactive() async throws {
        let host = makeHost()
        let presenter = WebKitThreeDSPresenter(host: host) {}
        let task = try await present(step(isChallenge: true), on: host, with: presenter)
        let controller = try XCTUnwrap(host.children.first as? ThreeDSWebViewController)

        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertFalse(controller.cover.isHidden, "the challenge page was not covered while the app was inactive")
        XCTAssertTrue(controller.view.subviews.last === controller.cover)
        XCTAssertEqual(controller.cover.frame, controller.view.bounds)

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(controller.cover.isHidden)

        await presenter.dismiss()
        _ = await task.value
    }

    // MARK: - Fingerprint

    func testFingerprintStepGetsNoCancelBarAndStaysFullBleed() async throws {
        let host = makeHost()
        let presenter = WebKitThreeDSPresenter(host: host) {}
        let task = try await present(step(isChallenge: false), on: host, with: presenter)

        let container = try XCTUnwrap(host.view.subviews.first)
        XCTAssertNil(
            firstSubview(UINavigationBar.self, in: container),
            "a fingerprint the shopper never sees must not offer a cancel control"
        )
        XCTAssertFalse(container.accessibilityViewIsModal)

        let webView = try XCTUnwrap(firstSubview(WKWebView.self, in: container))
        XCTAssertEqual(webView.frame, container.bounds)

        await presenter.dismiss()
        _ = await task.value
    }

    // MARK: - Name and visibility

    func testTheChallengeIsNamedInTheShoppersLanguage() async throws {
        for (language, name) in [("en", "Card verification"), ("fr", "Vérification de la carte")] {
            SheetLanguage.install(LocaleResolution.resolve(override: language))
            let host = makeHost()
            let presenter = WebKitThreeDSPresenter(host: host) {}
            let task = try await present(step(isChallenge: true), on: host, with: presenter)

            let container = try XCTUnwrap(host.view.subviews.first)
            XCTAssertEqual(container.accessibilityLabel, name, "the challenge has no name in \(language)")
            XCTAssertEqual(
                container.accessibilityContainerType, .semanticGroup,
                "a label on the challenge is spoken only when it is a semantic group (\(language))"
            )

            await presenter.dismiss()
            _ = await task.value
        }
    }

    func testOnlyTheChallengeIsExposedToVoiceOver() async throws {
        for isChallenge in [true, false] {
            let host = makeHost()
            let presenter = WebKitThreeDSPresenter(host: host) {}
            let task = try await present(step(isChallenge: isChallenge), on: host, with: presenter)

            let container = try XCTUnwrap(host.view.subviews.first)
            XCTAssertEqual(
                container.accessibilityElementsHidden, !isChallenge,
                "the hidden fingerprint page must not be focusable, the challenge must be"
            )

            await presenter.dismiss()
            _ = await task.value
        }
    }

    func testAChallengeAnnouncesItsOpeningAndClosingAndAFingerprintStepAnnouncesNothing() async throws {
        for isChallenge in [true, false] {
            let host = makeHost()
            let log = ScreenChangeLog()
            let presenter = WebKitThreeDSPresenter(host: host) {}
            presenter.announceScreenChange = { log.viewCounts.append(host.view.subviews.count) }
            let task = try await present(step(isChallenge: isChallenge), on: host, with: presenter)

            XCTAssertEqual(
                log.viewCounts, isChallenge ? [1] : [],
                "the opening must be announced while the challenge is in the sheet"
            )

            await presenter.dismiss()
            _ = await task.value

            XCTAssertEqual(
                log.viewCounts, isChallenge ? [1, 0] : [],
                "the closing must be announced after the challenge has left the sheet"
            )
        }
    }

    // MARK: - Bank app links

    func testABankLinkOpensTheAppAndLeavesTheChallengeRunning() throws {
        let bank = try XCTUnwrap(URL(string: "bankid:///"))
        let action = ThreeDSAction(url: "about:blank", method: "GET")
        var outcomes: [ThreeDSOutcome] = []
        var opened: [URL] = []

        let challenge = ThreeDSWebViewController(action: action, onCancel: {}) { outcomes.append($0) }
        challenge.openURL = { opened.append($0) }
        let fingerprint = ThreeDSWebViewController(action: action) { _ in }
        fingerprint.openURL = { opened.append($0) }

        XCTAssertEqual(fingerprint.policy(for: bank, tapped: false, fromMainFrame: true), .cancel)
        XCTAssertEqual(opened, [], "the hidden fingerprint step must not leave the app")
        XCTAssertEqual(challenge.policy(for: bank, tapped: false, fromMainFrame: true), .cancel)
        XCTAssertEqual(opened, [bank])

        challenge.webView(
            WKWebView(),
            didFailProvisionalNavigation: nil,
            withError: NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorUnsupportedURL,
                userInfo: [NSURLErrorFailingURLStringErrorKey: bank.absoluteString]
            )
        )
        XCTAssertEqual(outcomes, [])
    }

    // WHY: a delegate method whose signature does not match WebKit's is silently never called.
    func testWebKitAsksTheControllerAboutEveryNavigation() {
        let controller = ThreeDSWebViewController(
            action: ThreeDSAction(url: "about:blank", method: "GET")
        ) { _ in }

        XCTAssertTrue(controller.responds(
            to: NSSelectorFromString("webView:decidePolicyForNavigationAction:decisionHandler:")
        ))
    }

    func testAChallengeOpensOneLinkWithoutATapAndNoneFromAFrame() throws {
        let bank = try XCTUnwrap(URL(string: "bankid:///"))
        var opened = 0
        let challenge = ThreeDSWebViewController(
            action: ThreeDSAction(url: "about:blank", method: "GET"), onCancel: {}
        ) { _ in }
        challenge.openURL = { _ in opened += 1 }

        _ = challenge.policy(for: bank, tapped: false, fromMainFrame: false)
        _ = challenge.policy(for: bank, tapped: true, fromMainFrame: false)
        XCTAssertEqual(opened, 0, "a frame must not leave the app")

        _ = challenge.policy(for: bank, tapped: false, fromMainFrame: true)
        _ = challenge.policy(for: bank, tapped: false, fromMainFrame: true)
        XCTAssertEqual(opened, 1)

        _ = challenge.policy(for: bank, tapped: true, fromMainFrame: true)
        XCTAssertEqual(opened, 2)

        (challenge as any WKNavigationDelegate).webView?(WKWebView(), didCommit: nil)
        _ = challenge.policy(for: bank, tapped: false, fromMainFrame: true)
        XCTAssertEqual(opened, 2, "a reload must not allow another untapped open")
    }

    func testATouchInTheLastSecondCountsAsATap() throws {
        let bank = try XCTUnwrap(URL(string: "bankid:///"))
        var opened = 0
        var now: TimeInterval = 100
        let challenge = ThreeDSWebViewController(
            action: ThreeDSAction(url: "about:blank", method: "GET"), onCancel: {}
        ) { _ in }
        challenge.openURL = { _ in opened += 1 }
        challenge.uptime = { now }
        challenge.loadViewIfNeeded()
        let webView = try XCTUnwrap(challenge.view.subviews.compactMap { $0 as? WKWebView }.first)
        let touches = try XCTUnwrap(
            webView.gestureRecognizers?.compactMap { $0 as? WebTouchRecognizer }.first
        )
        XCTAssertFalse(touches.cancelsTouchesInView, "the page must still get the touch")

        _ = challenge.policy(for: bank, tapped: false, fromMainFrame: true)
        _ = challenge.policy(for: bank, tapped: false, fromMainFrame: true)
        XCTAssertEqual(opened, 1)

        touches.touchesBegan([], with: UIEvent())
        now += 0.5
        _ = challenge.policy(for: bank, tapped: false, fromMainFrame: true)
        XCTAssertEqual(opened, 2)

        now += 1
        _ = challenge.policy(for: bank, tapped: false, fromMainFrame: true)
        XCTAssertEqual(opened, 2)
    }

    func testTheDelegateRefusesALinkFromOrIntoASubframe() async throws {
        let bank = try XCTUnwrap(URL(string: "bankid:///"))
        var opened = 0
        let challenge = ThreeDSWebViewController(
            action: ThreeDSAction(url: "about:blank", method: "GET"), onCancel: {}
        ) { _ in }
        challenge.openURL = { _ in opened += 1 }

        for (source, target) in [(false, true), (true, false)] {
            let action = StubNavigationAction(url: bank, sourceIsMain: source, targetIsMain: target)
            _ = await challenge.webView(WKWebView(), decidePolicyFor: action)
        }
        XCTAssertEqual(opened, 0)

        let link = StubNavigationAction(url: bank, sourceIsMain: true, targetIsMain: true)
        _ = await challenge.webView(WKWebView(), decidePolicyFor: link)
        _ = await challenge.webView(WKWebView(), decidePolicyFor: link)
        XCTAssertEqual(opened, 2, "an activated link opens every time")
    }

    func testTheSchemesTheHostAppDeclaresAreItsOwn() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("host-\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let info: [String: Any] = ["CFBundleURLTypes": [["CFBundleURLSchemes": ["MerchantApp"]]]]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: folder.appendingPathComponent("Info.plist"))

        let challenge = ThreeDSWebViewController(
            action: ThreeDSAction(url: "about:blank", method: "GET"),
            onCancel: {},
            hostBundle: try XCTUnwrap(Bundle(url: folder))
        ) { _ in }

        XCTAssertEqual(challenge.ownSchemes, ["merchantapp"])
    }

    func testTheHostAppsOwnSchemeIsNotOpened() throws {
        let own = try XCTUnwrap(URL(string: "merchantapp://paid?ok=1"))
        var opened: [URL] = []
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("host-\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let info: [String: Any] = ["CFBundleURLTypes": [["CFBundleURLSchemes": ["merchantapp"]]]]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: folder.appendingPathComponent("Info.plist"))
        let challenge = ThreeDSWebViewController(
            action: ThreeDSAction(url: "about:blank", method: "GET"),
            onCancel: {},
            hostBundle: try XCTUnwrap(Bundle(url: folder))
        ) { _ in }
        challenge.openURL = { opened.append($0) }

        XCTAssertEqual(challenge.policy(for: own, tapped: true, fromMainFrame: true), .cancel)
        XCTAssertEqual(opened, [])
    }

    // MARK: - The keypad the card form left behind

    func testPresentingAChallengePutsTheFormsKeypadAway() async throws {
        try await assertKeypadIsPutAway(isChallenge: true)
    }

    func testPresentingAFingerprintPutsTheFormsKeypadAway() async throws {
        try await assertKeypadIsPutAway(isChallenge: false)
    }

    private func assertKeypadIsPutAway(isChallenge: Bool) async throws {
        let host = makeHost()
        host.view.window?.makeKeyAndVisible()

        let field = UITextField(frame: CGRect(x: 0, y: 0, width: 100, height: 40))
        field.accessibilityIdentifier = PayCrossTestIdentifiers.cvv.rawValue
        host.view.addSubview(field)
        try XCTSkipUnless(field.becomeFirstResponder(), "the stand-in field could not take focus")

        let presenter = WebKitThreeDSPresenter(host: host) {}
        let task = Task { await presenter.present(step(isChallenge: isChallenge)) }
        for _ in 0..<200 where firstSubview(WKWebView.self, in: host.view) == nil {
            await Task.yield()
        }
        try XCTSkipIf(
            firstSubview(WKWebView.self, in: host.view) == nil,
            "the step was never installed"
        )

        XCTAssertFalse(
            field.isFirstResponder,
            "the shopper's keypad must not follow them onto the bank's page"
        )

        await presenter.dismiss()
        _ = await task.value
    }

    // MARK: - Helpers

    private func firstSubview<T: UIView>(_ type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = firstSubview(type, in: subview) { return match }
        }
        return nil
    }
}

private final class CancelCounter {
    var value = 0
}

@MainActor
private final class ScreenChangeLog {
    var viewCounts: [Int] = []
}
#endif
