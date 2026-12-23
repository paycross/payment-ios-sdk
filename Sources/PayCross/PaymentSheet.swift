#if os(iOS)
import SwiftUI
import UIKit
import WebKit
import PayCrossCore

/// Presents the PayCross payment flow.
///
/// ```swift
/// PayCrossAPI.configure(environment: .sandbox)
/// let sheet = PaymentSheet(sessionToken: token)
/// switch await sheet.present(from: viewController) {
/// case .succeeded(let id, _, let amount, let savedCardToken): …
/// case .failed(_, let recovery) where recovery.isRetryable: …
/// case .failed: …
/// case .pending(let transactionID, _): // Reconcile before charging again.
/// case .cancelled(let transactionID): …
/// }
/// ```
///
/// Nothing throws: a decline is returned as `.failed`, not as a Swift `Error`.
@MainActor
public final class PaymentSheet {
    private static var openSessions: Set<String> = []
    private let sessionToken: String

    /// Called on the main actor for each payment attempt that fails while the sheet is open. It is not the outcome of the payment: the PaymentResult and your server's webhook decide. Do not fulfil or cancel an order, create a new session, or present anything from it. Set it before present(from:). Attempts are not delivered later if the app is killed. A reopened sheet can report the last failed attempt again, so deduplicate by transaction id.
    public var onFailedAttempt: (@MainActor (FailedPaymentAttempt) -> Void)?

    /// Creates a sheet for a session token from your server. The session decides
    /// the saved cards, field groups and whether saving is offered.
    public init(sessionToken: String) {
        self.sessionToken = sessionToken
    }

    /// Presents the sheet and resolves when the payment reaches a terminal state
    /// or the shopper dismisses it.
    /// A sheet reopened for the same session while the bank is still waiting shows the form, not the old challenge.
    /// While a sheet for the same session is open, a second call returns `.failed(transactionID: nil, recovery: .contactSupport)` at once and presents nothing.
    public func present(from presenter: UIViewController) async -> PaymentResult {
        guard let configuration = PayCrossAPI.configuration, configuration.environment.isUsable else {
            assertionFailure("PayCrossAPI.configure(environment:) must be called first")
            return .failed(transactionID: nil, recovery: .contactSupport)
        }

        let claims: SessionClaims
        do {
            claims = try SessionTokenDecoder.decode(sessionToken)
        } catch {
            return .failed(transactionID: nil, recovery: .restart)
        }

        if claims.isExpired() {
            // WHY: an earlier run may have paid, and nothing tells the SDK that it did not.
            return .pending(
                transactionID: PaymentLedger.shared.doubt(for: claims.sessionID).transactionID,
                reason: .serverVerify
            )
        }

        guard Self.openSessions.insert(claims.sessionID).inserted else {
            return .failed(transactionID: nil, recovery: .contactSupport)
        }
        defer { Self.openSessions.remove(claims.sessionID) }

        SheetLanguage.install(LocaleResolution.resolve(
            override: configuration.locale,
            device: DeviceLanguages.preferred()
        ))

        let model = PaymentSheetModel(
            sessionToken: sessionToken,
            claims: claims,
            configuration: configuration,
            ledger: PaymentLedger.shared
        )
        model.onFailedAttempt = onFailedAttempt

        let host = PaymentHostController(model: model)
        host.isModalInPresentation = true
        host.presenter = presenter
        model.threeDSPresenter = WebKitThreeDSPresenter(
            host: host,
            surfaceColor: model.appearance.uiColor(\.surface)
        ) { [weak model] in
            model?.cancelFromChallenge()
        }
        presenter.present(host, animated: true) { host.presentationDidEnd() }

        let result = await model.awaitResult()
        await host.dismissSelf()
        SheetLanguage.reset()
        return result
    }
}

