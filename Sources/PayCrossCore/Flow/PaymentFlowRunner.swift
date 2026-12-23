import Foundation

package protocol ThreeDSPresenting: Sendable {
    func present(_ step: ThreeDSStep) async -> ThreeDSOutcome
    func dismiss() async
}

package enum ThreeDSOutcome: Sendable, Equatable {
    case completed
    case failed
}

package protocol FlowScheduler: Sendable {
    func sleep(for duration: Duration) async throws
    func elapsed() async -> Duration
}

package actor ContinuousScheduler: FlowScheduler {
    private let start = ContinuousClock().now

    package init() {}

    package func sleep(for duration: Duration) async throws {
        try await ContinuousClock().sleep(for: duration)
    }

    package func elapsed() async -> Duration {
        ContinuousClock().now - start
    }
}

package enum FlowOutcome: Sendable, Equatable {
    case finished(PaymentResult)
    case reArmForm(message: String)
}

package actor PaymentFlowRunner {
    private let client: PayCrossAPIClient
    private let presenter: any ThreeDSPresenting
    private let scheduler: any FlowScheduler
    private var state: PaymentFlowState
    private var presentationTask: Task<Void, Never>?
    private var skipNextSleep = false
    private var cancelIgnored = false
    private var stepDismissed = false
    /// The server's last rejection text. Never shown to the shopper, as it can name internal fields.
    package private(set) var lastServerDiagnostic: String?
    /// Whether the server answered the submit. A run with no answer keeps its Idempotency-Key for the next Pay.
    package private(set) var serverResponded = false

    /// Called with the transaction id as soon as the flow has one.
    private let onTransactionID: @Sendable (String) async -> Void

    private let messages: FlowMessages

    private let ledger: PaymentLedger?

    private let onFailedAttempt: @Sendable (FailedPaymentAttempt) async -> Void

    package init(
        client: PayCrossAPIClient,
        presenter: any ThreeDSPresenting,
        scheduler: any FlowScheduler = ContinuousScheduler(),
        claims: SessionClaims? = nil,
        messages: FlowMessages = .english,
        onTransactionID: @escaping @Sendable (String) async -> Void = { _ in },
        ledger: PaymentLedger? = nil,
        onFailedAttempt: @escaping @Sendable (FailedPaymentAttempt) async -> Void = { _ in }
    ) {
        self.onFailedAttempt = onFailedAttempt
        self.ledger = ledger
        self.client = client
        self.presenter = presenter
        self.scheduler = scheduler
        self.state = PaymentFlowState(claims: claims)
        self.messages = messages
        self.onTransactionID = onTransactionID
    }

    package func currentState() -> PaymentFlowState { state }

    /// Polls an existing transaction to its terminal state without submitting it again.
    package func resume(transactionID: String) async -> FlowOutcome {
        // WHY: the payment may still complete, so the caller's cancel must not end the run; the work is detached.
        await runDetached { await self.resumePolling(transactionID: transactionID) }
    }

    package func run(
        _ request: SubmitCardRequest,
        idempotencyKey: String? = nil
    ) async -> FlowOutcome {
        if Task.isCancelled { return await stopped() }
        let key = idempotencyKey ?? client.newIdempotencyKey()
        // WHY: once the submit may have been received, the caller's cancel must not end the run; the work is detached.
        return await runDetached { await self.submitAndPoll(request, idempotencyKey: key) }
    }

    private func runDetached(_ body: @escaping @Sendable () async -> FlowOutcome) async -> FlowOutcome {
        cancelIgnored = false
        stepDismissed = false
        return await withTaskCancellationHandler {
            await Task { await body() }.value
        } onCancel: {
            Task { await self.markCancelIgnored() }
        }
    }

    private func markCancelIgnored() {
        cancelIgnored = true
    }

    private func resumePolling(transactionID: String) async -> FlowOutcome {
        state.transactionID = transactionID
        record { $0.transactionID = transactionID }
        await onTransactionID(transactionID)
        return await poll(transactionID: transactionID)
    }

    private func submitAndPoll(
        _ request: SubmitCardRequest,
        idempotencyKey: String
    ) async -> FlowOutcome {
        switch await submitWithRetry(request, idempotencyKey: idempotencyKey) {
        case .failure(let message):
            return .reArmForm(message: message)
        case .cancelled:
            return await stopped()
        case .success(let transactionID):
            state.transactionID = transactionID
            await onTransactionID(transactionID)
            return await poll(transactionID: transactionID)
        }
    }

    // MARK: - Submit

    private enum SubmitResult {
        case success(String)
        case failure(String)
        case cancelled
    }

    private func submitWithRetry(
        _ request: SubmitCardRequest,
        idempotencyKey: String
    ) async -> SubmitResult {

        let earlier = currentDoubt()

        for attempt in 0..<FlowLimits.maxSubmitAttempts {
            if Task.isCancelled { return .cancelled }

            record { $0.unansweredKeys.insert(idempotencyKey) }
            let response: SubmitCardResponse
            do {
                response = try await client.submitCard(request, idempotencyKey: idempotencyKey)
                serverResponded = true
            } catch let error as PayCrossError {
                if case .notSent = error {
                    // WHY: after a retry_after an earlier attempt of this Pay did leave, so only the first proves nothing was sent.
                    if attempt == 0 && !earlier.unansweredKeys.contains(idempotencyKey) {
                        settle(idempotencyKey)
                        await reportRefusedPay()
                    }
                    return .failure(messages.networkError)
                }
                // Not retried: the request may already have been received.
                if case .transport = error {
                    return .failure(messages.networkError)
                }
                lastServerDiagnostic = error.serverMessage
                let isResend = attempt > 0 || earlier.unansweredKeys.contains(idempotencyKey)
                if isResend && answeredBeforeKeyLookup(error) {
                    // WHY: a retry_after earlier in this run set it, and the key must still be resent.
                    serverResponded = false
                    return .failure(messages.submissionFailed)
                }
                serverResponded = !keepsKey(error)
                if provesNothingStarted(error) {
                    settle(idempotencyKey)
                    await reportRefusedPay()
                }
                return .failure(messages.submissionFailed)
            } catch {
                return .failure(messages.networkError)
            }

            if response.success == true, let transactionID = response.transactionID {
                record {
                    $0.unansweredKeys.remove(idempotencyKey)
                    // WHY: accepting this Pay proves nothing about an earlier one, and its id is replaced here.
                    if let replaced = earlier.transactionID, replaced != transactionID {
                        $0.unansweredKeys.insert(PaymentDoubt.unkeyed)
                    }
                    $0.transactionID = transactionID
                }
                return .success(transactionID)
            }

            guard let retryAfter = response.retryAfter else {
                if response.success != true {
                    settle(idempotencyKey)
                    await reportRefusedPay()
                }
                return .failure(response.error ?? messages.submissionFailed)
            }

            // retry_after is uncapped from the server, and cancellation must be observed here.
            do {
                try await scheduler.sleep(for: .seconds(retryAfter))
            } catch {
                return .cancelled
            }
        }

        return .failure(messages.submissionFailed)
    }

    private func reportRefusedPay() async {
        await onFailedAttempt(FailedPaymentAttempt(transactionID: nil, recovery: .retry))
    }

    private func provesNothingStarted(_ error: PayCrossError) -> Bool {
        switch error {
        case .http(let status, _):
            // WHY: the server answers 409 for a key it has already seen, even one still processing.
            return status < 500 && status != 409
        case .sessionExpired, .notConfigured, .notSent:
            return true
        case .transport, .notFound, .decoding:
            return false
        }
    }

    // WHY: the server gives these before it looks the key up, so they say nothing about an earlier send of it.
    private func answeredBeforeKeyLookup(_ error: PayCrossError) -> Bool {
        if case .sessionExpired = error { return true }
        guard case .http(let status, _) = error else { return false }
        return status == 403 || status == 429
    }

    // WHY: a gateway's error is not the server's answer, and a 409 with retry_after is the same Pay still running.
    private func keepsKey(_ error: PayCrossError) -> Bool {
        guard case .http(let status, let body) = error else { return false }
        if status == 502 || status == 504 { return true }
        guard status == 409, let body else { return false }
        let response = try? JSONDecoder().decode(SubmitCardResponse.self, from: Data(body.utf8))
        return response?.retryAfter != nil
    }

    // MARK: - Doubt

    private func settle(_ idempotencyKey: String) {
        record { $0.unansweredKeys.remove(idempotencyKey) }
    }

    private func currentDoubt() -> PaymentDoubt {
        guard let ledger, let sessionID = state.claims?.sessionID else { return PaymentDoubt() }
        return ledger.doubt(for: sessionID)
    }

    private func record(_ change: (inout PaymentDoubt) -> Void) {
        guard let ledger, let sessionID = state.claims?.sessionID else { return }
        ledger.update(sessionID, change)
    }

    // MARK: - Poll

    private func poll(transactionID: String) async -> FlowOutcome {
        state.isPolling = true
        // The deadline is measured from the start of polling, so the retry-after loop does not use up the budget.
        let start = await scheduler.elapsed()

        while await scheduler.elapsed() - start < FlowLimits.pollDeadline {
            if Task.isCancelled { return await stopped() }

            do {
                let status = try await client.status(transactionID: transactionID)
                if let failed = PaymentFlowReducer.failedAttempt(in: status) {
                    await onFailedAttempt(failed)
                }
                if TransactionStatus(rawValue: status.status) == .failed,
                   Recovery(apiValue: status.recovery) != .verifyBeforeRetry {
                    record {
                        // WHY: a late decline must not erase a newer id that a reopened sheet recorded.
                        if $0.transactionID == status.transactionID { $0.transactionID = nil }
                    }
                }
                let effects = PaymentFlowReducer.reduce(
                    state: &state,
                    event: .statusReceived(status),
                    messages: messages
                )
                if case .succeeded = state.result {
                    record { $0.unansweredKeys = [] }
                }
                if let outcome = await apply(effects) {
                    guard case .finished(let result) = outcome else { return outcome }
                    return .finished(currentDoubt().verdict(on: result))
                }
            } catch {
                // Transient, so polling continues until the deadline.
            }

            if skipNextSleep {
                skipNextSleep = false
                continue
            }

            let interval = await scheduler.elapsed() - start < FlowLimits.fastPollWindow
                ? FlowLimits.fastPollInterval
                : FlowLimits.pollInterval

            // A cancelled sleep returns at once, so the error must not be swallowed.
            do {
                try await scheduler.sleep(for: interval)
            } catch {
                return await stopped()
            }
        }

        let effects = PaymentFlowReducer.reduce(
            state: &state, event: .pollDeadlineReached, messages: messages
        )
        // WHY: an ignored cancel ends the poll without a dismiss, so the 3DS step is closed here unless a dismiss already ran.
        if cancelIgnored && !stepDismissed { await presenter.dismiss() }
        return await apply(effects)
            ?? .finished(.pending(transactionID: transactionID, reason: .pollTimeout))
    }

    private func stopped() async -> FlowOutcome {
        state.isPolling = false
        presentationTask?.cancel()
        presentationTask = nil
        await presenter.dismiss()
        return .finished(.cancelled(transactionID: state.transactionID))
    }

    // Both outcomes are handled alike: the server owns the verdict, and polling surfaces it.
    private func threeDSResolved(_ outcome: ThreeDSOutcome) async {
        // WHY: a challenge that failed to load gives no verdict to wait for, so the next status check runs without its sleep.
        if outcome == .failed {
            skipNextSleep = true
        }
        let effects = PaymentFlowReducer.reduce(
            state: &state, event: .threeDSCompleted, messages: messages
        )
        _ = await apply(effects)
    }

    /// Runs the reducer's effects and returns an outcome when the run is over.
    private func apply(_ effects: [PaymentFlowEffect]) async -> FlowOutcome? {
        var outcome: FlowOutcome?

        for effect in effects {
            switch effect {
            case .dismiss3DS:
                stepDismissed = true
                await presenter.dismiss()

            case .present3DS(let step):
                // Not awaited: polling continues while the challenge is shown, as on Android.
                presentationTask?.cancel()
                presentationTask = Task { [presenter] in
                    let outcome = await presenter.present(step)
                    // A cancelled step must not dismiss the step that replaced it.
                    guard !Task.isCancelled else { return }
                    await self.threeDSResolved(outcome)
                }

            case .finish(let result):
                presentationTask?.cancel()
                presentationTask = nil
                outcome = .finished(result)

            case .stopPolling:
                state.isPolling = false
                if outcome == nil {
                    outcome = .reArmForm(message: state.inlineError ?? messages.paymentFailed)
                }
            }
        }

        // A finish wins over a re-arm in the same batch.
        if case .some(.reArmForm) = outcome, state.result != nil {
            return .finished(state.result!)
        }
        return outcome
    }
}
