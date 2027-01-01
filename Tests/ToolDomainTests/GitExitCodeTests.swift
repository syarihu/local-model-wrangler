import Foundation
import Testing
@testable import ToolDomain

/// git also exits non-zero to report what it found, which is not a failure.
@Suite("git exit code Tests")
struct GitExitCodeTests {
    private static let header = "Differences found (git exited with code 1)"
    private static let showNote = ". If several objects were given, those after the first finding "
        + "may not be shown or checked"

    private static func checkHeader(_ code: Int) -> String {
        "Whitespace problems or conflict markers found (git exited with code \(code))"
    }

    /// Commits a new file whose only line ends in a space.
    private func commitProblem(_ name: String, in fixture: GitToolFixture) async throws {
        try write("bad \n", to: fixture.scope + "/" + name)
        try await fixture.git(["add", name])
        try await fixture.git(["commit", "-q", "-m", "add " + name])
    }

    private func write(_ text: String, to path: String) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    @Test("differences are not an error")
    func differences() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        for directory in [fixture.scope, fixture.plain] {
            try write("one\n", to: directory + "/a")
            try write("two\n", to: directory + "/b")
        }

        let full = await fixture.run(["diff", "--exit-code", "HEAD~1", "HEAD"])
        #expect(full.hasPrefix(Self.header + "\n") && full.contains("+more"), "\(full)")
        #expect(await fixture.run(["diff", "--quiet", "HEAD~1", "HEAD"]) == Self.header)
        #expect(await fixture.run(["diff", "--no-index", "--quiet", "a", "b"]) == Self.header)
        for (cwd, args) in [
            (fixture.scope, ["diff", "--no-index", "a", "b"]),
            (fixture.plain, ["diff", "a", "b"])
        ] {
            let output = await fixture.run(args, cwd: cwd)
            #expect(output.hasPrefix(Self.header + "\n") && output.contains("+two"), "\(args): \(output)")
        }
    }

    /// `--word-diff` prints unchanged lines as they are, so one can read like a failure.
    @Test("a diff that ends like a failure is still a diff")
    func wordDiff() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        try write("one\nerror: kept\n", to: fixture.scope + "/a")
        try write("two\nerror: kept\n", to: fixture.scope + "/b")
        for color in ["--color=never", "--color=always"] {
            let output = await fixture.run(["diff", "--no-index", "--word-diff", color, "a", "b"])
            let lastLine = output.split(whereSeparator: \.isNewline).last ?? ""
            #expect(lastLine.hasPrefix("error: "), "\(color): \(output)")
            #expect(output.hasPrefix(Self.header + "\n"), "\(color): \(output)")
        }
    }

    @Test("equal inputs give no output", arguments: [
        ["diff", "--exit-code", "HEAD", "HEAD"],
        ["diff", "--quiet", "HEAD", "HEAD"],
        ["diff", "--no-index", "src/foo.swift", "src/foo.swift"]
    ])
    func noDifferences(args: [String]) async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        #expect(await fixture.run(args) == "(no output)")
    }

    @Test("failures stay errors", arguments: [
        // Exits 1, like a run that found differences.
        (["diff", "--no-index", "src/foo.swift", "missing"], "Error: git exited with code 1\n"),
        (["diff", "--exit-code", "no-such-revision"], "Error: git exited with code 128\n"),
        (["log", "no-such-revision"], "Error: git exited with code 128\n"),
        (["diff", "--no-index", "--check", "src/foo.swift", "missing"], "Error: git exited with code 1\n"),
        (["log", "--exit-code", "no-such-revision"], "Error: git exited with code 128\n"),
        (["show", "--check", "no-such-revision"], "Error: git exited with code 128\n"),
        (["diff", "--check", "no-such-revision"], "Error: git exited with code 128\n")
    ])
    func failures(args: [String], prefix: String) async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        let output = await fixture.run(args)
        #expect(output.hasPrefix(prefix), "\(output)")
    }

    @Test("log and show with --exit-code report differences", arguments: ["log", "show"])
    func historyDifferences(subcommand: String) async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        let header = Self.header + (subcommand == "show" ? Self.showNote : "")
        let output = await fixture.run([subcommand, "--exit-code", "-p", "-1"])
        #expect(output.hasPrefix(header + "\n") && output.contains("+more"), "\(output)")
    }

    @Test("log --exit-code on an empty commit is a plain result")
    func emptyCommit() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        try await fixture.git(["commit", "-q", "--allow-empty", "-m", "nothing"])
        #expect(await fixture.run(["log", "--exit-code", "--format=%s", "-1"]) == "nothing")
    }

    @Test("a commit subject that reads like a failure is still a finding")
    func errorSubject() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        try write("one\n", to: fixture.scope + "/a")
        try await fixture.git(["add", "a"])
        try await fixture.git(["commit", "-q", "-m", "error: fix parser"])
        let output = await fixture.run(["log", "--exit-code", "--format=%s", "-1"])
        #expect(output == Self.header + "\nerror: fix parser", "\(output)")
    }

    @Test("--check reports problems", arguments: [
        (["diff", "--check", "HEAD~1", "HEAD"], checkHeader(2)),
        (["diff", "--check", "--exit-code", "HEAD~1", "HEAD"], checkHeader(3)),
        (["log", "--check", "-1"], checkHeader(2)),
        (["log", "--check", "--exit-code", "-1"], checkHeader(2)),
        (["show", "--check", "HEAD"], checkHeader(2) + showNote),
        (["show", "--check", "--exit-code", "HEAD"], checkHeader(2) + showNote)
    ])
    func problems(args: [String], header: String) async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        try await commitProblem("a", in: fixture)
        let output = await fixture.run(args)
        #expect(output.hasPrefix(header + "\n") && output.contains("a:1: trailing whitespace."), "\(output)")
    }

    @Test("--check without the index reports problems")
    func noIndexProblems() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        for directory in [fixture.scope, fixture.plain] {
            try write("one\n", to: directory + "/a")
            try write("two \n", to: directory + "/b")
        }
        for (cwd, args) in [
            (fixture.plain, ["diff", "--check", "a", "b"]),
            (fixture.scope, ["diff", "--no-index", "--check", "a", "b"])
        ] {
            let output = await fixture.run(args, cwd: cwd)
            #expect(output.hasPrefix(Self.checkHeader(3) + "\n"), "\(args): \(output)")
            #expect(output.contains("b:1: trailing whitespace."), "\(args): \(output)")
        }
    }

    /// git stops at the first object with a finding, which is why the header has a note.
    @Test("show leaves out the objects after the first finding", arguments: [
        (["--exit-code"], header), (["--check"], checkHeader(2))
    ])
    func showStops(options: [String], header: String) async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        try await commitProblem("a", in: fixture)
        try await commitProblem("b", in: fixture)
        let output = await fixture.run(["show", "--format=%s"] + options + ["HEAD", "HEAD~1"])
        #expect(output.hasPrefix(header + Self.showNote + "\nadd b"), "\(output)")
        #expect(!output.contains("add a"), "\(output)")
    }

    @Test("show --check over a range prints the problems of every commit")
    func rangeProblems() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        try await commitProblem("a", in: fixture)
        try await commitProblem("b", in: fixture)
        let output = await fixture.run(["show", "--check", "HEAD~2..HEAD"])
        #expect(output.hasPrefix(Self.checkHeader(2) + Self.showNote + "\n"), "\(output)")
        #expect(output.contains("a:1: trailing whitespace."), "\(output)")
        #expect(output.contains("b:1: trailing whitespace."), "\(output)")
    }

    @Test("--check with differences but no problems reports differences", arguments: [
        (["diff", "--check", "--exit-code", "HEAD~1", "HEAD"], header),
        (["log", "--check", "--exit-code", "-1"], header),
        (["show", "--check", "--exit-code", "HEAD"], header + showNote)
    ])
    func checkDifferences(args: [String], header: String) async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        let output = await fixture.run(args)
        #expect(output == header || output.hasPrefix(header + "\n"), "\(output)")
    }

    @Test("--quiet turns --check off, and the result says so")
    func quietCheck() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        try await commitProblem("a", in: fixture)
        let output = await fixture.run(["diff", "--check", "--quiet", "HEAD~1", "HEAD"])
        #expect(output == Self.header + ". --quiet turned --check off", "\(output)")
    }

    @Test("a clean diff --check gives no output")
    func cleanCheck() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        #expect(await fixture.run(["diff", "--check", "HEAD~1", "HEAD"]) == "(no output)")
    }

    private func finding(
        _ args: [String],
        exitCode: Int32 = 1,
        timedOut: Bool = false,
        output: String = ""
    ) -> String? {
        BuiltinShellTools.findingHeader(args: args, exitCode: exitCode, timedOut: timedOut, output: output)
    }

    private func found(
        _ output: String,
        subcommand: String = "diff",
        exitCode: Int32 = 1,
        timedOut: Bool = false
    ) -> Bool {
        finding([subcommand], exitCode: exitCode, timedOut: timedOut, output: output) != nil
    }

    @Test("only a finished diff that exits 1 without a failure found differences")
    func decision() {
        #expect(found(""))
        #expect(found("warning: in the working copy of 'a', CRLF will be replaced by LF\r\n"))
        #expect(found("diff --cc a\nerror: kept\n"))
        #expect(!found("error: Could not access 'a'\n"))
        #expect(!found("error: Could not access 'diff --git a'\n"))
        #expect(!found("error: Could not access 'missing\nfile'\n"))
        for trace in ["trace: ", "\u{1B}[32mtrace: "] {
            #expect(!found(trace + "git diff --no-index a 'diff --git b'\nerror: Could not access 'diff --git b'\n"))
        }
        #expect(!found("xcrun: error: missing DEVELOPER_DIR path: /nonexistent\n"))
        #expect(!found("xcode-select: note: No developer tools were found.\nSee `man xcode-select` for more details.\n"))
        #expect(!found("", subcommand: "log"))
        #expect(!found("", subcommand: "show"))
        #expect(!found("", exitCode: 0))
        #expect(!found("", exitCode: 128))
        #expect(!found("", timedOut: true))
    }

    @Test("codes that mean nothing for the arguments are not findings")
    func otherCodes() {
        #expect(finding(["log"]) == nil)
        #expect(finding(["show"]) == nil)
        for code: Int32 in [2, 3] {
            for subcommand in ["diff", "log", "show"] {
                #expect(finding([subcommand], exitCode: code) == nil)
                #expect(finding([subcommand, "-S--check"], exitCode: code) == nil)
                #expect(finding([subcommand, "--grep=--check"], exitCode: code) == nil)
            }
        }
        #expect(finding(["log", "--check"], exitCode: 3) == nil)
        #expect(finding(["show", "--check"], exitCode: 3) == nil)
        for code: Int32 in [1, 2, 3] {
            #expect(finding(["diff", "--check", "--exit-code"], exitCode: code, timedOut: true) == nil)
        }
        for subcommand in ["diff", "log", "show"] {
            #expect(finding([subcommand, "--check", "--exit-code"], exitCode: 128) == nil)
        }
        for code: Int32 in [1, 2, 3] {
            #expect(finding(["blame", "--check", "--exit-code"], exitCode: code) == nil)
        }
    }

    @Test("a shim that cannot start git is not a finding", arguments: [
        "xcrun: error: missing DEVELOPER_DIR path: /nonexistent\n",
        "xcode-select: note: No developer tools were found.\n"
    ])
    func shimFailure(output: String) {
        #expect(finding(["diff", "--check"], output: output) == nil)
        #expect(finding(["log", "--exit-code"], output: output) == nil)
        #expect(finding(["show", "--exit-code"], output: output) == nil)
    }
}
