import Foundation
import LMWProtocol

// `lmw run <agent>` — launches an external coding agent (Claude Code / Codex)
// pointed at the LLM server that the Mac app manages, ollama-run style.
//
// Flow: connect to the app's socket (opening the app if needed), do the hello
// handshake, have the app start or finish loading the server if needed, inject
// the matching env vars, then `execvp` into the agent so this process is
// replaced (no relaying — the agent talks to the local server directly). For
// Claude Code, ask the app to ensure the Anthropic proxy is up (no model
// reload) before launching.
enum RunAgent {
    /// `arguments` is everything after the `run` token, i.e.
    /// `[--start-server] <agent> [-- args]`.
    static func run(arguments: ArraySlice<String>) async -> Never {
        var arguments = arguments
        var startServer = false
        while arguments.first == "--start-server" {
            startServer = true
            arguments = arguments.dropFirst()
        }
        guard let agentName = arguments.first else {
            fputs("usage: lmw run [--start-server] <claude|codex> [-- agent-args...]\n", stderr)
            exit(2)
        }
        // Checked up front so that a typo never starts the server.
        guard ["claude", "claude-code", "codex"].contains(agentName) else {
            fputs("Unsupported agent: \(agentName) (supported: claude, codex)\n", stderr)
            exit(2)
        }
        // Pass everything after the agent name through to the agent. A single
        // leading `--` separator is optional and dropped.
        var passthrough = Array(arguments.dropFirst())
        if passthrough.first == "--" {
            passthrough.removeFirst()
        }

        let canAsk = isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1
        let client = await connect()
        // One iterator for the whole flow. AsyncStream is single-consumer:
        // creating a fresh iterator per read (a second `for await client.events`)
        // drops/misroutes events, which lost the post-ensureProxy hello_ok.
        var events = client.events.makeAsyncIterator()
        var hello = await handshake(client, &events)

        hello = await readyServer(client, &events, hello: hello, agentName: agentName, startServer: startServer, canAsk: canAsk)

        var env: [String: String] = [:]
        let agentBinary: String
        let endpoint: String
        var defaultArgs: [String] = []

        switch agentName {
        case "claude", "claude-code":
            // Claude Code speaks Anthropic; it needs the conversion proxy, which
            // the app starts against the running backend if needed (lightweight
            // sidecar, no model reload). Always asked, because the URL in the
            // handshake may be of a proxy that is gone.
            if hello.anthropicBaseUrl == nil {
                fputs("Starting the Anthropic proxy… (this takes a few seconds)\n", stderr)
            }
            hello = await ensureProxy(client, &events)
            guard let base = hello.anthropicBaseUrl else {
                await client.send(.bye)
                client.close()
                fputs("""
                Could not start the Anthropic proxy.
                Check the app's log (llama-server.log); uv or the proxy may still
                need to be set up.
                """ + "\n", stderr)
                exit(1)
            }
            // Key must look like a real key (sk-…) or Claude Code rejects it.
            // The DISABLE_* vars stop Claude Code from reaching the real
            // Anthropic API for telemetry/auxiliary calls, which would hang or
            // error against the local proxy.
            env["ANTHROPIC_BASE_URL"] = base
            env["ANTHROPIC_API_KEY"] = "sk-no-key-required"
            env["ANTHROPIC_MODEL"] = hello.modelName
            env["ANTHROPIC_SMALL_FAST_MODEL"] = hello.modelName
            env["ANTHROPIC_CUSTOM_MODEL_OPTION"] = hello.modelName
            env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
            env["DISABLE_NON_ESSENTIAL_MODEL_CALLS"] = "1"
            env["CLAUDE_CODE_DISABLE_TERMINAL_TITLE"] = "1"
            env["CLAUDE_CODE_NO_FLICKER"] = "1"
            agentBinary = "claude"
            endpoint = base

        default: // codex
            guard let base = hello.openaiBaseUrl else {
                await client.send(.bye)
                client.close()
                fputs("No OpenAI-compatible endpoint found (check that the server is running)\n", stderr)
                exit(1)
            }
            // Codex selects its upstream via a configured provider, not env. The
            // `llama_cpp` provider (base_url = 127.0.0.1:8080/v1) is expected in
            // ~/.codex/config.toml. OPENAI_API_KEY is a harmless fallback.
            env["OPENAI_API_KEY"] = "sk-no-key-required"
            defaultArgs = ["--model", hello.modelName, "-c", "model_provider=llama_cpp"]
            agentBinary = "codex"
            endpoint = base
        }

        await client.send(.bye)
        client.close()

        fputs("→ Launching \(agentBinary) against the managed server (endpoint=\(endpoint), model=\(hello.modelName))\n", stderr)

        for (key, value) in env {
            setenv(key, value, 1)
        }
        // Caller-supplied args win: defaults first, passthrough after.
        exec(binary: agentBinary, passthrough: defaultArgs + passthrough)
    }

