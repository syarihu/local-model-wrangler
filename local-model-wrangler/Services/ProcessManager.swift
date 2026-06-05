import Foundation

/// Dedicated ObservableObject that decouples high-frequency log lines from
/// the host service's subscribers. Upper-level Views like `ChatView` /
/// `ServerManagementView` often only want to observe low-frequency values
/// such as status, so we confine log publishing to this buffer and let only
/// the log-display View subscribe to it.
/// Shared by single-stream uses (`ProcessManager` / `EmbeddingServerService`).
@MainActor
final class LogBuffer: ObservableObject {
    @Published private(set) var logLines: [String] = []

    private var pendingLogLines: [String] = []
    private var logFlushTask: Task<Void, Never>?
    private let flushInterval: TimeInterval
    private let maxLines: Int

    init(flushInterval: TimeInterval = 0.15, maxLines: Int = 200) {
        self.flushInterval = flushInterval
        self.maxLines = maxLines
    }

    /// Splits `text` by newlines, skips empty lines and lines matching the
    /// exclusion patterns, and queues the rest into pending. Publishes them
    /// together after `flushInterval`.
    func append(_ text: String, dropContaining: [String] = []) {
        let lines = text.components(separatedBy: .newlines)
        for line in lines where !line.isEmpty {
            if dropContaining.contains(where: { line.contains($0) }) { continue }
            pendingLogLines.append(line)
        }
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard logFlushTask == nil else { return }
        logFlushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.flushInterval * 1_000_000_000))
            self.logFlushTask = nil
            self.flush()
        }
    }

    private func flush() {
        guard !pendingLogLines.isEmpty else { return }
        var merged = logLines
        merged.append(contentsOf: pendingLogLines)
        if merged.count > maxLines {
            merged = Array(merged.suffix(maxLines))
        }
        logLines = merged
        pendingLogLines.removeAll(keepingCapacity: true)
    }
}

/// Dict-keyed variant that holds a line array per repoID. Used when one
/// service aggregates multiple log streams, like `MCPServerManager.serverLogs`
/// / `RepoService.buildLog`. Separating observation lets upper Views subscribe
/// only to the card-list state (server status / config) so they aren't
/// re-evaluated on log updates.
@MainActor
final class KeyedLogBuffer: ObservableObject {
    @Published private(set) var logs: [String: [String]] = [:]

    private var pendingLogs: [String: [String]] = [:]
    private var logFlushTask: Task<Void, Never>?
    private let flushInterval: TimeInterval
    private let maxLinesPerKey: Int

    init(flushInterval: TimeInterval = 0.15, maxLinesPerKey: Int = 500) {
        self.flushInterval = flushInterval
        self.maxLinesPerKey = maxLinesPerKey
    }

    func logs(for key: String) -> [String] {
        logs[key] ?? []
    }

    /// Splits and appends `text` into the queue for the given key. Publishes
    /// them together after `flushInterval`.
    func append(key: String, text: String) {
        let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }
        pendingLogs[key, default: []].append(contentsOf: lines)
        scheduleFlush()
    }

    func reset(key: String) {
        pendingLogs[key] = nil
        if logs[key] != nil {
            logs[key] = []
        }
    }

    private func scheduleFlush() {
        guard logFlushTask == nil else { return }
        logFlushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.flushInterval * 1_000_000_000))
            self.logFlushTask = nil
            self.flush()
        }
    }

    private func flush() {
        guard !pendingLogs.isEmpty else { return }
        // Repeating `logs[key] = ...` per key would fire @Published once per
        // key, causing Views that subscribe to the whole object (LogPanelView /
        // ServerEditSheet) to be re-evaluated multiple times per flush. Merge
        // locally first, then assign to self.logs exactly once at the end.
        var next = logs
        for (key, newLines) in pendingLogs {
            var existing = next[key] ?? []
            existing.append(contentsOf: newLines)
            if existing.count > maxLinesPerKey {
                existing = Array(existing.suffix(maxLinesPerKey))
            }
            next[key] = existing
        }
        pendingLogs.removeAll(keepingCapacity: true)
        logs = next
    }
}

@MainActor
class ProcessManager: ObservableObject {
    /// Canonical instance referenced when services outside the UI hierarchy
    /// (e.g. `SemanticIndexService`) pause/restart the chat server.
    /// `StatusBarManager` and `SettingsWindow` share the same instance.
    static let shared = ProcessManager()

