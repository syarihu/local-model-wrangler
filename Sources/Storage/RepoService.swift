import Foundation
import Model
import Utility
import Yams

public enum RepoError: LocalizedError, Equatable, Sendable {
    case loadFailed(String)
    case saveFailed(String)
    case cloneFailed(String)
    case pullFailed(String)
    case buildFailedExit(Int32)
    case buildFailed(String)

    /// Localization hook. See `ConfigError.messageProvider`.
    public nonisolated(unsafe) static var messageProvider: (@Sendable (RepoError) -> String?)?

    public var errorDescription: String? {
        if let localized = Self.messageProvider?(self) { return localized }
        switch self {
        case let .loadFailed(msg): return "Failed to load repos.yaml: \(msg)"
        case let .saveFailed(msg): return "Failed to save repos.yaml: \(msg)"
        case let .cloneFailed(msg): return "Failed to clone repository: \(msg)"
        case let .pullFailed(msg): return "Failed to pull repository: \(msg)"
        case let .buildFailedExit(code): return "Build failed with exit code \(code)"
        case let .buildFailed(msg): return "Build failed: \(msg)"
        }
    }
}

@MainActor
public final class RepoService: ObservableObject {
    public static var shared: RepoService {
        get {
            if let instance = _shared { return instance }
            let instance = if let provider = defaultSettingsProvider?() {
                RepoService(settingsProvider: provider)
            } else {
                RepoService(
                    reposConfigURL: PathResolver.reposConfigURL(for: AppSettings.default),
                    reposDirectoryURL: PathResolver.reposDirectoryURL(for: AppSettings.default)
                )
            }
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: RepoService?

    /// Settings source used when `shared` has to create the instance itself.
    /// See `ConfigService.defaultSettingsProvider` for why this exists.
    public nonisolated(unsafe) static var defaultSettingsProvider: (@MainActor @Sendable () -> any AppSettingsProviding)?

    @Published public var reposConfig: ReposConfig = .init() {
        didSet { sortedReposCache = nil }
    }

    @Published public var lastError: String?

    /// Memoized cache for `sortedRepos`. Invalidated on `reposConfig` update
    /// (`didSet`). Avoids the cost of the `ServerManagementView` parent
    /// re-sorting the dictionary on every body evaluation.
    private var sortedReposCache: [(String, RepoConfig)]?

    /// Per-repoID build logs separated into `buildLogStorage`. Keeps the
    /// `ServerManagementView` parent from re-evaluating on build-log flushes;
    /// only the edit sheet and log panel subscribe.
    public let buildLogStorage = KeyedLogBuffer(flushInterval: 0.15, maxLinesPerKey: 500)

    /// Access exposed for compatibility. New subscribers should prefer
    /// `buildLogStorage.logs(for:)`.
    public var buildLog: [String: [String]] {
        buildLogStorage.logs
    }

    private let settingsProvider: (any AppSettingsProviding)?
    private let reposConfigURL: URL
    private let reposDirectoryURL: URL

    public init(
        reposConfigURL: URL,
        reposDirectoryURL: URL,
        settingsProvider: (any AppSettingsProviding)? = nil
    ) {
        self.settingsProvider = settingsProvider
        self.reposConfigURL = reposConfigURL
        self.reposDirectoryURL = reposDirectoryURL
        _ = load()
    }

    public convenience init(settingsProvider: any AppSettingsProviding) {
        self.init(
            reposConfigURL: settingsProvider.reposConfigURL,
            reposDirectoryURL: settingsProvider.reposDirectoryURL,
            settingsProvider: settingsProvider
        )
    }

    // MARK: - Repo Path Resolution

    public func repoLocalURL(for repo: RepoConfig) -> URL {
        if let localPath = repo.localPath, !localPath.isEmpty {
            return URL(fileURLWithPath: PathResolver.expandTilde(localPath))
        }
        return reposDirectoryURL.appendingPathComponent(repo.id)
    }

    // MARK: - Load / Save

    @discardableResult
    public func load() -> Bool {
        let url = reposConfigURL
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
            lastError = RepoError.loadFailed(error.localizedDescription).errorDescription
            return false
        }
    }

    @discardableResult
    public func save() -> Bool {
        if let settingsProvider {
            settingsProvider.ensureDirectoryStructure()
        } else {
            let dir = reposConfigURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        do {
            let encoder = YAMLEncoder()
            let yamlString = try encoder.encode(reposConfig)
            let url = reposConfigURL
            try yamlString.write(to: url, atomically: true, encoding: .utf8)
            lastError = nil
            return true
        } catch {
            lastError = RepoError.saveFailed(error.localizedDescription).errorDescription
            return false
        }
    }

    // MARK: - Clone Status Detection

    public func refreshCloneStatuses() {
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

    public func initializeDefaults() {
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

    public func addRepo(_ repo: RepoConfig) {
        reposConfig.repos[repo.id] = repo
        _ = save()
    }

    public func updateRepo(_ repo: RepoConfig) {
        reposConfig.repos[repo.id] = repo
        _ = save()
    }

    public func deleteRepo(id: String, deleteFiles: Bool = false) {
        if deleteFiles, let repo = reposConfig.repos[id] {
            let localURL = repoLocalURL(for: repo)
            try? FileManager.default.removeItem(at: localURL)
        }
        reposConfig.repos.removeValue(forKey: id)
        _ = save()
    }

    // MARK: - Clone

    public func cloneRepo(id: String) async {
        guard var repo = reposConfig.repos[id] else { return }
        repo.cloneStatus = .cloning
        reposConfig.repos[id] = repo

        let targetURL = repoLocalURL(for: repo)
        if let settingsProvider {
            settingsProvider.ensureDirectoryStructure()
        } else {
            let dir = targetURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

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
                lastError = RepoError.cloneFailed(result.output).errorDescription
            }
        } catch {
            reposConfig.repos[id]?.cloneStatus = .error
            lastError = RepoError.cloneFailed(error.localizedDescription).errorDescription
        }

        _ = save()
    }

    public func cloneAll() async {
        let uncloned = reposConfig.repos.filter { $0.value.cloneStatus == .notCloned }
        for (id, _) in uncloned {
            await cloneRepo(id: id)
        }
    }

    // MARK: - Pull

    public func pullRepo(id: String) async {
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
                lastError = RepoError.pullFailed(result.output).errorDescription
            }
        } catch {
            lastError = RepoError.pullFailed(error.localizedDescription).errorDescription
        }
    }

    // MARK: - Build (for llama.cpp etc.)

    public func buildRepo(id: String, environment: [String: String]? = nil) async {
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
                lastError = RepoError.buildFailedExit(result.exitCode).errorDescription
            }
        } catch {
            lastError = RepoError.buildFailed(error.localizedDescription).errorDescription
        }
    }

    // MARK: - Xcode Detection

    /// Scans `/Applications` for an Xcode whose path contains no spaces. It only
    /// touches the filesystem and not `RepoService` state, so it's nonisolated
    /// to be callable from async caches etc. without occupying the MainActor.
    public nonisolated func findSpaceFreeXcode() -> URL? {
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

    public func appendBuildLog(repoID: String, text: String) {
        buildLogStorage.append(key: repoID, text: text)
    }

    public var sortedRepos: [(String, RepoConfig)] {
        if let cached = sortedReposCache {
            return cached
        }
        let computed = reposConfig.repos.sorted { $0.value.name < $1.value.name }
        sortedReposCache = computed
        return computed
    }
}
