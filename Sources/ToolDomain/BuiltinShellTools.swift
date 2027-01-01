import Foundation
import Utility

/// Read-only `gh` and `git` shell wrappers exposed as builtin tools.
/// Both start through the user's login shell (`zsh -l`) so the host's PATH is honored.
/// Subcommand and argument allowlists keep them read-only; they run without approval.
public enum BuiltinShellTools: BuiltinTool {
    private static let ghAllowedSubcommands: [String: Set<String>] = [
        "pr": ["view", "list", "diff", "checks", "status"],
        "issue": ["view", "list", "status"],
        "search": ["prs", "issues", "code", "commits", "repos"],
        "run": ["view", "list"],
        "repo": ["view"],
        "release": ["view", "list"],
        "label": ["list"]
    ]

    private static let gitAllowedSubcommands: Set<String> = [
        "log", "diff", "show", "blame", "status",
        "branch", "tag", "ls-files", "rev-parse",
        "describe", "shortlog", "remote"
    ]

    public static let ghTool = MCPTool(
        name: "gh",
        description: """
        Run a read-only GitHub CLI command. Allowed:
        - pr: view, list, diff, checks, status
        - issue: view, list, status
        - search: prs, issues, code, commits, repos
        - run: view, list
        - repo: view
        - release: view, list
        - label: list

        Examples: ["pr","view","123"], ["pr","diff","123","--patch"], \
        ["issue","list","--state","open","--limit","20"], \
        ["search","code","--repo","owner/repo","query"].

        Pass `cwd` to auto-detect the repo, or use `--repo owner/repo` in args. \
        `--web` and jq expressions that use `env` are refused.
        """,
        inputSchema: [
            "type": "object",
            "properties": [
                "args": [
                    "type": "array",
                    "items": ["type": "string"],
                    "description": "Arguments passed to gh, e.g. [\"pr\",\"view\",\"123\"]"
                ],
                "cwd": [
                    "type": "string",
                    "description": "Optional working directory (absolute path) so gh auto-detects the repo"
                ]
            ],
            "required": ["args"]
        ]
    )

    public static let gitTool = MCPTool(
        name: "git",
        description: """
        Run a read-only git subcommand inside `cwd`. Allowed: \
        log, diff, show, blame, status, branch, tag, ls-files, rev-parse, \
        describe, shortlog, remote.

        Examples: ["log","--oneline","-20"], ["diff","main..HEAD","--","src/"], \
        ["blame","-L","100,150","src/foo.swift"], ["show","HEAD"].

        `branch`, `tag` and `remote` only list. Paths must be inside the selected \
        targets. Options outside the read-only set are refused.
        """,
        inputSchema: [
            "type": "object",
            "properties": [
                "args": [
                    "type": "array",
                    "items": ["type": "string"],
                    "description": "Arguments passed to git, e.g. [\"log\",\"--oneline\",\"-20\"]"
                ],
                "cwd": [
                    "type": "string",
                    "description": "Absolute path to the git repo to operate in"
                ]
            ],
            "required": ["args", "cwd"]
        ]
    )

    public static var tools: [MCPTool] {
        [ghTool, gitTool]
    }

    public static func minimumSessionMode(for name: String) -> SessionMode? {
        handles(name) ? .explore : nil
    }

    public static func isMutating(name _: String) -> Bool {
        false
    }

    public static func isSerial(name _: String) -> Bool {
        false
    }

    public static func needsApproval(name _: String) -> Bool {
        false
    }

    public static func callTool(name: String, arguments: [String: Any]) async -> String {
        switch name {
        case "gh":
            guard let args = arguments["args"] as? [String] else {
                return "Error: missing required argument 'args'"
            }
            return await runGH(args: args, arguments: arguments)
        case "git":
            guard let args = arguments["args"] as? [String] else {
                return "Error: missing required argument 'args'"
            }
            guard let cwd = arguments["cwd"] as? String, !cwd.isEmpty else {
                return "Error: missing required argument 'cwd'"
            }
            return await runGit(args: args, cwd: cwd, arguments: arguments)
        default:
            return "Error: unsupported tool '\(name)'"
        }
    }

