import Foundation
import Utility

/// Builtin GitHub integration tools (`gh_pr_create`).
/// Destructive operations require inline user approval.
public enum BuiltinGitHubTools: BuiltinTool {
    public static let prCreateTool = MCPTool(
        name: "gh_pr_create",
        description: """
        Create a GitHub pull request via the `gh` CLI. Requires inline \
        approval. `cwd` must be inside one of the session's selected \
        exploration targets. The body is piped to `gh` over stdin (no \
        temp file on disk). `base` defaults to whatever `gh` infers \
        from the repo (usually the default branch). `head` defaults to \
        the currently checked-out branch. Set `draft` to open as a \
        draft PR. Requires the `gh` CLI to be installed and \
        authenticated (`gh auth login`).
        """,
        inputSchema: [
            "type": "object",
            "properties": [
                "cwd": [
                    "type": "string",
                    "description": "Absolute path to the git repo."
                ],
                "title": [
                    "type": "string",
                    "description": "PR title."
                ],
                "body": [
                    "type": "string",
                    "description": "PR body / description (markdown)."
                ],
                "base": [
                    "type": "string",
                    "description": "Optional base branch. Defaults to the repo's default branch."
                ],
                "head": [
                    "type": "string",
                    "description": "Optional head branch. Defaults to the current branch."
                ],
                "draft": [
                    "type": "boolean",
                    "default": false,
                    "description": "Open as a draft PR."
                ]
            ],
            "required": ["cwd", "title", "body"]
        ]
    )

    public static var tools: [MCPTool] {
        [prCreateTool]
    }

    public static func minimumSessionMode(for name: String) -> SessionMode? {
        handles(name) ? .command : nil
    }

    public static func isMutating(name: String) -> Bool {
        handles(name)
    }

    public static func isSerial(name: String) -> Bool {
        handles(name)
    }

    public static func needsApproval(name: String) -> Bool {
        handles(name)
    }

    public static func callTool(name: String, arguments: [String: Any]) async -> String {
        if let modeError = ToolHelpers.enforceSessionMode(toolName: name, arguments: arguments, minimum: .command) {
            return modeError
        }

        switch name {
        case "gh_pr_create":
            return await runGhPrCreate(arguments: arguments)
        default:
            return "Error: unsupported tool '\(name)'"
        }
    }

    private static func runGhPrCreate(arguments: [String: Any]) async -> String {
        guard let cwd = arguments["cwd"] as? String, !cwd.isEmpty else {
            return "Error: missing required argument 'cwd'"
        }
        guard let title = (arguments["title"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !title.isEmpty
        else {
            return "Error: missing required argument 'title'"
        }
        guard let body = arguments["body"] as? String else {
            return "Error: missing required argument 'body'"
        }
        let base = (arguments["base"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
        let head = (arguments["head"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
        let draft = (arguments["draft"] as? Bool) ?? false
        let scopedTargetIDs = ToolHelpers.parseTargetIDs(arguments["_target_ids"])
        let cwdURL = ToolHelpers.resolveURL(cwd)
        if let scopeError = await ToolHelpers.ensurePathInScope(cwdURL, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }
        let environment = ToolHelpers.gitEnvironment(cwd: cwdURL.path, arguments: arguments)
        guard let ctx = ToolHelpers.approvalContext(arguments: arguments) else {
            return "Error: missing approval context (_session_id / _turn_id). This tool must be invoked through ChatService."
        }

        let resolvedHead: String
        if let head {
            resolvedHead = head
        } else {
            let h = await ToolHelpers.runGit(
                args: ["rev-parse", "--abbrev-ref", "HEAD"],
                cwd: cwdURL.path,
                environment: environment
            )
            resolvedHead = h.exitCode == 0
                ? h.output.trimmingCharacters(in: .whitespacesAndNewlines)
                : "(current branch)"
        }

        var ghArgs: [String] = ["pr", "create", "--title", title, "--body-file", "-"]
        if let base { ghArgs.append(contentsOf: ["--base", base]) }
        if let head { ghArgs.append(contentsOf: ["--head", head]) }
        if draft { ghArgs.append("--draft") }
        let displayCommand = (["gh"] + ghArgs).map(ToolHelpers.shellEscape).joined(separator: " ")
            + " < <(body via stdin)"

        let bodyPreview: String = {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count <= 800 { return trimmed }
            return String(trimmed.prefix(800)) + "\n... (preview truncated)"
        }()
        let detailLines = [
            "Title: \(title)",
            "Head: \(resolvedHead)",
            base.map { "Base: \($0)" } ?? "Base: (gh default)",
            "Draft: \(draft)",
            "",
            "Body:",
            bodyPreview
        ].compactMap { $0 }

        // Fail closed. An unset handler means the tool environment was never
        // installed, i.e. this call did not come through ChatService. Treating
        // that as "approved" would run an approval-gated operation without ever
        // showing the approval UI, so refuse instead.
        guard let handler = ToolContext.current.approvalHandler else {
            return "Error: tool environment is not configured (no approval handler installed). "
                + "This tool must be invoked through ChatService."
        }
        let approval = await handler(
            ctx.sessionID,
            ctx.turnID,
            "gh_pr_create",
            draft ? "gh pr create (draft)" : "gh pr create",
            "Open PR: \(title)",
            detailLines.joined(separator: "\n"),
            displayCommand
        )

        if !approval.isApproved {
            return ToolApprovalResult.formatDenied(
                toolName: "gh_pr_create",
                action: "creating the PR",
                userMessage: approval.denialMessage
            )
        }

        let result = await ToolHelpers.runGh(
            args: ghArgs,
            cwd: cwdURL.path,
            stdin: Data(body.utf8),
            environment: environment
        )
        if result.exitCode != 0 {
            if result.output.contains("failed to launch gh") {
                return "Error: `gh` CLI not found. Install with `brew install gh` then run `gh auth login`."
            }
            return "Error: gh pr create failed (exit \(result.exitCode))\n\(result.output)"
        }
        let trimmed = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "PR created successfully." : trimmed
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