@MainActor
final class PaymentHostController: UIHostingController<PaymentSheetView> {
    init(model: PaymentSheetModel) {
        super.init(rootView: PaymentSheetView(model: model))
        overrideUserInterfaceStyle = model.appearance.userInterfaceStyle
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    weak var presenter: UIViewController?

    private var presentationEnded = false

    private var dismissWhenPresented: (() -> Void)?

    func presentationDidEnd() {
        presentationEnded = true
        dismissWhenPresented?()
        dismissWhenPresented = nil
    }

    func dismissSelf() async {
        await withCheckedContinuation { continuation in
            let target: UIViewController
            if let presentingViewController {
                target = presentingViewController
            } else if let presenter, presenter.presentedViewController === self {
                target = presenter
            } else {
                return continuation.resume()
            }
            let dismissNow = { target.dismiss(animated: true) { continuation.resume() } }
            // Dismissing before the present call's completion can leave the dismiss completion uncalled, so the dismissal waits for presentationDidEnd().
            guard presentationEnded else {
                dismissWhenPresented = dismissNow
                return
            }
            dismissNow()
        }
    }
}

@MainActor
final class PaymentSheetModel: ObservableObject {
    @Published var form: CardFormState
    @Published private(set) var isLoading = false
    @Published private(set) var isPreparing = true
    @Published private(set) var sessionData: SessionData?
    @Published private(set) var appearance: AppearanceStyle
    private var warnedAppearance: ResolvedAppearance?
    @Published private(set) var formattingLocale: Locale = SheetLanguage.locale
    @Published private(set) var languageTag: String = SheetLanguage.tag
    @Published var fieldValues: [String: [String: String]] = [:] {
        didSet {
            let groups = Set(fieldValues.keys).union(oldValue.keys)
            let changed = groups.filter { fieldValues[$0] != oldValue[$0] }
            fieldErrors.removeAll { changed.contains($0.groupKey) }
        }
    }
    @Published var optedInGroups: Set<String> = [] {
        didSet {
            guard optedInGroups != oldValue else { return }
            let active = Set(activeFieldGroups.map(\.key))
            fieldErrors.removeAll { !active.contains($0.groupKey) }
        }
    }
    @Published private(set) var fieldErrors: [FieldGroupError] = []
    @Published private(set) var cardAttempted = false
    @Published var isConfirmingCancel = false
    @Published var cardPendingRemoval: SavedCard?
    @Published private(set) var isConcealed = false

    let claims: SessionClaims

    var allowsCardRemoval: Bool {
        sessionData?.allowsSavedCardRemoval ?? false
    }

    var allowsSavingCard: Bool {
        sessionData?.allowsSavingCard ?? false
    }

    var fieldGroups: [FieldGroup] {
        sessionData?.fieldGroups ?? []
    }

    var activeFieldGroups: [FieldGroup] {
        FieldGroupLogic.activeGroups(fieldGroups, optedIn: optedInGroups)
    }

    // sessionData stays nil when load() fails, and the button needs the session's currency and amount.
    var showsApplePayButton: Bool {
        guard sessionData != nil else { return false }

        return WalletGate.offersApplePay(
            data: sessionData,
            merchantIdentifier: applePayMerchantIdentifier,
            deviceCanPay: deviceCanPay()
        )
    }