    private static func runGH(args: [String], arguments: [String: Any]) async -> String {
        guard let subcommand = args.first, !subcommand.isEmpty else {
            return "Error: gh requires at least one argument (subcommand)"
        }
        guard let allowedActions = ghAllowedSubcommands[subcommand] else {
            let allowed = ghAllowedSubcommands.keys.sorted().joined(separator: ", ")
            return "Error: gh subcommand '\(subcommand)' is not allowed. Allowed families: \(allowed)"
        }
        if !allowedActions.isEmpty {
            guard args.count >= 2 else {
                let list = allowedActions.sorted().joined(separator: ", ")
                return "Error: gh \(subcommand) needs an action (\(list))"
            }
            guard allowedActions.contains(args[1]) else {
                let list = allowedActions.sorted().joined(separator: ", ")
                return "Error: gh \(subcommand) action must be one of: \(list)"
            }
        }

        if args.contains(where: containsNUL) {
            return "Error: gh arguments cannot contain NUL"
        }
        if let refusal = GitHubArgumentPolicy.refusal(for: args) {
            return refusal
        }

        var directory: Directory?
        if let cwd = arguments["cwd"] as? String, !cwd.isEmpty {
            switch await checkedDirectory(cwd, arguments: arguments) {
            case let .success(checked): directory = checked
            case let .failure(refusal): return refusal.message
            }
        }

        return await execShell(
            executable: "gh",
            args: args,
            directory: directory,
            commandDescription: "gh"
        )
    }

    private static func runGit(args: [String], cwd: String, arguments: [String: Any]) async -> String {
        guard let subcommand = args.first, !subcommand.isEmpty else {
            return "Error: git requires at least one argument (subcommand)"
        }
        guard gitAllowedSubcommands.contains(subcommand) else {
            let list = gitAllowedSubcommands.sorted().joined(separator: ", ")
            return "Error: git subcommand '\(subcommand)' is not allowed. Allowed: \(list)"
        }

        for arg in args where arg.utf8.elementsEqual("-c".utf8) || arg.utf8.starts(with: "--config=".utf8) {
            return "Error: git -c/--config overrides are not permitted"
        }
        if args.contains(where: containsNUL) {
            return "Error: git arguments cannot contain NUL"
        }
        let checked: GitArgumentPolicy.Checked
        switch GitArgumentPolicy.check(args) {
        case let .success(result): checked = result
        case let .failure(refusal): return refusal.message
        }

        var directory: Directory
        switch await checkedDirectory(cwd, arguments: arguments) {
        case let .success(checked): directory = checked
        case let .failure(refusal): return refusal.message
        }

        if let scopeError = await operandScopeError(checked.operands, cwd: directory.url.path, arguments: arguments) {
            return scopeError
        }
        for name in checked.remoteNames {
            let url = await ToolHelpers.runGit(
                args: ["remote", "get-url", name],
                cwd: directory.url.path,
                environment: directory.environment
            )
            guard url.exitCode == 0 else {
                return "Error: git remote '\(name)' is not configured. Run [\"remote\",\"-v\"] to list the remotes"
            }
        }
        // Keeps `status` from rewriting the index.
        directory.environment = (directory.environment ?? [:]).merging(["GIT_OPTIONAL_LOCKS": "0"]) { _, new in new }

        return await execShell(
            executable: "git",
            args: checked.args,
            directory: directory,
            commandDescription: "git"
        )
    }

    private static func containsNUL(_ argument: String) -> Bool {
        argument.utf8.contains(0)
    }

    /// git can read an operand as a file, so each one must be inside the session's
    /// targets, both as the system opens it (symlinks before `..`) and with `..`
    /// removed first, as git does for pathspecs. A revision resolves to a path
    /// that does not exist inside `cwd`.
    private static func operandScopeError(
        _ operands: [String],
        cwd: String,
        arguments: [String: Any]
    ) async -> String? {
        let scopedTargetIDs = ToolHelpers.parseTargetIDs(arguments["_target_ids"])
        for operand in operands {
            let joined = operand.utf8.first == UInt8(ascii: "/") ? operand : cwd + "/" + operand
            for path in [joined, lexicallyNormalized(joined)] {
                let url = URL(fileURLWithPath: path)
                if let error = await ToolHelpers.ensurePathInScope(url, scopedTargetIDs: scopedTargetIDs) {
                    return error
                }
            }
        }
        return nil
    }

