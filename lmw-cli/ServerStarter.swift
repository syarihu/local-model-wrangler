import Foundation
import LMWProtocol

/// Why `lmw` could not get the app or the server ready.
struct StartupFailure: Error {
    /// `reason` in `--format json`.
    var reason: String
    var message: String

    static func app(_ message: String) -> Self {
        .init(reason: "app_start_failed", message: message)
    }

    static func server(_ message: String) -> Self {
        .init(reason: "server_start_failed", message: message)
    }

    func report(format: OutputFormat, mode: String?) {
        fputs(ServerStarter.printableLines(message) + "\n", stderr)
        guard format == .json else { return }
        let result = OneShotResult(
            text: "",
            reason: reason,
            pendingContinuation: false,
            continuations: 0,
            mode: mode ?? "",
            targets: [],
            error: message
        )
        print(result.encodedJSON())
    }
}

/// Starts or waits for the chat server through the app, which is the only one
/// that launches it. Questions and progress go to stderr.
enum ServerStarter {
    typealias EventIterator = AsyncStream<CLIServerMessage>.Iterator

    private static let helloTimeout: TimeInterval = 30
    /// Longer than the app's own limit, so that its reason arrives first.
    private static let ensureTimeout: TimeInterval = 330

    enum Outcome {
        case ready(CLIServerMessage.HelloOK)
        case leftStopped(CLIServerMessage.HelloOK)
        case failed(StartupFailure)
    }

    /// Opens the app and readies the server over a connection of its own, before
    /// the session starts. nil to carry on.
    static func prepare(startRequested: Bool, canAsk: Bool) async -> StartupFailure? {
        let client: LMWClient
        switch await AppLauncher.connect() {
        case let .success(connected): client = connected
        case let .failure(failure): return failure
        }
        var events = client.events.makeAsyncIterator()
        let outcome: Outcome
        switch await hello(client, &events) {
        case let .success(hello):
            outcome = await ensure(client, &events, hello: hello, startRequested: startRequested, canAsk: canAsk)
        case let .failure(failure):
            outcome = .failed(failure)
        }
        // No `bye` after a failure: the connection may already be closed.
        if case let .failed(failure) = outcome {
            client.close()
            return failure
        }
        await client.send(.bye)
        client.close()
        return nil
    }

    static func hello(
        _ client: LMWClient,
        _ events: inout EventIterator
    ) async -> Result<CLIServerMessage.HelloOK, StartupFailure> {
        await request(
            .hello(.init(
                protocolVersion: LMWProtocol.version,
                cwd: FileManager.default.currentDirectoryPath,
                pid: ProcessInfo.processInfo.processIdentifier
            )),
            client,
            &events,
            timeout: helloTimeout,
            failure: StartupFailure.app,
            timeoutMessage: "The app did not respond"
        )
    }

    /// `events` is the caller's iterator: the stream has a single consumer.
    static func ensure(
        _ client: LMWClient,
        _ events: inout EventIterator,
        hello: CLIServerMessage.HelloOK,
        startRequested: Bool,
        canAsk: Bool
    ) async -> Outcome {
        let startIfStopped: Bool
        switch ServerStartPolicy.action(
            serverRunning: hello.serverRunning,
            serverStatus: hello.serverStatus,
            startRequested: startRequested,
            canAsk: canAsk
        ) {
        case .proceed:
            return .ready(hello)
        case .leaveStopped:
            return .leftStopped(hello)
        case .unsupported:
            return .failed(.init(
                reason: "server_start_unsupported",
                message: "This version of the app cannot start the server from lmw. "
                    + "Update the app, or start the server from its menu bar."
            ))
        case .ask:
            guard ask(modelName: hello.modelName) else { return .leftStopped(hello) }
            startIfStopped = true
        case .start:
            startIfStopped = true
        case .wait:
            startIfStopped = startRequested
        }

        let progress = showProgress()
        let result = await request(
            .ensureServer(.init(startIfStopped: startIfStopped)),
            client,
            &events,
            timeout: ensureTimeout,
            failure: StartupFailure.server,
            timeoutMessage: "The app did not report the server as ready in time"
        )
        progress.cancel()
        await progress.value
        switch result {
        case let .success(ready):
            return ready.serverRunning ? .ready(ready) : .failed(.server("The server was stopped"))
        case let .failure(failure): return .failed(failure)
        }
    }

