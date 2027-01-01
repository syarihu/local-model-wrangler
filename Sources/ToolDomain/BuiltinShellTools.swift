import Foundation
import Utility

/// Read-only `gh` and `git` shell wrappers exposed as builtin tools.
/// Both delegate to the user's login shell (`zsh -l -c`) so the host's PATH is honored.
/// Subcommand allowlists block any destructive operation.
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

        Pass `cwd` to auto-detect the repo, or use `--repo owner/repo` in args.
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

        for arg in args where arg == "-c" || arg.hasPrefix("--config=") {
            return "Error: git -c/--config overrides are not permitted"
        }

        let directory: Directory
        switch await checkedDirectory(cwd, arguments: arguments) {
        case let .success(checked): directory = checked
        case let .failure(refusal): return refusal.message
        }

        return await execShell(
            executable: "git",
            args: args,
            directory: directory,
            commandDescription: "git"
        )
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
        let command = ([executable] + args).map(ToolHelpers.shellEscape).joined(separator: " ")
        do {
            let result = try await ShellHelper.runShell(
                command: command,
                workingDirectory: directory?.url,
                environment: directory?.environment
            )
            let trimmedOutput = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if result.exitCode != 0 {
                let body = trimmedOutput.isEmpty ? "(no output)" : trimmedOutput
                return "Error: \(commandDescription) exited with code \(result.exitCode)\n\(body)"
            }
            return trimmedOutput.isEmpty ? "(no output)" : trimmedOutput
        } catch {
            return "Error: failed to run \(commandDescription): \(error.localizedDescription)"
        }
    }
}