    private static func lexicallyNormalized(_ path: String) -> String {
        var components: [String] = []
        for bytes in path.utf8.split(separator: UInt8(ascii: "/")) {
            let component = String(Substring(bytes))
            if component == ".." {
                _ = components.popLast()
            } else if component != "." {
                components.append(component)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    private struct Directory {
        let url: URL
        var environment: [String: String]?
    }

    private struct Refusal: Error {
        let message: String
    }

    /// Resolves `cwd`, refuses it outside the session's targets, and applies the
    /// limits of a folder target (`_folder_root` / `_folder_restricted`, set by
    /// the runtime, never by the model).
    private static func checkedDirectory(
        _ cwd: String,
        arguments: [String: Any]
    ) async -> Result<Directory, Refusal> {
        let requested = ToolHelpers.resolveURL(cwd)
        let url = ToolHelpers.canonicalURL(requested) ?? requested
        let scopedTargetIDs = ToolHelpers.parseTargetIDs(arguments["_target_ids"])
        if let scopeError = await ToolHelpers.ensurePathInScope(url, scopedTargetIDs: scopedTargetIDs) {
            return .failure(Refusal(message: scopeError))
        }
        if arguments["_folder_restricted"] as? Bool == true,
           let folder = arguments["_folder_root"] as? String,
           PathScope.contains(root: folder, path: url.path) {
            return .failure(Refusal(message: "Error: this folder is not trusted, so git and gh cannot run inside it. "
                + "Run gh without `cwd` (use `--repo owner/repo`), or ask the user to trust the folder."))
        }
        let environment = ToolHelpers.gitEnvironment(cwd: url.path, arguments: arguments)
        return .success(Directory(url: url, environment: environment))
    }

    private static func execShell(
        executable: String,
        args: [String],
        directory: Directory?,
        commandDescription: String
    ) async -> String {
        // The login shell only provides PATH: the arguments are handed over as
        // they are, never as shell text, so what was checked is what runs.
        do {
            let result = try await ShellHelper.run(
                executable: "/bin/zsh",
                arguments: ["-l", "-c", "exec \"$@\"", "zsh", executable] + args,
                workingDirectory: directory?.url,
                environment: directory?.environment,
                timeoutSeconds: ShellHelper.runShellDefaultTimeoutSec
            )
            let trimmedOutput = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if executable == "git", let header = findingHeader(
                args: args,
                exitCode: result.exitCode,
                timedOut: result.timedOut,
                output: result.output
            ) {
                return trimmedOutput.isEmpty ? header : "\(header)\n\(trimmedOutput)"
            }
            if result.exitCode != 0 {
                let body = trimmedOutput.isEmpty ? "(no output)" : trimmedOutput
                return "Error: \(commandDescription) exited with code \(result.exitCode)\n\(body)"
            }
            return trimmedOutput.isEmpty ? "(no output)" : trimmedOutput
        } catch {
            return "Error: failed to run \(commandDescription): \(error.localizedDescription)"
        }
    }

    /// The first line of a result whose non-zero exit reports what git found, or
    /// nil for any other run. `args` must have passed `GitArgumentPolicy`, which
    /// leaves options such as `--check` recognizable as whole tokens.
    static func findingHeader(args: [String], exitCode: Int32, timedOut: Bool, output: String) -> String? {
        guard let subcommand = args.first, !timedOut else { return nil }
        let isHistory = subcommand == "log" || subcommand == "show"
        let checks = args.contains("--check")
        let differences = "Differences found (git exited with code 1)"
        // The macOS shim exits 1 when it cannot start git.
        let shimFailures = ["xcrun: error: ", "xcode-select: "]
        var header: String
        switch exitCode {
        case 1 where subcommand == "diff":
            // `git diff` also exits 1 when it cannot read a file.
            guard !reportsFailure(output, prefixes: ["error: "] + shimFailures) else { return nil }
            header = differences
            if checks, args.contains("--quiet") { header += ". --quiet turned --check off" }
        case 1 where isHistory && args.contains("--exit-code"):
            // Not `error: `, which can start a commit subject.
            guard !reportsFailure(output, prefixes: shimFailures) else { return nil }
            header = differences
        case 2 where checks && (isHistory || subcommand == "diff"),
             3 where checks && subcommand == "diff":
            header = "Whitespace problems or conflict markers found (git exited with code \(exitCode))"
        default:
            return nil
        }
        if subcommand == "show" {
            header += ". If several objects were given, those after the first finding may not be shown or checked"
        }
        return header
    }

    /// Whether a line before the first diff header starts with one of `prefixes`.
    private static func reportsFailure(_ output: String, prefixes: [String]) -> Bool {
        let lines = output.split(whereSeparator: \.isNewline)
        // Not `fatal:` or `warning:`, which can come with real differences.
        guard let failure = lines.firstIndex(where: { line in
            prefixes.contains { line.hasPrefix($0) }
        }) else { return false }
        // `--word-diff` content has no line prefix, so a real diff can contain such
        // a line. With color, escape codes precede the header.
        let header = #/(\x1B\[[0-9;]*m)*diff --(git|cc) /#
        return !lines[..<failure].contains { $0.prefixMatch(of: header) != nil }
    }
}
