import Foundation
import Yams

@MainActor
class RepoService: ObservableObject {
    static let shared = RepoService()

    @Published var reposConfig: ReposConfig = .init()
    @Published var lastError: String?
    @Published var buildLog: [String: [String]] = [:]

    private let appSettings = AppSettingsService.shared

    /// repoID 毎の未 publish 行。ビルド出力は burst で来るので、1 行毎に
    /// `buildLog[repoID] = ...` 全置換すると ServerManagement 系の View が
    /// 連打されて重くなる。`ProcessManager` / `MCPServerManager` /
    /// `EmbeddingServerService` と同じく 150ms 単位にまとめて 1 回だけ assign する。
    private var pendingBuildLog: [String: [String]] = [:]
    private var buildLogFlushTask: Task<Void, Never>?
    private static let buildLogFlushInterval: TimeInterval = 0.15
    private static let buildLogMaxLines: Int = 500

    init() {
        _ = load()
    }

    // MARK: - Repo Path Resolution

    func repoLocalURL(for repo: RepoConfig) -> URL {
        if let localPath = repo.localPath, !localPath.isEmpty {
            return URL(fileURLWithPath: PathResolver.expandTilde(localPath))
        }
        return appSettings.reposDirectoryURL.appendingPathComponent(repo.id)
    }

    // MARK: - Load / Save

