import Foundation
import Utility

/// Builtin git modification tools (`git_commit`, `git_create_branch`, `git_push`).
/// Destructive operations require inline user approval.
public enum BuiltinGitTools: BuiltinTool {
    public static let commitTool = MCPTool(
        name: "git_commit",
        description: """
        Stage paths and create a git commit. Surfaces an inline approval \
        panel showing the staged diff before running — the user must \
        approve. `cwd` must be inside one of the session's selected \
        exploration targets. If `paths` is empty, all currently staged \
        changes are committed; otherwise the listed paths (relative to \
        `cwd`) are staged first via `git add`. Pre-commit hooks are NOT \
        bypassed.
        """,
        inputSchema: [
            "type": "object",
            "properties": [
                "cwd": [
                    "type": "string",
                    "description": "Absolute path to the git repo to commit in."
                ],
                "message": [
                    "type": "string",
                    "description": "Commit message."
                ],
                "paths": [
                    "type": "array",
                    "items": ["type": "string"],
                    "description": "Optional file paths (relative to cwd) to stage before committing."
                ]
            ],
            "required": ["cwd", "message"]
        ]
    )

    public static let createBranchTool = MCPTool(
        name: "git_create_branch",
        description: """
        Create a new git branch and check it out. Requires inline \
        approval. `cwd` must be inside one of the session's selected \
        exploration targets. `base` defaults to the current HEAD; pass \
        it explicitly to fork from a specific revision (e.g. `main`).
        """,
        inputSchema: [
            "type": "object",
            "properties": [
                "cwd": [
                    "type": "string",
                    "description": "Absolute path to the git repo."
                ],
                "branch_name": [
                    "type": "string",
                    "description": "Name of the new branch."
                ],
                "base": [
                    "type": "string",
                    "description": "Optional base ref (branch / commit) to fork from. Defaults to HEAD."
                ]
            ],
            "required": ["cwd", "branch_name"]
        ]
    )

    public static let pushTool = MCPTool(
        name: "git_push",
        description: """
        Push the current branch to a remote. Requires inline approval. \
        `cwd` must be inside one of the session's selected exploration \
        targets. `remote` defaults to `origin`; `branch` defaults to the \
        currently checked-out branch. `set_upstream` (default true) adds \
        `--set-upstream` for first-time pushes. `force` (default false) \
        uses `--force-with-lease` rather than `--force` to avoid \
        clobbering unseen remote commits.
        """,
        inputSchema: [
            "type": "object",
            "properties": [
                "cwd": [
                    "type": "string",
                    "description": "Absolute path to the git repo."
                ],
                "remote": [
                    "type": "string",
                    "description": "Remote name. Defaults to 'origin'."
                ],
                "branch": [
                    "type": "string",
                    "description": "Branch to push. Defaults to the current branch."
                ],
                "set_upstream": [
                    "type": "boolean",
                    "default": true,
                    "description": "Add --set-upstream so future `git push` calls work without args."
                ],
                "force": [
                    "type": "boolean",
                    "default": false,
                    "description": "Use --force-with-lease (still rejects updates the local copy hasn't seen)."
                ]
            ],
            "required": ["cwd"]
        ]
    )

    public static var tools: [MCPTool] {
        [commitTool, createBranchTool, pushTool]
    }

    public static func minimumSessionMode(for name: String) -> SessionMode? {
        switch name {
        case "git_commit", "git_create_branch":
            return .edit
        case "git_push":
            return .command
        default:
            return nil
        }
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
        guard let minimum = minimumSessionMode(for: name) else {
            return "Error: unsupported tool '\(name)'"
        }
        if let modeError = ToolHelpers.enforceSessionMode(toolName: name, arguments: arguments, minimum: minimum) {
            return modeError
        }

        switch name {
        case "git_commit":
            return await runGitCommit(arguments: arguments)
        case "git_create_branch":
            return await runGitCreateBranch(arguments: arguments)
        case "git_push":
            return await runGitPush(arguments: arguments)
        default:
            return "Error: unsupported tool '\(name)'"
        }
    }

