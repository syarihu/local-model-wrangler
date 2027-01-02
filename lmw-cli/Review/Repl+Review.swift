import Foundation
import LMWProtocol

/// What the REPL keeps while a review drives it instead of the user.
struct ReviewState {
    /// Set once the first session runs; later sessions are shown without a banner.
    var started = false
    var stop: ReviewStop?
    var targetNote: String?
    /// Whether a turn ran in the current session, which fixes its mode.
    var turnStarted = false
    /// The assistant messages since the prompt was sent.
    var messages: [String] = []
    var messageID: UUID?
    var toolResultBytes = 0
    var busy = false
    var connectionLost = false
    /// A retried prompt is not echoed again.
    var echoedLabel: String?

    mutating func newSession() {
        targetNote = nil
        turnStarted = false
    }

    mutating func collect(_ delta: CLIServerMessage.TextDelta) {
        if messageID != delta.messageId || messages.isEmpty {
            messageID = delta.messageId
            messages.append("")
        }
        messages[messages.count - 1] += delta.text
    }
}

extension Repl {
    /// Set before the first session starts.
    func setReviewing(_ reviewing: Bool) {
        review = reviewing ? ReviewState() : nil
    }

    /// Hands the REPL over to the chat, which must behave as without a review.
    func endReview() async {
        review = nil
        resetTurn()
        lastSigint = nil
        // A failed rotation leaves no session behind.
        if sessionID == nil {
            await startSession(mode: "explore", trust: trust)
        } else {
            transition(to: .idle)
        }
    }

    var reviewStop: ReviewStop? {
        review?.stop
    }

    var reviewConnectionLost: Bool {
        review?.connectionLost ?? false
    }

    var reviewElapsedMs: Int? {
        hasElapsedMs ? totalElapsedMs : nil
    }

    var reviewTargets: [String] {
        targets
    }

    /// Why the last session cannot be reviewed in, if it cannot.
    var reviewTargetFailure: ReviewFailure? {
        let note = review?.targetNote
        if note == "explore_only" || note?.hasPrefix("declined") == true {
            return .init(
                reason: "untrusted_folder",
                message: "This folder is not trusted, so git cannot be used here (run `lmw review --trust`)"
            )
        }
        if targets.isEmpty {
            return .init(reason: "no_target", message: "target: " + Self.noTargetText(note: note))
        }
        return nil
    }

    /// Why the app ended or refused something.
    var reviewFailure: ReviewFailure {
        var reason = failureReason
        if reason == "session_closed" || reason == "unknown" {
            reason = "connection_closed"
        }
        return .init(reason: reason, message: failureError ?? "The turn ended with \(reason)")
    }

    /// Once a turn ran, `set_mode` is answered with an error.
    var reviewNeedsModeReset: Bool {
        review?.turnStarted == false
    }

    func reportModeChange(_ mode: String) {
        // A review sets the mode itself.
        guard review == nil else { return }
        if outputFormat == .pretty {
            ui.emit(ANSI.dim("mode: \(mode)") + "\n")
        } else {
            fputs("mode: \(mode)\n", stderr)
        }
    }

    func reviewNote(_ text: String) {
        if ui.interactive {
            ui.emit(ANSI.dim(text) + "\n")
        } else {
            fputs(text + "\n", stderr)
        }
    }

    // MARK: - Turns

    private func resetTurn() {
        oneShotOutcome = .pending
        failureReason = "unknown"
        failureError = nil
        pendingContinuationFinal = false
        continuationsUsed = 0
    }

    func sendReviewPrompt(_ prompt: String, label: String) async {
        resetTurn()
        review?.messages = []
        review?.messageID = nil
        review?.toolResultBytes = 0
        review?.busy = false
        // Checked here, so that a Ctrl+C cannot slip in between the check and
        // the send, where its cancel_turn would have no turn to cancel.
        guard reviewStop == nil, let sessionID else {
            oneShotOutcome = .failed
            return
        }
        echoReviewLabel(label)
        transition(to: .streaming)
        // The app's mode picker is open until the first message of a session.
        if reviewNeedsModeReset {
            await client.send(.setMode(.init(mode: "explore")))
            // A Ctrl+C during that send had no turn to cancel.
            guard reviewStop == nil else {
                oneShotOutcome = .failed
                transition(to: .idle)
                return
            }
        }
        await client.send(.userMessage(.init(sessionId: sessionID, text: prompt, displayText: label)))
    }

