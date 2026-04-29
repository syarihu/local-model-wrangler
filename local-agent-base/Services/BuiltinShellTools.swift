import Foundation

/// Read-only `gh` and `git` shell wrappers exposed as builtin tools.
///
/// Both delegate to the user's login shell (`zsh -l -c`) so the host's PATH
/// (Homebrew installs of `gh`, etc.) is honored without us hardcoding paths.
/// Subcommand allowlists block any destructive operation up front.
enum BuiltinShellTools {
    /// gh families → allowed actions. Empty set = "any action allowed under
    /// this family"; we only use that for things that are read-only by design.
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

    static let tools: [MCPTool] = [
        MCPTool(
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
        ),
        MCPTool(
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
    ]

    private static let toolNames: Set<String> = Set(tools.map(\.name))

    static func handles(_ name: String) -> Bool {
        toolNames.contains(name)
    }

    static func callTool(name: String, arguments: [String: Any]) async -> String {
        switch name {
        case "gh":
            guard let args = arguments["args"] as? [String] else {
                return "Error: missing required argument 'args'"
            }
            let cwd = arguments["cwd"] as? String
            return await runGH(args: args, cwd: cwd)
        case "git":
            guard let args = arguments["args"] as? [String] else {
                return "Error: missing required argument 'args'"
            }
            guard let cwd = arguments["cwd"] as? String, !cwd.isEmpty else {
                return "Error: missing required argument 'cwd'"
            }
            return await runGit(args: args, cwd: cwd)
        default:
            return "Error: unknown shell tool '\(name)'"
        }
    }

    // MARK: - gh

    private static func runGH(args: [String], cwd: String?) async -> String {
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

        return await execShell(
            executable: "gh",
            args: args,
            cwd: cwd,
            commandDescription: "gh"
        )
    }

    // MARK: - git

    private static func runGit(args: [String], cwd: String) async -> String {
        guard let subcommand = args.first, !subcommand.isEmpty else {
            return "Error: git requires at least one argument (subcommand)"
        }
        guard gitAllowedSubcommands.contains(subcommand) else {
            let list = gitAllowedSubcommands.sorted().joined(separator: ", ")
            return "Error: git subcommand '\(subcommand)' is not allowed. Allowed: \(list)"
        }

        // Reject `-c <key>=<value>` overrides since they can re-enable destructive
        // hooks (e.g. core.hooksPath). The named subcommands above don't need it.
        for arg in args where arg == "-c" || arg.hasPrefix("--config=") {
            return "Error: git -c/--config overrides are not permitted"
        }

        return await execShell(
            executable: "git",
            args: args,
            cwd: cwd,
            commandDescription: "git"
        )
    }

    // MARK: - shell

    private static func execShell(
        executable: String,
        args: [String],
        cwd: String?,
        commandDescription: String
    ) async -> String {
        let resolvedCwd: URL? = cwd.flatMap { value in
            value.isEmpty ? nil : URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        }

        let command = buildShellCommand(executable: executable, args: args)
        do {
            let result = try await ShellHelper.runShell(
                command: command,
                workingDirectory: resolvedCwd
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

    private static func buildShellCommand(executable: String, args: [String]) -> String {
        ([executable] + args).map(shellEscape).joined(separator: " ")
    }

    private static func shellEscape(_ value: String) -> String {
        if value.isEmpty { return "''" }
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./=:-+@")
        if value.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