    private static func runGitCommit(arguments: [String: Any]) async -> String {
        guard let cwd = arguments["cwd"] as? String, !cwd.isEmpty else {
            return "Error: missing required argument 'cwd'"
        }
        guard let message = arguments["message"] as? String, !message.isEmpty else {
            return "Error: missing required argument 'message'"
        }
        let paths = (arguments["paths"] as? [String]) ?? []
        let scopedTargetIDs = ToolHelpers.parseTargetIDs(arguments["_target_ids"])
        let cwdURL = ToolHelpers.resolveURL(cwd)
        if let scopeError = await ToolHelpers.ensurePathInScope(cwdURL, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }
        let environment = ToolHelpers.gitEnvironment(cwd: cwdURL.path, arguments: arguments)

        if !paths.isEmpty {
            let stageResult = await ToolHelpers.runGit(args: ["add", "--"] + paths, cwd: cwdURL.path, environment: environment)
            if stageResult.exitCode != 0 {
                return "Error: git add failed (exit \(stageResult.exitCode))\n\(stageResult.output)"
            }
        }

        let diffResult = await ToolHelpers.runGit(args: ["diff", "--cached", "--stat"], cwd: cwdURL.path, environment: environment)
        let stagedSummary = diffResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if stagedSummary.isEmpty {
            return "Error: no staged changes to commit. Pass `paths` or stage files first."
        }

        guard let ctx = ToolHelpers.approvalContext(arguments: arguments) else {
            return "Error: missing approval context (_session_id / _turn_id). This tool must be invoked through ChatService."
        }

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
            "git_commit",
            "git commit",
            "Commit in \(cwdURL.path)",
            "Message:\n\(message)\n\nStaged changes:\n\(stagedSummary)\n\n"
                + "(git hooks may execute — review staged content carefully)",
            "git commit -m " + ShellHelper.shellEscape(message)
        )

        if !approval.isApproved {
            return ToolApprovalResult.formatDenied(
                toolName: "git_commit",
                action: "the commit",
                userMessage: approval.denialMessage
            )
        }