    private func echoReviewLabel(_ label: String) {
        guard review?.echoedLabel != label else { return }
        review?.echoedLabel = label
        if outputFormat == .pretty {
            ui.emit("\n" + ANSI.userEcho("❯ ") + Self.printable(label) + "\n\n")
        } else {
            fputs(Self.printable(label) + "\n", stderr)
        }
    }

    func continueReviewTurn() async {
        resetTurn()
        review?.busy = false
        guard reviewStop == nil else {
            oneShotOutcome = .failed
            return
        }
        transition(to: .streaming)
        await client.send(.continueTurn)
    }

    func reviewTurnBusy() {
        review?.busy = true
        oneShotOutcome = .failed
        transition(to: .idle)
    }

    var reviewTurn: ReviewTurn {
        let outcome: ReviewTurn.Outcome
        if review?.busy == true {
            outcome = .busy
        } else if case .succeeded = oneShotOutcome {
            outcome = .completed
        } else if pendingContinuationFinal, failureReason == "max_rounds" {
            outcome = .roundLimit
        } else {
            outcome = .failed(reviewFailure)
        }
        return ReviewTurn(
            outcome: outcome,
            messages: review?.messages ?? [],
            toolResultBytes: review?.toolResultBytes ?? 0,
            contextUsed: lastContextUsed,
            contextMax: lastContextMax
        )
    }

    func reviewConnectionEnded() {
        review?.connectionLost = true
        oneShotOutcome = .failed
        failureReason = "connection_closed"
        failureError = failureError ?? "The connection ended (the app may have quit)"
    }

    // MARK: - Sessions

    func rotateReviewSession() async {
        resetTurn()
        // The new session starts with an empty context.
        lastContextUsed = nil
        lastContextMax = nil
        review?.newSession()
        await startSession(mode: "explore", trust: "allow_once")
    }

    private func startSession(mode: String, trust: String) async {
        sessionID = nil
        transition(to: .starting)
        await client.send(.startSession(.init(
            mode: mode,
            cwd: FileManager.default.currentDirectoryPath,
            trust: trust
        )))
    }

    // MARK: - Ctrl+C and timeout

    /// The first Ctrl+C stops the review; a second one gives up on the app.
    func reviewSigint() async {
        if review?.stop == .cancelled {
            review?.connectionLost = true
            client.close()
            return
        }
        reviewNote("(cancelling the review…)")
        review?.stop = .cancelled
        await client.send(.cancelTurn)
    }

    func timeOutReview() async {
        review?.stop = .timeout
        await client.send(.cancelTurn)
    }

    func closeReviewConnection() {
        review?.connectionLost = true
        client.close()
    }
}

/// The review's view of the REPL. It pumps the server events itself, on the
/// same iterator as the chat, which takes it back afterwards.
struct LiveReviewSession: ReviewSession {
    let repl: Repl
    var events: AsyncStream<CLIServerMessage>.Iterator

    mutating func send(prompt: String, label: String) async -> ReviewTurn {
        await repl.sendReviewPrompt(prompt, label: label)
        return await finishTurn()
    }

    mutating func continueTurn() async -> ReviewTurn {
        await repl.continueReviewTurn()
        return await finishTurn()
    }

    private mutating func finishTurn() async -> ReviewTurn {
        while await !repl.settled {
            guard let event = await events.next() else {
                await repl.reviewConnectionEnded()
                break
            }
            await repl.handle(event)
        }
        return await repl.reviewTurn
    }

    mutating func startNewSession() async -> ReviewFailure? {
        await repl.rotateReviewSession()
        while await !repl.hasSession {
            if await repl.settled {
                return await repl.reviewFailure
            }
            guard let event = await events.next() else {
                await repl.reviewConnectionEnded()
                return await repl.reviewFailure
            }
            await repl.handle(event)
        }
        return await repl.reviewTargetFailure
    }

    func stopReason() async -> ReviewStop? {
        await repl.reviewStop
    }

    func sleep(seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    func note(_ text: String) async {
        await repl.reviewNote(text)
    }
}
