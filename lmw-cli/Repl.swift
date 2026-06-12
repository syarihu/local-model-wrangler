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
}

/// Unbuffered stdout write — needed for token streaming.
func writeOut(_ s: String) {
    fputs(s, stdout)
    fflush(stdout)
}

/// REPL state machine. All terminal output and all client sends are routed
/// through this actor, so streamed tokens and prompts never interleave.
actor Repl {
    enum State {
        case idle
        case streaming
        case awaitingApproval(id: UUID)
        case awaitingDenyMessage(id: UUID)
    }

    private let client: LMWClient
    private var state: State = .idle
    private var sessionID: UUID?
    private var currentMode: String
    private var lastSigint: Date?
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
        quitting = true
    }

    init(client: LMWClient, initialMode: String?) {
        self.client = client
        currentMode = initialMode ?? ""
    }

    // MARK: - Lifecycle

    /// Handshake + first session. Returns false on fatal failure.
    func start(cwd: String, requestedMode: String?) async -> Bool {
        await client.send(.hello(.init(
            protocolVersion: LMWProtocol.version,
            cwd: cwd,
            pid: ProcessInfo.processInfo.processIdentifier
        )))
        await client.send(.startSession(.init(mode: requestedMode, cwd: cwd)))
        return true
    }

    // MARK: - Server events

    /// Returns false when the connection should be considered finished.
    func handle(_ event: CLIServerMessage) async {
        switch event {
        case let .helloOK(p):
            var line = "local-model-wrangler に接続しました (model: \(p.modelName))"
            if !p.serverRunning {
                line += ANSI.yellow(" — LLM サーバーは停止中です。アプリのメニューから起動してください")
            }
            writeOut(ANSI.dim(line) + "\n")

        case let .sessionStarted(p):
            sessionID = p.sessionId
            currentMode = p.mode
            let targets = p.targets.isEmpty
                ? ANSI.yellow("なし（このディレクトリは探索対象に未登録。リポジトリツールは無効）")
                : p.targets.joined(separator: ", ")
            writeOut(ANSI.dim("session: \(p.sessionId.uuidString.lowercased().prefix(8)) / mode: \(p.mode) / target: \(targets)") + "\n")
            prompt()

        case .turnStarted:
            state = .streaming

        case let .textDelta(p):
            writeOut(p.text)

        case .assistantDone:
            writeOut("\n")

        case let .toolCallStarted(p):
            let args = p.arguments.replacingOccurrences(of: "\n", with: " ")
            writeOut(ANSI.dim("⚙ \(p.name)(\(String(args.prefix(120))))") + "\n")

        case let .toolCallFinished(p):
            if p.isError {
                writeOut(ANSI.red("  ↳ error") + ANSI.dim(" \(String(p.resultPreview.prefix(200)))") + "\n")
            } else {
                writeOut(ANSI.dim("  ↳ ok (\(formatBytes(p.resultBytes)))") + "\n")
            }

        case let .approvalRequest(p):
            state = .awaitingApproval(id: p.approvalId)
            printApprovalBox(p)

        case let .approvalResolved(p):
            if case let .awaitingApproval(id) = state, id == p.approvalId {
                writeOut(ANSI.dim("(アプリ側で応答されました)") + "\n")
                state = .streaming
            } else if case let .awaitingDenyMessage(id) = state, id == p.approvalId {
                writeOut(ANSI.dim("(アプリ側で応答されました)") + "\n")
                state = .streaming
            }

        case let .turnDone(p):
            state = .idle
            var line = "── \(p.reason)"
            if let ms = p.elapsedMs {
                line += String(format: " (%.1fs)", Double(ms) / 1000)
            }
            writeOut(ANSI.dim(line) + "\n")
            if p.pendingContinuation {
                writeOut(ANSI.yellow("ツールラウンド上限に達しました。/continue で続行できます") + "\n")
            }
            prompt()

        case let .modeChanged(p):
            currentMode = p.mode
            writeOut(ANSI.dim("mode: \(p.mode)") + "\n")
            prompt()

        case .busy:
            state = .idle
            writeOut(ANSI.yellow("アプリ側で別のターンが実行中です。完了を待ってから送信してください") + "\n")
            prompt()

        case .sessionClosed:
            writeOut(ANSI.dim("サーバー側からセッションが閉じられました") + "\n")

        case let .error(p):
            writeOut(ANSI.red("error[\(p.code)]: \(p.message)") + "\n")
            if p.fatal {
                quitting = true
            } else {
                // .error frames are bridge-side request rejections (a turn
                // that never started); in-turn failures arrive as
                // turn_done(reason: error). Roll back the optimistic
                // streaming state so input works again.
                state = .idle
                prompt()
            }
        }
    }

    // MARK: - User input

    func handleInput(_ line: String) async {
        switch state {
        case let .awaitingApproval(id):
            await handleApprovalInput(line, id: id)
            return
        case let .awaitingDenyMessage(id):
            let message = line.trimmingCharacters(in: .whitespacesAndNewlines)
            state = .streaming
            await client.send(.approvalResponse(.init(
                approvalId: id,
                approved: false,
                message: message.isEmpty ? nil : message
            )))
            return
        case .streaming:
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                writeOut(ANSI.dim("(応答の生成中です。中断するには Ctrl+C)") + "\n")
            }
            return
        case .idle:
            break
        }

        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            prompt()
            return
        }

        if trimmed.hasPrefix("/") {
            await handleSlashCommand(trimmed)
            return
        }

        guard let sessionID else {
            writeOut(ANSI.red("セッションが未開始です") + "\n")
            prompt()
            return
        }
        state = .streaming
        await client.send(.userMessage(.init(sessionId: sessionID, text: line)))
    }

    private func handleApprovalInput(_ line: String, id: UUID) async {
        switch line.trimmingCharacters(in: .whitespaces).lowercased() {
        case "y", "yes":
            state = .streaming
            await client.send(.approvalResponse(.init(approvalId: id, approved: true, message: nil)))
        case "n", "no", "":
            state = .streaming
            await client.send(.approvalResponse(.init(approvalId: id, approved: false, message: nil)))
        case "m":
            state = .awaitingDenyMessage(id: id)
            writeOut(ANSI.bold("拒否理由 (LLM に伝えるメッセージ): "))
        default:
            writeOut(ANSI.bold("[y]承認 [n]拒否 [m]理由を付けて拒否 ❯ "))
        }
    }

    private func handleSlashCommand(_ input: String) async {
        let parts = input.dropFirst().split(separator: " ", maxSplits: 1)
        let command = parts.first.map(String.init) ?? ""
        let arg = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch command {
        case "help":
            printHelp()
            prompt()
        case "quit", "exit", "q":
            quitting = true
            await client.send(.bye)
        case "clear":
            await client.send(.startSession(.init(
                mode: currentMode.isEmpty ? nil : currentMode,
                cwd: FileManager.default.currentDirectoryPath
            )))
        case "mode":
            if arg.isEmpty {
                writeOut("現在のモード: \(currentMode)。/mode explore|edit|command|auto_command で変更（送信前のみ）\n")
                prompt()
            } else {
                await client.send(.setMode(.init(mode: arg)))
            }
        case "cancel":
            await client.send(.cancelTurn)
            prompt()
        case "continue":
            state = .streaming
            await client.send(.continueTurn)
        default:
            writeOut(ANSI.red("不明なコマンド: /\(command)（/help で一覧）") + "\n")
            prompt()
        }
    }

    /// Ctrl+C: cancel the in-flight turn, or double-tap to exit when idle.
    func handleSigint() async {
        switch state {
        case .streaming:
            writeOut("\n" + ANSI.dim("(キャンセル中…)") + "\n")
            await client.send(.cancelTurn)
        case let .awaitingApproval(id), let .awaitingDenyMessage(id):
            // Treat as a deny — same as the app's cancel paths.
            state = .streaming
            await client.send(.approvalResponse(.init(approvalId: id, approved: false, message: nil)))
            writeOut("\n")
        case .idle:
            let now = Date()
            if let last = lastSigint, now.timeIntervalSince(last) < 1.5 {
                quitting = true
                await client.send(.bye)
                writeOut("\n")
                exit(0)
            }
            lastSigint = now
            writeOut("\n" + ANSI.dim("(もう一度 Ctrl+C で終了。/quit でも終了できます)") + "\n")
            prompt()
        }
    }

    // MARK: - Rendering

    private func prompt() {
        writeOut(ANSI.bold("❯ "))
    }

    private func printApprovalBox(_ p: CLIServerMessage.ApprovalRequest) {
        var lines: [String] = []
        lines.append(ANSI.yellow("┌─ 承認リクエスト: \(p.toolName)"))
        if !p.title.isEmpty { lines.append(ANSI.yellow("│ ") + ANSI.bold(p.title)) }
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
        lines.append(ANSI.yellow("└─ ") + ANSI.bold("[y]承認 [n]拒否 [m]理由を付けて拒否 ❯ "))
        writeOut("\n" + lines.joined(separator: "\n"))
    }

    private func printHelp() {
        writeOut("""
        /help              このヘルプ
        /quit              終了
        /clear             新しいセッションを開始（履歴はアプリ側に残ります）
        /mode <mode>       モード変更 (explore|edit|command|auto_command, 送信前のみ)
        /cancel            実行中ターンのキャンセル
        /continue          ツールラウンド上限で止まったターンの続行
        Ctrl+C             ターン中: キャンセル / 待機中: 2回で終了

        """)
    }

    private func formatBytes(_ bytes: Int) -> String {
        bytes < 1024 ? "\(bytes)B" : String(format: "%.1fKB", Double(bytes) / 1024)
    }
}
