import Foundation
import Model
import Storage
import Utility

public enum MCPServerStartError: LocalizedError, Equatable, Sendable {
    case cannotStart
    case uvNotFound(String)
    case startFailed(repoName: String, reason: String)

    /// Localization hook. The app target installs an `L10n`-backed renderer at
    /// launch; this module can't reach the app's string catalog, so it ships the
    /// English text below as the fallback.
    public nonisolated(unsafe) static var messageProvider: (@Sendable (MCPServerStartError) -> String?)?

    public var errorDescription: String? {
        if let localized = Self.messageProvider?(self) { return localized }
        switch self {
        case .cannotStart:
            return "Cannot start MCP server"
        case let .uvNotFound(path):
            return "uv not found at \(path)"
        case let .startFailed(name, reason):
            return "Failed to start \(name): \(reason)"
        }
    }
}

@MainActor
public final class MCPServerManager: ObservableObject {
    public static var shared: MCPServerManager {
        get {
            if let instance = _shared { return instance }
            let instance = MCPServerManager()
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: MCPServerManager?

    /// Machine-readable reason for `lastError`, so the UI can offer a targeted
    /// remedy (the uv install hint) without string-matching localized text.
    public enum StartFailureKind: Sendable {
        case uvNotFound
    }

    public static var uvPathProvider: @MainActor @Sendable () -> String = {
        AppSettings.default.uvPath
    }

    public static var repoServiceProvider: @MainActor () -> RepoService = {
        RepoService.shared
    }

    @Published public var serverStatuses: [String: ServerStatus] = [:]
    @Published public var lastError: String?
    @Published public var lastErrorKind: StartFailureKind?

    private func setError(_ message: String, kind: StartFailureKind? = nil) {
        lastError = message
        lastErrorKind = kind
    }

    /// Per-repoID logs are published via `logStorage`, so the
    /// `ServerManagementView` parent only needs to subscribe to
    /// `serverStatuses` for card layout, while log updates are subscribed only
    /// by the LogPanel's MCP content and the EditSheet.
    public let logStorage = KeyedLogBuffer(flushInterval: 0.15, maxLinesPerKey: 500)

    private var processes: [String: Process] = [:]
    private let healthMonitor = ServerHealthMonitor.shared
    private var repoService: RepoService {
        Self.repoServiceProvider()
    }

    public init() {}

    // MARK: - Start

    public func startServer(repoID: String) {
        guard let repo = repoService.reposConfig.repos[repoID],
              let serverConfig = repo.serverConfig,
              repo.cloneStatus == .cloned
        else {
            setError(MCPServerStartError.cannotStart.localizedDescription)
            return
        }

        if processes[repoID]?.isRunning == true {
            return
        }

        serverStatuses[repoID] = .starting
        logStorage.reset(key: repoID)

        let repoURL = repoService.repoLocalURL(for: repo)
        let workDir: URL
        if let wd = serverConfig.workingDirectory {
            workDir = repoURL.appendingPathComponent(wd)
        } else {
            workDir = repoURL
        }

        let uvPath = PathResolver.expandTilde(Self.uvPathProvider())

        let proc = Process()
        let components = serverConfig.startCommand.components(separatedBy: " ")

        if components.first == "uv" {
            guard FileManager.default.fileExists(atPath: uvPath) else {
                serverStatuses[repoID] = .error
                setError(MCPServerStartError.uvNotFound(uvPath).localizedDescription, kind: .uvNotFound)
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
            setError(MCPServerStartError.startFailed(repoName: repo.name, reason: error.localizedDescription).localizedDescription)
        }
    }

    // MARK: - Stop

    public func stopServer(repoID: String) {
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

    public func stopAll() {
        for repoID in processes.keys {
            stopServer(repoID: repoID)
        }
    }

    /// Synchronous version, to reliably stop all MCP servers in `applicationWillTerminate`.
    public func stopAllSync(timeout: TimeInterval = 2.0) {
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

    public func status(for repoID: String) -> ServerStatus {
        serverStatuses[repoID] ?? .stopped
    }

    public func isRunning(_ repoID: String) -> Bool {
        processes[repoID]?.isRunning == true
    }

    // MARK: - Log

    public func logs(for repoID: String) -> [String] {
        logStorage.logs(for: repoID)
    }

    private func appendLog(repoID: String, text: String) {
        logStorage.append(key: repoID, text: text)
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
