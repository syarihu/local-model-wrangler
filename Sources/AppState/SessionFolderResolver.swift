import Darwin
import Foundation
import Model
import Utility

/// Where a terminal session's tools should work.
public enum SessionFolder: Equatable, Sendable {
    case registered(ExplorationTarget)
    /// Canonical path of an unregistered folder that can be used once trusted.
    case folder(String)
    /// The home directory or above: too wide a scope to offer.
    case tooBroad
}

/// Picks the folder for a terminal session. Home and the registered targets are
/// passed in, so nothing here reads app state.
public enum SessionFolderResolver {
    /// nil when `cwd` cannot be resolved.
    public static func resolve(cwd: String, home: String, registered: [ExplorationTarget]) -> SessionFolder? {
        guard let cwd = PathScope.canonicalPath(cwd) else { return nil }
        if let target = matchRegistered(cwd: cwd, registered: registered) { return .registered(target) }
        if isTooBroad(cwd, home: home) { return .tooBroad }
        return .folder(gitRoot(of: cwd, home: home) ?? cwd)
    }

    /// Deepest registered target containing `cwd`, so a worktree child wins
    /// over its parent repository.
    public static func matchRegistered(cwd: String, registered: [ExplorationTarget]) -> ExplorationTarget? {
        guard let cwd = PathScope.canonicalPath(cwd) else { return nil }
        var best: (target: ExplorationTarget, depth: Int)?
        for target in registered {
            guard let path = canonicalTargetPath(target), PathScope.contains(root: path, path: cwd) else { continue }
            if best == nil || path.count > best!.depth {
                best = (target, path.count)
            }
        }
        return best?.target
    }

    /// Whether `cwd` is in a git worktree that is not registered yet, which is
    /// the case until the registrar has scanned a newly created one.
    public static func isInUnregisteredWorktree(
        cwd: String,
        home: String,
        registered: [ExplorationTarget]
    ) -> Bool {
        guard let cwd = PathScope.canonicalPath(cwd),
              let root = gitRoot(of: cwd, home: home),
              isWorktreeRoot(root)
        else { return false }
        return !registered.contains { target in
            canonicalTargetPath(target).map { PathScope.isSame($0, root) } ?? false
        }
    }

    /// Nearest ancestor of `path` (inclusive) that is a repository root. The walk
    /// stops before a too-broad directory, so a repository of dotfiles in the
    /// home directory does not claim every folder below it.
    static func gitRoot(of path: String, home: String) -> String? {
        var directory = path
        while !isTooBroad(directory, home: home) {
            if hasGitEntry(directory) { return directory }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// `/`, the home directory or one of its ancestors. Also compares inodes,
    /// which catches a second route to the same directory.
    static func isTooBroad(_ path: String, home: String) -> Bool {
        if path == "/" || path.isEmpty { return true }
        // An unknown home leaves nothing to compare against, so refuse.
        guard var ancestor = PathScope.canonicalPath(home) else { return true }
        var candidate = stat()
        guard stat(path, &candidate) == 0 else { return PathScope.contains(root: path, path: ancestor) }
        while true {
            var info = stat()
            if PathScope.isSame(ancestor, path)
                || (stat(ancestor, &info) == 0 && info.st_dev == candidate.st_dev && info.st_ino == candidate.st_ino) {
                return true
            }
            if ancestor == "/" { return false }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
    }

    private static let gitFileMarker = "gitdir:"

    /// A `.git` that git itself would take: a directory with a `HEAD`, or a
    /// file pointing at one. Anything else must not move the folder.
    private static func hasGitEntry(_ directory: String) -> Bool {
        let entry = directory + "/.git"
        var info = stat()
        guard stat(entry, &info) == 0 else { return false }
        if info.st_mode & S_IFMT == S_IFDIR {
            var head = stat()
            return lstat(entry + "/HEAD", &head) == 0
        }
        return prefix(ofRegularFile: entry)?.hasPrefix(gitFileMarker) == true
    }

    private static func isWorktreeRoot(_ root: String) -> Bool {
        guard let content = prefix(ofRegularFile: root + "/.git"), content.hasPrefix(gitFileMarker) else {
            return false
        }
        let gitDirectory = content.dropFirst(gitFileMarker.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return ((gitDirectory as NSString).deletingLastPathComponent as NSString).lastPathComponent == "worktrees"
    }

    /// The start of `path`, or nil unless it is a regular file. This runs on the
    /// main actor for a folder nobody has trusted yet, so a FIFO must not block
    /// and a huge file must not be read whole.
    private static func prefix(ofRegularFile path: String) -> String? {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try? handle.read(upToCount: 4096)
        else { return nil }
        return String(bytes: data, encoding: .utf8)
    }

    private static func canonicalTargetPath(_ target: ExplorationTarget) -> String? {
        PathScope.canonicalPath(PathResolver.expandTilde(target.path))
    }
}
