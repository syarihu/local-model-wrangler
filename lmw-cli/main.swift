import Foundation
import LMWProtocol

// lmw — terminal front-end for local-model-wrangler.
//
// The Mac app must be running (Docker Desktop model): it owns the LLM server,
// the agent loop, tools, approval, and the session list. This binary is a thin
// client over the app's Unix domain socket.

let arguments = CommandLine.arguments.dropFirst()

// `lmw run <agent>` launches an external agent (Claude Code / Codex) against the
// app-managed server instead of starting the built-in chat. It never returns
// (execs into the agent or exits), so dispatch before the chat-arg parsing.
if arguments.first == "run" {
    await RunAgent.run(arguments: arguments.dropFirst())
}

var requestedMode: String?
var oneShotPrompt: String?
var oneShotTimeoutSeconds: Int?

var iterator = arguments.makeIterator()
while let arg = iterator.next() {
    switch arg {
    case "--mode", "-m":
        guard let value = iterator.next() else {
            fputs("--mode には値が必要です (explore|edit|command|auto_command)\n", stderr)
            exit(2)
        }
        requestedMode = value
    case "--prompt", "-p":
        guard let value = iterator.next() else {
            fputs("--prompt には値が必要です\n", stderr)
            exit(2)
        }
        oneShotPrompt = value
    case "--timeout":
        guard let value = iterator.next(), let secs = Int(value), secs > 0 else {
            fputs("--timeout には正の秒数が必要です\n", stderr)
            exit(2)
        }
        oneShotTimeoutSeconds = secs
    case "--version":
        print("lmw protocol v\(LMWProtocol.version)")
        exit(0)
    case "--help", "-h":
        print("""
        usage: lmw [--mode explore|edit|command|auto_command] [--prompt "..."] [--timeout SECS]
               lmw run <claude|codex> [-- agent-args...]

        local-model-wrangler の Mac アプリに接続して、ターミナルからチャットします。
        アプリが起動している必要があります。カレントディレクトリが探索対象に
        登録されていれば、そのリポジトリがセッションのターゲットになります。

        run サブコマンド: Claude Code / Codex の接続先をアプリ管理のローカルサーバーに
        向けて起動します（ollama run 風）。サーバーが起動していれば、Claude Code 用の
        Anthropic プロキシは必要に応じて自動起動します（モデルの再ロードは不要）。
        `--` 以降の引数はそのままエージェントへ渡します。

        --prompt/-p "..." を渡すと非対話のワンショット実行になります: プロンプトを
        1 回送り、ターン完了まで待って結果を出力し、終了します（ベンチ / スクリプト用）。
        承認要求は自動で拒否されます。

        --timeout SECS  ワンショット時のみ有効。ターンが SECS 秒を超えたらキャンセルを
        送って失敗終了します（暴走 / ハング対策）。

        セッション内コマンドは /help を参照してください。
        """)
        exit(0)
    default:
        fputs("不明な引数: \(arg) (--help で使い方)\n", stderr)
        exit(2)
    }
}

let client = LMWClient()
do {
    try await client.connect()
} catch {
    fputs("""
    local-model-wrangler に接続できません: \(error.localizedDescription)
    Mac アプリが起動しているか確認してください (socket: \(LMWProtocol.socketURL.path))
    """ + "\n", stderr)
    exit(1)
}

/// Claude-code-style UI: input box pinned at the bottom, output stacks above.
/// Falls back to plain line I/O when stdin/stdout is not a TTY (pipes, tests).
/// One-shot mode forces the plain path (no input box) and never reads stdin.
let ui = TerminalUI(forcePlain: oneShotPrompt != nil)
if oneShotPrompt == nil {
    ui.start()
}

let repl = Repl(client: client, ui: ui, initialMode: requestedMode)

// Ctrl+C is a REPL action (cancel turn / double-tap quit), not process kill.
signal(SIGINT, SIG_IGN)
let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigintSource.setEventHandler {
    Task { await repl.handleSigint() }
}

