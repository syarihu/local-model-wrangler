import Foundation

/// Service that tracks the current git branch of each ExplorationTarget.
///
/// Purpose: to show the UI "which branch you're currently searching".
/// Watches `.git/HEAD` via FSEvents and updates the branch name immediately
/// when `git checkout` runs.
///
/// Worktree support: inside a worktree, `<root>/.git` is a file (a gitdir
/// reference) rather than a directory, but calling `git rev-parse
/// --abbrev-ref HEAD` with `-C <root>` lets git resolve it itself, so no
/// special branching is needed here.
@MainActor
class GitBranchService: ObservableObject {
    static let shared = GitBranchService()

    /// target.id → current branch name (e.g. "main", "feature-x").
    /// No entry at all on fetch failure / non-git directory.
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

    /// Call when you want to reflect changes without waiting for the next tick,
    /// e.g. right after adding a target.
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

        for target in activeTargets where watchers[target.id] == nil {
            ensureWatcher(for: target)
            refreshBranch(for: target)
        }

        for (id, watcher) in watchers where !activeIDs.contains(id) {
            watcher.stop()
            watchers[id] = nil
            branches[id] = nil
        }
    }

    // MARK: - Watcher

    private func ensureWatcher(for target: ExplorationTarget) {
        let rootPath = PathResolver.expandTilde(target.path)
        // The old implementation watched the entire repo root, flooding the
        // MainActor with the mass of events from normal source edits, build
        // artifacts, etc. All we actually need is changes to `<gitdir>/HEAD`,
        // so narrow the watch scope to `.git` (the referenced gitdir for a
        // worktree) and do the filtering on the FSEvents bg queue too.
        guard let gitDirPath = Self.resolveGitDir(rootPath: rootPath) else {
            // Don't set up a watcher for non-git directories. branches[id] stays nil too.
            return
        }
        let targetID = target.id
        let watcher = FSEventsWatcher(path: gitDirPath) { [weak self] urls in
            // Filter on the bg queue. Only paths ending in `/HEAD` matter;
            // others (refs/, packed-refs, COMMIT_EDITMSG, etc.) are unrelated
            // to the branch name.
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

    /// Resolves the gitdir path to watch from the repo root. If `<root>/.git`
    /// is a directory it's a normal repo, so return it as-is; if it's a file
    /// (a worktree's `.git` reference), read the `gitdir: ` line and return
    /// worktrees/<name>. nil if not under git.
    private nonisolated static func resolveGitDir(rootPath: String) -> String? {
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
        // The path can be relative (`gitdir: ../.git/worktrees/foo`); resolve
        // it relative to root.
        if raw.hasPrefix("/") {
            return raw
        }
        return URL(fileURLWithPath: rootPath).appendingPathComponent(raw).standardizedFileURL.path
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

    /// Runs `git rev-parse --abbrev-ref HEAD` to get the branch name.
    /// Always call in the background since it's heavy (spawning a Process).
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
            // Avoid pipe deadlock: read first, then wait for exit.
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            let text = String(data: data, encoding: .utf8) ?? ""
            let branch = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // When `HEAD` is returned (e.g. detached HEAD), substitute the short SHA.
            if branch == "HEAD" {
                return await readShortSHA(at: rootPath)
            }
            return branch.isEmpty ? nil : branch
        }.value
    }

    /// Fallback for when `--abbrev-ref` returns "HEAD" in a detached HEAD state
    /// (e.g. checking out `HEAD~3`). Emits the short SHA so it's recognizable
    /// as "detached" (the UI is expected to show it as "@abc123" etc.).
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