    // Trimmed here, where the string becomes payload, so the gate and the request agree.
    private var applePayMerchantIdentifier: String? {
        guard let configured = configuration.applePayMerchantIdentifier else { return nil }
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private let sessionToken: String
    private let configuration: Configuration
    private var continuation: CheckedContinuation<PaymentResult, Never>?
    private var paymentTask: Task<Void, Never>?
    private var sessionDeadlineTask: Task<Void, Never>?
    private(set) var removalTask: Task<Void, Never>?
    private(set) var lastTransactionID: String?
    private var keyedAttempt: (key: String, card: CardData, fieldValues: [String: [String: String]])?
    private var unansweredWalletKey: String?
    private var isLeavingChallenge = false
    var onFailedAttempt: (@MainActor (FailedPaymentAttempt) -> Void)?
    private var reportedTransactionIDs: Set<String> = []
    private var hasFinished = false
    var threeDSPresenter: (any ThreeDSPresenting)?
    var scheduler: any FlowScheduler = ContinuousScheduler()
    private let walletAuthorizer: (any WalletAuthorizing)?

    private let transport: any HTTPTransport
    private let ledger: PaymentLedger

    private let deviceCanPay: @Sendable () -> Bool

    init(
        sessionToken: String,
        claims: SessionClaims,
        configuration: Configuration,
        walletAuthorizer: (any WalletAuthorizing)? = PassKitWalletAuthorizer(),
        deviceCanPay: @escaping @Sendable () -> Bool = {
            PassKitWalletAuthorizer.canMakePayments(networks: ApplePayNetwork.allCases)
        },
        sessionData: SessionData? = nil,
        isPreparing: Bool = true,
        transport: any HTTPTransport = URLSessionTransport(),
        ledger: PaymentLedger
    ) {
        self.ledger = ledger
        self.sessionToken = sessionToken
        self.claims = claims
        self.configuration = configuration
        self.walletAuthorizer = walletAuthorizer
        self.deviceCanPay = deviceCanPay
        self.sessionData = sessionData
        self.isPreparing = isPreparing
        self.transport = transport
        self.appearance = AppearanceStyle(
            resolved: AppearanceResolver.resolve(
                appearance: configuration.appearance,
                serverBrandColor: sessionData?.branding?.brandColor
            )
        )

        var initial = CardFormState(source: .newCard)
        if let prefill = configuration.effectiveTestCardPrefill {
            CardFormReducer.reduce(state: &initial, event: .nameChanged(prefill.cardholderName))
            CardFormReducer.reduce(state: &initial, event: .panChanged(prefill.pan))
            CardFormReducer.reduce(
                state: &initial,
                event: .expiryChanged(prefill.expireMonth + String(prefill.expireYear.suffix(2)))
            )
            CardFormReducer.reduce(state: &initial, event: .cvvChanged(prefill.cvv))
            initial.saveCard = prefill.saveCard
        }
        self.form = initial

        warnAboutContrast()
    }

    var amount: Amount { claims.amount }

    private func makeClient() -> PayCrossAPIClient {
        PayCrossAPIClient(
            baseURL: configuration.environment.baseURL,
            transport: transport,
            userAgentProvider: {
                ClientIdentity.current(platform: PayCrossAPI.platform, version: PayCrossAPI.version)
            }
        )
    }

    func load() async {
        // The form must not wait on WebKit; the user agent is read at submit.
        DeviceInfo.startReadingUserAgent()

        var response = try? await makeClient()
            .session(id: claims.sessionID, sessionToken: sessionToken)

        // Ahead of the switch on purpose: the `.resume` branch builds a runner,
        // and a runner is handed its sentences at construction.
        installLanguage(session: response?.data?.locale)

        let clock = ContinuousClock()
        let started = clock.now
        // WHY: without the known id a failed session read would show a payable form over a live payment.
        let known = ledger.doubt(for: claims.sessionID).transactionID
        func resolution() -> SessionResolution {
            SessionResolver.resolve(response, claims: claims, localTransactionID: known)
        }
        if case .awaitTransaction = resolution() {
            ledger.update(claims.sessionID) { $0.unansweredKeys.insert(PaymentDoubt.unkeyed) }
        }
        while case .awaitTransaction = resolution(),
              clock.now - started < FlowLimits.pollDeadline {
            do { try await clock.sleep(for: FlowLimits.pollInterval) } catch { return }
            if let fresh = try? await makeClient()
                .session(id: claims.sessionID, sessionToken: sessionToken) {
                response = fresh
            }
        }

        switch resolution() {
        case .finish(let result):
            isPreparing = false
            finish(result)

        case .resume(let transactionID):
            let isFinished = response?.status == SessionLifecycle.completed
                || response?.status == SessionLifecycle.expired
            if transactionID == known, !isFinished {
                let status = try? await makeClient().status(transactionID: transactionID)
                let isWaiting = status?.status.hasPrefix("threeds_") == true
                // WHY: resuming would reopen the challenge the shopper left, and no other card could be used.
                if isWaiting, response != nil {
                    showForm(response?.data)
                    return
                }
                // WHY: polling would hold the shopper for minutes with Cancel disabled, unless the payment is this sheet's own. Without the session there is no form to show over a waiting challenge.
                if isWaiting || (status == nil && (response == nil || lastTransactionID == nil)) {
                    isPreparing = false
                    finish(.pending(transactionID: transactionID, reason: .serverVerify))
                    return
                }
            }

            // A transaction already exists. Poll it rather than creating another.
            isPreparing = false
            isLoading = true
            let outcome = await makeRunner().resume(transactionID: transactionID)
            switch outcome {
            case .finished(let result):
                finish(result)
            case .reArmForm(let message):
                applySessionData(response?.data)
                reArm(with: message)
            }

        case .awaitTransaction:
            isPreparing = false
            finish(.pending(transactionID: nil, reason: .pollTimeout))

        case .showForm(let data):
            showForm(data)
        }
    }

    private func showForm(_ data: SessionData?) {
        applySessionData(data)
        isPreparing = false
        startSessionDeadline()
    }

    private func installLanguage(session sessionLocale: String?) {
        SheetLanguage.install(LocaleResolution.resolve(
            override: configuration.locale,
            session: sessionLocale,
            device: DeviceLanguages.preferred()
        ))
        formattingLocale = SheetLanguage.locale
        languageTag = SheetLanguage.tag
    }

    var flowMessages: FlowMessages {
        FlowMessages(
            paymentFailed: L("paycross_error_payment_failed", "Payment failed. Please try again."),
            networkError: L("paycross_error_network", "Network error. Please try again."),
            submissionFailed: L("paycross_error_submission_failed", "Payment submission failed"),
            fieldRequired: L("paycross_field_required", "%@ is required"),
            fieldInvalid: L("paycross_field_invalid", "%@ is invalid"),
            fieldTooLong: L(
                "paycross_field_max_length", "%@ must be %@ characters or fewer"
            )
        )
    }

    private func applySessionData(_ data: SessionData?) {
        guard let data else { return }
        sessionData = data
        appearance = AppearanceStyle(
            resolved: AppearanceResolver.resolve(
                appearance: configuration.appearance,
                serverBrandColor: data.branding?.brandColor
            )
        )
        warnAboutContrast()
        fieldValues = FieldGroupLogic.initialValues(data.fieldGroups ?? [])
        // A session re-read must not carry over a group the shopper opted into.
        optedInGroups = []
        form.savedCards = data.unexpiredSavedCards(now: Date())

        // A preselected saved card still needs its CVV before it can be charged.
        if data.preselectsSavedCard, let first = form.savedCards.first {
            CardFormReducer.reduce(state: &form, event: .sourceSelected(.saved(first)))
        }
    }

    private func warnAboutContrast() {
        #if DEBUG
        guard warnedAppearance != appearance.resolved else { return }
        warnedAppearance = appearance.resolved
        for warning in AppearanceResolver.contrastWarnings(for: appearance.resolved) {
            print("PayCrossAppearance: \(warning)")
        }
        #endif
    }

    func requestRemoval(of card: SavedCard) {
        cardPendingRemoval = card
    }

    func cancelRemoval() {
        cardPendingRemoval = nil
    }

    func confirmRemoval() {
        guard let card = cardPendingRemoval else { return }
        cardPendingRemoval = nil
        removeSavedCard(card)
    }

    func removeSavedCard(_ card: SavedCard) {
        // A card is not removed while a payment that may charge it is running.
        guard !isLoading else { return }

        removalTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.makeClient().deleteSavedCard(
                    uuid: card.id, sessionToken: self.sessionToken
                )
                self.drop(card)
            } catch PayCrossError.notFound {
                // notFound means the card is already gone, so the row is dropped without an error.
                self.drop(card)
            } catch PayCrossError.sessionExpired {
                // A retry cannot succeed on an expired session.
                self.show(L(
                    "paycross_session_expired",
                    "This payment session has expired. Start again."
                ))
            } catch {
                self.show(L(
                    "paycross_remove_card_failed",
                    "Could not remove the card. Try again."
                ))
            }
        }
    }