    /// Sends `message` and awaits its `hello_ok`. An app that never replies gets
    /// the connection closed after `timeout`, which ends the event stream.
    private static func request(
        _ message: CLIClientMessage,
        _ client: LMWClient,
        _ events: inout EventIterator,
        timeout: TimeInterval,
        failure: (String) -> StartupFailure,
        timeoutMessage: String
    ) async -> Result<CLIServerMessage.HelloOK, StartupFailure> {
        let timer = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            } catch {
                return false
            }
            client.close()
            return true
        }
        await client.send(message)
        let result = await awaitHelloOK(&events, failure: failure)
        timer.cancel()
        if await timer.value, case .failure = result { return .failure(failure(timeoutMessage)) }
        return result
    }

    /// The next `hello_ok`, or why none is coming.
    private static func awaitHelloOK(
        _ events: inout EventIterator,
        failure: (String) -> StartupFailure
    ) async -> Result<CLIServerMessage.HelloOK, StartupFailure> {
        while let event = await events.next() {
            switch event {
            case let .helloOK(payload): return .success(payload)
            case let .error(error): return .failure(failure(error.message))
            case .sessionClosed: return .failure(failure("The app quit"))
            default: continue
            }
        }
        return .failure(failure("The connection ended (the app may have quit)"))
    }

    private static func showProgress() -> Task<Void, Never> {
        let hint = "(Ctrl+C stops waiting; the app keeps loading)"
        let start = ProcessInfo.processInfo.systemUptime
        return Task {
            // Stay silent when the server turns out to be ready.
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard isatty(STDERR_FILENO) == 1 else {
                if !Task.isCancelled {
                    fputs("Waiting for the model to load… \(hint)\n", stderr)
                }
                return
            }
            if Task.isCancelled { return }
            while !Task.isCancelled {
                let elapsed = Int(ProcessInfo.processInfo.systemUptime - start)
                fputs("\r\u{1B}[2KLoading the model… \(elapsed)s \(hint)", stderr)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            fputs("\r\u{1B}[2K", stderr)
        }
    }

    // MARK: - Question

    private static func ask(modelName: String) -> Bool {
        let model = Repl.printable((modelName as NSString).lastPathComponent)
        while true {
            fputs("The LLM server is stopped (model: \(model)). Start it? [y/n] ", stderr)
            guard let line = readAnswerLine() else {
                fputs("\n", stderr)
                return false
            }
            if let answer = answer(line) { return answer }
        }
    }

    static func answer(_ line: String) -> Bool? {
        switch line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "y", "yes": true
        case "n", "no": false
        default: nil
        }
    }

    /// Reads a byte at a time so that input typed ahead stays on the descriptor
    /// for the REPL. nil at EOF.
    private static func readAnswerLine() -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while true {
            let count = read(STDIN_FILENO, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { return nil }
            if byte == 0x0A { return String(bytes: bytes, encoding: .utf8) ?? "" }
            bytes.append(byte)
        }
    }

    // MARK: - Wording

    /// `Repl.printable` for text that has line breaks of its own.
    static func printableLines(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { Repl.printable(String($0)) }
            .joined(separator: "\n")
    }

    /// The banner line for a session whose server is not running.
    static func stoppedNotice(serverStatus: String?) -> String {
        switch serverStatus {
        case "starting":
            "The LLM server is still loading the model."
        case nil:
            "The LLM server is stopped. Start it from the app's menu bar."
        default:
            "The LLM server is stopped. Start it from the app's menu bar, or restart lmw with --start-server."
        }
    }

    /// Added here rather than by the app, so that an older `lmw` is never told
    /// about an option it does not have.
    static func hinted(_ error: CLIServerMessage.ServerError, serverStatus: String?) -> String {
        guard error.code == "server_not_running", serverStatus != nil else { return error.message }
        return error.message + ". Running lmw with --start-server waits for the server, starting it if needed."
    }
}
