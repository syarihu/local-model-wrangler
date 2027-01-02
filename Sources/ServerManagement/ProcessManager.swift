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
    /// The process stopped because its partner exited. Its shutdown output would
    /// push the reason for the exit out of the log tail that `lmw` reports.
    private var silencedProcess: Process?
    /// A proxy we hold no handle to (e.g. orphaned by a previous app run)
    /// answered at the last check. Never set for one we launched, whose handle
    /// says whether it is still there.
    private var anthropicProxyAdopted = false
    /// Concurrent `ensureAnthropicProxy` callers share this.
    private var proxyEnsure: Task<String?, Never>?
    /// Bumped by every teardown of the standalone proxy, so that an ensure
    /// spanning it neither acts on its stale probe nor is joined any more.
    private var proxyGeneration = 0
    private var startedAt: Date?
    /// Bumped by every `start` / `stop`, so that a wait spanning an `await` can
    /// tell that the server it was watching has been replaced or stopped.
    private var startGeneration = 0
    private var stopGeneration = 0
    private var startedModel: ModelConfig?
    /// Why the last `start` was refused, when another program held a port.
    private var portRefusal: String?
    /// Why the server last exited on its own. Kept apart from the log, whose
    /// late output can push it out of the tail.
    private var exitReason: String?
    /// Exists only while a server is on its way up.
    /// `stops`: the `stopGeneration` the wait began with.
    private var readinessWait: (stops: Int, task: Task<ServerStartOutcome, Never>)?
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

    /// Also true after a start that left nothing running, so that proxy mode
    /// can be turned off when its port is taken.
    public var canChangeSettings: Bool {
        status == .stopped || (status == .error && process == nil && backendProcess == nil)
    }

    public func setSandboxEnabled(_ enabled: Bool) {
        guard canChangeSettings else { return }
        sandboxEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "sandboxEnabled")
    }

    public func setUseMLXProxy(_ enabled: Bool) {
        guard canChangeSettings else { return }
        useMLXProxy = enabled
        UserDefaults.standard.set(enabled, forKey: "useMLXProxy")
    }

    public func setToolMode(_ mode: String) {
        guard canChangeSettings else { return }
        toolMode = mode
        UserDefaults.standard.set(mode, forKey: "toolMode")
    }

    public func setVerboseProxy(_ enabled: Bool) {
        guard canChangeSettings else { return }
        verboseProxy = enabled
        UserDefaults.standard.set(enabled, forKey: "verboseProxy")
    }

    // MARK: - Start

    public func start(model: ModelConfig) {
        guard status == .stopped || status == .error else { return }

        if process != nil {
            cleanupProcess()
        }

        startGeneration += 1
        startedModel = model
        portRefusal = nil
        exitReason = nil

        if useMLXProxy {
            startProxyMode(model: model)
        } else {
            startSingleProcess(model: model)
        }
    }

    /// Builds and launches the chat backend (llama-server or mlx_lm.server) on
    /// the backend port.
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
        proc.environment = ServerPort.environment(for: CommandLineBuilder.mlxBackendPort)

        configurePipes(for: proc, queue: queue)
        watchExit(of: proc)

        do {
            try proc.run()
            return proc
        } catch {
            status = .error
            appendLog("[server] failed to start: \(error.localizedDescription)")
            return nil
        }
    }

    /// Starts the backend on the backend port plus the Anthropic-compatible
    /// proxy on the proxy port (Claude Code talks to the proxy). The proxy just
    /// forwards to an OpenAI-compatible upstream, so it is backend-agnostic —
    /// this works for both MLX and llama.cpp.
    private func startProxyMode(model: ModelConfig) {
        // Before the ports are checked, so a refusal is in this session's log tail.
        appendServerLogSessionMarker("backend + proxy start: \(model.id)")
        guard reclaimPorts([CommandLineBuilder.mlxBackendPort, CommandLineBuilder.mlxProxyPort]) else { return }

        status = .starting
        startedAt = Date()

        let queue = DispatchQueue(label: "llm-serve-pipe", attributes: .concurrent)

        guard let backend = launchBackendProcess(model: model, queue: queue) else { return }
        backendProcess = backend
        appendLog("[proxy] backend started on port \(CommandLineBuilder.mlxBackendPort)")

        let proxy = Process()
        proxy.executableURL = CommandLineBuilder.uvPath
        proxy.arguments = ["run", "main.py"]
        proxy.currentDirectoryURL = CommandLineBuilder.mlxProxyRepoPath
        proxy.environment = proxyEnvironment(for: model)
        configurePipes(for: proxy, queue: queue)
        watchExit(of: proxy)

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

        // The proxy's /health also says whether the backend is ready, so only the
        // proxy is polled.
        let healthURL = CommandLineBuilder.healthCheckURL(for: model, useMLXProxy: true)
        healthMonitor.startMonitoring(url: healthURL, expectsProxyHealth: true) { [weak self] healthy in
            Task { @MainActor in
                guard let self else { return }
                if healthy, self.process === proxy, proxy.isRunning, backend.isRunning {
                    self.status = .running
                } else if !healthy {
                    self.handleServerDown()
                }
            }
        }
    }

    /// Starts a standalone Anthropic proxy against the already-running backend
    /// (port 8080) so Claude Code can connect without restarting the model.
    /// Does nothing if a proxy is already up. Returns a reason when another
    /// program holds the proxy port or the server was stopped meanwhile; other
    /// failures show up as `anthropicProxyRunning` staying false.
    ///
    /// Used by the CLI bridge for `lmw run claude` so the user doesn't have to
    /// flip the proxy toggle and restart the server by hand.
    public func ensureAnthropicProxy() async -> String? {
        await ensureAnthropicProxy(
            probe: { await self.waitForProxyHealth(timeout: 2) },
            start: { await self.startStandaloneProxy() }
        )
    }

    /// Internal for tests.
    func ensureAnthropicProxy(
        probe: @escaping @MainActor () async -> Bool,
        start: @escaping @MainActor () async -> String?
    ) async -> String? {
        // Before the alive check: a proxy still starting is alive but not ready.
        if let proxyEnsure { return await proxyEnsure.value }
        // Not probed: a busy proxy must not be taken for a dead one and killed.
        if status == .running, useMLXProxy { return nil }
        if auxProxyProcess?.isRunning == true { return nil }

        let generation = proxyGeneration
        let task = Task { @MainActor () -> String? in
            // A newer ensure may be in flight after a teardown.
            defer { if generation == self.proxyGeneration { self.proxyEnsure = nil } }
            let answered = await probe()
            guard generation == self.proxyGeneration else { return ServerStartWait.stoppedReason }
            // Adopted rather than killed and relaunched, which failed spuriously.
            self.anthropicProxyAdopted = answered
            if answered { return nil }
            return await start()
        }
        proxyEnsure = task
        return await task.value
    }

    private func startStandaloneProxy() async -> String? {
        guard status == .running else { return nil }
        guard let model = ConfigService.shared.selectedModel() else { return nil }

        if let holder = ServerPort.reclaim(CommandLineBuilder.mlxProxyPort) {
            let reason = ServerPort.inUseMessage(holder)
            appendLog("[proxy] \(reason)")
            return reason
        }

        let proxy = Process()
        proxy.executableURL = CommandLineBuilder.uvPath
        proxy.arguments = ["run", "main.py"]
        proxy.currentDirectoryURL = CommandLineBuilder.mlxProxyRepoPath
        proxy.environment = proxyEnvironment(for: model)

        do {
            try runStandaloneProxy(proxy)
            appendLog("[proxy] standalone Anthropic proxy started on port \(CommandLineBuilder.mlxProxyPort)")
        } catch {
            appendLog("[proxy] standalone proxy failed: \(error.localizedDescription)")
            return nil
        }

        let ready = await waitForProxyHealth(while: { proxy.isRunning })
        // A `stop` during the wait has already taken it down.
        guard auxProxyProcess === proxy else { return ServerStartWait.stoppedReason }
        if !ready {
            appendLog("[proxy] standalone proxy did not become healthy")
            // Also sweeps a child that an exited `uv` left on the port.
            teardownAuxProxy()
        }
        return nil
    }

    private func proxyEnvironment(for model: ModelConfig) -> [String: String] {
        ServerPort.environment(
            for: CommandLineBuilder.mlxProxyPort,
            base: CommandLineBuilder.buildMLXProxyEnvironment(for: model, toolMode: toolMode, verbose: verboseProxy)
        )
    }

    /// Frees the ports for a server about to start. Stops nothing when another
    /// program holds one of them.
    private func reclaimPorts(_ ports: [Int]) -> Bool {
        // `reclaim` refuses the first port before stopping anything by itself.
        for port in ports.dropFirst() {
            if let holder = ServerPort.foreignHolder(port) { return refuseStart(holder) }
        }
        for port in ports {
            if let holder = ServerPort.reclaim(port) { return refuseStart(holder) }
        }
        return true
    }

    private func refuseStart(_ holder: ServerPort.Holder) -> Bool {
        let reason = ServerPort.inUseMessage(holder)
        portRefusal = reason
        appendLog("[server] \(reason)")
        healthMonitor.stopMonitoring()
        status = .error
        return false
    }

    /// Polls the proxy's `/health` until it reports the backend reachable, or
    /// the timeout elapses. The proxy always answers 200 (body carries
    /// `{"backend": bool}`), so we must inspect the body — a 200 alone would
    /// also accept an orphan proxy whose backend is gone.
    private func waitForProxyHealth(timeout: TimeInterval = 30, while alive: () -> Bool = { true }) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(CommandLineBuilder.mlxProxyPort)/health") else { return false }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, alive() {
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
        guard let (data, response) = try? await session.data(from: url) else { return false }
        return ServerHealthMonitor.proxyReportsBackend(statusCode: (response as? HTTPURLResponse)?.statusCode, body: data)
    }

    private func startSingleProcess(model: ModelConfig) {
        appendServerLogSessionMarker("llama-server start: \(model.id)")
        guard reclaimPorts([CommandLineBuilder.mlxBackendPort]) else { return }

        status = .starting
        startedAt = Date()

        let queue = DispatchQueue(label: "llm-serve-pipe", attributes: .concurrent)

        guard let proc = launchBackendProcess(model: model, queue: queue) else {
            process = nil
            return
        }
        process = proc

        let healthURL = CommandLineBuilder.healthCheckURL(for: model, useMLXProxy: false)
        healthMonitor.startMonitoring(url: healthURL, treats503AsLoading: true) { [weak self] healthy in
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
        stopGeneration += 1
        portRefusal = nil
        exitReason = nil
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
            ServerPort.stopLeftovers(CommandLineBuilder.mlxProxyPort)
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
    /// hold its handle) plus any orphan of ours still bound to the proxy port, and
    /// clears the adopted flag. An ensure in flight is abandoned either way. Stops
    /// nothing when no standalone proxy was in play, so it won't disturb proxy
    /// *mode* (where the proxy is `process`).
    private func teardownAuxProxy() {
        proxyGeneration += 1
        proxyEnsure = nil
        let hadAuxProxy = auxProxyProcess != nil || anthropicProxyAdopted
        if let aux = auxProxyProcess {
            auxProxyProcess = nil
            terminateInBackground(aux)
        }
        if hadAuxProxy {
            anthropicProxyAdopted = false
            ServerPort.stopLeftovers(CommandLineBuilder.mlxProxyPort)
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

    // MARK: - Ensure ready

    /// Returns once the chat server can answer requests, starting it with the
    /// selected model first when `startIfStopped`. Concurrent callers share one
    /// wait and its outcome. Giving up leaves the server running.
    public func ensureServerReady(startIfStopped: Bool, timeout: TimeInterval = 300) async -> ServerStartOutcome {
        // Never retried: a stop, an exit or a timeout is the answer for everyone
        // who was waiting. A request made after a stop is a new one.
        if let wait = readinessWait, wait.stops == stopGeneration { return await wait.task.value }

        // An exit may not have been handled yet.
        let entry = ServerStartWait.entry(
            status: status,
            hasProcess: process != nil,
            hasExitedProcess: [process, backendProcess].contains { $0?.isRunning == false },
            startIfStopped: startIfStopped
        )
        switch entry {
        case .refuseStopped:
            return .failed(ServerStartWait.stoppedReason)
        case .refuseExited:
            return await failureAfterExit()
        case .restart:
            // Before the task, which only runs once the processes may have changed.
            stop()
        case .join, .start:
            break
        }
        // Unstructured on purpose: a client going away must not abort the wait
        // that others may be joining.
        let stops = stopGeneration
        let task = Task { @MainActor in
            let outcome = await self.waitForServer(entry: entry, timeout: timeout)
            if self.readinessWait?.stops == stops { self.readinessWait = nil }
            return outcome
        }
        readinessWait = (stops, task)
        return await task.value
    }

    private func waitForServer(entry: ServerStartWait.Entry, timeout: TimeInterval) async -> ServerStartOutcome {
        if entry != .join, let failure = await startSelectedModel() { return failure }
        return await pollUntilReady(timeout: timeout)
    }

    /// nil once a server is starting, whether from here or from elsewhere.
    private func startSelectedModel() async -> ServerStartOutcome? {
        guard let model = ConfigService.shared.selectedModel() else {
            return .failed("No model is selected. Select one in the app's menu bar.")
        }
        // Someone else may have started it since the caller looked.
        guard process == nil, status == .stopped || status == .error else { return nil }
        start(model: model)
        // Not read from the log: late output of a stopped server can push it out.
        if let portRefusal { return .failed(portRefusal) }
        if process == nil, status != .starting, status != .running {
            return await .failed(logFailureReason("The server could not be started."))
        }
        return nil
    }

    /// Internal for tests.
    func pollUntilReady(timeout: TimeInterval) async -> ServerStartOutcome {
        let deadline = Date().addingTimeInterval(timeout)
        var generation = startGeneration
        var stops = stopGeneration
        var watched = [process, backendProcess].compactMap { $0 }
        while true {
            if generation != startGeneration {
                generation = startGeneration
                stops = stopGeneration
                watched = [process, backendProcess].compactMap { $0 }
            }
            let backendReady = await probeBackendReady()
            let proxyReady = await probeProxyReadyIfNeeded()
            if generation != startGeneration { continue }

            switch ServerStartWait.step(.init(
                status: status,
                stopped: stops != stopGeneration,
                hasProcess: !watched.isEmpty,
                // An exit handled before the first look leaves nothing to watch.
                processExited: exitReason != nil || watched.contains { !$0.isRunning },
                backendReady: backendReady,
                proxyReady: proxyReady,
                timedOut: Date() >= deadline
            )) {
            case .ready:
                return .ready
            case .stopped:
                // A start made elsewhere during the wait may have been refused.
                return .failed(portRefusal ?? ServerStartWait.stoppedReason)
            case .exited:
                return await failureAfterExit()
            case .timedOut:
                return .failed(ServerStartWait.timeoutReason(seconds: Int(timeout)))
            case .wait:
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func failureAfterExit() async -> ServerStartOutcome {
        await .failed(logFailureReason("The server process exited before it was ready."))
    }

    private func logFailureReason(_ summary: String) async -> String {
        let generation = startGeneration
        let handled = exitReason
        // The last output can still be on its way from the pipe.
        try? await Task.sleep(nanoseconds: 300_000_000)
        logBuffer.flush()
        // The exit may be handled only during the sleep. A later start's is not ours.
        let exit = handled ?? (generation == startGeneration ? exitReason : nil)
        let tail = ServerStartWait.logTail(logBuffer.logLines).filter { $0 != exit }
        return ([summary] + [exit].compactMap { $0 } + tail + ["Log: \(serverLogFileURL.path)"]).joined(separator: "\n")
    }

    private func probeBackendReady() async -> Bool {
        guard status == .running, let model = startedModel else { return false }
        return await probeStatusCode(CommandLineBuilder.healthCheckURL(for: model, useMLXProxy: false)) == 200
    }

    private func probeProxyReadyIfNeeded() async -> Bool {
        guard useMLXProxy else { return true }
        guard status == .running,
              let url = URL(string: "http://127.0.0.1:\(CommandLineBuilder.mlxProxyPort)/health")
        else { return false }
        return await probeProxyHealthOnce(url)
    }

    /// nil when nothing answers. A fresh session per probe, for the reason given
    /// on `probeProxyHealthOnce`.
    private func probeStatusCode(_ urlString: String) async -> Int? {
        guard let url = URL(string: urlString) else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 3
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let response = try? await session.data(from: url).1
        return (response as? HTTPURLResponse)?.statusCode
    }

    // MARK: - Internal

    private func configurePipes(for proc: Process, queue: DispatchQueue) {
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr

        // Not the process itself, which holds the pipes.
        let source = ObjectIdentifier(proc)
        let receive: @Sendable (String) -> Void = { [weak self] text in
            Task { @MainActor in
                self?.appendOutput(text, from: source)
            }
        }
        observePipe(stdout, queue: queue, handler: receive)
        observePipe(stderr, queue: queue, handler: receive)
    }

    private func appendOutput(_ text: String, from source: ObjectIdentifier) {
        if let silencedProcess, ObjectIdentifier(silencedProcess) == source {
            appendToServerLogFile(text)
        } else {
            appendLog(text)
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

    /// For a server that stops answering while alive. Exits belong to
    /// `handleExit`, and a late health result after one changes nothing.
    private func handleServerDown() {
        guard process != nil, [process, backendProcess].allSatisfy({ $0?.isRunning != false }) else { return }
        if let startedAt, Date().timeIntervalSince(startedAt) < startupGracePeriod {
            // keep .starting during grace period
        } else {
            startedAt = nil
            status = .error
            appendLog("[server] stopped responding")
        }
    }

    // MARK: - Exit

    /// Must be called before `run`, so that an immediate exit is not missed.
    private func watchExit(of proc: Process) {
        proc.terminationHandler = { [weak self] exited in
            Task { @MainActor in
                self?.handleExit(of: exited)
            }
        }
    }

    /// One server process cannot serve without the other, so an exit of either
    /// takes both down. Deliberate stops drop the handles first and are ignored
    /// here. Neither generation is bumped: a `lmw` wait has to see this as an
    /// exit, not as a stop or a new server.
    func handleExit(of proc: Process) {
        // The server goes on without the standalone proxy. Its handle is kept so
        // that a later teardown still sweeps a child it left on the port.
        if proc === auxProxyProcess {
            let cause = ServerExit.cause(
                signaled: proc.terminationReason == .uncaughtSignal,
                code: proc.terminationStatus
            )
            appendLog("[proxy] standalone proxy \(cause)")
            return
        }
        guard proc === process || proc === backendProcess else { return }
        let role: ServerExit.Role = proc === backendProcess ? .backend : backendProcess == nil ? .server : .proxy
        let partner = proc === process ? backendProcess : process
        // One that has exited too may still have its own reason on the way.
        let survivor = partner?.isRunning == true ? partner : nil
        let outcome = ServerExit.outcome(
            status: status,
            exited: role,
            signaled: proc.terminationReason == .uncaughtSignal,
            code: proc.terminationStatus,
            stopsPartner: survivor != nil
        )

        healthMonitor.stopMonitoring()
        startedAt = nil
        appendLog(outcome.message)
        exitReason = outcome.message
        silencedProcess = survivor
        cleanupProcess()
        status = outcome.status
    }

    /// For tests: runs stand-in processes and tracks them as `start` does.
    func runStandIns(process: Process, backend: Process? = nil, status: ServerStatus) throws {
        let queue = DispatchQueue(label: "llm-serve-pipe", attributes: .concurrent)
        if let backend {
            configurePipes(for: backend, queue: queue)
            watchExit(of: backend)
            try backend.run()
            backendProcess = backend
        }
        configurePipes(for: process, queue: queue)
        watchExit(of: process)
        try process.run()
        self.process = process
        self.status = status
        exitReason = nil
    }

    /// Runs and tracks the standalone proxy. Internal for tests.
    func runStandaloneProxy(_ proxy: Process) throws {
        let queue = DispatchQueue(label: "llm-serve-pipe", attributes: .concurrent)
        configurePipes(for: proxy, queue: queue)
        watchExit(of: proxy)
        try proxy.run()
        auxProxyProcess = proxy
    }

    /// For tests: forgets the standalone proxy without sweeping the real port,
    /// as a teardown would.
    func dropStandaloneProxy() {
        auxProxyProcess = nil
        anthropicProxyAdopted = false
    }
}
