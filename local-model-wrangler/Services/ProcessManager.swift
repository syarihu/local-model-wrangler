import Foundation

/// 高頻度に流れる log 行を「本体 service の購読者」から切り離すための
/// 専用 ObservableObject。`ChatView` / `ServerManagementView` のような上位 View
/// は status などの低頻度値だけ購読したいケースが多いので、ログ系の publish を
/// この buffer に閉じ込めて、ログ表示 View だけが購読するようにする。
/// 単一ストリーム用 (`ProcessManager` / `EmbeddingServerService`) に共通で使える。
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

    /// `text` を改行で分割し、空行と除外パターンに合致する行をスキップして
    /// pending に積む。`flushInterval` 後にまとめて publish する。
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

/// repoID 毎に行配列を保持する dict-keyed 版。`MCPServerManager.serverLogs` /
/// `RepoService.buildLog` のように複数のログストリームを 1 service にまとめる
/// 用途で使う。observation を分離することで、上位 View はカード一覧の状態
/// (server status / config) だけを購読してログ更新では再評価されない構造にする。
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

    /// 指定 key のキューに `text` を分割追加。`flushInterval` 後にまとめて publish。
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
        // key ごとに `logs[key] = ...` を繰り返すと @Published が key 数だけ発火し
        // て、`whole-object` を購読している View (LogPanelView / ServerEditSheet)
        // が 1 flush で複数回再評価されてしまう。一度ローカルにマージしてから
        // 最後に 1 回だけ self.logs に代入する。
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
    /// `SemanticIndexService` 等、UI 階層に居ないサービスから chat サーバーを
    /// 一時停止/再起動するときに参照する canonical インスタンス。`StatusBarManager`
    /// と `SettingsWindow` も同じ instance を共有する。
    static let shared = ProcessManager()

    @Published var status: ServerStatus = .stopped
    @Published var errorMessage: String?
    @Published var sandboxEnabled: Bool = UserDefaults.standard.object(forKey: "sandboxEnabled") as? Bool ?? true
    @Published var useMLXProxy: Bool = UserDefaults.standard.object(forKey: "useMLXProxy") as? Bool ?? false
    @Published var toolMode: String = UserDefaults.standard.string(forKey: "toolMode") ?? "slim"
    @Published var verboseProxy: Bool = UserDefaults.standard.object(forKey: "verboseProxy") as? Bool ?? false

    /// log 行は `logBuffer` 側に分離して publish。`ProcessManager` 自体の
    /// `@Published` を発火させないので、`ChatView` のように `status` だけ気にして
    /// いる購読者が log flush で巻き込まれない。
    let logBuffer = LogBuffer(flushInterval: 0.15, maxLines: 200)

    /// llama-server / mlx-lm の stdout+stderr をファイルに永続化する書き込みキュー。
    /// UI 側の `LogBuffer` は 200 行で打ち切りになるので、KV cache eviction や
    /// slot 動作の調査に必要な長期ログはここに流す。append-only で 1 ファイルに
    /// 全セッションぶん書き続け、サーバ起動毎にセパレータ行を入れる。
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

        // 1) Start mlx-lm backend server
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

        // 2) Start proxy server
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

        // 3) Monitor proxy health (proxy checks backend via /health)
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

    /// 同期版 — `applicationWillTerminate` などアプリ終了前に確実に子プロセスを
    /// 落としたい場面用。`stop` の async dispatch はアプリ自体が消えるとレースで
    /// 負けて孤立プロセスが残るため、シャットダウン時はこちらを使う。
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

    /// `serverLogFileURL` に追記。書き込み中の I/O で MainActor を止めないよう
    /// utility queue に逃がす。テキストは server がそのまま吐いた raw bytes を
    /// 流すだけで、行分割や timestamp 付与は llama-server 側のフォーマットに任せる
    /// (server 自身が `[INFO] [time] ...` を出すので二重タイムスタンプは無駄)。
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

    /// サーバ起動時にセパレータを入れて、後で grep するときに「どのセッションの
    /// ログか」を識別しやすくする。`appendLog` 経由なので UI ログにも残る。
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
