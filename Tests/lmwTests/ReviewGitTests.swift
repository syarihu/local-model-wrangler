import Foundation
@testable import lmw
import Testing

/// A repository in a temporary directory, untouched by the user's git settings.
private struct Repository {
    let root: String
    var environment = ProcessInfo.processInfo.environment.merging([
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"
    ]) { $1 }

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("review_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = directory.resolvingSymlinksInPath().path
        try git("init", "-q", "-b", "main")
    }

    func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false"
        ] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.environment = environment
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
    }

    func write(_ path: String, _ content: String) throws {
        let url = URL(fileURLWithPath: root + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    func commit(_ path: String, _ content: String) throws {
        try write(path, content)
        try git("add", "-A")
        try git("commit", "-q", "-m", path)
    }

    func changes(
        base: String? = nil, uncommitted: Bool = false, in subdirectory: String = "", home: String = "/nonexistent/home"
    ) throws -> ReviewChanges {
        let git = ReviewGit(cwd: root + subdirectory, home: home, environment: environment)
        return try git.changes(base: base, uncommitted: uncommitted)
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: root)
    }
}

@Suite("Review git")
struct ReviewGitTests {
    @Test("A branch is compared with the default branch, from a subdirectory too")
    func branch() throws {
        let repository = try Repository()
        defer { repository.cleanup() }
        try repository.commit("sub/a.txt", "one\n")
        try repository.git("checkout", "-q", "-b", "feature")
        try repository.commit("b.txt", "two\n")
        try repository.git("config", "diff.noprefix", "true")

        let changes = try repository.changes(in: "/sub")
        #expect(changes.base == "main")
        #expect(changes.head == "feature")
        #expect(changes.files.map(\.path) == ["b.txt"])
        #expect(!changes.dirty)

        try repository.write("sub/a.txt", "changed\n")
        #expect(try repository.changes().dirty)
    }

    @Test("A base that is also a file name is the revision")
    func baseNamedLikeAFile() throws {
        let repository = try Repository()
        defer { repository.cleanup() }
        try repository.commit("topic", "one\n")
        try repository.git("branch", "topic")
        try repository.commit("a.txt", "two\n")
        #expect(try repository.changes(base: "topic").files.map(\.path) == ["a.txt"])
        #expect(throws: ReviewGitError(message: "Unknown base: nothing")) {
            try repository.changes(base: "nothing")
        }
    }

    @Test("Uncommitted changes include untracked files")
    func uncommitted() throws {
        let repository = try Repository()
        defer { repository.cleanup() }
        try repository.commit(".gitignore", "ignored\n")
        try repository.commit("a.txt", "one\n")
        try repository.write("a.txt", "two\n")
        try repository.write("new dir/new.txt", "x\r\ny\r\n")
        try repository.write("ignored", "x")
        try repository.write("bin", "a\u{0}b")
        try repository.write("yarn.lock", "x")
        try repository.write("big", String(repeating: "x", count: 1024 * 1024 + 1))
        try FileManager.default.createSymbolicLink(
            atPath: repository.root + "/link", withDestinationPath: "/etc/hosts"
        )

        let changes = try repository.changes(uncommitted: true)
        #expect(changes.base == nil)
        #expect(changes.files.map(\.path) == ["a.txt", "new dir/new.txt"])
        #expect(changes.files[1].hunks[0].lines == ["    1 + x", "    2 + y"])
        #expect(changes.skipped == [
            .init(file: "big", reason: "over 1 MB"), .init(file: "bin", reason: "binary"),
            .init(file: "link", reason: "not a regular file"), .init(file: "yarn.lock", reason: "lock file")
        ])
    }

    @Test("A repository without commits")
    func noCommits() throws {
        let repository = try Repository()
        defer { repository.cleanup() }
        try repository.write("a.txt", "one\n")
        try repository.git("add", "a.txt")
        try repository.write("b.txt", "two\n")
        #expect(try repository.changes(uncommitted: true).files.map(\.path) == ["a.txt", "b.txt"])
        #expect(throws: ReviewGitError(message: "There is no commit to review yet (use --uncommitted)")) {
            try repository.changes()
        }
    }

    @Test("Histories without a common ancestor")
    func noMergeBase() throws {
        let repository = try Repository()
        defer { repository.cleanup() }
        try repository.commit("a.txt", "one\n")
        try repository.git("checkout", "-q", "--orphan", "other")
        try repository.commit("b.txt", "two\n")
        #expect {
            try repository.changes(base: "main")
        } throws: { error in
            (error as? ReviewGitError)?.message.contains("shallow") == true
        }
    }

    @Test("Repository overrides of the caller are ignored")
    func inheritedOverrides() throws {
        var repository = try Repository()
        defer { repository.cleanup() }
        try repository.commit("a.txt", "one\n")
        try repository.write("a.txt", "two\n")
        for name in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"] {
            repository.environment[name] = "/nonexistent"
        }
        #expect(try repository.changes(uncommitted: true).files.map(\.path) == ["a.txt"])
    }

    @Test("A changed submodule commit is shown whatever the config says")
    func submodule() throws {
        let repository = try Repository()
        defer { repository.cleanup() }
        func link(_ digit: String) throws {
            let hash = String(repeating: digit, count: 40)
            try repository.git("update-index", "--add", "--cacheinfo", "160000,\(hash),sub")
            try repository.git("commit", "-q", "-m", digit)
        }
        try link("1")
        try repository.git("checkout", "-q", "-b", "feature")
        try link("2")
        try repository.git("config", "diff.ignoreSubmodules", "all")
        #expect(try repository.changes().files.map(\.path) == ["sub"])
    }

    @Test("The home directory and above are not reviewed")
    func home() throws {
        let repository = try Repository()
        defer { repository.cleanup() }
        try repository.commit("a.txt", "one\n")
        for home in [repository.root, repository.root + "/user"] {
            #expect(throws: ReviewGitError.self) {
                try repository.changes(uncommitted: true, home: home)
            }
        }
    }
}
