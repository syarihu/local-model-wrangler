import Foundation
import LMWProtocol

// lmw — terminal front-end for local-model-wrangler.
//
// The Mac app owns the LLM server, the agent loop, tools, approval, and the
// session list (Docker Desktop model). This binary is a thin client over the
// app's Unix domain socket that can open the app and ask it to start the server.

let arguments = CommandLine.arguments.dropFirst()

// `lmw run <agent>` launches an external agent (Claude Code / Codex) against the
// app-managed server instead of starting the built-in chat. It never returns
// (execs into the agent or exits), so dispatch before the chat-arg parsing.
if arguments.first == "run" {
    await RunAgent.run(arguments: arguments.dropFirst())
}

var requestedMode: String?
var promptText: String?
var promptFilePath: String?
var readPromptFromStdin = false
var oneShotTimeoutSeconds: Int?
var outputFormat: OutputFormat = .pretty
var maxContinuations = 0
var waitTimeoutSeconds = 0
var trustFolder = false
var startServer = false

// `lmw review` has arguments of its own, and shares the rest with the chat.
var reviewOptions: ReviewOptions?
if arguments.first == "review" {
    switch ReviewOptions.parse(Array(arguments.dropFirst())) {
    case let .run(options):
        reviewOptions = options
        requestedMode = "explore"
        outputFormat = options.format
        trustFolder = options.trust
        startServer = options.startServer
    case .help:
        print(ReviewOptions.usage)
        exit(0)
    case let .usageError(message):
        fputs(message + "\n", stderr)
        exit(2)
    }
}

var iterator = (reviewOptions == nil ? arguments : []).makeIterator()
while let arg = iterator.next() {
    switch arg {
    case "--mode", "-m":
        guard let value = iterator.next() else {
            fputs("--mode requires a value (explore|edit|command|auto_command)\n", stderr)
            exit(2)
        }
        requestedMode = value
    case "--prompt", "-p":
        guard let value = iterator.next() else {
            fputs("--prompt requires a value\n", stderr)
            exit(2)
        }
        promptText = value
    case "--prompt-file":
        guard let value = iterator.next() else {
            fputs("--prompt-file requires a path\n", stderr)
            exit(2)
        }
        promptFilePath = value
    case "--stdin":
        readPromptFromStdin = true
    case "--trust":
        trustFolder = true
    case "--start-server":
        startServer = true
    case "--format":
        guard let value = iterator.next(), let parsed = OutputFormat(rawValue: value) else {
            fputs("--format requires a value (pretty|plain|json)\n", stderr)
            exit(2)
        }
        outputFormat = parsed
    case "--max-continuations":
        guard let value = iterator.next(), let count = Int(value), count >= 0 else {
            fputs("--max-continuations requires a non-negative integer\n", stderr)
            exit(2)
        }
        maxContinuations = count
    case "--wait-timeout":
        guard let value = iterator.next(), let secs = Int(value), secs >= 0 else {
            fputs("--wait-timeout requires a non-negative number of seconds\n", stderr)
            exit(2)
        }
        waitTimeoutSeconds = secs
    case "--timeout":
        guard let value = iterator.next(), let secs = Int(value), secs > 0 else {
            fputs("--timeout requires a positive number of seconds\n", stderr)
            exit(2)
        }
        oneShotTimeoutSeconds = secs
    case "--version":
        print("lmw protocol v\(LMWProtocol.version)")
        exit(0)
    case "--help", "-h":
        print("""
        usage: lmw [--mode explore|edit|command|auto_command]
                   [--prompt "..." | --prompt-file PATH] [--stdin]
                   [--format pretty|plain|json] [--max-continuations N]
                   [--wait-timeout SECS] [--timeout SECS] [--trust] [--start-server]
               lmw review [base] [--uncommitted] (lmw review --help)
               lmw run [--start-server] <claude|codex> [-- agent-args...]

        Connects to the local-model-wrangler Mac app and chats from the terminal.
        lmw opens the app if it is not running. At a terminal it asks before having
        the app start a stopped LLM server. If the current directory is a registered
        exploration target, that repository becomes the session's target.
        Otherwise the git root (or the current directory outside a repository) is
        used for that session once you trust it; lmw asks on the first run and
        remembers the answer. The home directory and above are never used.

        --start-server  Has the app start the LLM server without asking, then waits
        until the model has loaded. One-shot runs and runs with piped input never
        start the server without it. Put it before the agent name with `lmw run`.
        Stop the server from the app's menu bar.

        --trust  Trusts the current folder without asking. With a terminal the
        answer is remembered; in one-shot or piped runs it holds for that run.
        Without it those runs never ask: they are limited to explore mode, with
        git off, and --mode edit or above is refused.

        review subcommand: reviews the changes of the current branch (base...HEAD),
        or the uncommitted ones, and stays in the chat at a terminal.

        run subcommand: launches Claude Code / Codex pointed at the local server the
        app manages (in the spirit of `ollama run`). While the server is up, the
        Anthropic proxy Claude Code needs starts on demand, with no model reload.
        Arguments after `--` are passed through to the agent untouched.

        --prompt/-p "..." runs one non-interactive shot: it sends the prompt once,
        waits for the turn to finish, prints the result and exits (for benchmarks
        and scripts). Approval requests are denied automatically.

        --prompt-file PATH  Reads the one-shot prompt from a UTF-8 file.

        --stdin             Reads prompt content from stdin and enables one-shot
        mode. When combined with --prompt or --prompt-file, stdin is appended after
        a blank line (useful for `git diff | lmw -m explore -p "Review" --stdin`).

        --format pretty|plain|json  Output format for one-shot mode (default: pretty).
        plain prints only the final assistant reply on stdout (no wrapping, banner,
        or footer) and writes diagnostics to stderr. json prints a single structured
        JSON object on stdout and writes diagnostics to stderr.

        --max-continuations N  In one-shot mode, automatically send continue_turn up
        to N times when the turn stops at the tool-round limit (default: 0).

        --wait-timeout SECS  In one-shot mode, wait and retry with backoff up to
        SECS seconds when another turn is running in the app (default: 0, fail
        immediately with reason=busy).

        --timeout SECS  Only meaningful in one-shot mode. If the turn runs longer
        than SECS, sends a cancel and exits with a failure (guards against a runaway
        or hung turn). The wait for the server to start does not count.

        For the in-session commands, see /help.
        """)
        exit(0)
    default:
        fputs("Unknown argument: \(arg) (--help for usage)\n", stderr)
        exit(2)
    }
}

