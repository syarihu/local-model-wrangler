import Foundation
import Testing
@testable import ToolDomain

/// `git diff` exits 1 when it finds differences, which is not a failure.
@Suite("git diff exit code Tests")
struct GitDiffExitCodeTests {
    private static let header = "Differences found (git exited with code 1)"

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
        (["log", "no-such-revision"], "Error: git exited with code 128\n")
    ])
    func failures(args: [String], prefix: String) async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        let output = await fixture.run(args)
        #expect(output.hasPrefix(prefix), "\(output)")
    }

    private func found(
        _ output: String,
        subcommand: String = "diff",
        exitCode: Int32 = 1,
        timedOut: Bool = false
    ) -> Bool {
        BuiltinShellTools.meansDifferencesFound(
            subcommand: subcommand,
            exitCode: exitCode,
            timedOut: timedOut,
            output: output
        )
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
}
