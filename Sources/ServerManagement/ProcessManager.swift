import Foundation
import Model
import Storage
import Utility

@MainActor
public final class ProcessManager: ObservableObject {
    /// Canonical instance referenced when services outside the UI hierarchy
    /// (e.g. `SemanticIndexService`) pause/restart the chat server.
    /// `StatusBarManager` and `SettingsWindow` share the same instance.
    public static var shared: ProcessManager {
        get {
            if let instance = _shared { return instance }
            let instance = ProcessManager()
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: ProcessManager?

    public static var baseDirectoryURLProvider: @MainActor @Sendable () -> URL = {
        PathResolver.baseDirectoryURL(for: AppSettings.default)
    }

    @Published public var status: ServerStatus = .stopped
    @Published public var sandboxEnabled: Bool = UserDefaults.standard.object(forKey: "sandboxEnabled") as? Bool ?? true
    @Published public var useMLXProxy: Bool = UserDefaults.standard.object(forKey: "useMLXProxy") as? Bool ?? false
    @Published public var toolMode: String = UserDefaults.standard.string(forKey: "toolMode") ?? "slim"
    @Published public var verboseProxy: Bool = UserDefaults.standard.object(forKey: "verboseProxy") as? Bool ?? false

    /// Log lines are published separately via `logBuffer`. Since this does not
    /// fire `ProcessManager`'s own `@Published`, subscribers that only care
    /// about `status` (like `ChatView`) aren't dragged in on log flushes.
    public let logBuffer = LogBuffer(flushInterval: 0.15, maxLines: 200)

    /// Write queue that persists llama-server / mlx-lm stdout+stderr to a file.
    /// The UI's `LogBuffer` is capped at 200 lines, so long-lived logs needed
    /// to investigate KV cache eviction or slot behavior are routed here.
    /// Append-only into a single file across all sessions, with a separator
    /// line inserted on each server start.
    private let serverLogWriteQueue = DispatchQueue(
        label: "ProcessManager.serverLog.write",
        qos: .utility
    )

    /// `~/.local-model-wrangler/logs/llama-server.log`
    public var serverLogFileURL: URL {
        Self.baseDirectoryURLProvider()
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("llama-server.log")
    }

    private var process: Process?
    private var backendProcess: Process?
    /// A standalone Anthropic proxy started after the fact (e.g. by `lmw run
    /// claude`) against an already-running single-mode backend, without a model
    /// reload. Distinct from proxy *mode*, where the proxy is `process` itself.
    private var auxProxyProcess: Process?
    /// Set once a standalone proxy is confirmed healthy on the proxy port —
    /// possibly one *adopted* from a previous app run (orphan), for which we
    /// hold no `Process` handle. Detection is therefore port/health based, not
    /// handle based, so an app relaunch doesn't lose track of a live proxy.
    private var anthropicProxyAdopted = false
    private var startedAt: Date?
    private let startupGracePeriod: TimeInterval = 10
    private let healthMonitor = ServerHealthMonitor.shared

    public init() {}

    public var hasProcess: Bool {
        process != nil
    }

    /// True when the Anthropic-compatible proxy (the Claude Code endpoint) is
    /// up — either because the server was started in proxy mode (`useMLXProxy`),
    /// or because a standalone proxy was started after the fact.
    public var anthropicProxyRunning: Bool {
        if status == .running, useMLXProxy { return true }
        if auxProxyProcess?.isRunning == true { return true }
        return anthropicProxyAdopted
    }

    public func setSandboxEnabled(_ enabled: Bool) {
        guard status == .stopped else { return }
        sandboxEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "sandboxEnabled")
    }

    public func setUseMLXProxy(_ enabled: Bool) {
        guard status == .stopped else { return }
        useMLXProxy = enabled
        UserDefaults.standard.set(enabled, forKey: "useMLXProxy")
    }

    public func setToolMode(_ mode: String) {
        guard status == .stopped else { return }
        toolMode = mode
        UserDefaults.standard.set(mode, forKey: "toolMode")
    }

    public func setVerboseProxy(_ enabled: Bool) {
        guard status == .stopped else { return }
        verboseProxy = enabled
        UserDefaults.standard.set(enabled, forKey: "verboseProxy")
    }

    // MARK: - Start

    public func start(model: ModelConfig) {
        guard status == .stopped || status == .error else { return }

        if process != nil {
            cleanupProcess()
        }

        if useMLXProxy {
            startProxyMode(model: model)
        } else {
            startSingleProcess(model: model)
        }
    }

    /// Builds and launches the chat backend (llama-server or mlx_lm.server) on
    /// the backend port. Retries on a transient mlx port conflict (EADDRINUSE).
    /// Returns the running Process, or nil after setting `status` on failure.
    /// Does not set up health monitoring — the caller wires that up.
    private func launchBackendProcess(model: ModelConfig, queue: DispatchQueue) -> Process? {
        let proc = Process()
        let serverURL = CommandLineBuilder.serverPath(for: model)
        if sandboxEnabled, !model.isMLX {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            proc.arguments = ["-p", CommandLineBuilder.sandboxProfile, serverURL.path]
                + CommandLineBuilder.buildArguments(for: model)
        } else {
            proc.executableURL = serverURL
            proc.arguments = CommandLineBuilder.buildArguments(for: model)
        }

        configurePipes(for: proc, queue: queue)

        var runError: Error?
        var attempts = 0
        while attempts < 3 {
            attempts += 1
            do {
                try proc.run()
                return proc
            } catch {
                runError = error
                if model.isMLX, (error as NSError).code == 48 {
                    clearPort(CommandLineBuilder.mlxBackendPort)
                    Thread.sleep(forTimeInterval: 1.0)
                    continue
                }
                break
            }
        }

        status = .error
        appendLog("[server] failed to start: \(runError?.localizedDescription ?? "unknown")")
        return nil
    }

    /// Starts the backend on the backend port plus the Anthropic-compatible
    /// proxy on the proxy port (Claude Code talks to the proxy). The proxy just
    /// forwards to an OpenAI-compatible upstream, so it is backend-agnostic —
    /// this works for both MLX and llama.cpp.
    private func startProxyMode(model: ModelConfig) {
        clearPort(CommandLineBuilder.mlxBackendPort)
        clearPort(CommandLineBuilder.mlxProxyPort)
        if !waitForPort(CommandLineBuilder.mlxBackendPort) {
            appendLog("[warning] ポート \(CommandLineBuilder.mlxBackendPort) が解放されないため続行します")
        }
        if !waitForPort(CommandLineBuilder.mlxProxyPort) {
            appendLog("[warning] ポート \(CommandLineBuilder.mlxProxyPort) が解放されないため続行します")
        }

        status = .starting
        startedAt = Date()
        appendServerLogSessionMarker("backend + proxy start: \(model.id)")

        let queue = DispatchQueue(label: "llm-serve-pipe", attributes: .concurrent)

        guard let backend = launchBackendProcess(model: model, queue: queue) else { return }
        backendProcess = backend
        appendLog("[proxy] backend started on port \(CommandLineBuilder.mlxBackendPort)")

        let proxy = Process()
        proxy.executableURL = CommandLineBuilder.uvPath
        proxy.arguments = ["run", "main.py"]
        proxy.currentDirectoryURL = CommandLineBuilder.mlxProxyRepoPath
        proxy.environment = CommandLineBuilder.buildMLXProxyEnvironment(for: model, toolMode: toolMode, verbose: verboseProxy)
        configurePipes(for: proxy, queue: queue)

        do {
            try proxy.run()
            process = proxy
            appendLog("[proxy] proxy started on port \(CommandLineBuilder.mlxProxyPort)")
        } catch {
            status = .error
            appendLog("[proxy] failed to start: \(error.localizedDescription)")
            terminateInBackground(backend)
            backendProcess = nil
            return
        }

        // Proxy itself checks the backend via /health, so we only monitor the proxy.
        let healthURL = CommandLineBuilder.healthCheckURL(for: model, useMLXProxy: true)
        healthMonitor.startMonitoring(url: healthURL) { [weak self] healthy in
            Task { @MainActor in
                guard let self else { return }
                if healthy, self.process === proxy, proxy.isRunning {
                    self.status = .running
                } else if !healthy {
                    self.handleServerDown()
                }
            }
        }
    }

    /// Starts a standalone Anthropic proxy against the already-running backend
    /// (port 8080) so Claude Code can connect without restarting the model.
    /// Idempotent: returns true immediately if a proxy is already up. Returns
    /// false when the backend isn't running or the proxy doesn't come up.
    ///
    /// Used by the CLI bridge for `lmw run claude` so the user doesn't have to
    /// flip the proxy toggle and restart the server by hand.
    public func ensureAnthropicProxy() async -> Bool {
        if anthropicProxyRunning { return true }

        // A proxy may already be listening on the port — started in proxy mode,
        // or orphaned from a previous app run we hold no handle to. Adopt it
        // instead of killing it and racing to relaunch (which is what made this
        // fail spuriously). Cheap probe so the common "nothing there" path stays
        // fast.
        if await waitForProxyHealth(timeout: 2) {
            anthropicProxyAdopted = true
            return true
        }

        guard status == .running else { return false }
        guard let model = ConfigService.shared.selectedModel() else { return false }

        clearPort(CommandLineBuilder.mlxProxyPort)
        if !waitForPort(CommandLineBuilder.mlxProxyPort) {
            appendLog("[warning] ポート \(CommandLineBuilder.mlxProxyPort) が解放されないため続行します")
        }

        let queue = DispatchQueue(label: "llm-serve-pipe", attributes: .concurrent)
        let proxy = Process()
        proxy.executableURL = CommandLineBuilder.uvPath
        proxy.arguments = ["run", "main.py"]
        proxy.currentDirectoryURL = CommandLineBuilder.mlxProxyRepoPath
        proxy.environment = CommandLineBuilder.buildMLXProxyEnvironment(for: model, toolMode: toolMode, verbose: verboseProxy)
        configurePipes(for: proxy, queue: queue)

        do {
            try proxy.run()
            auxProxyProcess = proxy
            appendLog("[proxy] standalone Anthropic proxy started on port \(CommandLineBuilder.mlxProxyPort)")
        } catch {
            appendLog("[proxy] standalone proxy failed: \(error.localizedDescription)")
            return false
        }

        let ready = await waitForProxyHealth()
        anthropicProxyAdopted = ready
        if !ready {
            appendLog("[proxy] standalone proxy did not become healthy")
            terminateInBackground(proxy)
            auxProxyProcess = nil
        }
        return ready
    }

    /// Polls the proxy's `/health` until it reports the backend reachable, or
    /// the timeout elapses. The proxy always answers 200 (body carries
    /// `{"backend": bool}`), so we must inspect the body — a 200 alone would
    /// also accept an orphan proxy whose backend is gone.
    private func waitForProxyHealth(timeout: TimeInterval = 30) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(CommandLineBuilder.mlxProxyPort)/health") else { return false }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await probeProxyHealthOnce(url) { return true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    /// One health probe over a *fresh* ephemeral session. Reusing a session
    /// across probes is unsafe here: rapid probes against the not-yet-bound port
    /// poison the connection pool for that host:port, so later probes keep
    /// failing with "could not connect" even after the proxy binds. A throwaway
    /// session per probe sidesteps that.
    private func probeProxyHealthOnce(_ url: URL) async -> Bool {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return false
        }
        return json["backend"] as? Bool == true
    }

