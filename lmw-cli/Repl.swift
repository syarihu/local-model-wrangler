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

/// REPL state machine. All terminal output and all client sends are routed
/// through this actor; rendering goes through TerminalUI, which keeps the
/// input box pinned at the bottom while output stacks up above it.
actor Repl {
    enum State {
        case idle
        case streaming
        case awaitingApproval(id: UUID)
        case awaitingDenyMessage(id: UUID)
    }

    private let client: LMWClient
    private let ui: TerminalUI
    private var state: State = .idle
    private var sessionID: UUID?
    private var currentMode: String
    private var targetsLabel = ""
    /// App-defined slash commands (from session_started); invocations are sent
    /// as plain user_messages and expanded by the bridge.
    private var serverCommandNames: Set<String> = []
    private var lastSigint: Date?

    private static let builtinSuggestions: [TerminalUI.Suggestion] = [
        .init(name: "help", argumentHint: "", description: "ヘルプを表示"),
        .init(name: "clear", argumentHint: "", description: "新しいセッションを開始"),
        .init(name: "mode", argumentHint: "<mode>", description: "モード変更（送信前のみ）"),
        .init(name: "continue", argumentHint: "", description: "止まったターンの続行"),
        .init(name: "cancel", argumentHint: "", description: "実行中ターンのキャンセル"),
        .init(name: "quit", argumentHint: "", description: "終了")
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
        quitting = true
    }

    init(client: LMWClient, ui: TerminalUI, initialMode: String?) {
        self.client = client
        self.ui = ui
        currentMode = initialMode ?? ""
    }

    // MARK: - Lifecycle

    /// Handshake + first session. Returns false on fatal failure.
    func start(cwd: String, requestedMode: String?) async -> Bool {
        ui.setStatus("接続中…")
        await client.send(.hello(.init(
            protocolVersion: LMWProtocol.version,
            cwd: cwd,
            pid: ProcessInfo.processInfo.processIdentifier
        )))
        await client.send(.startSession(.init(mode: requestedMode, cwd: cwd)))
        return true
    }

    /// Restore the terminal before the process exits.
    func shutdownUI() {
        ui.shutdown()
    }

    // MARK: - Status line

    private func refreshStatus() {
        switch state {
        case .idle:
            var parts = ["mode: \(currentMode)"]
            if !targetsLabel.isEmpty {
                parts.append("target: \(targetsLabel)")
            }
            parts.append("/help")
            parts.append("Ctrl+C ×2 で終了")
            ui.setStatus(parts.joined(separator: " · "))
        case .streaming:
            ui.setStatus("応答を生成中… · Ctrl+C で中断 · 入力は次のメッセージとして保持されます")
        case .awaitingApproval:
            ui.setStatus("[y] 承認 · [n] 拒否 · [m] 理由を付けて拒否")
        case .awaitingDenyMessage:
            ui.setStatus("拒否理由を入力して Enter（空 Enter で理由なし拒否）")
        }
    }

    private func transition(to newState: State) {
        state = newState
        refreshStatus()
    }

    // MARK: - Server events

    func handle(_ event: CLIServerMessage) async {
        switch event {
        case let .helloOK(p):
            var line = "local-model-wrangler に接続しました (model: \(p.modelName))"
            if !p.serverRunning {
                line += ANSI.yellow(" — LLM サーバーは停止中です。アプリのメニューから起動してください")
            }
            ui.emit(ANSI.dim(line) + "\n")

        case let .sessionStarted(p):
            sessionID = p.sessionId
            currentMode = p.mode
            targetsLabel = p.targets.joined(separator: ", ")
            let serverCommands = p.slashCommands ?? []
            serverCommandNames = Set(serverCommands.map(\.name))
            ui.setSuggestionSource(Self.builtinSuggestions + serverCommands.map {
                .init(
                    name: $0.name,
                    argumentHint: $0.argumentHint ?? "",
                    description: [$0.description, "(\($0.scope))"].compactMap { $0 }.joined(separator: " ")
                )
            })
            let targets = p.targets.isEmpty
                ? ANSI.yellow("なし（このディレクトリは探索対象に未登録。リポジトリツールは無効）")
                : p.targets.joined(separator: ", ")
            ui.emit(ANSI.dim("session: \(p.sessionId.uuidString.lowercased().prefix(8)) / mode: \(p.mode) / target: \(targets)") + "\n")
            transition(to: .idle)

        case .turnStarted:
            transition(to: .streaming)

        case let .textDelta(p):
            ui.emit(p.text)

        case .assistantDone:
            ui.emit("\n")

        case let .toolCallStarted(p):
            let args = p.arguments.replacingOccurrences(of: "\n", with: " ")
            ui.emit(ANSI.dim("⚙ \(p.name)(\(String(args.prefix(120))))") + "\n")

        case let .toolCallFinished(p):
            if p.isError {
                ui.emit(ANSI.red("  ↳ error") + ANSI.dim(" \(String(p.resultPreview.prefix(200)))") + "\n")
            } else {
                ui.emit(ANSI.dim("  ↳ ok (\(formatBytes(p.resultBytes)))") + "\n")
            }

        case let .approvalRequest(p):
            transition(to: .awaitingApproval(id: p.approvalId))
            ui.emit(approvalBoxText(p))

        case let .approvalResolved(p):
            switch state {
            case let .awaitingApproval(id) where id == p.approvalId,
                 let .awaitingDenyMessage(id) where id == p.approvalId:
                ui.emit(ANSI.dim("(アプリ側で応答されました)") + "\n")
                transition(to: .streaming)
            default:
                break
            }

        case let .turnDone(p):
            var line = "── \(p.reason)"
            if let ms = p.elapsedMs {
                line += String(format: " (%.1fs)", Double(ms) / 1000)
            }
            ui.emit(ANSI.dim(line) + "\n")
            if p.pendingContinuation {
                ui.emit(ANSI.yellow("ツールラウンド上限に達しました。/continue で続行できます") + "\n")
            }
            transition(to: .idle)

        case let .modeChanged(p):
            currentMode = p.mode
            ui.emit(ANSI.dim("mode: \(p.mode)") + "\n")
            refreshStatus()

        case .busy:
            ui.emit(ANSI.yellow("アプリ側で別のターンが実行中です。完了を待ってから送信してください") + "\n")
            transition(to: .idle)

        case .sessionClosed:
            ui.emit(ANSI.dim("サーバー側からセッションが閉じられました") + "\n")

        case let .error(p):
            ui.emit(ANSI.red("error[\(p.code)]: \(p.message)") + "\n")
            if p.fatal {
                quitting = true
            } else {
                // .error frames are bridge-side request rejections (a turn
                // that never started); in-turn failures arrive as
                // turn_done(reason: error). Roll back the optimistic
                // streaming state so input works again.
                transition(to: .idle)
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
            ui.emit(ANSI.dim("❯ \(line)") + "\n")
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

        ui.emit(ANSI.dim("❯ \(line)") + "\n")

        if trimmed.hasPrefix("/") {
            await handleSlashCommand(trimmed)
            return
        }

        guard let sessionID else {
            ui.emit(ANSI.red("セッションが未開始です") + "\n")
            return
        }
        transition(to: .streaming)
        await client.send(.userMessage(.init(sessionId: sessionID, text: line)))
    }

    private func handleApprovalInput(_ line: String, id: UUID) async {
        switch line.trimmingCharacters(in: .whitespaces).lowercased() {
        case "y", "yes":
            ui.emit(ANSI.dim("❯ y") + "\n")
            transition(to: .streaming)
            await client.send(.approvalResponse(.init(approvalId: id, approved: true, message: nil)))
        case "n", "no", "":
            ui.emit(ANSI.dim("❯ n") + "\n")
            transition(to: .streaming)
            await client.send(.approvalResponse(.init(approvalId: id, approved: false, message: nil)))
        case "m":
            transition(to: .awaitingDenyMessage(id: id))
        default:
            ui.setStatus("y / n / m のいずれかを入力してください")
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
            await client.send(.startSession(.init(
                mode: currentMode.isEmpty ? nil : currentMode,
                cwd: FileManager.default.currentDirectoryPath
            )))
        case "mode":
            if arg.isEmpty {
                ui.emit("現在のモード: \(currentMode)。/mode explore|edit|command|auto_command で変更（送信前のみ）\n")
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
                ui.emit(ANSI.red("不明なコマンド: /\(command)（/help で一覧）") + "\n")
            }
        }
    }

    /// Ctrl+C: cancel the in-flight turn, or double-tap to exit when idle.
    func handleSigint() async {
        switch state {
        case .streaming:
            ui.emit(ANSI.dim("(キャンセル中…)") + "\n")
            await client.send(.cancelTurn)
        case let .awaitingApproval(id), let .awaitingDenyMessage(id):
            // Treat as a deny — same as the app's cancel paths.
            transition(to: .streaming)
            await client.send(.approvalResponse(.init(approvalId: id, approved: false, message: nil)))
        case .idle:
            let now = Date()
            if let last = lastSigint, now.timeIntervalSince(last) < 1.5 {
                quitting = true
                await client.send(.bye)
                ui.shutdown()
                exit(0)
            }
            lastSigint = now
            ui.setStatus("もう一度 Ctrl+C で終了します（/quit でも終了できます）")
        }
    }

    // MARK: - Rendering

    private func approvalBoxText(_ p: CLIServerMessage.ApprovalRequest) -> String {
        var lines: [String] = []
        lines.append(ANSI.yellow("┌─ 承認リクエスト: \(p.toolName)"))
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
        lines.append(ANSI.yellow("└─ 承認しますか？"))
        return lines.joined(separator: "\n") + "\n"
    }

    private func printHelp() {
        ui.emit("""
        /help              このヘルプ
        /quit              終了
        /clear             新しいセッションを開始（履歴はアプリ側に残ります）
        /mode <mode>       モード変更 (explore|edit|command|auto_command, 送信前のみ)
        /cancel            実行中ターンのキャンセル
        /continue          ツールラウンド上限で止まったターンの続行
        Ctrl+C             ターン中: キャンセル / 待機中: 2回で終了
        Esc                入力欄をクリア

        """)
    }

    private func formatBytes(_ bytes: Int) -> String {
        bytes < 1024 ? "\(bytes)B" : String(format: "%.1fKB", Double(bytes) / 1024)
    }
}