    private func drop(_ card: SavedCard) {
        CardFormReducer.reduce(state: &form, event: .savedCardRemoved(uuid: card.id))
    }

    private func show(_ message: String) {
        // Not a reducer event, which would clear the CVV the shopper still needs.
        form.inlineError = message
    }

    func awaitResult() async -> PaymentResult {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func cancel() {
        guard !isLoading else { return }
        paymentTask?.cancel()
        paymentTask = nil
        finish(ledger.doubt(for: claims.sessionID).cancelResult(lastTransactionID: lastTransactionID))
    }

    // WHY: a challenge that never returns must not trap the shopper, so this skips the in-flight guard.
    func cancelFromChallenge() {
        guard let transactionID = lastTransactionID, !isLeavingChallenge else { return }
        isLeavingChallenge = true
        Task { [self] in
            await threeDSPresenter?.dismiss()
            let status = try? await makeClient().status(transactionID: transactionID)
            let result = status.map { PaymentFlowReducer.resultAfterChallengeCancel($0, claims: claims) }
                ?? .pending(transactionID: transactionID, reason: .serverVerify)
            switch result {
            case .failed:
                ledger.update(claims.sessionID) {
                    if $0.transactionID == transactionID { $0.transactionID = nil }
                }
            case .succeeded:
                ledger.update(claims.sessionID) { $0.unansweredKeys = [] }
            case .pending, .cancelled:
                break
            }
            if let attempt = status.flatMap({ PaymentFlowReducer.failedAttempt(in: $0) }) {
                report(attempt)
            }
            finish(ledger.doubt(for: claims.sessionID).verdict(on: result))
        }
    }

    func setConcealed(_ concealed: Bool) { isConcealed = concealed }

    func pay() {
        cardAttempted = true
        guard let card = form.cardData(), !isLoading else { return }

        // Validated here, not in the form reducer, because visibility depends on sibling values.
        fieldErrors = FieldGroupLogic.validate(
            groups: activeFieldGroups, values: fieldValues,
            messages: flowMessages, language: languageTag
        )
        guard fieldErrors.isEmpty else { return }

        isLoading = true
        sessionDeadlineTask?.cancel()
        // The CVV is cleared from form state on hand-off (Req 3.3.1).
        CardFormReducer.reduce(state: &form, event: .paySubmitted)

        paymentTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.runFlow(with: card)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .finished(let result):
                self.finish(result)
            case .reArmForm(let message):
                self.reArm(with: message)
            }
        }
    }

    func payWithApplePay() {
        // A wallet payment has no card data, so pay()'s guard cannot be used.
        guard !isLoading else { return }

        // Checked before validation, so no field errors appear when no sheet can open.
        guard let merchantIdentifier = applePayMerchantIdentifier,
              let authorizer = walletAuthorizer
        else { return }

        // Validated before the wallet sheet, so a rejection is shown before Face ID is asked.
        fieldErrors = FieldGroupLogic.validate(
            groups: activeFieldGroups, values: fieldValues,
            messages: flowMessages, language: languageTag
        )
        guard fieldErrors.isEmpty else { return }

        let spec = ApplePayRequestSpec.make(
            claims: claims,
            data: sessionData,
            merchantIdentifier: merchantIdentifier
        )

        isLoading = true
        sessionDeadlineTask?.cancel()

        paymentTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await authorizer.authorize(spec)
            guard !Task.isCancelled else { return }

            switch outcome {
            case .cancelled:
                self.isLoading = false
                self.startSessionDeadline()

            case .failed(let message):
                #if DEBUG
                print("PayCross: Apple Pay refused: \(message)")
                #endif
                self.reArmAfterWalletDecline(
                    with: L(
                        "paycross_apple_pay_unavailable",
                        "Apple Pay could not be used for this payment. Try again or pay by card."
                    )
                )

            case .authorized(let token):
                await self.submitWallet(token, merchantIdentifier: merchantIdentifier)
            }
        }
    }

    private func submitWallet(_ token: JSONValue, merchantIdentifier: String) async {
        // Fails closed rather than force-unwrapping, because a body without `merchant_identifier` reads as a web token.
        guard let walletToken = WalletToken.applePay(
            data: token, merchantIdentifier: merchantIdentifier
        ) else {
            isLoading = false
            CardFormReducer.reduce(
                state: &form,
                event: .walletDeclined(
                    message: L(
                        "paycross_apple_pay_not_configured",
                        "Apple Pay is not configured for this merchant."
                    )
                )
            )
            return
        }

        let outcome = await runFlow(with: walletToken)
        guard !Task.isCancelled else { return }
        switch outcome {
        case .finished(let result):
            finish(result)
        case .reArmForm(let message):
            reArmAfterWalletDecline(with: message)
        }
    }

    func reArm(with message: String) {
        reArm(showing: .declined(message: message))
    }

    func reArmAfterWalletDecline(with message: String) {
        reArm(showing: .walletDeclined(message: message))
    }

    private func reArm(showing event: CardFormEvent) {
        guard !isLeavingChallenge else { return }
        isLoading = false
        CardFormReducer.reduce(state: &form, event: event)
        startSessionDeadline()
    }

    private func startSessionDeadline() {
        sessionDeadlineTask?.cancel()
        // Without an expiry claim the session is unbounded, not expired.
        guard let remaining = SessionLifetime.remaining(claims: claims) else { return }

        sessionDeadlineTask = Task { [weak self] in
            try? await Task.sleep(for: remaining)
            guard !Task.isCancelled, let self else { return }
            self.finish(self.ledger.doubt(for: self.claims.sessionID).expiryResult)
        }
    }

    private func makeRunner() -> PaymentFlowRunner {
        PaymentFlowRunner(
            client: makeClient(),
            // A missing presenter reports .failed, so an unanswered challenge is not shown as answered.
            presenter: threeDSPresenter ?? ThreeDSPresenterStub(),
            scheduler: scheduler,
            claims: claims,
            messages: flowMessages,
            onTransactionID: { [weak self] id in
                await MainActor.run { self?.lastTransactionID = id }
            },
            ledger: ledger,
            onFailedAttempt: { [weak self] attempt in
                await MainActor.run { self?.report(attempt) }
            }
        )
    }

    private func report(_ attempt: FailedPaymentAttempt) {
        guard !hasFinished else { return }
        if let id = attempt.transactionID {
            guard reportedTransactionIDs.insert(id).inserted else { return }
        }
        onFailedAttempt?(attempt)
    }

    private func runFlow(with card: CardData) async -> FlowOutcome {
        let runner = makeRunner()
        let reusedKey = keyedAttempt.flatMap { attempt in
            attempt.card == card && attempt.fieldValues == fieldValues ? attempt.key : nil
        }
        let idempotencyKey = reusedKey ?? makeClient().newIdempotencyKey()
        let request = SubmitCardRequest(
            session: sessionToken,
            card: card,
            browserInfo: await DeviceInfo.browserInfo(),
            // A hidden field's stale value must not be submitted.
            fieldGroups: FieldGroupLogic.submissionValues(
                groups: activeFieldGroups, values: fieldValues
            ).nilIfEmpty
        )
        let outcome = await runner.run(request, idempotencyKey: idempotencyKey)
        let responded = await runner.serverResponded
        keyedAttempt = responded ? nil : (key: idempotencyKey, card: card, fieldValues: fieldValues)
        return outcome
    }

    private func runFlow(with walletToken: WalletToken) async -> FlowOutcome {
        let runner = makeRunner()
        let request = SubmitCardRequest(
            session: sessionToken,
            walletToken: walletToken,
            browserInfo: await DeviceInfo.browserInfo(),
            fieldGroups: FieldGroupLogic.submissionValues(
                groups: activeFieldGroups, values: fieldValues
            ).nilIfEmpty
        )
        let key = unansweredWalletKey ?? makeClient().newIdempotencyKey()
        let outcome = await runner.run(request, idempotencyKey: key)
        let responded = await runner.serverResponded
        unansweredWalletKey = responded ? nil : key
        return outcome
    }

    private func finish(_ result: PaymentResult) {
        hasFinished = true
        sessionDeadlineTask?.cancel()
        sessionDeadlineTask = nil
        continuation?.resume(returning: result)
        continuation = nil
    }
}

