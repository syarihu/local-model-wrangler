import Foundation
import LMWProtocol

// `lmw run <agent>` — launches an external coding agent (Claude Code / Codex)
// pointed at the LLM server that the Mac app manages, ollama-run style.
//
// Flow: connect to the app's socket, do the hello handshake to learn whether a
// server is up and which base URLs are live, inject the matching env vars, then
// `execvp` into the agent so this process is replaced (no relaying — the agent
// talks to the local server directly). For Claude Code, if no Anthropic proxy
// is up yet, ask the app to start one (no model reload) before launching.
enum RunAgent {
    /// `arguments` is everything after the `run` token, i.e. `<agent> [-- args]`.
    static func run(arguments: ArraySlice<String>) async -> Never {
        guard let agentName = arguments.first else {
            fputs("usage: lmw run <claude|codex> [-- agent-args...]\n", stderr)
            exit(2)
        }
        // Pass everything after the agent name through to the agent. A single
        // leading `--` separator is optional and dropped.
        var passthrough = Array(arguments.dropFirst())
        if passthrough.first == "--" {
            passthrough.removeFirst()
        }

        let client = await connect()
        // One iterator for the whole flow. AsyncStream is single-consumer:
        // creating a fresh iterator per read (a second `for await client.events`)
        // drops/misroutes events, which lost the post-ensureProxy hello_ok.
        var events = client.events.makeAsyncIterator()
        var hello = await handshake(client, &events)

        guard hello.serverRunning else {
            await client.send(.bye)
            client.close()
            fputs("""
            サーバーが起動していません。
            アプリのメニューからモデルを起動してから、もう一度 `lmw run \(agentName)` を実行してください。
            """ + "\n", stderr)
            exit(1)
        }

        var env: [String: String] = [:]
        let agentBinary: String
        let endpoint: String
        var defaultArgs: [String] = []

        switch agentName {
        case "claude", "claude-code":
            // Claude Code speaks Anthropic; it needs the conversion proxy. If
            // it's not up yet, ask the app to start one against the running
            // backend (lightweight sidecar, no model reload).
            if hello.anthropicBaseUrl == nil {
                fputs("Anthropic プロキシを起動しています…（数秒かかります）\n", stderr)
                hello = await ensureProxy(client, &events)
            }
            guard let base = hello.anthropicBaseUrl else {
                await client.send(.bye)
                client.close()
                fputs("""
                Anthropic プロキシを起動できませんでした。
                アプリのログ（llama-server.log）を確認してください。uv / プロキシのセットアップが
                必要な場合があります。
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

        case "codex":
            guard let base = hello.openaiBaseUrl else {
                await client.send(.bye)
                client.close()
                fputs("OpenAI 互換エンドポイントが見つかりません（サーバーが起動しているか確認してください）\n", stderr)
                exit(1)
            }
            // Codex selects its upstream via a configured provider, not env. The
            // `llama_cpp` provider (base_url = 127.0.0.1:8080/v1) is expected in
            // ~/.codex/config.toml. OPENAI_API_KEY is a harmless fallback.
            env["OPENAI_API_KEY"] = "sk-no-key-required"
            defaultArgs = ["--model", hello.modelName, "-c", "model_provider=llama_cpp"]
            agentBinary = "codex"
            endpoint = base

        default:
            await client.send(.bye)
            client.close()
            fputs("未対応の agent: \(agentName)（対応: claude, codex）\n", stderr)
            exit(2)
        }

        await client.send(.bye)
        client.close()

        fputs("→ \(agentBinary) を lmw 管理サーバーに接続して起動します (endpoint=\(endpoint), model=\(hello.modelName))\n", stderr)

        for (key, value) in env {
            setenv(key, value, 1)
        }
        // Caller-supplied args win: defaults first, passthrough after.
        exec(binary: agentBinary, passthrough: defaultArgs + passthrough)
    }

    /// Opens the socket, or exits with a message if the app is unreachable.
    private static func connect() async -> LMWClient {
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
        return client
    }

    private typealias EventIterator = AsyncStream<CLIServerMessage>.Iterator

    /// Sends `hello` and returns the server's `hello_ok`.
    private static func handshake(_ client: LMWClient, _ events: inout EventIterator) async -> CLIServerMessage.HelloOK {
        await client.send(.hello(.init(
            protocolVersion: LMWProtocol.version,
            cwd: FileManager.default.currentDirectoryPath,
            pid: ProcessInfo.processInfo.processIdentifier
        )))
        return await awaitHelloOK(client, &events)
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
                fputs("サーバーエラー: \(serverError.message)\n", stderr)
                client.close()
                exit(1)
            default:
                continue
            }
        }
        fputs("ハンドシェイクに失敗しました（接続が切断された可能性があります）\n", stderr)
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
        fputs("\(binary) を起動できません（PATH に存在するか確認してください）: \(reason)\n", stderr)
        exit(127)
    }
}
