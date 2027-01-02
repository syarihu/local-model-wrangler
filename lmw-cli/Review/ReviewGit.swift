import Foundation

struct ReviewGitError: Error, Equatable {
    var message: String
}

struct ReviewChanges {
    /// nil for uncommitted changes.
    var base: String?
    /// The branch, or the short hash when detached.
    var head: String
    var files: [ReviewFile]
    var skipped: [ReviewSkipped]
    /// What was compared, as commit hashes: the branch can move while the review runs.
    var revisions: [String] = []
    /// A branch review of a working tree with uncommitted changes.
    var dirty = false
}

/// Reads the changes to review. git gets an argument array, never a shell.
struct ReviewGit {
    var cwd: String
    var home: String
    var environment: [String: String]

    private static let maxUntrackedBytes = 1024 * 1024
    /// Set in git hooks, for one: they would point git away from `cwd`.
    private static let repositoryOverrides = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_PREFIX"
    ]
    private static let defaultBranches = ["origin/main", "origin/master", "main", "master"]

    init(
        cwd: String,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.cwd = cwd
        self.home = home
        var environment = environment.filter { !Self.repositoryOverrides.contains($0.key) }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        // Keeps git from adopting a repository at or above the home directory.
        environment["GIT_CEILING_DIRECTORIES"] = [environment["GIT_CEILING_DIRECTORIES"], home]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ":")
        environment["GIT_PAGER"] = "cat"
        environment["LC_ALL"] = "C"
        self.environment = environment
    }

    func changes(base: String?, uncommitted: Bool) throws -> ReviewChanges {
        var git = self
        git.cwd = try topLevel()
        return try uncommitted ? git.uncommittedChanges() : git.branchChanges(base: base)
    }

    // MARK: - What to compare

    private func branchChanges(base: String?) throws -> ReviewChanges {
        guard let head = commit("HEAD") else {
            throw ReviewGitError(message: "There is no commit to review yet (use --uncommitted)")
        }
        let (name, hash) = try base.map { try ($0, resolveBase($0)) } ?? defaultBase()
        guard let mergeBase = line(["merge-base", hash, head]) else {
            throw ReviewGitError(
                message: "\(name) and HEAD have no common ancestor (a shallow clone may need `git fetch --unshallow`)"
            )
        }
        let (files, skipped) = try ReviewDiff.filter(diff([mergeBase, head]))
        let status = try checked(["status", "--porcelain", "--untracked-files=normal", "-z"])
        return ReviewChanges(
            base: name, head: headLabel(), files: files, skipped: skipped,
            revisions: [mergeBase, head], dirty: !status.isEmpty
        )
    }

    private func uncommittedChanges() throws -> ReviewChanges {
        // The empty tree before the first commit.
        let from = try commit("HEAD") ?? text(checked(["hash-object", "-t", "tree", "/dev/null"]))
        var (files, skipped) = try ReviewDiff.filter(diff([from]))
        let untracked = try checked(["ls-files", "--others", "--exclude-standard", "-z"])
        for name in untracked.split(separator: 0) {
            // swiftlint:disable:next optional_data_string_conversion
            let path = String(decoding: name, as: UTF8.self)
            switch readUntracked(path) {
            case let .success(file): files.append(file)
            case let .failure(reason): skipped.append(.init(file: path, reason: reason.message))
            }
        }
        return ReviewChanges(
            base: nil, head: headLabel(), files: files, skipped: skipped, revisions: [from]
        )
    }

    private func readUntracked(_ path: String) -> Result<ReviewFile, ReviewGitError> {
        func skip(_ reason: String) -> Result<ReviewFile, ReviewGitError> {
            .failure(.init(message: reason))
        }
        if ReviewDiff.isLockFile(path) { return skip("lock file") }
        let full = cwd + "/" + path
        // attributesOfItem does not follow a symlink.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: full),
              attributes[.type] as? FileAttributeType == .typeRegular
        else { return skip("not a regular file") }
        guard (attributes[.size] as? Int ?? .max) <= Self.maxUntrackedBytes else { return skip("over 1 MB") }
        guard let data = FileManager.default.contents(atPath: full) else { return skip("unreadable") }
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { return skip("binary") }
        return .success(ReviewDiff.addedFile(path: path, content: data))
    }

    private func topLevel() throws -> String {
        let result = try run(["rev-parse", "--show-toplevel"])
        guard result.status == 0 else {
            throw ReviewGitError(message: "Not a git repository: \(result.error)")
        }
        let top = text(result.output)
        let resolvedTop = URL(fileURLWithPath: top).resolvingSymlinksInPath().path
        let resolvedHome = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        let prefix = resolvedTop.hasSuffix("/") ? resolvedTop : resolvedTop + "/"
        guard resolvedHome != resolvedTop, !resolvedHome.hasPrefix(prefix) else {
            throw ReviewGitError(message: "The repository at the home directory or above it is not reviewed")
        }
        return top
    }

    private func commit(_ name: String) -> String? {
        line(["rev-parse", "--verify", "--quiet", "--end-of-options", "\(name)^{commit}"])
    }

    private func resolveBase(_ name: String) throws -> String {
        guard let hash = commit(name) else {
            throw ReviewGitError(message: "Unknown base: \(name)")
        }
        return hash
    }

    private func defaultBase() throws -> (name: String, hash: String) {
        let originHead = line(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"])
        for name in [originHead].compactMap({ $0 }) + Self.defaultBranches {
            if let hash = commit(name) {
                return (name, hash)
            }
        }
        throw ReviewGitError(message: "No default branch found; pass the base: lmw review <base>")
    }

    private func headLabel() -> String {
        line(["symbolic-ref", "--quiet", "--short", "HEAD"])
            ?? line(["rev-parse", "--short", "HEAD"])
            ?? "HEAD"
    }

    /// The user's diff settings must not change what the parser sees.
    private func diff(_ revisions: [String]) throws -> [ReviewFile] {
        try ReviewDiff.parse(checked([
            "-c", "core.quotePath=false", "-c", "diff.suppressBlankEmpty=false",
            "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-relative", "-M",
            "--unified=3", "--inter-hunk-context=0", "--submodule=short", "--ignore-submodules=dirty",
            "--src-prefix=a/", "--dst-prefix=b/"
        ] + revisions + ["--"]))
    }

    // MARK: - Process

    private func text(_ data: Data) -> String {
        // swiftlint:disable:next optional_data_string_conversion
        String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    /// The first line of a command that may fail.
    private func line(_ arguments: [String]) -> String? {
        guard let result = try? run(arguments), result.status == 0 else { return nil }
        let output = text(result.output)
        return output.isEmpty ? nil : output
    }

    private func checked(_ arguments: [String]) throws -> Data {
        let result = try run(arguments)
        guard result.status == 0 else {
            throw ReviewGitError(message: "git failed: \(result.error)")
        }
        return result.output
    }

    private func run(_ arguments: [String]) throws -> (status: Int32, output: Data, error: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            throw ReviewGitError(message: "git could not be run: \(error.localizedDescription)")
        }
        // Both pipes are drained at once: git blocks when either one fills up.
        let errorData = DataBox()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            errorData.value = errors.fileHandleForReading.readDataToEndOfFile()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        return (process.terminationStatus, data, text(errorData.value))
    }

    /// Written by one thread and read only after it has finished.
    private final class DataBox: @unchecked Sendable {
        var value = Data()
    }
}