if promptText != nil, promptFilePath != nil {
    fputs("--prompt and --prompt-file cannot be used together\n", stderr)
    exit(2)
}

var oneShotPrompt: String?
if let path = promptFilePath {
    do {
        oneShotPrompt = try String(contentsOfFile: path, encoding: .utf8)
    } catch {
        fputs("Failed to read --prompt-file '\(path)': \(error.localizedDescription)\n", stderr)
        exit(2)
    }
} else if let promptText {
    oneShotPrompt = promptText
}

if readPromptFromStdin {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard let stdinText = String(data: data, encoding: .utf8) else {
        fputs("Failed to decode stdin as UTF-8\n", stderr)
        exit(2)
    }
    if let existing = oneShotPrompt, !existing.isEmpty {
        oneShotPrompt = stdinText.isEmpty ? existing : existing + "\n\n" + stdinText
    } else {
        oneShotPrompt = stdinText
    }
    if (oneShotPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        fputs("--stdin received empty input and no prompt was provided\n", stderr)
        exit(2)
    }
}

if outputFormat != .pretty, oneShotPrompt == nil, reviewOptions == nil {
    fputs("--format \(outputFormat.rawValue) requires one-shot mode (--prompt, --prompt-file, or --stdin)\n", stderr)
    exit(2)
}

let isOneShot = oneShotPrompt != nil
/// Nobody is there to type: a one-shot, or a review that prints and exits.
let isBatch = isOneShot || (reviewOptions != nil
    && (outputFormat != .pretty || isatty(STDIN_FILENO) != 1 || isatty(STDOUT_FILENO) != 1))

@MainActor
func report(_ failure: StartupFailure) {
    guard let reviewOptions else {
        failure.report(format: outputFormat, mode: requestedMode)
        return
    }
    ReviewCommand.reportFailure(
        .init(reason: failure.reason, message: failure.message),
        format: reviewOptions.format,
        ui: nil
    )
}

/// Done before the REPL takes over the terminal, while Ctrl+C still just quits.
let canAsk = !isBatch && isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1
if startServer || canAsk, let failure = await ServerStarter.prepare(startRequested: startServer, canAsk: canAsk) {
    report(failure)
    exit(1)
}

let client: LMWClient
switch await AppLauncher.connect() {
case let .success(connected):
    client = connected
case let .failure(failure):
    report(failure)
    exit(1)
}

/// Claude-code-style UI: input box pinned at the bottom, output stacks above.
/// Falls back to plain line I/O when stdin/stdout is not a TTY (pipes, tests).
/// One-shot mode forces the plain path (no input box) and never reads stdin
/// interactively.
let ui = TerminalUI(forcePlain: isBatch)
if !isBatch {
    ui.start()
}

let repl = Repl(
    client: client,
    ui: ui,
    initialMode: requestedMode,
    trust: ui.interactive
        ? (trustFolder ? "allow" : "ask")
        : (trustFolder ? "allow_once" : "explore_only"),
    outputFormat: outputFormat,
    maxContinuations: maxContinuations,
    waitTimeoutSeconds: waitTimeoutSeconds
)

// Ctrl+C is a REPL action (cancel turn / double-tap quit), not process kill.
signal(SIGINT, SIG_IGN)
let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigintSource.setEventHandler {
    Task { await repl.handleSigint() }
}

sigintSource.resume()

