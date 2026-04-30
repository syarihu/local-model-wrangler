import Foundation

/// 親リポ配下の worktree を自動検出して、ExplorationTarget の子として登録する常駐サービス。
///
/// 役割:
/// - `git worktree list --porcelain` で各 top-level target 配下の worktree を取得
/// - まだ登録されてない worktree を子 target として `ExplorationTargetService` に追加
/// - 既に登録された子 target で worktree が消えてる (= ユーザーが `git worktree remove`)
///   ものは target からも削除し、対応する chunks もクリーンアップ
///
/// 親子関係: `ExplorationTarget.parentID == nil` を top-level、`parentID == 親.id`
/// を子 (= worktree) とする。子は WorktreeRegistrar が完全管理する規約 — 手動で
/// `parentID` 付きで作る用途は無い前提。
@MainActor
class WorktreeRegistrarService: ObservableObject {
    static let shared = WorktreeRegistrarService()

    private static let reconcileInterval: TimeInterval = 60

    private var loopTask: Task<Void, Never>?

    private let targetService = ExplorationTargetService.shared

    func start() {
        guard loopTask == nil else { return }
        // 起動直後に 1 回走らせて、検出済み worktree がすぐ UI に出るように。
        Task { @MainActor [weak self] in
            await self?.reconcile()
        }
        loopTask = Task { @MainActor [weak self] in
            await self?.runLoop()
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
    }

    /// target 追加時等、次のティックを待たずに反映させたいとき。
    func refresh() {
        Task { @MainActor [weak self] in
            await self?.reconcile()
        }
    }

    // MARK: - Loop

    private func runLoop() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(Self.reconcileInterval))
            } catch {
                return
            }
            await reconcile()
        }
    }

    private func reconcile() async {
        // top-level targets だけ対象 (子 = worktree 自身を再帰的に展開する必要なし)
        let topLevels = targetService.targets.filter { $0.parentID == nil }
        for parent in topLevels {
            await reconcileWorktrees(for: parent)
        }
    }

    // MARK: - Per-parent reconcile

    private func reconcileWorktrees(for parent: ExplorationTarget) async {
        let rootPath = PathResolver.expandTilde(parent.path)
        let rootURL = URL(fileURLWithPath: rootPath)
        let detected = await Task.detached(priority: .utility) {
            Self.parseWorktrees(under: rootURL)
        }.value

        // 親自身は detected の最初に含まれるので除外
        let standardizedRoot = rootURL.standardizedFileURL.path
        let childWorktrees = detected.filter { $0.path != standardizedRoot }

        let existingChildren = targetService.targets.filter { $0.parentID == parent.id }

        // 追加: detected にあって existingChildren に無い
        for wt in childWorktrees {
            if existingChildren.contains(where: { PathResolver.expandTilde($0.path) == wt.path }) {
                continue
            }
            let displayName = wt.branchName ?? URL(fileURLWithPath: wt.path).lastPathComponent
            let newTarget = ExplorationTarget(
                id: UUID(),
                name: displayName,
                path: wt.path,
                parentID: parent.id
            )
            targetService.add(newTarget)
        }

        // 削除: existingChildren にあって detected に無い (worktree が外で消された)
        for child in existingChildren {
            let childPath = PathResolver.expandTilde(child.path)
            if !childWorktrees.contains(where: { $0.path == childPath }) {
                // chunks も巻き取って消す。残しておくと「存在しない worktree」を
                // 検索で誤ヒットする原因になる。
                SemanticIndexService.shared.removeTarget(child)
                targetService.delete(id: child.id)
            }
        }
    }

    // MARK: - git worktree list parsing

    struct ParsedWorktree {
        let path: String
        let branchName: String?
    }

    /// `git worktree list --porcelain` の出力を `(path, branchName)` の配列に変換。
    /// 出力例:
    /// ```
    /// worktree /Users/x/repo
    /// HEAD abc...
    /// branch refs/heads/main
    ///
    /// worktree /Users/x/repo/.claude/worktrees/feature-x
    /// HEAD def...
    /// branch refs/heads/feature-x
    ///
    /// worktree /Users/x/repo/.claude/worktrees/detached-test
    /// HEAD ghi...
    /// detached
    /// ```
    /// `branch refs/heads/<name>` の `<name>` だけ抜き出す。detached ならブランチ nil。
    nonisolated static func parseWorktrees(under root: URL) -> [ParsedWorktree] {
        let gitDir = root.appendingPathComponent(".git")
        guard FileManager.default.fileExists(atPath: gitDir.path) else { return [] }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["-C", root.path, "worktree", "list", "--porcelain"]
        let stdout = Pipe()
        proc.standardOutput = stdout
        proc.standardError = Pipe()
        do {
            try proc.run()
        } catch {
            return []
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return [] }
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        var results: [ParsedWorktree] = []
        var currentPath: String?
        var currentBranch: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") {
                // 前のブロックを flush
                if let p = currentPath {
                    results.append(ParsedWorktree(path: p, branchName: currentBranch))
                }
                let raw = String(line.dropFirst("worktree ".count))
                currentPath = URL(fileURLWithPath: raw).standardizedFileURL.path
                currentBranch = nil
            } else if line.hasPrefix("branch refs/heads/") {
                currentBranch = String(line.dropFirst("branch refs/heads/".count))
            }
        }
        // 最後のブロック
        if let p = currentPath {
            results.append(ParsedWorktree(path: p, branchName: currentBranch))
        }
        return results
    }
}