    private func startSingleProcess(model: ModelConfig) {
        if model.isMLX {
            clearPort(CommandLineBuilder.mlxBackendPort)
            if !waitForPort(CommandLineBuilder.mlxBackendPort) {
                appendLog("[warning] ポート \(CommandLineBuilder.mlxBackendPort) が解放されないため続行します")
            }
        }

        status = .starting
        startedAt = Date()
        appendServerLogSessionMarker("llama-server start: \(model.id)")

        let queue = DispatchQueue(label: "llm-serve-pipe", attributes: .concurrent)

        guard let proc = launchBackendProcess(model: model, queue: queue) else {
            process = nil
            return
        }
        process = proc

        let healthURL = CommandLineBuilder.healthCheckURL(for: model, useMLXProxy: false)
        healthMonitor.startMonitoring(url: healthURL) { [weak self] healthy in
            Task { @MainActor in
                guard let self else { return }
                if healthy, self.process === proc, proc.isRunning {
                    self.status = .running
                } else if !healthy {
                    self.handleServerDown()
                }
            }
        }
    }

    // MARK: - Stop

    public func stop() {
        healthMonitor.stopMonitoring()
        status = .stopped

        if let proc = process {
            process = nil
            terminateInBackground(proc)
        }
        if let backend = backendProcess {
            backendProcess = nil
            terminateInBackground(backend)
        }
        teardownAuxProxy()
    }

