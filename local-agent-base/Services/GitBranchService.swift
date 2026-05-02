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
        // 旧実装は repo root 全体を監視していて、通常のソース編集・ビルド生成物
        // などの大量イベントを毎回 MainActor へ流していた。実際に必要なのは
        // `<gitdir>/HEAD` の変化だけなので、監視範囲を `.git` (worktree なら
        // 参照先 gitdir) に絞り、フィルタも FSEvents の bg queue 側で済ませる。
        guard let gitDirPath = Self.resolveGitDir(rootPath: rootPath) else {
            // 非 git ディレクトリは watcher を立てない。branches[id] も nil のまま。
            return
        }
        let targetID = target.id
        let watcher = FSEventsWatcher(path: gitDirPath) { [weak self] urls in
            // bg queue 上で filter する。`/HEAD` を末尾に持つパスだけ意味があり、
            // それ以外 (refs/, packed-refs, COMMIT_EDITMSG 等) はブランチ名と無関係。
            let needsRefresh = urls.contains { url in
                url.standardizedFileURL.path.hasSuffix("/HEAD")
            }
            guard needsRefresh else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      let liveTarget = self.targetService.targets.first(where: { $0.id == targetID })
                else { return }
                self.refreshBranch(for: liveTarget)
            }
        }
        watcher.start()
        watchers[target.id] = watcher
    }

    /// repo root から監視すべき gitdir パスを解決する。`<root>/.git` が
    /// ディレクトリなら通常リポなのでそのまま、ファイル (worktree の `.git`
    /// 参照) なら `gitdir: ` 行を読み取って worktrees/<name> を返す。git 配下
    /// でないなら nil。
    nonisolated private static func resolveGitDir(rootPath: String) -> String? {
        let fm = FileManager.default
        let gitURL = URL(fileURLWithPath: rootPath).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: gitURL.path, isDirectory: &isDir) else {
            return nil
        }
        if isDir.boolValue {
            return gitURL.path
        }
        guard let content = try? String(contentsOf: gitURL, encoding: .utf8) else {
            return nil
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "gitdir: "
        guard trimmed.hasPrefix(prefix) else { return nil }
        let raw = String(trimmed.dropFirst(prefix.count))
        // 相対パスが書かれていることもある (`gitdir: ../.git/worktrees/foo`)。
        // root 基準で解決する。
        if raw.hasPrefix("/") {
            return raw
        }
        let resolved = URL(fileURLWithPath: rootPath).appendingPathComponent(raw).standardizedFileURL.path
        return resolved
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
