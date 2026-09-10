import Foundation
import Yams

@MainActor
class RepoService: ObservableObject {
    static let shared = RepoService()

    @Published var reposConfig: ReposConfig = .init() {
        didSet { sortedReposCache = nil }
    }

    @Published var lastError: String?

    /// Memoized cache for `sortedRepos`. Invalidated on `reposConfig` update
    /// (`didSet`). Avoids the cost of the `ServerManagementView` parent
    /// re-sorting the dictionary on every body evaluation.
    private var sortedReposCache: [(String, RepoConfig)]?

    /// Per-repoID build logs separated into `buildLogStorage`. Keeps the
    /// `ServerManagementView` parent from re-evaluating on build-log flushes;
    /// only the edit sheet and log panel subscribe.
    let buildLogStorage = KeyedLogBuffer(flushInterval: 0.15, maxLinesPerKey: 500)

    /// Access exposed for compatibility. New subscribers should prefer
    /// `buildLogStorage.logs(for:)`.
    var buildLog: [String: [String]] {
        buildLogStorage.logs
    }

    private let appSettings: AppSettingsProviding

    init(settingsProvider: AppSettingsProviding = AppSettingsService.shared) {
        appSettings = settingsProvider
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
            lastError = L10n.repoErrorLoadFailed(error.localizedDescription)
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
            lastError = L10n.repoErrorSaveFailed(error.localizedDescription)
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
                lastError = L10n.repoErrorCloneFailed(result.output)
            }
        } catch {
            reposConfig.repos[id]?.cloneStatus = .error
            lastError = L10n.repoErrorCloneFailed(error.localizedDescription)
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
                lastError = L10n.repoErrorPullFailed(result.output)
            }
        } catch {
            lastError = L10n.repoErrorPullFailed(error.localizedDescription)
        }
    }

    // MARK: - Build (for llama.cpp etc.)

    func buildRepo(id: String, environment: [String: String]? = nil) async {
        guard let repo = reposConfig.repos[id],
              let buildCommand = repo.buildCommand,
              repo.cloneStatus == .cloned else { return }

        let localURL = repoLocalURL(for: repo)
        // Clear both buffer and published log at build start, so old build
        // output still pending via flush doesn't bleed into the new build.
        buildLogStorage.reset(key: id)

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
                lastError = L10n.repoErrorBuildFailedExit(result.exitCode)
            }
        } catch {
            lastError = L10n.repoErrorBuildFailed(error.localizedDescription)
        }
    }

    // MARK: - Xcode Detection

    /// Scans `/Applications` for an Xcode whose path contains no spaces. It only
    /// touches the filesystem and not `RepoService` state, so it's nonisolated
    /// to be callable from async caches etc. without occupying the MainActor.
    nonisolated func findSpaceFreeXcode() -> URL? {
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
        buildLogStorage.append(key: repoID, text: text)
    }

    var sortedRepos: [(String, RepoConfig)] {
        if let cached = sortedReposCache {
            return cached
        }
        let computed = reposConfig.repos.sorted { $0.value.name < $1.value.name }
        sortedReposCache = computed
        return computed
    }
}