private struct ThreeDSPresenterStub: ThreeDSPresenting {
    func present(_ step: ThreeDSStep) async -> ThreeDSOutcome { .failed }
    func dismiss() async {}
}

@MainActor
private final class FirstAnswer {
    private var continuation: CheckedContinuation<String?, Never>?

    init(_ continuation: CheckedContinuation<String?, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: String?) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

typealias UserAgentProvider = @MainActor @Sendable () async -> String?

typealias BoundedWait = @MainActor @Sendable (Duration) async -> Void

@MainActor
enum WebKitUserAgent {
    static func read() async -> String? {
        let webView = WKWebView(frame: .zero)
        return try? await webView.evaluateJavaScript("navigator.userAgent") as? String
    }
}

@MainActor
enum DeviceInfo {
    private static var cachedUserAgent: String?

    private static var reading: Task<String?, Never>?

    static var userAgentProvider: UserAgentProvider = WebKitUserAgent.read {
        didSet {
            cachedUserAgent = nil
            reading?.cancel()
            reading = nil
        }
    }

    static var boundedWait: BoundedWait = { duration in
        try? await Task.sleep(for: duration)
    }

    static func startReadingUserAgent() {
        guard cachedUserAgent == nil, reading == nil else { return }
        reading = Task { await userAgentProvider() }
    }

