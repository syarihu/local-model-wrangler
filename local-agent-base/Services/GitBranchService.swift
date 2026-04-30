import Foundation

/// 各 ExplorationTarget の現在 git ブランチを追跡するサービス。
///
/// 役割: UI に「いま何のブランチを検索してるか」を見せるため。`.git/HEAD` を
/// FSEvents で監視して、`git checkout` が走ったら即座にブランチ名を更新する。
///
/// Worktree 対応: worktree 内では `<root>/.git` がディレクトリではなくファイル
/// (gitdir 参照) になるが、`git rev-parse --abbrev-ref HEAD` を `-C <root>` で
/// 呼べば git 自身が解決してくれるので、こちら側で特別な分岐は不要。
@MainActor
class GitBranchService: ObservableObject {
    static let shared = GitBranchService()

    /// target.id → 現在ブランチ名 (e.g. "main", "feature-x")。
    /// 取得失敗 / 非 git ディレクトリは entry 自体が無し。
    @Published private(set) var branches: [UUID: String] = [:]

    private var watchers: [UUID: FSEventsWatcher] = [:]
    private var loopTask: Task<Void, Never>?

    private let targetService = ExplorationTargetService.shared

    private static let reconcileInterval: TimeInterval = 30

    func start() {
        guard loopTask == nil else { return }
        reconcile()
        loopTask = Task { @MainActor [weak self] in
            await self?.runLoop()
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        for watcher in watchers.values {
            watcher.stop()
        }
        watchers.removeAll()
        branches.removeAll()
    }

    /// target 追加直後等、次のティックを待たずに反映させたい時に呼ぶ。
    func refresh() {
        reconcile()
    }

    // MARK: - Loop

    private func runLoop() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(Self.reconcileInterval))
            } catch {
                return
            }
            reconcile()
        }
    }

    private func reconcile() {
        let activeTargets = targetService.targets
        let activeIDs = Set(activeTargets.map(\.id))

        // 新規 target に watcher を立てて初回ブランチ取得
        for target in activeTargets where watchers[target.id] == nil {
            ensureWatcher(for: target)
            refreshBranch(for: target)
        }

        // 消えた target の watcher を停止
        for (id, watcher) in watchers where !activeIDs.contains(id) {
            watcher.stop()
            watchers[id] = nil
            branches[id] = nil
        }
    }

    // MARK: - Watcher

    private func ensureWatcher(for target: ExplorationTarget) {
        let rootPath = PathResolver.expandTilde(target.path)
        let target = target // capture
        let watcher = FSEventsWatcher(path: rootPath) { [weak self] urls in
            Task { @MainActor [weak self] in
                self?.handleEvents(urls, target: target, rootPath: rootPath)
            }
        }
        watcher.start()
        watchers[target.id] = watcher
    }

    private func handleEvents(_ urls: [URL], target: ExplorationTarget, rootPath: String) {
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        // `.git/HEAD` か worktree 配下の HEAD のいずれかが変わったら再取得。
        // それ以外 (通常のソースファイル変更) では git ブランチは変わらないので
        // 反応しない。
        let shouldRefresh = urls.contains { url in
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(rootPrefix) else { return false }
            let rel = String(path.dropFirst(rootPrefix.count))
            return rel == ".git/HEAD" || rel.hasPrefix(".git/worktrees/")
        }
        if shouldRefresh {
            refreshBranch(for: target)
        }
    }

    // MARK: - Branch fetch

    private func refreshBranch(for target: ExplorationTarget) {
        let rootPath = PathResolver.expandTilde(target.path)
        let targetID = target.id
        Task { @MainActor [weak self] in
            let branch = await Self.readBranch(at: rootPath)
            self?.branches[targetID] = branch
        }
    }

    /// `git rev-parse --abbrev-ref HEAD` を実行してブランチ名を取得。
    /// detached / 重い処理 (Process 起動) なので必ずバックグラウンドで呼ぶ。
    nonisolated static func readBranch(at rootPath: String) async -> String? {
        await Task.detached(priority: .utility) {
            let gitDir = URL(fileURLWithPath: rootPath).appendingPathComponent(".git")
            guard FileManager.default.fileExists(atPath: gitDir.path) else { return nil }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            proc.arguments = ["-C", rootPath, "rev-parse", "--abbrev-ref", "HEAD"]
            let stdout = Pipe()
            proc.standardOutput = stdout
            proc.standardError = Pipe()
            do {
                try proc.run()
            } catch {
                return nil
            }
            // pipe デッドロック回避: 先に読んでから exit 待ち。
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            let text = String(data: data, encoding: .utf8) ?? ""
            let branch = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // detached HEAD 等で `HEAD` が返ってきた場合は短縮 SHA で代用。
            if branch == "HEAD" {
                return await readShortSHA(at: rootPath)
            }
            return branch.isEmpty ? nil : branch
        }.value
    }

    /// detached HEAD 状態 (`HEAD~3` をチェックアウト等) で `--abbrev-ref` が
    /// "HEAD" を返したときの fallback。短縮 SHA を出して「detached」と分かる
    /// ようにする (UI では "@abc123" 等で表示する想定)。
    private nonisolated static func readShortSHA(at rootPath: String) async -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["-C", rootPath, "rev-parse", "--short", "HEAD"]
        let stdout = Pipe()
        proc.standardOutput = stdout
        proc.standardError = Pipe()
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        let text = String(data: data, encoding: .utf8) ?? ""
        let sha = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : "@\(sha)"
    }
}
