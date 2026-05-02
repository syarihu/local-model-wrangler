import Foundation

@MainActor
class MCPServerManager: ObservableObject {
    static let shared = MCPServerManager()

    @Published var serverStatuses: [String: ServerStatus] = [:]
    @Published var serverLogs: [String: [String]] = [:]
    @Published var lastError: String?

    private var processes: [String: Process] = [:]
    private let healthMonitor = ServerHealthMonitor.shared
    private let repoService = RepoService.shared

    /// repoID -> 未 publish の追加行。MCP サーバーは初期化時にバースト的に
    /// stderr へ吐く実装が多いので、1 行ごとに serverLogs[repoID] = ... 更新だと
    /// SwiftUI 側 NSTextView の更新が連打されてフリーズする。150ms 単位に
    /// まとめて 1 回だけ assign する。
    private var pendingMCPLogs: [String: [String]] = [:]
    private var logFlushTask: Task<Void, Never>?
    private static let logFlushInterval: TimeInterval = 0.15
    private static let logMaxLines: Int = 500

    // MARK: - Start

    func startServer(repoID: String) {
        guard let repo = repoService.reposConfig.repos[repoID],
              let serverConfig = repo.serverConfig,
              repo.cloneStatus == .cloned
        else {
            lastError = "サーバーを起動できません（リポジトリ未クローンまたは設定なし）"
            return
        }

        if processes[repoID]?.isRunning == true {
            return
        }

        serverStatuses[repoID] = .starting
        serverLogs[repoID] = []

        let repoURL = repoService.repoLocalURL(for: repo)
        let workDir: URL
        if let wd = serverConfig.workingDirectory {
            workDir = repoURL.appendingPathComponent(wd)
        } else {
            workDir = repoURL
        }

        let appSettings = AppSettingsService.shared
        let uvPath = PathResolver.expandTilde(appSettings.settings.uvPath)

        let proc = Process()
        let components = serverConfig.startCommand.components(separatedBy: " ")

        if components.first == "uv" {
            guard FileManager.default.fileExists(atPath: uvPath) else {
                serverStatuses[repoID] = .error
                lastError = "uv が見つかりません（パス: \(uvPath)）"
                appendLog(repoID: repoID, text: "[mcp] uv が見つかりません: \(uvPath)")
                return
            }
            proc.executableURL = URL(fileURLWithPath: uvPath)
            proc.arguments = Array(components.dropFirst())
        } else {
            proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
            proc.arguments = ["-c", serverConfig.startCommand]
        }

        proc.currentDirectoryURL = workDir

        var env = ProcessInfo.processInfo.environment
        for (key, value) in serverConfig.environmentVariables {
            env[key] = value
        }
        proc.environment = env

        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr

        let queue = DispatchQueue(label: "mcp-server-\(repoID)", attributes: .concurrent)

        observePipe(stdout, repoID: repoID, queue: queue)
        observePipe(stderr, repoID: repoID, queue: queue)

        proc.terminationHandler = { [weak self] process in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let code = process.terminationStatus
                if code != 0 {
                    self.appendLog(repoID: repoID, text: "[mcp] プロセスが異常終了しました (exit code: \(code))")
                    self.serverStatuses[repoID] = .error
                } else {
                    self.appendLog(repoID: repoID, text: "[mcp] プロセスが終了しました")
                    if self.serverStatuses[repoID] != .stopped {
                        self.serverStatuses[repoID] = .stopped
                    }
                }
                self.healthMonitor.stopMonitoring(id: "mcp-\(repoID)")
                self.processes.removeValue(forKey: repoID)
            }
        }

