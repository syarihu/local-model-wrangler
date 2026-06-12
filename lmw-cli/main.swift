import Foundation
import LMWProtocol

// lmw — terminal front-end for local-model-wrangler.
//
// The Mac app must be running (Docker Desktop model): it owns the LLM server,
// the agent loop, tools, approval, and the session list. This binary is a thin
// client over the app's Unix domain socket.

let arguments = CommandLine.arguments.dropFirst()
var requestedMode: String?

var iterator = arguments.makeIterator()
while let arg = iterator.next() {
    switch arg {
    case "--mode", "-m":
        guard let value = iterator.next() else {
            fputs("--mode には値が必要です (explore|edit|command|auto_command)\n", stderr)
            exit(2)
        }
        requestedMode = value
    case "--version":
        print("lmw protocol v\(LMWProtocol.version)")
        exit(0)
    case "--help", "-h":
        print("""
        usage: lmw [--mode explore|edit|command|auto_command]

        local-model-wrangler の Mac アプリに接続して、ターミナルからチャットします。
        アプリが起動している必要があります。カレントディレクトリが探索対象に
        登録されていれば、そのリポジトリがセッションのターゲットになります。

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

let repl = Repl(client: client, initialMode: requestedMode)

// Ctrl+C is a REPL action (cancel turn / double-tap quit), not process kill.
signal(SIGINT, SIG_IGN)
let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigintSource.setEventHandler {
    Task { await repl.handleSigint() }
}

sigintSource.resume()

/// stdin lines on a dedicated thread; readLine blocks.
let inputLines = AsyncStream<String> { continuation in
    Thread {
        while let line = readLine(strippingNewline: true) {
            continuation.yield(line)
        }
        continuation.finish()
    }.start()
}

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
            fputs("\n接続が終了しました（アプリが終了した可能性があります）\n", stderr)
            return 1
        }
        await repl.handle(event)
        if await repl.quitting {
            return 1
        }
    }

    let inputTask = Task {
        for await line in inputLines {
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

    if await repl.quitting {
        return 0
    }
    fputs("\n接続が終了しました（アプリが終了した可能性があります）\n", stderr)
    return 1
}

exit(await runREPL())