        let commitResult = await ToolHelpers.runGit(args: ["commit", "-m", message], cwd: cwdURL.path, environment: environment)
        if commitResult.exitCode != 0 {
            return "Error: git commit failed (exit \(commitResult.exitCode))\n\(commitResult.output)"
        }
        let trimmed = commitResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "(commit succeeded)" : trimmed
    }

    private static func runGitCreateBranch(arguments: [String: Any]) async -> String {
        guard let cwd = arguments["cwd"] as? String, !cwd.isEmpty else {
            return "Error: missing required argument 'cwd'"
        }
        guard let branchName = (arguments["branch_name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !branchName.isEmpty
        else {
            return "Error: missing required argument 'branch_name'"
        }
        guard !branchName.hasPrefix("-") else {
            return "Error: invalid branch name '\(branchName)' (cannot start with '-')"
        }
        let base = (arguments["base"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !base.isEmpty, base.hasPrefix("-") {
            return "Error: invalid base ref '\(base)' (cannot start with '-')"
        }
        let scopedTargetIDs = ToolHelpers.parseTargetIDs(arguments["_target_ids"])
        let cwdURL = ToolHelpers.resolveURL(cwd)
        if let scopeError = await ToolHelpers.ensurePathInScope(cwdURL, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }
        let environment = ToolHelpers.gitEnvironment(cwd: cwdURL.path, arguments: arguments)
        guard let ctx = ToolHelpers.approvalContext(arguments: arguments) else {
            return "Error: missing approval context (_session_id / _turn_id). This tool must be invoked through ChatService."
        }

        let resolvedBase: String
        if base.isEmpty {
            let head = await ToolHelpers.runGit(args: ["rev-parse", "--abbrev-ref", "HEAD"], cwd: cwdURL.path, environment: environment)
            resolvedBase = head.exitCode == 0
                ? head.output.trimmingCharacters(in: .whitespacesAndNewlines)
                : "HEAD"
        } else {
            resolvedBase = base
        }

        let gitArgs: [String] = base.isEmpty
            ? ["checkout", "-b", branchName]
            : ["checkout", "-b", branchName, base]
        let resolvedCommand = (["git"] + gitArgs).map(ShellHelper.shellEscape).joined(separator: " ")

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
            "git_create_branch",
            "git create branch",
            "Create '\(branchName)' from \(resolvedBase) in \(cwdURL.path)",
            "New branch: \(branchName)\nBase: \(resolvedBase)\n\n(post-checkout hook may execute)",
            resolvedCommand
        )

        if !approval.isApproved {
            return ToolApprovalResult.formatDenied(
                toolName: "git_create_branch",
                action: "the branch creation",
                userMessage: approval.denialMessage
            )
        }

        let result = await ToolHelpers.runGit(args: gitArgs, cwd: cwdURL.path, environment: environment)
        if result.exitCode != 0 {
            return "Error: git checkout -b failed (exit \(result.exitCode))\n\(result.output)"
        }
        let trimmed = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Created and checked out branch '\(branchName)'" : trimmed
    }

    private static func runGitPush(arguments: [String: Any]) async -> String {
        guard let cwd = arguments["cwd"] as? String, !cwd.isEmpty else {
            return "Error: missing required argument 'cwd'"
        }
        let remoteRaw = (arguments["remote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let remote = (remoteRaw?.isEmpty ?? true) ? "origin" : remoteRaw!
        let setUpstream = (arguments["set_upstream"] as? Bool) ?? true
        let force = (arguments["force"] as? Bool) ?? false
        let scopedTargetIDs = ToolHelpers.parseTargetIDs(arguments["_target_ids"])
        let cwdURL = ToolHelpers.resolveURL(cwd)
        if let scopeError = await ToolHelpers.ensurePathInScope(cwdURL, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }
        let environment = ToolHelpers.gitEnvironment(cwd: cwdURL.path, arguments: arguments)
        guard let ctx = ToolHelpers.approvalContext(arguments: arguments) else {
            return "Error: missing approval context (_session_id / _turn_id). This tool must be invoked through ChatService."
        }

        let resolvedBranch: String
        if let explicit = (arguments["branch"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            resolvedBranch = explicit
        } else {
            let head = await ToolHelpers.runGit(args: ["rev-parse", "--abbrev-ref", "HEAD"], cwd: cwdURL.path, environment: environment)
            if head.exitCode != 0 {
                return "Error: failed to resolve current branch (exit \(head.exitCode))\n\(head.output)"
            }
            let name = head.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || name == "HEAD" {
                return "Error: HEAD is detached. Pass `branch` explicitly."
            }
            resolvedBranch = name
        }

        var gitArgs = ["push"]
        if setUpstream { gitArgs.append("--set-upstream") }
        if force { gitArgs.append("--force-with-lease") }
        gitArgs.append(remote)
        gitArgs.append(resolvedBranch)
        let resolvedCommand = (["git"] + gitArgs).map(ShellHelper.shellEscape).joined(separator: " ")

        let detailLines = [
            "Remote: \(remote)",
            "Branch: \(resolvedBranch)",
            "Set upstream: \(setUpstream)",
            "Force (--force-with-lease): \(force)",
            "",
            "(pre-push hook may execute)"
        ]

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
            "git_push",
            force ? "git push (force-with-lease)" : "git push",
            "Push \(resolvedBranch) → \(remote)",
            detailLines.joined(separator: "\n"),
            resolvedCommand
        )

        if !approval.isApproved {
            return ToolApprovalResult.formatDenied(
                toolName: "git_push",
                action: "the push",
                userMessage: approval.denialMessage
            )
        }

        let result = await ToolHelpers.runGit(args: gitArgs, cwd: cwdURL.path, environment: environment)
        if result.exitCode != 0 {
            return "Error: git push failed (exit \(result.exitCode))\n\(result.output)"
        }
        let trimmed = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Pushed \(resolvedBranch) to \(remote)" : trimmed
    }
}