        do {
            try proc.run()
            processes[repoID] = proc
            appendLog(repoID: repoID, text: "[mcp] サーバー起動: \(repo.name)")

            if let healthURL = serverConfig.healthCheckURL {
                healthMonitor.startMonitoring(id: "mcp-\(repoID)", url: healthURL) { [weak self] healthy in
                    Task { @MainActor in
                        guard let self else { return }
                        if healthy {
                            if self.serverStatuses[repoID] != .running {
                                self.serverStatuses[repoID] = .running
                            }
                        } else if self.processes[repoID]?.isRunning != true {
                            self.serverStatuses[repoID] = .stopped
                            self.healthMonitor.stopMonitoring(id: "mcp-\(repoID)")
                        } else if self.serverStatuses[repoID] != .error {
                            self.serverStatuses[repoID] = .error
                            self.appendLog(repoID: repoID, text: "[mcp] ヘルスチェック失敗: \(healthURL)")
                        }
                    }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        if self.processes[repoID]?.isRunning == true {
                            self.serverStatuses[repoID] = .running
                        } else {
                            self.serverStatuses[repoID] = .error
                        }
                    }
                }
            }
        } catch {
            serverStatuses[repoID] = .error
            lastError = "\(repo.name) の起動に失敗: \(error.localizedDescription)"
        }
    }

    // MARK: - Stop

    func stopServer(repoID: String) {
        healthMonitor.stopMonitoring(id: "mcp-\(repoID)")

        guard let proc = processes[repoID] else {
            serverStatuses[repoID] = .stopped
            return
        }

        processes.removeValue(forKey: repoID)
        serverStatuses[repoID] = .stopped
        appendLog(repoID: repoID, text: "[mcp] サーバー停止")

        terminateInBackground(proc)
    }

    func stopAll() {
        for repoID in processes.keys {
            stopServer(repoID: repoID)
        }
    }

    /// 同期版 — `applicationWillTerminate` で全 MCP サーバーを確実に落とす。
    func stopAllSync(timeout: TimeInterval = 2.0) {
        let count = max(processes.count, 1)
        let perProc = max(timeout / Double(count), 0.3)
        for repoID in Array(processes.keys) {
            healthMonitor.stopMonitoring(id: "mcp-\(repoID)")
            if let proc = processes.removeValue(forKey: repoID) {
                serverStatuses[repoID] = .stopped
                Self.terminateSync(proc, timeout: perProc)
            }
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

    // MARK: - Status

    func status(for repoID: String) -> ServerStatus {
        serverStatuses[repoID] ?? .stopped
    }

    func isRunning(_ repoID: String) -> Bool {
        processes[repoID]?.isRunning == true
    }

    // MARK: - Log

    func logs(for repoID: String) -> [String] {
        serverLogs[repoID] ?? []
    }

    private func appendLog(repoID: String, text: String) {
        let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }
        pendingMCPLogs[repoID, default: []].append(contentsOf: lines)
        scheduleLogFlush()
    }

    private func scheduleLogFlush() {
        guard logFlushTask == nil else { return }
        logFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.logFlushInterval * 1_000_000_000))
            guard let self else { return }
            self.logFlushTask = nil
            self.flushPendingMCPLogs()
        }
    }

    private func flushPendingMCPLogs() {
        guard !pendingMCPLogs.isEmpty else { return }
        for (repoID, newLines) in pendingMCPLogs {
            var existing = serverLogs[repoID] ?? []
            existing.append(contentsOf: newLines)
            if existing.count > Self.logMaxLines {
                existing = Array(existing.suffix(Self.logMaxLines))
            }
            serverLogs[repoID] = existing
        }
        pendingMCPLogs.removeAll(keepingCapacity: true)
    }

    // MARK: - Pipe Observation

    private nonisolated func observePipe(_ pipe: Pipe, repoID: String, queue: DispatchQueue) {
        let fileHandle = pipe.fileHandleForReading
        queue.async {
            while true {
                let data = fileHandle.availableData
                if data.isEmpty { break }
                if let text = String(data: data, encoding: .utf8) {
                    Task { @MainActor [weak self] in
                        self?.appendLog(repoID: repoID, text: text)
                    }
                }
            }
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
}
