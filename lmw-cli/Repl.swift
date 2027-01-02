import Foundation
import LMWProtocol

/// ANSI styling, disabled automatically when stdout is not a TTY.
enum ANSI {
    static let enabled = isatty(STDOUT_FILENO) == 1

    static func dim(_ s: String) -> String {
        enabled ? "\u{1B}[2m\(s)\u{1B}[0m" : s
    }

    static func bold(_ s: String) -> String {
        enabled ? "\u{1B}[1m\(s)\u{1B}[0m" : s
    }

    static func red(_ s: String) -> String {
        enabled ? "\u{1B}[31m\(s)\u{1B}[0m" : s
    }

    static func green(_ s: String) -> String {
        enabled ? "\u{1B}[32m\(s)\u{1B}[0m" : s
    }

    static func yellow(_ s: String) -> String {
        enabled ? "\u{1B}[33m\(s)\u{1B}[0m" : s
    }

    static func cyan(_ s: String) -> String {
        enabled ? "\u{1B}[36m\(s)\u{1B}[0m" : s
    }

    /// Inline code span — a distinct 256-color (soft orange) so code reads
    /// apart from prose without a heavy background.
    static func code(_ s: String) -> String {
        enabled ? "\u{1B}[38;5;215m\(s)\u{1B}[0m" : s
    }

    /// The `❯` prompt marker echoed before a user's submitted line — green so
    /// the turn boundary stands out from agent text.
    static func userEcho(_ s: String) -> String {
        enabled ? "\u{1B}[32m\(s)\u{1B}[0m" : s
    }
}

/// Output format for non-interactive one-shot runs.
enum OutputFormat: String {
    case pretty
    case plain
    case json
}

/// Structured result emitted on stdout when `--format json` is used.
struct OneShotResult: Codable {
    var text: String
    var reason: String
    var pendingContinuation: Bool
    var elapsedMs: Int?
    var contextUsed: Int?
    var contextMax: Int?
    var tokensPerSecond: Double?
    var continuations: Int
    var mode: String
    var targets: [String]
    var error: String?

    func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard let data = try? encoder.encode(self),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }
}