    @discardableResult
    func load() -> Bool {
        let url = appSettings.reposConfigURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            reposConfig = ReposConfig()
            initializeDefaults()
            return true
        }
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            let decoder = YAMLDecoder()
            reposConfig = try decoder.decode(ReposConfig.self, from: content)
            refreshCloneStatuses()
            lastError = nil
            return true
        } catch {
            lastError = "repos.yaml の読み込みに失敗: \(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func save() -> Bool {
        appSettings.ensureDirectoryStructure()
        do {
            let encoder = YAMLEncoder()
            let yamlString = try encoder.encode(reposConfig)
            let url = appSettings.reposConfigURL
            try yamlString.write(to: url, atomically: true, encoding: .utf8)
            lastError = nil
            return true
        } catch {
            lastError = "repos.yaml の保存に失敗: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - Clone Status Detection

    func refreshCloneStatuses() {
        for (key, repo) in reposConfig.repos {
            let localURL = repoLocalURL(for: repo)
            let gitDir = localURL.appendingPathComponent(".git")
            if FileManager.default.fileExists(atPath: gitDir.path) {
                reposConfig.repos[key]?.cloneStatus = .cloned
            } else if repo.cloneStatus != .cloning {
                reposConfig.repos[key]?.cloneStatus = .notCloned
            }
        }
    }

    // MARK: - Default Repos

    func initializeDefaults() {
        let defaults: [(String, RepoConfig)] = [
            ("llama-cpp", RepoConfig(
                id: "llama-cpp",
                name: "llama.cpp",
                gitURL: "git@github.com:ggml-org/llama.cpp.git",
                repoType: .llamaCpp,
                buildCommand: "cmake -B build && cmake --build build --config Release -j",
                isDefault: true,
                cloneStatus: .notCloned
            )),
            ("claude-code-mlx-proxy", RepoConfig(
                id: "claude-code-mlx-proxy",
                name: "Claude Code MLX Proxy",
                gitURL: "git@github.com:syarihu/claude-code-mlx-proxy.git",
                repoType: .proxy,
                isDefault: true,
                cloneStatus: .notCloned,
                serverConfig: MCPServerConfig(
                    startCommand: "uv run main.py",
                    environmentVariables: [
                        "PORT": "8888",
                        "HOST": "127.0.0.1",
                        "TOOL_MODE": "slim",
                        "VERBOSE": "false"
                    ],
                    port: 8888,
                    transportType: .http,
                    healthCheckURL: nil,
                    autoStart: false
                )
            ))
        ]

        for (key, config) in defaults {
            if reposConfig.repos[key] == nil {
                reposConfig.repos[key] = config
            }
        }

        refreshCloneStatuses()
        _ = save()
    }

    // MARK: - CRUD

    func addRepo(_ repo: RepoConfig) {
        reposConfig.repos[repo.id] = repo
        _ = save()
    }

    func updateRepo(_ repo: RepoConfig) {
        reposConfig.repos[repo.id] = repo
        _ = save()
    }

    func deleteRepo(id: String, deleteFiles: Bool = false) {
        if deleteFiles, let repo = reposConfig.repos[id] {
            let localURL = repoLocalURL(for: repo)
            try? FileManager.default.removeItem(at: localURL)
        }
        reposConfig.repos.removeValue(forKey: id)
        _ = save()
    }

    // MARK: - Clone

    func cloneRepo(id: String) async {
        guard var repo = reposConfig.repos[id] else { return }
        repo.cloneStatus = .cloning
        reposConfig.repos[id] = repo

        let targetURL = repoLocalURL(for: repo)
        appSettings.ensureDirectoryStructure()

        do {
            var args = ["clone", repo.gitURL, targetURL.path]
            if let branch = repo.branch {
                args.insert(contentsOf: ["-b", branch], at: 1)
            }

            let result = try await ShellHelper.run(
                executable: "/usr/bin/git",
                arguments: args
            ) { [weak self] text in
                Task { @MainActor in
                    self?.appendBuildLog(repoID: id, text: text)
                }
            }

            if result.exitCode == 0 {
                reposConfig.repos[id]?.cloneStatus = .cloned
            } else {
                reposConfig.repos[id]?.cloneStatus = .error
                lastError = "クローンに失敗: \(result.output)"
            }
        } catch {
            reposConfig.repos[id]?.cloneStatus = .error
            lastError = "クローンに失敗: \(error.localizedDescription)"
        }

        _ = save()
    }

    func cloneAll() async {
        let uncloned = reposConfig.repos.filter { $0.value.cloneStatus == .notCloned }
        for (id, _) in uncloned {
            await cloneRepo(id: id)
        }
    }

    // MARK: - Pull

    func pullRepo(id: String) async {
        guard let repo = reposConfig.repos[id], repo.cloneStatus == .cloned else { return }
        let localURL = repoLocalURL(for: repo)

        do {
            let result = try await ShellHelper.run(
                executable: "/usr/bin/git",
                arguments: ["pull"],
                workingDirectory: localURL
            ) { [weak self] text in
                Task { @MainActor in
                    self?.appendBuildLog(repoID: id, text: text)
                }
            }

            if result.exitCode != 0 {
                lastError = "Pull に失敗: \(result.output)"
            }
        } catch {
            lastError = "Pull に失敗: \(error.localizedDescription)"
        }
    }

    // MARK: - Build (for llama.cpp etc.)

    func buildRepo(id: String, environment: [String: String]? = nil) async {
        guard let repo = reposConfig.repos[id],
              let buildCommand = repo.buildCommand,
              repo.cloneStatus == .cloned else { return }

        let localURL = repoLocalURL(for: repo)
        // ビルド開始時はバッファ・公開ログともクリア。flush 経由で到着待ちの
        // 旧ビルド出力を新ビルドに混入させない。
        pendingBuildLog[id] = nil
        buildLog[id] = []

        do {
            let result = try await ShellHelper.runShell(
                command: buildCommand,
                workingDirectory: localURL,
                environment: environment
            ) { [weak self] text in
                Task { @MainActor in
                    self?.appendBuildLog(repoID: id, text: text)
                }
            }

            if result.exitCode != 0 {
                lastError = "ビルドに失敗 (exit \(result.exitCode))"
            }
        } catch {
            lastError = "ビルドに失敗: \(error.localizedDescription)"
        }
    }

    // MARK: - Xcode Detection

    func findSpaceFreeXcode() -> URL? {
        let appsDir = URL(fileURLWithPath: "/Applications")
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: appsDir, includingPropertiesForKeys: nil
        ) else { return nil }

        return contents
            .filter { url in
                let name = url.lastPathComponent
                return name.hasPrefix("Xcode") && name.hasSuffix(".app")
                    && !name.contains(" ")
                    && FileManager.default.fileExists(
                        atPath: url.appendingPathComponent("Contents/Developer").path
                    )
            }
            .first
    }

    // MARK: - Log

    private func appendBuildLog(repoID: String, text: String) {
        let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }
        pendingBuildLog[repoID, default: []].append(contentsOf: lines)
        scheduleBuildLogFlush()
    }

    private func scheduleBuildLogFlush() {
        guard buildLogFlushTask == nil else { return }
        buildLogFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.buildLogFlushInterval * 1_000_000_000))
            guard let self else { return }
            self.buildLogFlushTask = nil
            self.flushPendingBuildLog()
        }
    }

    private func flushPendingBuildLog() {
        guard !pendingBuildLog.isEmpty else { return }
        for (repoID, newLines) in pendingBuildLog {
            var existing = buildLog[repoID] ?? []
            existing.append(contentsOf: newLines)
            if existing.count > Self.buildLogMaxLines {
                existing = Array(existing.suffix(Self.buildLogMaxLines))
            }
            buildLog[repoID] = existing
        }
        pendingBuildLog.removeAll(keepingCapacity: true)
    }

    var sortedRepos: [(String, RepoConfig)] {
        reposConfig.repos.sorted { $0.value.name < $1.value.name }
    }
}