@MainActor
func consumeInput() -> Task<Void, Never> {
    Task {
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
}

/// The review's report when the app refused or dropped the session before it
/// started. A plain quit reports nothing.
@MainActor
func reportStartFailure(connectionEnded: Bool = false) async {
    let rejected = await repl.rejected
    guard let reviewOptions, connectionEnded || rejected else { return }
    if connectionEnded {
        await repl.reviewConnectionEnded()
    }
    await ReviewCommand.reportFailure(repl.reviewFailure, format: reviewOptions.format, ui: ui)
}

@MainActor
func startOneShotTimeout(seconds: Int) -> Task<Void, Never> {
    Task {
        try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
        if Task.isCancelled { return }
        fputs("One-shot timed out (\(seconds)s) — cancelling the turn\n", stderr)
        await repl.requestCancel(timedOut: true)
        try? await Task.sleep(nanoseconds: 15 * 1_000_000_000)
        if Task.isCancelled { return }
        fputs("The cancel did not take effect in time — disconnecting\n", stderr)
        client.close()
    }
}

/// Returns the exit status after a review, or nil to go on to the chat.
@MainActor
func leaveReview(status: Int32) async -> Int32? {
    let lost = await repl.reviewConnectionLost
    if isBatch || lost {
        await client.send(.bye)
        client.close()
        ui.shutdown()
        return lost && !isBatch ? 1 : status
    }
    if await !repl.quitting {
        await repl.endReview()
    }
    return nil
}

/// Top-level storage is MainActor-isolated and can't host a mutating async
/// iterator, so the loop body lives in a function with local state.
@MainActor
func runREPL() async -> Int32 {
    await repl.setReviewing(reviewOptions != nil)
    guard await repl.start(cwd: FileManager.default.currentDirectoryPath, requestedMode: requestedMode) else {
        return 1
    }

    // Drain handshake events (hello_ok → session_started) before consuming any
    // stdin, so piped input can't race ahead of session creation.
    var eventIterator = client.events.makeAsyncIterator()

    // `ui.lines` gets one consumer. At a terminal it runs from the start, so a
    // line typed before the trust question appears goes back to the input box
    // instead of being taken as the answer.
    var inputTask = ui.interactive ? consumeInput() : nil

    while await !repl.hasSession {
        guard let event = await eventIterator.next() else {
            // Quitting at the trust question closes the connection too.
            if await repl.quitting {
                ui.shutdown()
                return 0
            }
            if isOneShot {
                await repl.finalizeOneShotOutput(connectionEnded: true)
            }
            await reportStartFailure(connectionEnded: true)
            ui.shutdown()
            fputs("\nThe connection ended (the app may have quit)\n", stderr)
            return 1
        }
        await repl.handle(event)
        if await repl.quitting {
            if isOneShot {
                await repl.finalizeOneShotOutput()
            }
            await reportStartFailure()
            ui.shutdown()
            return await repl.rejected ? 1 : 0
        }
        // The app can close the session before it started; no session_started
        // is coming then.
        if isOneShot, await repl.settled {
            await repl.finalizeOneShotOutput()
            await client.send(.bye)
            client.close()
            ui.shutdown()
            return 1
        }
    }

    if let reviewOptions {
        var session = LiveReviewSession(repl: repl, events: eventIterator)
        let status = await ReviewCommand.run(reviewOptions, session: &session, ui: ui)
        eventIterator = session.events
        if let exitStatus = await leaveReview(status: status) {
            return exitStatus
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
            fputs("One-shot mode needs a prompt to start the turn\n", stderr)
            await client.send(.bye)
            client.close()
            ui.shutdown()
            return 2
        }
        // Optional wall-clock guard: a runaway/stuck turn would otherwise hang
        // the one-shot (and pile a huge response onto the app). On timeout we
        // cancel the turn; if the app doesn't surface turn_done(cancelled) in a
        // short grace window, force the connection closed so we still exit.
        let timeoutTask = oneShotTimeoutSeconds.map(startOneShotTimeout)
        var connectionEnded = false
        while true {
            guard let event = await eventIterator.next() else {
                connectionEnded = true
                break
            }
            await repl.handle(event)
            if await repl.settled {
                break
            }
        }
        timeoutTask?.cancel()
        await repl.finalizeOneShotOutput(connectionEnded: connectionEnded)
        // The loop also exits when the event stream ends (lost connection /
        // app quit / forced close on timeout). In those cases oneShotOutcome is
        // still .pending, so oneShotSucceeded is false and we report failure.
        await client.send(.bye)
        client.close()
        ui.shutdown()
        return await repl.oneShotSucceeded ? 0 : 1
    }

    if inputTask == nil {
        inputTask = consumeInput()
    }

    while let event = await eventIterator.next() {
        await repl.handle(event)
        if await repl.quitting {
            break
        }
    }

    inputTask?.cancel()
    client.close()
    ui.shutdown()

    if await repl.quitting {
        return await repl.rejected ? 1 : 0
    }
    fputs("\nThe connection ended (the app may have quit)\n", stderr)
    return 1
}

exit(await runREPL())