    @Published var status: ServerStatus = .stopped
    @Published var errorMessage: String?
    @Published var sandboxEnabled: Bool = UserDefaults.standard.object(forKey: "sandboxEnabled") as? Bool ?? true
    @Published var useMLXProxy: Bool = UserDefaults.standard.object(forKey: "useMLXProxy") as? Bool ?? false
    @Published var toolMode: String = UserDefaults.standard.string(forKey: "toolMode") ?? "slim"
    @Published var verboseProxy: Bool = UserDefaults.standard.object(forKey: "verboseProxy") as? Bool ?? false

    /// Log lines are published separately via `logBuffer`. Since this does not
    /// fire `ProcessManager`'s own `@Published`, subscribers that only care
    /// about `status` (like `ChatView`) aren't dragged in on log flushes.
    let logBuffer = LogBuffer(flushInterval: 0.15, maxLines: 200)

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
    var serverLogFileURL: URL {
        AppSettingsService.shared.baseDirectoryURL
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("llama-server.log")
    }

    private var process: Process?
    private var backendProcess: Process?
    private var startedAt: Date?
    private let startupGracePeriod: TimeInterval = 10
    private let healthMonitor = ServerHealthMonitor.shared

    var hasProcess: Bool {
        process != nil
    }

    func setSandboxEnabled(_ enabled: Bool) {
        guard status == .stopped else { return }
        sandboxEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "sandboxEnabled")
    }

    func setUseMLXProxy(_ enabled: Bool) {
        guard status == .stopped else { return }
        useMLXProxy = enabled
        UserDefaults.standard.set(enabled, forKey: "useMLXProxy")
    }

    func setToolMode(_ mode: String) {
        guard status == .stopped else { return }
        toolMode = mode
        UserDefaults.standard.set(mode, forKey: "toolMode")
    }

    func setVerboseProxy(_ enabled: Bool) {
        guard status == .stopped else { return }
        verboseProxy = enabled
        UserDefaults.standard.set(enabled, forKey: "verboseProxy")
    }

    // MARK: - Start

    func start(model: ModelConfig) {
        guard status == .stopped || status == .error else { return }

        if process != nil {
            cleanupProcess()
        }

        if model.isMLX, useMLXProxy {
            startMLXProxyMode(model: model)
        } else {
            startSingleProcess(model: model)
        }
    }

    private func startMLXProxyMode(model: ModelConfig) {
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
        appendServerLogSessionMarker("MLX backend + proxy start: \(model.id)")

        let queue = DispatchQueue(label: "llm-serve-pipe", attributes: .concurrent)

        let backend = Process()
        backend.executableURL = CommandLineBuilder.mlxServerPath
        backend.arguments = CommandLineBuilder.buildMLXArguments(for: model)
        configurePipes(for: backend, queue: queue)

        do {
            try backend.run()
            backendProcess = backend
            appendLog("[proxy] mlx-lm backend started on port \(CommandLineBuilder.mlxBackendPort)")
        } catch {
            status = .error
            errorMessage = "バックエンドの起動に失敗しました: \(error.localizedDescription)"
            return
        }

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
            errorMessage = "プロキシの起動に失敗しました: \(error.localizedDescription)"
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

        let proc = Process()
        let queue = DispatchQueue(label: "llm-serve-pipe", attributes: .concurrent)

        if sandboxEnabled, !model.isMLX {
            let serverURL = CommandLineBuilder.serverPath(for: model)
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            let serverArgs = CommandLineBuilder.buildArguments(for: model)
            proc.arguments = ["-p", CommandLineBuilder.sandboxProfile, serverURL.path] + serverArgs
        } else {
            let serverURL = CommandLineBuilder.serverPath(for: model)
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
                process = proc
                runError = nil
                break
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

        if runError != nil {
            status = .error
            errorMessage = "サーバーの起動に失敗しました: \(runError!.localizedDescription)"
            process = nil
            return
        }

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

    func stop() {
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
    }

    /// Synchronous variant — for cases like `applicationWillTerminate` where we
    /// must reliably kill child processes before the app exits. `stop`'s async
    /// dispatch loses the race and leaves orphaned processes when the app
    /// itself disappears, so use this at shutdown time.
    func stopSync(timeout: TimeInterval = 2.0) {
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

    private func observePipe(_ pipe: Pipe, queue: DispatchQueue, handler: @escaping (String) -> Void) {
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
        } else if let startedAt, Date().timeIntervalSince(startedAt) < startupGracePeriod {
            // keep .starting during grace period
        } else {
            startedAt = nil
            status = .error
            errorMessage = "サーバーが応答を停止しました"
        }
    }
}