    /// Opens the socket, or exits with a message if the app is unreachable.
    private static func connect() async -> LMWClient {
        switch await AppLauncher.connect() {
        case let .success(client):
            return client
        case let .failure(failure):
            failure.report(format: .pretty, mode: nil)
            exit(1)
        }
    }

    /// Returns a `hello_ok` with the server running, or exits.
    private static func readyServer(
        _ client: LMWClient,
        _ events: inout EventIterator,
        hello: CLIServerMessage.HelloOK,
        agentName: String,
        startServer: Bool,
        canAsk: Bool
    ) async -> CLIServerMessage.HelloOK {
        switch await ServerStarter.ensure(client, &events, hello: hello, startRequested: startServer, canAsk: canAsk) {
        case let .ready(ready):
            return ready
        case let .failed(failure):
            failure.report(format: .pretty, mode: nil)
            client.close()
            exit(1)
        case let .leftStopped(stopped):
            var message = """
            The server is not running.
            Start a model from the app's menu bar, then run `lmw run \(agentName)` again.
            """
            if stopped.serverStatus == "starting" {
                message = """
                The server is still loading the model.
                Run `lmw run --start-server \(agentName)` to wait for it.
                """
            } else if stopped.serverStatus != nil {
                message += "\nOr run `lmw run --start-server \(agentName)`."
            }
            fputs(message + "\n", stderr)
        }
        await client.send(.bye)
        client.close()
        exit(1)
    }

    private typealias EventIterator = AsyncStream<CLIServerMessage>.Iterator

    /// Sends `hello` and returns the server's `hello_ok`.
    private static func handshake(_ client: LMWClient, _ events: inout EventIterator) async -> CLIServerMessage.HelloOK {
        switch await ServerStarter.hello(client, &events) {
        case let .success(hello):
            return hello
        case let .failure(failure):
            failure.report(format: .pretty, mode: nil)
            client.close()
            exit(1)
        }
    }

    /// Asks the app to ensure the Anthropic proxy is up and returns the
    /// refreshed `hello_ok` (with `anthropicBaseUrl` populated on success).
    private static func ensureProxy(_ client: LMWClient, _ events: inout EventIterator) async -> CLIServerMessage.HelloOK {
        await client.send(.ensureProxy)
        return await awaitHelloOK(client, &events)
    }

    /// Reads events from the shared iterator until the next `hello_ok`. Exits on
    /// a server error or a dropped connection.
    private static func awaitHelloOK(_ client: LMWClient, _ events: inout EventIterator) async -> CLIServerMessage.HelloOK {
        while let event = await events.next() {
            switch event {
            case let .helloOK(payload):
                return payload
            case let .error(serverError):
                fputs("Server error: \(serverError.message)\n", stderr)
                client.close()
                exit(1)
            default:
                continue
            }
        }
        fputs("Handshake failed (the connection may have dropped)\n", stderr)
        exit(1)
    }

    /// Replaces this process with the agent. Returns only if exec fails.
    private static func exec(binary: String, passthrough: [String]) -> Never {
        let argv = [binary] + passthrough
        var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cArgs.append(nil)
        execvp(binary, &cArgs)
        // execvp only returns on failure.
        let reason = String(cString: strerror(errno))
        fputs("Cannot launch \(binary) (check that it is on your PATH): \(reason)\n", stderr)
        exit(127)
    }
}