    static func userAgent(timeout: Duration = .seconds(2)) async -> String {
        if let cachedUserAgent { return cachedUserAgent }
        startReadingUserAgent()
        guard let reading else { return defaultUserAgent }

        // Not a task group, which would wait for a read that may never finish.
        let resolved = await withCheckedContinuation { continuation in
            let answer = FirstAnswer(continuation)
            Task { @MainActor in answer.resume(await reading.value) }
            Task { @MainActor in
                await boundedWait(timeout)
                answer.resume(nil)
            }
        }

        if let resolved { cachedUserAgent = resolved }
        return resolved ?? defaultUserAgent
    }

    static func browserInfo(timeout: Duration = .seconds(2)) async -> BrowserInfo {
        await browserInfo(userAgent: userAgent(timeout: timeout))
    }

    private static func browserInfo(userAgent: String) -> BrowserInfo {
        let bounds = screenBounds()
        let scale = UITraitCollection.current.displayScale
        return BrowserInfo(
            userAgent: userAgent,
            // 3DS wants pixels, not points.
            screenWidth: Int(bounds.width * scale),
            screenHeight: Int(bounds.height * scale),
            timezoneOffset: BrowserInfo.timezoneOffsetMinutes(),
            // The backend rejects extension subtags, so the BCP-47 tag is clamped.
            language: BrowserInfo.clampedLanguageTag(Locale.current.identifier(.bcp47)),
            deviceType: deviceType(for: UIDevice.current.userInterfaceIdiom),
            deviceOS: DeviceAttributes.os(systemVersion: UIDevice.current.systemVersion),
            deviceModel: DeviceAttributes.model(
                machine: machineIdentifier(),
                simulatorModel: ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
            )
        )
    }

