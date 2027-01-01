import Foundation
import Testing
@testable import ToolDomain
import Utility

/// `root/scope` is a git repository and, with `root/plain` (not a repository),
/// the only allowed target. `root/outside` holds a file no tool may read.
struct GitToolFixture {
    static let secret = "TOP-SECRET-LINE"

    let root: String
    var scope: String { root + "/scope" }
    var plain: String { root + "/plain" }
    var outside: String { root + "/outside" }
    var secretFile: String { outside + "/secret.txt" }

    init() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("git_args_\(UUID().uuidString)")
        for name in ["scope/src", "plain", "outside"] {
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent(name),
                withIntermediateDirectories: true
            )
        }
        root = try #require(PathScope.canonicalPath(dir.path))
        try (Self.secret + "\n").write(toFile: root + "/outside/secret.txt", atomically: true, encoding: .utf8)

        try await git(["init", "-q", "-b", "main"])
        try await git(["config", "user.name", "Test"])
        try await git(["config", "user.email", "test@example.invalid"])
        try await git(["config", "commit.gpgsign", "false"])
        try await git(["config", "tag.gpgsign", "false"])
        let source = (1 ... 200).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try source.write(toFile: root + "/scope/src/foo.swift", atomically: true, encoding: .utf8)
        try await git(["add", "."])
        try await git(["commit", "-q", "-m", "first"])
        try (source + "more\n").write(toFile: root + "/scope/src/foo.swift", atomically: true, encoding: .utf8)
        try await git(["commit", "-q", "-a", "-m", "second"])
        try await git(["tag", "v1"])
        try await git(["branch", "other"])
        try await git(["remote", "add", "origin", root + "/outside/nowhere.git"])
    }

    @discardableResult
    func git(_ args: [String]) async throws -> String {
        let result = await ToolHelpers.runGit(args: args, cwd: scope)
        try #require(result.exitCode == 0, "git \(args.joined(separator: " ")): \(result.output)")
        return result.output
    }

    /// Every ref and remote, to show that nothing was created or removed.
    func state() async throws -> String {
        let refs = try await git(["for-each-ref", "--format=%(refname) %(objectname)"])
        return try await refs + git(["remote", "-v"])
    }

    var environment: ToolEnvironment {
        let roots = [scope, plain]
        return ToolEnvironment(
            scopeChecker: { url, _ in ToolHelpers.scopeViolation(url: url, allowedRoots: roots) },
            approvalHandler: { _, _, _, _, _, _, _ in .approved }
        )
    }

    func run(_ args: [String], cwd: String? = nil) async -> String {
        let directory = cwd ?? scope
        return await TestContextLock.shared.withContext(environment) {
            await BuiltinShellTools.callTool(name: "git", arguments: ["args": args, "cwd": directory])
        }
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: root)
    }
}