/// REPL state machine. All terminal output and all client sends are routed
/// through this actor; rendering goes through TerminalUI, which keeps the
/// input box pinned at the bottom while output stacks up above it.
actor Repl {
    enum State {
        /// Waiting for session_started (startup and /clear).
        case starting
        /// Waiting for the answer to the server's trust question.
        case awaitingTrust(path: String)
        case idle
        case streaming
        case awaitingApproval(id: UUID)
        case awaitingDenyMessage(id: UUID)
    }

    let client: LMWClient
    let ui: TerminalUI
    let outputFormat: OutputFormat
    private let maxContinuations: Int
    private let waitTimeoutSeconds: Int
    /// `start_session.trust`, repeated on every start_session.
    let trust: String
    /// The server turned down the start of a session, so exit with a failure.
    private(set) var rejected = false
    private var hadSession = false
    /// Non-nil while a review drives the session instead of the user.
    var review: ReviewState?
    private(set) var state: State = .starting
    var sessionID: UUID?
    private var currentMode: String
    var targets: [String] = []
    private var targetsLabel = ""
    /// App-defined slash commands (from session_started); invocations are sent
    /// as plain user_messages and expanded by the bridge.
    private var serverCommandNames: Set<String> = []
    var lastSigint: Date?
    /// Model name + server state from hello_ok, shown in the startup banner
    /// once session_started fills in mode/targets.
    private var modelName = ""
    private var serverRunning = false
    private var serverStatus: String?
    /// Renders streamed agent text from Markdown to ANSI, line by line.
    private var markdown = MarkdownRenderer()
    /// Most recent context-usage fragment from turn_done (e.g. `ctx 12%`),
    /// shown on the idle status line and the turn footer.
    private var statsLabel = ""
    /// True once a turn has finished, so the blank line before a user echo is
    /// only inserted between turns — not right after the startup banner.
    private var hasPriorTurn = false
    /// Monotonic start of the current turn (systemUptime, unaffected by
    /// wall-clock changes), for the count-up activity timer.
    private var turnStartUptime: TimeInterval?
    /// Repeating task that animates the streaming spinner + elapsed timer
    /// above the input box. Cancelled when the turn leaves the streaming state.
    private var activityTask: Task<Void, Never>?

    /// Raw text collection for `--format plain` and `--format json`.
    /// Tracks the current streaming assistant message separately so the final
    /// non-empty assistant reply is preserved without interleaving tool chatter.
    private var currentMessageID: UUID?
    private var currentMessageText = ""
    private var lastNonEmptyMessageText = ""
    var continuationsUsed = 0
    var totalElapsedMs = 0
    var hasElapsedMs = false
    var lastContextUsed: Int?
    var lastContextMax: Int?
    private var lastTokensPerSecond: Double?
    var failureReason = "unknown"
    var failureError: String?
    private var timedOut = false
    var pendingContinuationFinal = false
    private var didEmitStructuredOutput = false
    private var lastSubmittedPrompt: String?
    private var waitDeadlineUptime: TimeInterval?
    private var busyRetryAttempt = 0
    private var busyRetryTask: Task<Void, Never>?

    private static let spinnerFrames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    private static let builtinSuggestions: [TerminalUI.Suggestion] = [
        .init(name: "help", argumentHint: "", description: "Show this help"),
        .init(name: "clear", argumentHint: "", description: "Start a new session"),
        .init(name: "mode", argumentHint: "<mode>", description: "Change the mode (before the first message)"),
        .init(name: "continue", argumentHint: "", description: "Continue a turn that stopped"),
        .init(name: "cancel", argumentHint: "", description: "Cancel the running turn"),
        .init(name: "quit", argumentHint: "", description: "Quit")
    ]
    /// Set when the user asked to quit; the event loop ending then exits 0
    /// instead of reporting a lost connection.
    private(set) var quitting = false

    /// True once session_started arrived — main gates stdin consumption on
    /// this so piped input can't race ahead of the handshake.
    var hasSession: Bool {
        sessionID != nil
    }

    /// stdin EOF (piped input exhausted / Ctrl+D) counts as an intentional
    /// quit, not a lost connection.
    func markQuitting() {
        // Ctrl+D during a review ends it like Ctrl+C does.
        // Read first: assigning through `review?` while reading it traps.
        if !quitting, review?.stop == nil {
            review?.stop = .cancelled
        }
        quitting = true
    }

    /// Outcome of a one-shot (`lmw -p`) turn, mapped to the process exit code.
    /// `pending` until a terminal event arrives; a still-pending outcome at EOF
    /// (lost connection) is treated as a failure by the driver.
    enum OneShotOutcome {
        case pending
        case succeeded
        case failed
    }

    var oneShotOutcome: OneShotOutcome = .pending
    var oneShotSucceeded: Bool {
        if case .succeeded = oneShotOutcome { return true }
        return false
    }

    /// One-shot terminal condition: a terminal event arrived (turn_done / busy /
    /// non-fatal error / session closed set `oneShotOutcome`) or we're quitting.
    /// The non-interactive driver loops on this to exit after a single turn.
    var settled: Bool {
        if quitting { return true }
        if case .pending = oneShotOutcome { return false }
        return true
    }

    /// Whether the last `handleInput` actually started a turn (transitioned to
    /// `.streaming`). False for an empty prompt or a local-only slash command,
    /// which emit no server events — one-shot mode uses this to avoid hanging
    /// forever waiting for events that will never come.
    var didStartTurn: Bool {
        if case .streaming = state { return true }
        return false
    }

    /// In one-shot mode there is no human to answer approval prompts, so
    /// auto-deny them rather than hang forever. Read-only bench prompts never
    /// trigger an approval, so this is just a safety net.
    private var autoDenyApprovals = false
    func setAutoDenyApprovals(_ enabled: Bool) {
        autoDenyApprovals = enabled
    }

    /// Send a turn-cancel to the app (same message as `/cancel` and Ctrl+C).
    /// Used by the one-shot wall-clock timeout to stop a runaway / stuck turn.
    func requestCancel(timedOut: Bool = false) async {
        if timedOut {
            self.timedOut = true
            failureReason = "timeout"
            failureError = "One-shot timed out"
        }
        await client.send(.cancelTurn)
    }

    init(
        client: LMWClient,
        ui: TerminalUI,
        initialMode: String?,
        trust: String,
        outputFormat: OutputFormat = .pretty,
        maxContinuations: Int = 0,
        waitTimeoutSeconds: Int = 0
    ) {
        self.client = client
        self.ui = ui
        self.trust = trust
        currentMode = initialMode ?? ""
        self.outputFormat = outputFormat
        self.maxContinuations = max(0, maxContinuations)
        self.waitTimeoutSeconds = max(0, waitTimeoutSeconds)
    }

    private var isStructuredOutput: Bool {
        outputFormat != .pretty
    }

    private func emitDiagnostic(_ text: String) {
        fputs(text, stderr)
    }

    private func writeStdout(_ text: String) {
        guard !text.isEmpty else { return }
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { raw in
            write(STDOUT_FILENO, raw.baseAddress, raw.count)
        }
    }

    private func commitCurrentMessageText() {
        if !currentMessageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lastNonEmptyMessageText = currentMessageText
        }
        currentMessageText = ""
        currentMessageID = nil
    }

    /// Emits final stdout output for `--format plain` / `--format json`.
    /// Safe to call multiple times; only emits once.
    func finalizeOneShotOutput(connectionEnded: Bool = false) {
        guard isStructuredOutput, !didEmitStructuredOutput else { return }
        didEmitStructuredOutput = true
        commitCurrentMessageText()

        if case .pending = oneShotOutcome {
            if connectionEnded, !timedOut {
                failureReason = "connection_closed"
                failureError = failureError ?? "The connection ended"
            }
        }

        let resolvedReason: String = {
            if case .succeeded = oneShotOutcome {
                return "completed"
            }
            if timedOut {
                return "timeout"
            }
            return failureReason
        }()

        switch outputFormat {
        case .pretty:
            break
        case .plain:
            let text = lastNonEmptyMessageText
            if !text.isEmpty {
                writeStdout(text.hasSuffix("\n") ? text : text + "\n")
            }
        case .json:
            let result = OneShotResult(
                text: lastNonEmptyMessageText,
                reason: resolvedReason,
                pendingContinuation: pendingContinuationFinal,
                elapsedMs: hasElapsedMs ? totalElapsedMs : nil,
                contextUsed: lastContextUsed,
                contextMax: lastContextMax,
                tokensPerSecond: lastTokensPerSecond,
                continuations: continuationsUsed,
                mode: currentMode,
                targets: targets,
                error: failureError
            )
            writeStdout(result.encodedJSON() + "\n")
        }
    }

    // MARK: - Lifecycle

    /// Handshake + first session. Returns false on fatal failure.
    func start(cwd: String, requestedMode: String?) async -> Bool {
        ui.setStatus("Connecting…")
        await client.send(.hello(.init(
            protocolVersion: LMWProtocol.version,
            cwd: cwd,
            pid: ProcessInfo.processInfo.processIdentifier
        )))
        await client.send(.startSession(.init(mode: requestedMode, cwd: cwd, trust: trust)))
        return true
    }

    /// Restore the terminal before the process exits.
    func shutdownUI() {
        busyRetryTask?.cancel()
        busyRetryTask = nil
        stopActivityIndicator()
        ui.shutdown()
    }

    // MARK: - Banner & status line

    /// Startup banner: app name + model on one line, session context below.
    /// Drawn once per session (also on /clear).
    private func emitBanner(targets: [String], note: String?) {
        guard !isStructuredOutput, review?.started != true else { return }
        let shortModel = (modelName as NSString).lastPathComponent
        ui.emit(ANSI.bold(ANSI.cyan("◆ Local Model Wrangler")) + ANSI.dim("  \(shortModel)") + "\n")
        if !serverRunning {
            ui.emit(ANSI.yellow("  " + ServerStarter.stoppedNotice(serverStatus: serverStatus)) + "\n")
        }
        let targetText = targets.isEmpty
            ? ANSI.yellow(Self.noTargetText(note: note))
            : Self.printable(targets.joined(separator: ", "))
        ui.emit(ANSI.dim("  mode: \(currentMode) · target: \(targetText)") + "\n")
        if let limit = Self.limitText(note: note) {
            ui.emit(ANSI.yellow("  " + limit) + "\n")
        }
        ui.emit("\n")
    }

    private func updateStatsLabel(_ p: CLIServerMessage.TurnDone) {
        guard let used = p.contextUsed else {
            statsLabel = ""
            return
        }
        if let maxCtx = p.contextMax, maxCtx > 0 {
            let pct = Int((Double(used) / Double(maxCtx) * 100).rounded())
            statsLabel = "ctx \(pct)%"
        } else {
            statsLabel = "ctx \(used)"
        }
    }

    private func refreshStatus() {
        switch state {
        case .starting:
            ui.setStatus("Connecting…")
        case .awaitingTrust:
            ui.setStatus("[y] trust · [n] don't trust · Ctrl+C to quit")
        case .idle where review != nil:
            ui.setStatus("Reviewing · Ctrl+C to stop")
        case .idle:
            var parts = ["mode: \(currentMode)"]
            if !targetsLabel.isEmpty {
                parts.append("target: \(targetsLabel)")
            }
            if !statsLabel.isEmpty {
                parts.append(statsLabel)
            }
            parts.append("/help")
            parts.append("Ctrl+C ×2 to quit")
            ui.setStatus(parts.joined(separator: " · "))
        case .streaming:
            // The "generating…" indicator now lives above the input box; the
            // status line just carries the hints.
            ui.setStatus("Ctrl+C to interrupt · your input is kept for the next message")
        case .awaitingApproval:
            ui.setStatus("[y] approve · [n] deny · [m] deny with a reason")
        case .awaitingDenyMessage:
            ui.setStatus("Type a reason and press Enter (empty Enter denies without one)")
        }
    }

    func transition(to newState: State) {
        let wasStreaming = isStreaming(state)
        state = newState
        let nowStreaming = isStreaming(newState)
        if nowStreaming, !wasStreaming {
            startActivityIndicator()
        } else if !nowStreaming, wasStreaming {
            stopActivityIndicator()
        }
        refreshStatus()
    }

    private func isStreaming(_ s: State) -> Bool {
        if case .streaming = s { return true }
        return false
    }

    // MARK: - Activity indicator (streaming spinner + elapsed timer)

    /// Animate a spinner + count-up timer above the input box until the turn
    /// leaves the streaming state, so it's clear the agent is working.
    private func startActivityIndicator() {
        guard !isStructuredOutput else { return }
        activityTask?.cancel()
        activityTask = Task { [weak self] in
            var frame = 0
            while !Task.isCancelled {
                await self?.tickActivity(frame: frame)
                frame += 1
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }

    private func stopActivityIndicator() {
        activityTask?.cancel()
        activityTask = nil
        ui.setActivity("")
    }

    private func tickActivity(frame: Int) {
        guard isStreaming(state), let start = turnStartUptime else { return }
        let spinner = Self.spinnerFrames[frame % Self.spinnerFrames.count]
        let elapsed = Self.formatElapsed(ProcessInfo.processInfo.systemUptime - start)
        ui.setActivity(ANSI.cyan(spinner) + " " + ANSI.yellow("Generating…") + ANSI.dim(" (\(elapsed))"))
    }

    private static func formatElapsed(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        return total < 60 ? "\(total)s" : "\(total / 60)m\(total % 60)s"
    }

    // MARK: - Reply rendering

    /// Indent matching the `❯ ` echo prefix, so agent output and tool lines
    /// start in the same column as the user's typed text.
    private static let replyIndent = "  "

    /// Emit one agent/tool line at the reply indent. Blank lines are emitted
    /// bare (no trailing whitespace).
    private func emitReplyLine(_ line: String) {
        if line.isEmpty {
            ui.emit("\n")
        } else {
            ui.emit(Self.replyIndent + line + "\n")
        }
    }

    // MARK: - Server events

    func handle(_ event: CLIServerMessage) async {
        switch event {
        case let .helloOK(p):
            modelName = p.modelName
            serverRunning = p.serverRunning
            serverStatus = p.serverStatus

        case let .sessionStarted(p):
            sessionID = p.sessionId
            hadSession = true
            currentMode = p.mode
            targets = p.targets
            targetsLabel = Self.printable(p.targets.joined(separator: ", "))
            // A fresh session (incl. /clear) starts with no turn history.
            statsLabel = ""
            hasPriorTurn = false
            let serverCommands = p.slashCommands ?? []
            serverCommandNames = Set(serverCommands.map(\.name))
            ui.setSuggestionSource(Self.builtinSuggestions + serverCommands.map {
                .init(
                    name: $0.name,
                    argumentHint: $0.argumentHint ?? "",
                    description: [$0.description, "(\($0.scope))"].compactMap { $0 }.joined(separator: " ")
                )
            })
            emitBanner(targets: p.targets, note: p.targetNote)
            if isStructuredOutput, review?.started != true, let note = p.targetNote {
                let text = p.targets.isEmpty ? "target: " + Self.noTargetText(note: note) : Self.limitText(note: note)
                emitDiagnostic((text ?? note) + "\n")
            }
            review?.targetNote = p.targetNote
            review?.started = true
            transition(to: .idle)

        case let .trustRequest(request):
            transition(to: .awaitingTrust(path: request.path))
            emitTrustQuestion(path: request.path)

        case .turnStarted:
            review?.turnStarted = true
            busyRetryTask?.cancel()
            busyRetryTask = nil
            waitDeadlineUptime = nil
            busyRetryAttempt = 0
            if isStructuredOutput {
                currentMessageID = nil
                currentMessageText = ""
            } else {
                // Renderer owns the reply indent + word wrap, so its sink emits
                // lines verbatim (don't double-indent via emitReplyLine).
                markdown.reset(width: ui.outputColumns(), baseIndent: Self.replyIndent)
            }
            turnStartUptime = ProcessInfo.processInfo.systemUptime
            transition(to: .streaming)

        case let .textDelta(p):
            review?.collect(p)
            if isStructuredOutput {
                if currentMessageID != p.messageId {
                    commitCurrentMessageText()
                    currentMessageID = p.messageId
                }
                currentMessageText += p.text
            } else {
                markdown.feed(p.text) { ui.emit($0 + "\n") }
            }

        case .assistantDone:
            if isStructuredOutput {
                commitCurrentMessageText()
            } else {
                markdown.endMessage { ui.emit($0 + "\n") }
            }

        case let .toolCallStarted(p):
            let args = p.arguments.replacingOccurrences(of: "\n", with: " ")
            if isStructuredOutput {
                commitCurrentMessageText()
                emitDiagnostic("⚙ \(p.name)(\(String(args.prefix(120))))\n")
            } else {
                // Flush any buffered agent prose so the tool line lands in order.
                markdown.flush { ui.emit($0 + "\n") }
                emitReplyLine(ANSI.cyan("⚙ \(p.name)") + ANSI.dim("(\(String(args.prefix(120))))"))
            }

        case let .toolCallFinished(p):
            review?.toolResultBytes += p.resultBytes
            if isStructuredOutput {
                if p.isError {
                    emitDiagnostic("  ✗ error \(String(p.resultPreview.prefix(200)))\n")
                } else {
                    emitDiagnostic("  ✓ \(formatBytes(p.resultBytes))\n")
                }
            } else if p.isError {
                emitReplyLine("  " + ANSI.red("✗ error") + ANSI.dim(" \(String(p.resultPreview.prefix(200)))"))
            } else {
                emitReplyLine("  " + ANSI.dim("✓ \(formatBytes(p.resultBytes))"))
            }

        case let .approvalRequest(p):
            if !isStructuredOutput {
                markdown.flush { ui.emit($0 + "\n") }
            }
            if autoDenyApprovals || review != nil {
                await denyAutomatically(p.approvalId)
            } else {
                transition(to: .awaitingApproval(id: p.approvalId))
                ui.emit(approvalBoxText(p))
            }

        case let .approvalResolved(p):
            switch state {
            case let .awaitingApproval(id) where id == p.approvalId,
                 let .awaitingDenyMessage(id) where id == p.approvalId:
                if isStructuredOutput {
                    emitDiagnostic("(answered in the app)\n")
                } else {
                    ui.emit(ANSI.dim("(answered in the app)") + "\n")
                }
                transition(to: .streaming)
            default:
                break
            }

        case let .turnDone(p):
            if let ms = p.elapsedMs {
                totalElapsedMs += ms
                hasElapsedMs = true
            }
            lastContextUsed = p.contextUsed ?? lastContextUsed
            lastContextMax = p.contextMax ?? lastContextMax
            lastTokensPerSecond = p.tokensPerSecond ?? lastTokensPerSecond
            updateStatsLabel(p)

            // Auto-continue when the turn hit the tool-round limit and the
            // caller opted in via `--max-continuations`.
            if p.reason == "completed", p.pendingContinuation, continuationsUsed < maxContinuations {
                continuationsUsed += 1
                let msg = "Reached the tool-round limit — continuing (\(continuationsUsed)/\(maxContinuations))…\n"
                if isStructuredOutput {
                    commitCurrentMessageText()
                    emitDiagnostic(msg)
                } else {
                    markdown.endMessage { ui.emit($0 + "\n") }
                    ui.emit(ANSI.dim(msg))
                }
                turnStartUptime = ProcessInfo.processInfo.systemUptime
                transition(to: .streaming)
                await client.send(.continueTurn)
                return
            }

            pendingContinuationFinal = p.pendingContinuation
            // One-shot: error/cancelled is a failure, and a turn that stopped at
            // the tool-round limit (pendingContinuation, needs /continue) is NOT
            // a clean run either — counting it would fold a truncated sample
            // into a bench aggregate. Only a fully-completed turn is success.
            if p.reason == "error" || p.reason == "cancelled" || p.pendingContinuation {
                oneShotOutcome = .failed
                if timedOut {
                    failureReason = "timeout"
                } else if p.pendingContinuation, p.reason == "completed" {
                    failureReason = "max_rounds"
                } else {
                    failureReason = p.reason
                }
            } else {
                oneShotOutcome = .succeeded
            }

            var line = "── \(p.reason)"
            if p.pendingContinuation, p.reason == "completed" {
                line += " (max_rounds)"
            }
            if let ms = p.elapsedMs {
                line += String(format: " · %.1fs", Double(ms) / 1000)
            }
            if let tps = p.tokensPerSecond {
                line += String(format: " · %.0f t/s", tps)
            }
            if !statsLabel.isEmpty {
                line += " · \(statsLabel)"
            }
            if isStructuredOutput {
                commitCurrentMessageText()
                emitDiagnostic(line + "\n")
                if p.pendingContinuation, review == nil {
                    emitDiagnostic("Reached the tool-round limit. Use /continue or raise --max-continuations to keep going.\n")
                }
            } else {
                markdown.endMessage { ui.emit($0 + "\n") }
                // Blank line before the footer so the reply doesn't butt up
                // against it.
                ui.emit("\n" + ANSI.dim(line) + "\n")
                if p.pendingContinuation, review == nil {
                    ui.emit(ANSI.yellow("Reached the tool-round limit. Use /continue to keep going.") + "\n")
                }
            }
            hasPriorTurn = true
            turnStartUptime = nil
            transition(to: .idle)

        case let .modeChanged(p):
            currentMode = p.mode
            reportModeChange(p.mode)
            refreshStatus()

        case .busy:
            if review != nil {
                reviewTurnBusy()
                return
            }
            if let prompt = lastSubmittedPrompt, waitTimeoutSeconds > 0, let sessionID {
                let now = ProcessInfo.processInfo.systemUptime
                let deadline = waitDeadlineUptime ?? (now + TimeInterval(waitTimeoutSeconds))
                waitDeadlineUptime = deadline
                let remaining = deadline - now
                if remaining > 0 {
                    busyRetryAttempt += 1
                    let delay = min(remaining, min(5.0, Double(busyRetryAttempt) + 1.0))
                    let msg = String(
                        format: "Another turn is running in the app — waiting %.0fs before retrying (%.0fs left)…\n",
                        delay,
                        remaining
                    )
                    if isStructuredOutput {
                        emitDiagnostic(msg)
                    } else {
                        ui.emit(ANSI.dim(msg))
                    }
                    busyRetryTask?.cancel()
                    busyRetryTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        if Task.isCancelled { return }
                        await self?.retryPendingPrompt(sessionID: sessionID, prompt: prompt)
                    }
                    return
                }
            }
            // The turn never ran (another is in flight), so one-shot mode must
            // treat this as a failure rather than a clean completion.
            busyRetryTask?.cancel()
            busyRetryTask = nil
            waitDeadlineUptime = nil
            oneShotOutcome = .failed
            failureReason = "busy"
            failureError = "Another turn is running in the app"
            if isStructuredOutput {
                emitDiagnostic("Another turn is running in the app. Wait for it to finish before sending.\n")
            } else {
                ui.emit(ANSI.yellow("Another turn is running in the app. Wait for it to finish before sending.") + "\n")
            }
            transition(to: .idle)

        case .sessionClosed:
            review?.connectionLost = true
            // The connection may drop mid-stream; stop the spinner explicitly
            // since no turn_done / transition will arrive.
            stopActivityIndicator()
            turnStartUptime = nil
            oneShotOutcome = .failed
            failureReason = "session_closed"
            failureError = "The server closed the session"
            if isStructuredOutput {
                emitDiagnostic("The server closed the session\n")
            } else {
                ui.emit(ANSI.dim("The server closed the session") + "\n")
            }

        case let .error(p):
            let message = ServerStarter.hinted(p, serverStatus: serverStatus)
            if isStructuredOutput {
                emitDiagnostic("error[\(p.code)]: \(message)\n")
            } else {
                ui.emit(ANSI.red("error[\(p.code)]: \(message)") + "\n")
            }
            failureReason = p.code
            failureError = message
            // The trust question stays open through a non-fatal error.
            if !p.fatal, awaitingTrust { return }
            // Without a first session nothing else is going to arrive.
            if sessionID == nil, p.fatal || !hadSession {
                rejected = true
                oneShotOutcome = .failed
                quitting = true
            } else if p.fatal {
                review?.connectionLost = true
                stopActivityIndicator()
                turnStartUptime = nil
                oneShotOutcome = .failed
                quitting = true
            } else {
                // .error frames are bridge-side request rejections (a turn
                // that never started); in-turn failures arrive as
                // turn_done(reason: error). Roll back the optimistic
                // streaming state so input works again. For one-shot this is a
                // failed run (the prompt produced no completed turn).
                oneShotOutcome = .failed
                // A late reply to the session being replaced by /clear must
                // not open the input before the new one exists.
                if case .starting = state { return }
                transition(to: .idle)
            }
        }
    }

    // MARK: - User input

    func handleInput(_ line: String) async {
        // Lines typed during a review stay in the input box for the chat.
        if review != nil, !awaitingTrust {
            if !line.isEmpty {
                ui.setBuffer(line)
            }
            return
        }
        switch state {
        case let .awaitingTrust(path):
            await handleTrustInput(line, path: path)
            return
        case .starting:
            // Hand the line back until there is a session to send it to.
            if !line.isEmpty {
                ui.setBuffer(line)
            }
            return
        case let .awaitingApproval(id):
            await handleApprovalInput(line, id: id)
            return
        case let .awaitingDenyMessage(id):
            let message = line.trimmingCharacters(in: .whitespacesAndNewlines)
            ui.emit(ANSI.userEcho("❯ ") + line + "\n")
            transition(to: .streaming)
            await client.send(.approvalResponse(.init(
                approvalId: id,
                approved: false,
                message: message.isEmpty ? nil : message
            )))
            return
        case .streaming:
            // Type-ahead: hand the line back to the input box so it isn't
            // lost; it can be submitted once the turn finishes.
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                ui.setBuffer(line)
            }
            return
        case .idle:
            break
        }

        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return
        }

        // Blank line before the echo separates this turn from the previous
        // one's footer — but not right after the startup banner / a fresh
        // session, where there is no prior footer.
        if !isStructuredOutput {
            let leadingBlank = hasPriorTurn ? "\n" : ""
            ui.emit(leadingBlank + ANSI.userEcho("❯ ") + line + "\n")
        }

        if trimmed.hasPrefix("/") {
            await handleSlashCommand(trimmed)
            return
        }

        guard let sessionID else {
            if isStructuredOutput {
                emitDiagnostic("No session has been started\n")
            } else {
                ui.emit(ANSI.red("No session has been started") + "\n")
            }
            return
        }
        // Blank line between the echoed prompt and the streamed reply.
        if !isStructuredOutput {
            ui.emit("\n")
        }
        lastSubmittedPrompt = line
        waitDeadlineUptime = nil
        busyRetryAttempt = 0
        transition(to: .streaming)
        await client.send(.userMessage(.init(sessionId: sessionID, text: line)))
    }

    private func retryPendingPrompt(sessionID: UUID, prompt: String) async {
        guard !quitting, case .pending = oneShotOutcome else { return }
        transition(to: .streaming)
        await client.send(.userMessage(.init(sessionId: sessionID, text: prompt)))
    }

    private func denyAutomatically(_ id: UUID) async {
        let why = review == nil ? "non-interactive mode" : "review"
        let notice = "(\(why): denied the approval request automatically)"
        if isStructuredOutput {
            emitDiagnostic(notice + "\n")
        } else {
            ui.emit(ANSI.yellow(notice) + "\n")
        }
        await client.send(.approvalResponse(.init(approvalId: id, approved: false, message: why)))
    }

    private func handleApprovalInput(_ line: String, id: UUID) async {
        switch line.trimmingCharacters(in: .whitespaces).lowercased() {
        case "y", "yes":
            ui.emit(ANSI.userEcho("❯ ") + "y" + "\n")
            transition(to: .streaming)
            await client.send(.approvalResponse(.init(approvalId: id, approved: true, message: nil)))
        case "n", "no", "":
            ui.emit(ANSI.userEcho("❯ ") + "n" + "\n")
            transition(to: .streaming)
            await client.send(.approvalResponse(.init(approvalId: id, approved: false, message: nil)))
        case "m":
            transition(to: .awaitingDenyMessage(id: id))
        default:
            ui.setStatus("Enter y, n, or m")
        }
    }

    private func handleSlashCommand(_ input: String) async {
        let parts = input.dropFirst().split(separator: " ", maxSplits: 1)
        let command = parts.first.map(String.init) ?? ""
        let arg = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch command {
        case "help":
            printHelp()
        case "quit", "exit", "q":
            quitting = true
            await client.send(.bye)
        case "clear":
            sessionID = nil
            transition(to: .starting)
            await client.send(.startSession(.init(
                mode: currentMode.isEmpty ? nil : currentMode,
                cwd: FileManager.default.currentDirectoryPath,
                trust: trust
            )))
        case "mode":
            if arg.isEmpty {
                ui.emit("Current mode: \(currentMode). Use /mode explore|edit|command|auto_command to change it (before the first message).\n")
            } else {
                await client.send(.setMode(.init(mode: arg)))
            }
        case "cancel":
            await client.send(.cancelTurn)
        case "continue":
            transition(to: .streaming)
            await client.send(.continueTurn)
        default:
            // App-defined slash command: send the raw line; the bridge expands
            // the body server-side (same pipeline as the app UI).
            if serverCommandNames.contains(command), let sessionID {
                transition(to: .streaming)
                await client.send(.userMessage(.init(sessionId: sessionID, text: input)))
            } else {
                ui.emit(ANSI.red("Unknown command: /\(command) (/help lists them)") + "\n")
            }
        }
    }

    /// Ctrl+C: cancel the in-flight turn, or double-tap to exit when idle.
    func handleSigint() async {
        if review != nil, !awaitingTrust {
            await reviewSigint()
            return
        }
        switch state {
        case .streaming:
            ui.emit(ANSI.dim("(cancelling…)") + "\n")
            await client.send(.cancelTurn)
        case let .awaitingApproval(id), let .awaitingDenyMessage(id):
            // Treat as a deny — same as the app's cancel paths.
            transition(to: .streaming)
            await client.send(.approvalResponse(.init(approvalId: id, approved: false, message: nil)))
        case .awaitingTrust:
            // Quit without recording an answer.
            quitting = true
            await client.send(.bye)
            ui.shutdown()
            exit(0)
        case .idle, .starting:
            let now = Date()
            if let last = lastSigint, now.timeIntervalSince(last) < 1.5 {
                quitting = true
                await client.send(.bye)
                ui.shutdown()
                exit(0)
            }
            lastSigint = now
            ui.setStatus("Press Ctrl+C again to quit (/quit also works)")
        }
    }

    // MARK: - Rendering

    private func approvalBoxText(_ p: CLIServerMessage.ApprovalRequest) -> String {
        var lines: [String] = []
        lines.append(ANSI.yellow("┌─ Approval request: \(p.toolName)"))
        if !p.title.isEmpty {
            lines.append(ANSI.yellow("│ ") + ANSI.bold(p.title))
        }
        if !p.summary.isEmpty {
            for l in p.summary.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append(ANSI.yellow("│ ") + String(l))
            }
        }
        if !p.resolvedCommand.isEmpty {
            for l in p.resolvedCommand.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append(ANSI.yellow("│ ") + ANSI.cyan("$ \(l)"))
            }
        }
        lines.append(ANSI.yellow("└─ Approve?"))
        return lines.joined(separator: "\n") + "\n"
    }

    private func printHelp() {
        ui.emit("""
        /help              Show this help
        /quit              Quit
        /clear             Start a new session (the history stays in the app)
        /mode <mode>       Change the mode (explore|edit|command|auto_command, before the first message)
        /cancel            Cancel the running turn
        /continue          Continue a turn stopped at the tool-round limit
        Ctrl+C             During a turn: cancel / idle: press twice to quit
        Esc                Clear the input box
        Newline            Shift+Enter (needs a key mapping) / Ctrl+J / \\+Enter at end of line
        Send               Enter

        An unregistered folder is used once you trust it (asked on the first run,
        or pass --trust). The answers are in trusted_folders.yaml in the app's
        config directory.

        """)
    }

    private func formatBytes(_ bytes: Int) -> String {
        bytes < 1024 ? "\(bytes)B" : String(format: "%.1fKB", Double(bytes) / 1024)
    }
}
