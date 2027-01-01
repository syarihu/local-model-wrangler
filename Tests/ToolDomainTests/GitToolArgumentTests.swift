import Foundation
import Testing
@testable import ToolDomain

/// Effects observed through `callTool`: nothing outside the targets is read and
/// nothing is written.
@Suite("git tool argument Tests")
struct GitToolArgumentTests {
    @Test("files outside the targets are not read")
    func outsideReads() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        let secret = fixture.secretFile
        try FileManager.default.createSymbolicLink(atPath: fixture.scope + "/link", withDestinationPath: fixture.outside)
        try FileManager.default.createSymbolicLink(atPath: fixture.plain + "/link", withDestinationPath: fixture.outside)
        let cases: [(cwd: String, args: [String])] = [
            (fixture.scope, ["diff", "/dev/null", secret]),
            (fixture.scope, ["diff", "--no-index", "/dev/null", secret]),
            (fixture.scope, ["diff", "--", "/dev/null", secret]),
            (fixture.scope, ["diff", "/dev/null", "../outside/secret.txt"]),
            (fixture.scope, ["diff", "/dev/null", "link/secret.txt"]),
            (fixture.plain, ["diff", "/dev/null", "link/secret.txt"]),
            (fixture.scope, ["blame", "--contents", secret, "src/foo.swift"]),
            (fixture.scope, ["blame", "--conten=" + secret, "src/foo.swift"]),
            (fixture.scope, ["blame", "-S", secret, "src/foo.swift"]),
            (fixture.scope, ["blame", "--ignore-revs-file", secret, "src/foo.swift"])
        ]
        for item in cases {
            let output = await fixture.run(item.args, cwd: item.cwd)
            #expect(!output.contains(GitToolFixture.secret), "\(item.args)")
        }
    }

    @Test("no file is written")
    func fileOutput() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        let target = fixture.outside + "/written"
        let cases = [
            ["log", "--output=" + target],
            ["diff", "--output", target, "HEAD~1"],
            ["show", "--output=" + target]
        ]
        for args in cases {
            _ = await fixture.run(args)
            #expect(!FileManager.default.fileExists(atPath: target), "\(args)")
            try? FileManager.default.removeItem(atPath: target)
        }
    }

    @Test("refs and remotes are left alone")
    func mutations() async throws {
        let cases = [
            ["branch", "created"],
            ["branch", "--del", "other"],
            ["branch", "-vd", "other"],
            ["branch", "-v", "created"],
            ["branch", "--mov", "other", "renamed"],
            ["tag", "created"],
            ["tag", "--del", "v1"],
            ["remote", "add", "added", "somewhere"],
            ["remote", "-v", "remove", "origin"]
        ]
        for args in cases {
            let fixture = try await GitToolFixture()
            defer { fixture.cleanup() }
            let before = try await fixture.state()
            _ = await fixture.run(args)
            let after = try await fixture.state()
            #expect(before == after, "\(args)")
        }
    }

    @Test("an argument reaches git as it was written")
    func quoting() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        let marker = fixture.root + "/marker"
        _ = await fixture.run(["log", "--grep=a'\u{301};touch \(marker);'"])
        #expect(!FileManager.default.fileExists(atPath: marker))
        let expanded = await fixture.run(["rev-parse", "=ls"])
        #expect(!expanded.contains("/bin/ls"), "\(expanded)")
    }
}

