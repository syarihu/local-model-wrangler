import Foundation

/// Resident service that auto-detects worktrees under a parent repo and
/// registers them as children of an ExplorationTarget.
///
/// Responsibilities:
/// - Get worktrees under each top-level target via `git worktree list --porcelain`
/// - Add not-yet-registered worktrees to `ExplorationTargetService` as child targets
/// - For already-registered child targets whose worktree is gone (= the user
///   ran `git worktree remove`), remove them from the targets and clean up the
///   corresponding chunks
///
/// Parent/child relationship: `ExplorationTarget.parentID == nil` is top-level,
/// `parentID == parent.id` is a child (= worktree). The convention is that
/// children are fully managed by WorktreeRegistrar — it assumes there is no use
/// case for manually creating them with a `parentID`.
@MainActor
class WorktreeRegistrarService: ObservableObject {
    static let shared = WorktreeRegistrarService()

    private static let reconcileInterval: TimeInterval = 60

    private var loopTask: Task<Void, Never>?

    private let targetService = ExplorationTargetService.shared

    func start() {
        guard loopTask == nil else { return }
        // Run once right at startup so detected worktrees show up in the UI immediately.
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

    /// For when you want to reflect changes without waiting for the next tick,
    /// e.g. on target addition.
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

    /// Also awaited by the CLI bridge for a worktree the loop has not seen yet.
    func reconcile() async {
        // Only top-level targets (no need to recursively expand children = worktrees themselves).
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

        // The parent itself is the first entry in detected, so exclude it.
        let standardizedRoot = rootURL.standardizedFileURL.path
        let childWorktrees = detected.filter { $0.path != standardizedRoot }

        let existingChildren = targetService.targets.filter { $0.parentID == parent.id }

        // Add: in detected but not in existingChildren.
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

        // Delete: in existingChildren but not in detected (worktree removed externally).
        for child in existingChildren {
            let childPath = PathResolver.expandTilde(child.path)
            if !childWorktrees.contains(where: { $0.path == childPath }) {
                // Sweep up the chunks too. Leaving them causes searches to
                // falsely hit a "nonexistent worktree".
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

    /// Converts the output of `git worktree list --porcelain` into an array of
    /// `(path, branchName)`. Example output:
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
    /// Extracts just the `<name>` from `branch refs/heads/<name>`. Branch is nil if detached.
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
        if let p = currentPath {
            results.append(ParsedWorktree(path: p, branchName: currentBranch))
        }
        return results
    }
}