    /// Synchronous variant — for cases like `applicationWillTerminate` where we
    /// must reliably kill child processes before the app exits. `stop`'s async
    /// dispatch loses the race and leaves orphaned processes when the app
    /// itself disappears, so use this at shutdown time.
    public func stopSync(timeout: TimeInterval = 2.0) {
        healthMonitor.stopMonitoring()
        status = .stopped

        let perProc = max(timeout / 2, 0.5)
        if let proc = process {
            process = nil
            Self.terminateSync(proc, timeout: perProc)
        }
        if let backend = backendProcess {
            backendProcess = nil
            Self.terminateSync(backend, timeout: perProc)
        }
        let hadAuxProxy = auxProxyProcess != nil || anthropicProxyAdopted
        if let aux = auxProxyProcess {
            auxProxyProcess = nil
            Self.terminateSync(aux, timeout: perProc)
        }
        if hadAuxProxy {
            anthropicProxyAdopted = false
            clearPort(CommandLineBuilder.mlxProxyPort)
        }
    }

    private nonisolated static func terminateSync(_ proc: Process, timeout: TimeInterval) {
        let pid = proc.processIdentifier
        guard proc.isRunning else { return }
        proc.terminate()
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            kill(pid, SIGKILL)
        }
    }

    private func cleanupProcess() {
        if let proc = process {
            process = nil
            terminateInBackground(proc)
        }
        if let backend = backendProcess {
            backendProcess = nil
            terminateInBackground(backend)
        }
        teardownAuxProxy()
    }

    /// Tears down a standalone Anthropic proxy: the process we launched (if we
    /// hold its handle) plus any orphan still bound to the proxy port, and
    /// clears the adopted flag. No-op when no standalone proxy was in play, so
    /// it won't disturb proxy *mode* (where the proxy is `process`).
    private func teardownAuxProxy() {
        let hadAuxProxy = auxProxyProcess != nil || anthropicProxyAdopted
        if let aux = auxProxyProcess {
            auxProxyProcess = nil
            terminateInBackground(aux)
        }
        if hadAuxProxy {
            anthropicProxyAdopted = false
            clearPort(CommandLineBuilder.mlxProxyPort)
        }
    }

    private nonisolated func terminateInBackground(_ proc: Process) {
        let pid = proc.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            guard proc.isRunning else { return }
            proc.terminate()

            var countdown = 50
            while proc.isRunning, countdown > 0 {
                Thread.sleep(forTimeInterval: 0.1)
                countdown -= 1
            }

            if proc.isRunning {
                kill(pid, SIGKILL)
            }
        }
    }

    private func clearPort(_ port: Int) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = ["-c", "lsof -ti :\(port) | xargs kill -9 2>/dev/null; echo cleared"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try? process.run()
        process.waitUntilExit()
    }

    private func waitForPort(_ port: Int, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let process = Process()
            process.executableURL = URL(filePath: "/bin/bash")
            process.arguments = ["-c", "lsof -ti :\(port)"]
            let pipe = Pipe()
            process.standardOutput = pipe
            try? process.run()
            process.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .newlines)
            if output?.isEmpty ?? true {
                return true
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }

    // MARK: - Internal

    private func configurePipes(for proc: Process, queue: DispatchQueue) {
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr

        observePipe(stdout, queue: queue) { [weak self] text in
            Task { @MainActor in
                self?.appendLog(text)
            }
        }
        observePipe(stderr, queue: queue) { [weak self] text in
            Task { @MainActor in
                self?.appendLog(text)
            }
        }
    }

    private func observePipe(_ pipe: Pipe, queue: DispatchQueue, handler: @escaping @Sendable (String) -> Void) {
        let fileHandle = pipe.fileHandleForReading
        queue.async {
            while true {
                let data = fileHandle.availableData
                if data.isEmpty { break }
                if let text = String(data: data, encoding: .utf8) {
                    handler(text)
                }
            }
        }
    }

    private func appendLog(_ text: String) {
        logBuffer.append(text, dropContaining: ["GET /health", "GET /v1/models"])
        appendToServerLogFile(text)
    }

    /// Appends to `serverLogFileURL`. Offloaded to a utility queue so write I/O
    /// doesn't stall the MainActor. The text is just the raw bytes the server
    /// emitted; line splitting and timestamping are left to llama-server's own
    /// formatting (the server already emits `[INFO] [time] ...`, so a second
    /// timestamp would be redundant).
    private func appendToServerLogFile(_ text: String) {
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        let url = serverLogFileURL
        serverLogWriteQueue.async {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) {
                if let handle = try? FileHandle(forWritingTo: url) {
                    defer { _ = try? handle.close() }
                    _ = try? handle.seekToEnd()
                    _ = try? handle.write(contentsOf: data)
                }
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// Inserts a separator at server start so later grep can tell which
    /// session a log belongs to. Goes through `appendLog`, so it also shows
    /// up in the UI log.
    private func appendServerLogSessionMarker(_ note: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        appendLog("\n===== [server-session \(timestamp)] \(note) =====\n")
    }

    private func handleServerDown() {
        if let proc = process, !proc.isRunning {
            healthMonitor.stopMonitoring()
            process = nil
            startedAt = nil
            status = .stopped
            teardownAuxProxy()
        } else if let startedAt, Date().timeIntervalSince(startedAt) < startupGracePeriod {
            // keep .starting during grace period
        } else {
            startedAt = nil
            status = .error
            appendLog("[server] stopped responding")
        }
    }
}