    static func deviceType(for idiom: UIUserInterfaceIdiom) -> String? {
        switch idiom {
        case .phone: return "phone"
        case .pad: return "tablet"
        default: return nil
        }
    }

    private static func machineIdentifier() -> String? {
        var system = utsname()
        guard uname(&system) == 0 else { return nil }
        let bytes = withUnsafeBytes(of: system.machine) { Array($0) }
        let end = bytes.firstIndex(of: 0) ?? bytes.count
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    static let defaultUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) "
        + ClientIdentity.userAgent(
            platform: PayCrossAPI.platform, version: PayCrossAPI.version, wrapper: nil
        )

    private static func screenBounds() -> CGRect {
        // UIScreen.main is deprecated from iOS 16, so the active scene is read.
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.screen.bounds ?? CGRect(x: 0, y: 0, width: 390, height: 844)
    }
}

struct PaymentSheetView: View {
    @ObservedObject var model: PaymentSheetModel
    @AccessibilityFocusState private var cancelFocused: Bool

    var body: some View {
        NavigationStack {
            Group {
                if model.isPreparing {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .payCrossIdentifier(.loading)
                } else {
                    CardFormView(
                        state: $model.form,
                        amount: model.amount,
                        allowsSaving: model.allowsSavingCard,
                        allowsCardRemoval: model.allowsCardRemoval,
                        isLoading: model.isLoading,
                        fieldGroups: model.fieldGroups,
                        fieldValues: $model.fieldValues,
                        optedInGroups: $model.optedInGroups,
                        fieldErrors: model.fieldErrors,
                        showsCardErrors: model.cardAttempted,
                        language: model.languageTag,
                        onPay: model.pay,
                        showsApplePayButton: model.showsApplePayButton,
                        onApplePay: { model.payWithApplePay() },
                        onRemoveRequested: { model.requestRemoval(of: $0) }
                    )
                }
            }
            .payCrossContainerIdentifier(.sheet)
            .overlay { if model.isConcealed { Color(uiColor: .systemBackground).ignoresSafeArea() } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                model.setConcealed(true)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                model.setConcealed(false)
            }
            .task { await model.load() }
            // SwiftUI's formatting must follow the locale the amount is formatted in.
            .environment(\.locale, model.formattingLocale)
            .payCrossTint(model.appearance.color(\.brand))
            .payCrossSheetChrome(model.appearance)
            .navigationTitle(L("paycross_payment", "Payment"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("paycross_cancel", "Cancel")) { model.isConfirmingCancel = true }
                        .disabled(model.isLoading)
                        .payCrossIdentifier(PayCrossTestIdentifiers.cancel)
                        .accessibilityFocused($cancelFocused)
                }
            }
            // Not an `.alert`, because SwiftUI does not carry button identifiers onto `UIAlertAction`.
            .overlay { confirmation }
            .onChange(of: model.isConfirmingCancel) { isConfirming in
                if !isConfirming { cancelFocused = true }
            }
        }
        // The 3-D Secure challenge is not capped by this type scale; its page sizes its own text.
        .payCrossTypeScale(model.appearance)
    }