sigintSource.resume()

/// Top-level storage is MainActor-isolated and can't host a mutating async
/// iterator, so the loop body lives in a function with local state.
@MainActor
func runREPL() async -> Int32 {
    guard await repl.start(cwd: FileManager.default.currentDirectoryPath, requestedMode: requestedMode) else {
        return 1
    }

    // Drain handshake events (hello_ok → session_started) before consuming any
    // stdin, so piped input can't race ahead of session creation.
    var eventIterator = client.events.makeAsyncIterator()
    while await !repl.hasSession {
        guard let event = await eventIterator.next() else {
            ui.shutdown()
            fputs("\n接続が終了しました（アプリが終了した可能性があります）\n", stderr)
            return 1
        }
        await repl.handle(event)
        if await repl.quitting {
            ui.shutdown()
            return 1
        }
        // A pre-session non-fatal error (e.g. a rejected `--mode`) sets the
        // one-shot outcome to failed without ever starting a session. Bail here
        // instead of looping forever waiting for a session_started that the
        // server is never going to send.
        if oneShotPrompt != nil, await repl.settled {
            await client.send(.bye)
            client.close()
            ui.shutdown()
            return 1
        }
    }

    // One-shot mode: send the prompt, pump events until the turn settles
    // (a terminal event sets oneShotOutcome), then leave cleanly. No stdin.
    if let prompt = oneShotPrompt {
        await repl.setAutoDenyApprovals(true)
        await repl.handleInput(prompt)
        guard await repl.didStartTurn else {
            // Empty prompt or a local-only slash command: no turn was started,
            // so no server events will arrive. Leave instead of hanging.
            fputs("ワンショットモードにはターンを開始するプロンプトが必要です\n", stderr)
            await client.send(.bye)
            client.close()
            ui.shutdown()
            return 2
        }
        // Optional wall-clock guard: a runaway/stuck turn would otherwise hang
        // the one-shot (and pile a huge response onto the app). On timeout we
        // cancel the turn; if the app doesn't surface turn_done(cancelled) in a
        // short grace window, force the connection closed so we still exit.
        let timeoutTask: Task<Void, Never>? = oneShotTimeoutSeconds.map { secs in
            Task {
                try? await Task.sleep(nanoseconds: UInt64(secs) * 1_000_000_000)
                if Task.isCancelled { return }
                fputs("ワンショットがタイムアウト（\(secs)秒）— ターンをキャンセルします\n", stderr)
                await repl.requestCancel()
                try? await Task.sleep(nanoseconds: 15 * 1_000_000_000)
                if Task.isCancelled { return }
                fputs("キャンセルが時間内に反映されません — 切断します\n", stderr)
                client.close()
            }
        }
        while let event = await eventIterator.next() {
            await repl.handle(event)
            if await repl.settled {
                break
            }
        }
        timeoutTask?.cancel()
        // The loop also exits when the event stream ends (lost connection /
        // app quit / forced close on timeout). In those cases oneShotOutcome is
        // still .pending, so oneShotSucceeded is false and we report failure.
        await client.send(.bye)
        client.close()
        ui.shutdown()
        return await repl.oneShotSucceeded ? 0 : 1
    }

    let inputTask = Task {
        for await line in ui.lines {
            await repl.handleInput(line)
            if await repl.quitting {
                break
            }
        }
        // stdin EOF (Ctrl+D) — leave cleanly.
        await repl.markQuitting()
        await client.send(.bye)
    }

    while let event = await eventIterator.next() {
        await repl.handle(event)
        if await repl.quitting {
            break
        }
    }

    inputTask.cancel()
    client.close()
    ui.shutdown()

    if await repl.quitting {
        return 0
    }
    fputs("\n接続が終了しました（アプリが終了した可能性があります）\n", stderr)
    return 1
}

exit(await runREPL())