extension GitToolArgumentTests {
    @Test("refusals name the option and say why")
    func refusals() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        let cases: [(args: [String], message: String)] = [
            (["log", "--output=x"], "git log option '--output' is not allowed"),
            (["diff", "--ext-diff"], "'--ext-diff' is not allowed"),
            (["diff", "--textconv"], "'--textconv' is not allowed"),
            (["diff", "-O", "x"], "'-O' is not allowed"),
            (["show", "--show-signature"], "'--show-signature' is not allowed"),
            (["tag", "-v", "v1"], "'-v' is not allowed"),
            (["tag", "-a", "new"], "'-a' is not allowed"),
            (["tag", "--verify", "v1"], "'--verify' is not allowed"),
            (["branch", "--edit-description"], "'--edit-description' is not allowed"),
            (["branch", "-av", "-D", "other"], "'-D' is not allowed"),
            (["branch", "--del", "other"], "'--del' is not allowed"),
            (["ls-files", "-X", "x"], "'-X' is not allowed"),
            (["ls-files", "--exclude-from=x"], "'--exclude-from' is not allowed"),
            (["blame", "--conten=x", "src/foo.swift"], "'--conten' is not allowed"),
            (["blame", "-wS", "x", "src/foo.swift"], "'-S' is not allowed"),
            (["log", "-\u{301}p"], "is not allowed"),
            (["log", "--\u{301}oneline"], "is not allowed"),
            (["log", "--oneline=1"], "takes no value"),
            (["log", "--grep"], "needs a value"),
            (["log", "--grep", "--output=x"], "cannot take '--output=x'"),
            (["log", "--since", "--"], "cannot take '--'"),
            (["log", "-S", "--output=x"], "cannot take '--output=x'"),
            (["tag", "--contains", "--delete", "v1"], "cannot take '--delete'"),
            (["log", "--", "--output=x"], "write ./--output=x"),
            (["diff", "-"], "argument '-' is not allowed"),
            (["tag", "-nd", "v1"], "is not allowed"),
            (["log", "--format=%G?"], "signature"),
            (["log", "--pretty=format:%%%+GS"], "signature"),
            (["show", "--format=% GK"], "signature"),
            (["shortlog", "--group=format:%G?", "HEAD"], "signature"),
            (["shortlog", "--group", "%GS", "HEAD"], "signature"),
            (["show", "--remerge-diff"], "is not allowed"),
            (["diff", "HEAD:src/foo.swift", ":(literal,top)link"], "relative to cwd"),
            (["diff", "HEAD:src/foo.swift", "--", ":/link"], "relative to cwd"),
            (["diff", "HEAD:src/foo.swift", "--", ":!/link"], "relative to cwd"),
            (["blame", "--ignore-revs-file", "revs.txt", "src/foo.swift"], "needs an absolute path"),
            (["log", "--diff-merges=remerge"], "writes objects"),
            (["branch", "--format", "%(signature)"], "signature"),
            (["tag", "--format=%(*signature:grade)"], "signature"),
            (["branch", "--sort=-signature"], "signature"),
            (["tag", "--sort", "*signature"], "signature"),
            (["remote", "update"], "git remote 'update' is not allowed"),
            (["remote", "--", "prune", "origin"], "git remote 'prune' is not allowed"),
            (["remote", "show", "../elsewhere"], "takes a remote name"),
            (["remote", "show", "host:path"], "takes a remote name"),
            (["status", "x\u{0}y"], "cannot contain NUL"),
            (["status", "-c"], "-c/--config overrides are not permitted"),
            (["log", "--config=a.b=c"], "-c/--config overrides are not permitted")
        ]
        for item in cases {
            let output = await fixture.run(item.args)
            #expect(output.hasPrefix("Error:") && output.contains(item.message), "\(item.args): \(output)")
        }
    }

    @Test("operands outside the targets are refused")
    func outsideOperands() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        try FileManager.default.createSymbolicLink(atPath: fixture.scope + "/link", withDestinationPath: fixture.outside)
        let cases: [(cwd: String, args: [String])] = [
            (fixture.scope, ["diff", "--no-index", "src/foo.swift", "link/../outside/secret.txt"]),
            (fixture.scope, ["diff", "--no-index", "src/foo.swift", "src/../../outside/secret.txt"]),
            (fixture.scope, ["diff", "src/foo.swift", fixture.secretFile]),
            (fixture.scope, ["log", "--", fixture.secretFile]),
            (fixture.scope, ["diff", "HEAD:src/foo.swift", "--", ":(literal)link/secret.txt"]),
            (fixture.scope, ["diff", "HEAD:src/foo.swift", ":(icase,glob)link/secret.txt"]),
            (fixture.scope, ["diff", "HEAD:src/foo.swift", "--", ":!:link/secret.txt"]),
            (fixture.scope, ["diff", "-pS", fixture.secretFile]),
            (fixture.scope, ["ls-files", "../outside"]),
            (fixture.scope, ["blame", "--ignore-revs-file=" + fixture.secretFile, "src/foo.swift"]),
            (fixture.plain, ["diff", "../outside/secret.txt", "../outside/secret.txt"])
        ]
        for item in cases {
            let output = await fixture.run(item.args, cwd: item.cwd)
            #expect(output.contains("outside the session's selected targets"), "\(item.args): \(output)")
        }
    }

    /// git looks a missing remote up as a directory, from the repository root.
    @Test("remote show takes configured remotes only")
    func unknownRemote() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        try FileManager.default.createSymbolicLink(atPath: fixture.scope + "/mirror", withDestinationPath: fixture.outside)
        try await fixture.git(["remote", "add", "team/main", fixture.outside + "/nowhere.git"])
        for cwd in [fixture.scope, fixture.scope + "/src"] {
            #expect(await fixture.run(["remote", "show", "mirror"], cwd: cwd).contains("'mirror' is not configured"))
            #expect(await fixture.run(["remote", "get-url", "team/main"], cwd: cwd).hasSuffix("nowhere.git"))
            #expect(await fixture.run(["remote", "show", "-n", "origin"], cwd: cwd).contains("remote origin"))
        }
    }

    @Test("values and operands are told apart", arguments: [
        (["log", "-S", "value", "file"], ["file"]),
        (["log", "-Svalue", "file"], ["file"]),
        (["diff", "-U", "file"], ["file"]),
        (["diff", "-pS", "value", "file"], ["file", "value"]),
        (["log", "--grep", "value", "--", "file"], ["file"]),
        (["log", "--pretty", "file"], ["file"]),
        (["blame", "--ignore-revs-file", "/list", "file"], ["file", "/list"])
    ])
    func operands(args: [String], expected: [String]) throws {
        #expect(try GitArgumentPolicy.check(args).get().operands == expected)
    }

    @Test("branch and tag names only filter the list")
    func listOnly() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        let before = try await fixture.state()
        #expect(await fixture.run(["branch", "created"]).contains("needs --list"))
        #expect(await fixture.run(["branch", "--sort", "refname", "created"]).contains("needs --list"))
        #expect(await fixture.run(["tag", "created", "HEAD"]).contains("needs --list"))
        for args in [
            ["branch", "--contains", "HEAD", "created"],
            ["branch", "-v", "--list", "created"],
            ["branch", "--points-at", "HEAD", "--", "created"],
            ["tag", "-n", "5", "created"],
            ["tag", "--merged", "HEAD", "created"]
        ] {
            let output = await fixture.run(args)
            #expect(!output.hasPrefix("Error:"), "\(args): \(output)")
        }
        #expect(try await fixture.state() == before)
        #expect(await fixture.run(["branch", "--list", "oth*"]).contains("other"))
    }

    @Test("status leaves the index as it is")
    func statusKeepsIndex() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        let index = URL(fileURLWithPath: fixture.scope + "/.git/index")
        let before = try Data(contentsOf: index)
        // A new timestamp makes git want to refresh its cached file data.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
            ofItemAtPath: fixture.scope + "/src/foo.swift"
        )
        #expect(await fixture.run(["status"]).contains("nothing to commit"))
        #expect(try Data(contentsOf: index) == before)
    }

    @Test("reads return git's output")
    func readOutput() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        #expect(await fixture.run(["show", "HEAD"]).contains("+more"))
        #expect(await fixture.run(["log", "--oneline"]).contains("second"))
        #expect(await fixture.run(["blame", "-L", "1,1", "src/foo.swift"]).contains("line 1"))
        let revisions = fixture.scope + "/revisions"
        try (try await fixture.git(["rev-parse", "HEAD"])).write(toFile: revisions, atomically: true, encoding: .utf8)
        let ignoring = await fixture.run(["blame", "--ignore-revs-file", revisions, "src/foo.swift"])
        #expect(ignoring.contains("line 1"))
    }

    @Test("normal reads still work", arguments: [
        // The examples in the tool description.
        [["log", "--oneline", "-20"], ["diff", "main..HEAD", "--", "src/"],
         ["blame", "-L", "100,150", "src/foo.swift"], ["show", "HEAD"]],
        [["log", "-n", "5", "--stat", "--decorate", "--graph", "--all"], ["log", "-n5", "-p", "-U3", "-M50%"],
         ["log", "--format=%h %an %s", "--since", "2.weeks", "--author=Test"], ["log", "--pretty=format:%%G %s"],
         ["log", "--grep", "first", "-i", "--max-count=1"], ["log", "-S", "more", "--name-status"],
         ["log", "-pSmore"], ["log", "-L1,3:src/foo.swift"], ["log", "--follow", "--", "src/foo.swift"],
         ["log", "--date=short", "--no-merges", "main", "^v1~1"]],
        [["diff", "HEAD~1", "--", ".", ":!vendor", ":(exclude)*.lock"], ["diff", ":src/foo.swift", "src/foo.swift"],
         ["show", "-q", "--format=%h", "HEAD"], ["log", "-q", "-1"], ["status", "-s", "-M50%"]],
        [["diff"], ["diff", "--cached"], ["diff", "--stat", "HEAD~1", "HEAD"], ["diff", "HEAD~1...HEAD", "--name-only"],
         ["diff", "-w", "--unified=1", "--color=never", "HEAD~1"], ["diff", "--no-index", "src/foo.swift", "src/foo.swift"],
         ["show", "--stat", "v1"], ["show", "HEAD:src/foo.swift"], ["show", "--no-show-signature", "-2"]],
        [["blame", "src/foo.swift"], ["blame", "-wC", "-L10,+5", "HEAD", "--", "src/foo.swift"],
         ["blame", "--porcelain", "-L", "1,2", "src/foo.swift"], ["status"], ["status", "-sb"],
         ["status", "--porcelain=v2", "-uno"], ["shortlog", "-sne", "HEAD"], ["shortlog", "--group=author", "-n", "HEAD"]],
        [["branch"], ["branch", "-avv"], ["branch", "--show-current"], ["branch", "--sort", "-committerdate"],
         ["branch", "-r", "--format=%(refname)"], ["branch", "--contains"], ["tag"], ["tag", "--no-color", "-l", "-n3"],
         ["tag", "--sort=-creatordate"], ["tag", "--points-at", "HEAD"]],
        [["ls-files"], ["ls-files", "-o", "--exclude-standard"], ["ls-files", "--with-tree", "HEAD", "src"],
         ["rev-parse", "HEAD"], ["rev-parse", "--abbrev-ref", "HEAD"], ["rev-parse", "--short=8", "HEAD"],
         ["rev-parse", "--show-toplevel"], ["rev-parse", "--path-format=absolute", "--git-dir"],
         ["describe", "--tags", "--always", "--dirty"], ["remote"], ["remote", "-v"],
         ["remote", "show", "-n", "origin"], ["remote", "get-url", "--push", "origin"]]
    ])
    func normalReads(commands: [[String]]) async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        for args in commands {
            let output = await fixture.run(args)
            #expect(!output.hasPrefix("Error:"), "\(args): \(output)")
        }
    }

    /// A wrong entry would leave the token after the option unchecked.
    @Test("git requires a value for every option that takes the next token")
    func valueArity() async throws {
        let fixture = try await GitToolFixture()
        defer { fixture.cleanup() }
        var checked = 0
        for (subcommand, table) in GitArgumentPolicy.tables {
            for (name, kind) in table where kind == .value || kind == .path {
                let result = await ToolHelpers.runGit(args: [subcommand, name], cwd: fixture.scope)
                let missing = result.output.contains("requires a value")
                    || result.output.contains("requires an argument")
                #expect(result.exitCode != 0 && missing, "git \(subcommand) \(name): \(result.output)")
                checked += 1
            }
        }
        #expect(checked > 100)
    }
}
