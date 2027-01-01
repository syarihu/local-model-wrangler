import Foundation
import Testing
@testable import ToolDomain
import Utility

@Suite("Tool scope Tests", .serialized)
struct ScopeTests {
    /// `root/scope` is the only allowed folder; `root` itself is a git
    /// repository above it.
    private struct Fixture {
        let root: String
        var scope: String { root + "/scope" }
        var outside: String { root + "/outside" }

        init() throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("scope_tests_\(UUID().uuidString)")
            for name in ["scope", "outside"] {
                try FileManager.default.createDirectory(
                    at: dir.appendingPathComponent(name),
                    withIntermediateDirectories: true
                )
            }
            root = try #require(PathScope.canonicalPath(dir.path))
            try "secret".write(toFile: root + "/outside/secret.txt", atomically: true, encoding: .utf8)
        }

        func link(_ name: String, to destination: String) throws {
            try FileManager.default.createSymbolicLink(atPath: name, withDestinationPath: destination)
        }

        var environment: ToolEnvironment {
            let scope = scope
            return ToolEnvironment(
                scopeChecker: { url, _ in ToolHelpers.scopeViolation(url: url, allowedRoots: [scope]) },
                approvalHandler: { _, _, _, _, _, _, _ in .approved }
            )
        }

        func cleanup() {
            try? FileManager.default.removeItem(atPath: root)
        }
    }

    @Test("scopeViolation allows the roots and refuses everything else")
    func scopeViolation() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.link(fixture.scope + "/out", to: fixture.outside)
        try fixture.link(fixture.scope + "/loop", to: "loop")

        func violation(_ path: String, roots: [String]) -> String? {
            ToolHelpers.scopeViolation(url: URL(fileURLWithPath: path), allowedRoots: roots)
        }
        #expect(violation(fixture.scope + "/a.txt", roots: [fixture.scope]) == nil)
        #expect(violation(fixture.scope, roots: [fixture.scope]) == nil)
        let refused = ["-sibling", "/out/secret.txt", "/loop"].map { fixture.scope + $0 }
        for path in refused + [fixture.outside] {
            let message = violation(path, roots: [fixture.scope])
            #expect(message?.contains("is outside the session's selected targets") == true, "\(path)")
        }
        #expect(violation(fixture.scope, roots: [])?.contains("no exploration targets selected") == true)
        // A root that cannot be resolved grants nothing.
        #expect(violation(fixture.scope + "/a", roots: [fixture.scope + "/loop"]) != nil)
    }

    @Test("Write refuses a symlink that leaves the scope and keeps in-scope links")
    func writeThroughSymlinks() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.link(fixture.scope + "/out", to: fixture.outside + "/secret.txt")
        try fixture.link(fixture.outside + "/in", to: fixture.scope + "/target.txt")

        await TestContextLock.shared.withContext(fixture.environment) {
            func write(_ path: String) async -> String {
                await BuiltinFileTools.callTool(
                    name: "Write",
                    arguments: ["file_path": path, "content": "new", "_session_mode": SessionMode.edit.rawValue]
                )
            }
            #expect(await write(fixture.scope + "/out").contains("outside the session's selected targets"))
            // The link lives outside, so the file it points at is written, not the link.
            #expect(await write(fixture.outside + "/in").hasPrefix("Created "))
        }
        #expect(try String(contentsOfFile: fixture.outside + "/secret.txt", encoding: .utf8) == "secret")
        #expect(try String(contentsOfFile: fixture.scope + "/target.txt", encoding: .utf8) == "new")
        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: fixture.outside + "/in")
        #expect(destination == fixture.scope + "/target.txt")
    }

    @Test("git and gh only run in a cwd inside the scope")
    func shellToolCwd() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.link(fixture.scope + "/out", to: fixture.outside)

        await TestContextLock.shared.withContext(fixture.environment) {
            for cwd in [fixture.outside, fixture.scope + "/out", "relative"] {
                let git = await BuiltinShellTools.callTool(name: "git", arguments: ["args": ["status"], "cwd": cwd])
                #expect(git.contains("outside the session's selected targets"), "\(cwd)")
                let arguments: [String: Any] = ["args": ["pr", "list"], "cwd": cwd]
                let github = await BuiltinShellTools.callTool(name: "gh", arguments: arguments)
                #expect(github.contains("outside the session's selected targets"), "\(cwd)")
            }
        }
    }

    @Test("A restricted folder runs neither git nor gh inside it")
    func restrictedFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        await TestContextLock.shared.withContext(fixture.environment) {
            for (name, args) in [("git", ["status"]), ("gh", ["pr", "list"])] {
                let result = await BuiltinShellTools.callTool(name: name, arguments: [
                    "args": args,
                    "cwd": fixture.scope,
                    "_folder_root": fixture.scope,
                    "_folder_restricted": true
                ])
                #expect(result.contains("not trusted"), "\(name)")
            }
        }
    }

    @Test("git_commit in a folder target leaves a repository above it untouched")
    func gitCommitCeiling() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let initialized = await ToolHelpers.runGit(args: ["init", "-q"], cwd: fixture.root)
        try #require(initialized.exitCode == 0)
        try "x".write(toFile: fixture.scope + "/file.txt", atomically: true, encoding: .utf8)

        await TestContextLock.shared.withContext(fixture.environment) {
            let result = await BuiltinGitTools.callTool(name: "git_commit", arguments: [
                "cwd": fixture.scope,
                "message": "m",
                "paths": ["file.txt"],
                "_session_mode": SessionMode.edit.rawValue,
                "_session_id": UUID().uuidString,
                "_turn_id": UUID().uuidString,
                "_folder_root": fixture.scope
            ])
            #expect(result.contains("not a git repository"))
        }
        let staged = await ToolHelpers.runGit(args: ["diff", "--cached", "--name-only"], cwd: fixture.root)
        #expect(staged.exitCode == 0)
        #expect(staged.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test("git in a folder target does not adopt a repository above it")
    func gitCeiling() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let initialized = await ToolHelpers.runGit(args: ["init", "-q"], cwd: fixture.root)
        try #require(initialized.exitCode == 0)

        await TestContextLock.shared.withContext(fixture.environment) {
            let arguments: [String: Any] = ["args": ["rev-parse", "--is-inside-work-tree"], "cwd": fixture.scope]
            let adopted = await BuiltinShellTools.callTool(name: "git", arguments: arguments)
            #expect(adopted == "true")
            var limited = arguments
            limited["_folder_root"] = fixture.scope
            let refused = await BuiltinShellTools.callTool(name: "git", arguments: limited)
            #expect(refused.contains("not a git repository"))
        }
    }
}