    @ViewBuilder
    private var confirmation: some View {
        if model.isConfirmingCancel {
            // Two steps, so a stray tap cannot abandon a payment in flight.
            ConfirmationDialog(
                identifier: PayCrossTestIdentifiers.cancelDialog,
                title: L("paycross_cancel_payment_title", "Cancel Payment?"),
                message: L(
                    "paycross_cancel_payment_message",
                    "Are you sure you want to cancel this payment?"
                ),
                confirm: .init(
                    title: L("paycross_cancel_payment_yes", "Yes, Cancel"),
                    identifier: PayCrossTestIdentifiers.cancelConfirm,
                    action: model.cancel
                ),
                dismiss: .init(
                    title: L("paycross_cancel_payment_continue", "Continue Payment"),
                    identifier: PayCrossTestIdentifiers.cancelDismiss,
                    action: { model.isConfirmingCancel = false }
                )
            )
        } else if let card = model.cardPendingRemoval {
            // Deleting a card is not undoable, and the trash sits next to the row that selects it.
            ConfirmationDialog(
                identifier: PayCrossTestIdentifiers.removeDialog,
                title: L("paycross_remove_card_title", "Remove this card?"),
                message: L(
                    "paycross_remove_card_message",
                    "%@ will no longer be offered for future payments.",
                    card.rowTitle
                ),
                confirm: .init(
                    title: L("paycross_remove_card_confirm", "Remove"),
                    identifier: PayCrossTestIdentifiers.removeConfirm,
                    action: model.confirmRemoval
                ),
                dismiss: .init(
                    title: L("paycross_cancel", "Cancel"),
                    identifier: PayCrossTestIdentifiers.removeDismiss,
                    action: model.cancelRemoval
                )
            )
        }
    }
}
#endif

private extension Dictionary {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}
