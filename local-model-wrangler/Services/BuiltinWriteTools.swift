import AppKit
import Foundation

/// Write-side builtin tools (`Write`, `Edit`, `git_commit`,
/// `git_create_branch`, `git_push`, `gh_pr_create`) that complement the
/// read-only `BuiltinToolProvider` / `BuiltinShellTools`. All are scoped to
/// the chat session's selected exploration targets — the LLM can only touch
/// files inside paths the user explicitly opted into for this conversation.
///
/// Naming follows Claude Code (PascalCase `Write` / `Edit`) for file
/// primitives; git-side tools use `git_*` / `gh_*` for symmetry with the
/// underlying CLIs. The destructive ones (`git_commit`, `git_create_branch`,
/// `git_push`, `gh_pr_create`) request inline approval via
/// `WriteApprovalService` before any side effect.
enum BuiltinWriteTools {
    static let tools: [MCPTool] = [
        MCPTool(
            name: "Write",
            description: """
            Create or overwrite a file with the given contents. \
            The path must be absolute and must live inside one of the chat \
            session's selected exploration targets (or one of their worktrees) \
            — writes outside that scope are rejected. Parent directories are \
            created automatically.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "file_path": [
                        "type": "string",
                        "description": "Absolute path of the file to write."
                    ],
                    "content": [
                        "type": "string",
                        "description": "Full new contents of the file."
                    ]
                ],
                "required": ["file_path", "content"]
            ]
        ),
        MCPTool(
            name: "Edit",
            description: """
            Replace `old_string` with `new_string` inside an existing file. \
            By default `old_string` must occur exactly once in the file (the \
            edit fails otherwise — provide more surrounding context to make \
            the match unique). Set `replace_all` to true to replace every \
            occurrence. Path must be absolute and inside the session's \
            selected exploration targets.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "file_path": [
                        "type": "string",
                        "description": "Absolute path of the file to edit."
                    ],
                    "old_string": [
                        "type": "string",
                        "description": "Exact text to find."
                    ],
                    "new_string": [
                        "type": "string",
                        "description": "Replacement text."
                    ],
                    "replace_all": [
                        "type": "boolean",
                        "default": false,
                        "description": "Replace every occurrence instead of requiring exactly one match."
                    ]
                ],
                "required": ["file_path", "old_string", "new_string"]
            ]
        ),
        MCPTool(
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
        ),
        MCPTool(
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
        ),
        MCPTool(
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
        ),
        MCPTool(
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
        ),
        MCPTool(
            name: "run_command",
            description: """
            Run an arbitrary shell command via `zsh -lc` and return the merged \
            stdout+stderr plus exit code. EVERY call surfaces an inline \
            approval panel showing the resolved command, working directory, \
            and timeout — the user must approve before the process spawns. \
            The approval panel is the ONLY guard: this tool can read or modify \
            ANY path the user's account can reach, not just paths under the \
            session's selected exploration targets. The `cwd` argument only \
            sets the working directory at launch; the command itself is free \
            to `cd`, write to absolute paths, or read system files. Treat the \
            user's approval click as the security boundary, and keep commands \
            minimal and reviewable so the user can confidently approve. \
            \

            Pick `timeout_seconds` to fit the command's nature (default 300, \
            min 30, max 1800):
            - Quick file ops (cp, mv, ls, cat, mkdir, rm): 30-60
            - Tests / linters / type checks: 120-300
            - Builds (./gradlew, xcodebuild, cargo build, npm install, make): 600-1800
            - Long integration suites: up to 1800
            Underestimating wastes a turn on a SIGTERM result. Overestimating \
            costs nothing if the command finishes early. \
            \

            OUTPUT: returns a small labeled summary, not the raw stream — \
            fields are exit_code, status, total_lines, log_id, error_lines \
            (matched error/warning lines) and tail (last lines). The FULL \
            untruncated output is saved under the returned `log_id`. If \
            error_lines + tail don't show what you need, call \
            read_command_log(log_id, filter:"...") or read_command_log(log_id, \
            offset, limit) — do NOT re-run the command just to see its output. \
            Avoid commands that stream MB of progress (e.g. `find /` without \
            filters); they bloat the log without adding signal. \
            \

            Use this only when no more specific tool fits — prefer `Write` / \
            `Edit` for file changes, `git_commit` / `git_push` / `gh_pr_create` \
            for git/GitHub operations, and `read_file` / `grep` for inspection. \
            Run-command is the right tool for build / test / lint / package \
            install, or other operations the dedicated tools can't express.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "command": [
                        "type": "string",
                        "description": "Shell command to run (interpreted by `zsh -lc`). Pipes, redirects, and shell substitutions are supported. Keep it minimal so the user can review it in one glance — heredocs and multi-line scripts are technically allowed but make approval harder."
                    ],
                    "cwd": [
                        "type": "string",
                        "description": "Absolute path of the working directory at launch. MUST be inside one of the session's selected exploration targets — calls with cwd outside scope are rejected before launch, as a sanity nudge so the approval panel shows a familiar repo path. Note this is just where the process starts: the command itself is NOT confined to that path — it can `cd`, read /etc, write to ~/Documents, etc."
                    ],
                    "timeout_seconds": [
                        "type": "integer",
                        "default": 300,
                        "description": "Wall-clock timeout in seconds (clamped to 30..1800). Pick based on command nature; see tool description for hints."
                    ],
                    "requires_approval": [
                        "type": "boolean",
                        "default": false,
                        "description": """
                        Set to `true` when the command does anything potentially dangerous \
                        and the user should explicitly confirm it before it runs. Ignored in \
                        regular `command` mode (everything always asks). Honored in \
                        `auto_command` mode where most commands skip approval. \
                        Set `true` for: `rm -rf` of meaningful directories, `git push --force`, \
                        package installs (`npm install`, `pip install`, `brew install`, \
                        `cargo install`), modifying files outside the listed exploration \
                        targets, network operations with side effects (`curl -X POST`, `scp`, \
                        `rsync` to remote), database writes, container/VM destruction, \
                        anything that touches `/etc`, `/usr`, `/System`. \
                        Set `false` for: `ls`, `cat`, `pwd`, `git status`, `git log`, `npm test`, \
                        `cargo build`, `./gradlew assembleDebug`, file reads, lint runs, \
                        anything purely diagnostic or limited to project-local artifacts. \
                        Note: certain catastrophic patterns (`sudo`, `rm -rf /`, fork bombs) \
                        always force approval regardless of this hint.
                        """
                    ]
                ],
                "required": ["command", "cwd"]
            ]
        ),
        MCPTool(
            name: "read_command_log",
            description: """
            Read more of a `run_command`'s full output by its `log_id`. \
            `run_command` returns only a small labeled summary (exit_code, \
            error_lines, tail); the FULL untruncated output is saved under a \
            `log_id`. Use THIS to drill into that log — do NOT re-run the \
            command just to see its output. Pass `filter` to return only lines \
            containing a substring (case-insensitive), or `offset`/`limit` to \
            page through lines (1-indexed). When `filter` is set, `offset`/`limit` \
            paginate the matched lines. Output is capped, so prefer a specific \
            `filter` over reading the whole log.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "log_id": [
                        "type": "string",
                        "description": "The log_id (a UUID) from a prior run_command result."
                    ],
                    "filter": [
                        "type": "string",
                        "description": "Optional case-insensitive substring. Only lines containing it are returned, with line numbers. Cheaper and more precise than reading the whole log."
                    ],
                    "offset": [
                        "type": "integer",
                        "description": "Optional 1-indexed line (or match, when filter is set) to start from. Defaults to 1."
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "Optional max number of lines (or matches) to return. Defaults to as many as fit the output budget."
                    ]
                ],
                "required": ["log_id"]
            ]
        )
    ]

    private static let toolNames: Set<String> = Set(tools.map(\.name))

    static func handles(_ name: String) -> Bool {
        toolNames.contains(name)
    }

    static func callTool(name: String, arguments: [String: Any]) async -> String {
        // Second line of defense: `executeToolCalls`'s advertised allowlist
        // guards the mode boundary as the first line, but re-check
        // `_session_mode` at the tool entry point so that if `callTool` is ever
        // invoked directly via some future path, writes still can't run in
        // `.explore`. Also rejects `.command`-only tools here.
        if let modeError = enforceSessionMode(toolName: name, arguments: arguments) {
            return modeError
        }
        switch name {
        case "Write":
            return await runWrite(arguments: arguments)
        case "Edit":
            return await runEdit(arguments: arguments)
        case "git_commit":
            return await runGitCommit(arguments: arguments)
        case "git_create_branch":
            return await runGitCreateBranch(arguments: arguments)
        case "git_push":
            return await runGitPush(arguments: arguments)
        case "gh_pr_create":
            return await runGhPrCreate(arguments: arguments)
        case "run_command":
            return await runRunCommand(arguments: arguments)
        case "read_command_log":
            return await runReadCommandLog(arguments: arguments)
        default:
            return "Error: unknown write tool '\(name)'"
        }
    }

    /// Checks whether `_session_mode` satisfies this tool's minimum required
    /// mode. As a second line of defense, it references
    /// `BuiltinToolProvider.minimumSessionMode(for:)` as the single source of
    /// truth and fail-closed rejects both insufficient modes and missing
    /// metadata.
    ///
    /// All tools handled by `BuiltinWriteTools` are write-side and require
    /// `.edit` or higher, so absence of `_session_mode` is treated as an
    /// illegitimate path not going through ChatService and rejected — the safe
    /// side (i.e. a unit test or future direct call that forgets to pass
    /// `_session_mode` is caught immediately).
    private static func enforceSessionMode(toolName: String, arguments: [String: Any]) -> String? {
        guard let minimum = BuiltinToolProvider.minimumSessionMode(for: toolName) else {
            // Tool not recognized as a builtin — a bug in the call path, so reject.
            return "Error: tool '\(toolName)' is not a recognized builtin tool."
        }
        // This function is exclusive to the BuiltinWriteTools entry point, so the
        // minimum should be `.edit` or higher. If an `.explore` tool ever reaches
        // here it's a caller bug, so rather than letting it pass through it's
        // expected to be rejected upstream (the BuiltinToolProvider.callTool path).
        guard minimum >= .edit else { return nil }

        guard let modeRaw = arguments["_session_mode"] as? String,
              let mode = SessionMode(rawValue: modeRaw)
        else {
            return "Error: tool '\(toolName)' requires session context "
                + "(missing or invalid _session_mode). This call did not originate from "
                + "the chat runtime — refusing to execute."
        }

        if mode >= minimum { return nil }

        return "Error: tool '\(toolName)' requires session mode "
            + "'\(minimum.rawValue)' or higher (current mode: \(mode.rawValue)). "
            + "Open a new chat session with the appropriate mode to use it."
    }

    /// Pull approval-required identifiers out of the args dict. ChatService
    /// injects `_session_id` / `_turn_id` for every mutating tool call so we
    /// can attribute the approval to the right chat session.
    private static func approvalContext(arguments: [String: Any]) -> (sessionID: UUID, turnID: UUID)? {
        guard let sidStr = arguments["_session_id"] as? String,
              let sessionID = UUID(uuidString: sidStr),
              let tidStr = arguments["_turn_id"] as? String,
              let turnID = UUID(uuidString: tidStr)
        else {
            return nil
        }
        return (sessionID, turnID)
    }

    /// Restores the `_session_mode` passed via arguments into a `SessionMode`.
    /// If the value is unknown / invalid, conservatively returns `.command`
    /// (i.e. approval UI required). Used to decide whether to skip approval in
    /// auto mode.
    private static func sessionMode(from arguments: [String: Any]) -> SessionMode {
        if let raw = arguments["_session_mode"] as? String,
           let mode = SessionMode(rawValue: raw) {
            return mode
        }
        return .command
    }

    // MARK: - Write

    private static func runWrite(arguments: [String: Any]) async -> String {
        guard let filePath = arguments["file_path"] as? String, !filePath.isEmpty else {
            return "Error: missing required argument 'file_path'"
        }
        guard let content = arguments["content"] as? String else {
            return "Error: missing required argument 'content'"
        }
        let scopedTargetIDs = parseTargetIDs(arguments["_target_ids"])
        let resolved = resolveURL(filePath)
        if let scopeError = await ensurePathInScope(resolved, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }
        let isOverwrite = FileManager.default.fileExists(atPath: resolved.path)
        let oldContent = isOverwrite
            ? ((try? String(contentsOf: resolved, encoding: .utf8)) ?? "")
            : ""
        do {
            let parent = resolved.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try content.write(to: resolved, atomically: true, encoding: .utf8)
            let action = isOverwrite ? "Overwrote" : "Created"
            let header = "\(action) \(resolved.path) (\(content.count) chars)"
            let diff = await generateUnifiedDiff(
                oldContent: oldContent,
                newContent: content,
                label: resolved.lastPathComponent
            )
            return appendDiff(to: header, diff: diff)
        } catch {
            return "Error: failed to write file: \(error.localizedDescription)"
        }
    }

    // MARK: - Edit

    private static func runEdit(arguments: [String: Any]) async -> String {
        guard let filePath = arguments["file_path"] as? String, !filePath.isEmpty else {
            return "Error: missing required argument 'file_path'"
        }
        guard let oldString = arguments["old_string"] as? String else {
            return "Error: missing required argument 'old_string'"
        }
        guard let newString = arguments["new_string"] as? String else {
            return "Error: missing required argument 'new_string'"
        }
        if oldString == newString {
            return "Error: old_string and new_string are identical"
        }
        if oldString.isEmpty {
            return "Error: old_string must not be empty"
        }
        let replaceAll = (arguments["replace_all"] as? Bool) ?? false
        let scopedTargetIDs = parseTargetIDs(arguments["_target_ids"])
        let resolved = resolveURL(filePath)
        if let scopeError = await ensurePathInScope(resolved, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }
        guard FileManager.default.fileExists(atPath: resolved.path) else {
            return "Error: file does not exist: \(resolved.path)"
        }
        do {
            let original = try String(contentsOf: resolved, encoding: .utf8)
            let occurrences = countOccurrences(of: oldString, in: original)
            if occurrences == 0 {
                return "Error: old_string not found in file"
            }
            let updated: String
            let replacedCount: Int
            if replaceAll {
                updated = original.replacingOccurrences(of: oldString, with: newString)
                replacedCount = occurrences
            } else {
                if occurrences > 1 {
                    return "Error: old_string is not unique (\(occurrences) matches). Provide more surrounding context, or set replace_all to true."
                }
                guard let range = original.range(of: oldString) else {
                    return "Error: old_string not found in file"
                }
                updated = original.replacingCharacters(in: range, with: newString)
                replacedCount = 1
            }
            try updated.write(to: resolved, atomically: true, encoding: .utf8)
            let header = "Edited \(resolved.path) (\(replacedCount) replacement\(replacedCount == 1 ? "" : "s"))"
            let diff = await generateUnifiedDiff(
                oldContent: original,
                newContent: updated,
                label: resolved.lastPathComponent
            )
            return appendDiff(to: header, diff: diff)
        } catch {
            return "Error: failed to edit file: \(error.localizedDescription)"
        }
    }

    // MARK: - git_commit

    private static func runGitCommit(arguments: [String: Any]) async -> String {
        guard let cwd = arguments["cwd"] as? String, !cwd.isEmpty else {
            return "Error: missing required argument 'cwd'"
        }
        guard let message = arguments["message"] as? String, !message.isEmpty else {
            return "Error: missing required argument 'message'"
        }
        let paths = (arguments["paths"] as? [String]) ?? []
        let scopedTargetIDs = parseTargetIDs(arguments["_target_ids"])
        let cwdURL = resolveURL(cwd)
        if let scopeError = await ensurePathInScope(cwdURL, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }

        // Stage files if explicit paths were provided.
        if !paths.isEmpty {
            let stageResult = await runGit(args: ["add", "--"] + paths, cwd: cwdURL.path)
            if stageResult.exitCode != 0 {
                return "Error: git add failed (exit \(stageResult.exitCode))\n\(stageResult.output)"
            }
        }

        let diffResult = await runGit(args: ["diff", "--cached", "--stat"], cwd: cwdURL.path)
        let stagedSummary = diffResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if stagedSummary.isEmpty {
            return "Error: no staged changes to commit. Pass `paths` or stage files first."
        }

        guard let ctx = approvalContext(arguments: arguments) else {
            return "Error: missing approval context (_session_id / _turn_id). This tool must be invoked through ChatService."
        }
        // **Keep requiring approval even in `.autoCommand`**: `git commit` runs
        // `pre-commit` / `commit-msg` / `prepare-commit-msg` hooks, so it is
        // really an entry point for arbitrary code execution, not an
        // "easily reverted local operation". Skipping approval is dangerous even
        // in auto mode, and since this path does not go through the deny-list,
        // it always shows the approval UI.
        let approval = await WriteApprovalService.shared.requestApproval(
            sessionID: ctx.sessionID,
            turnID: ctx.turnID,
            toolName: "git_commit",
            title: "git commit",
            summary: "Commit in \(cwdURL.path)",
            detail: "Message:\n\(message)\n\nStaged changes:\n\(stagedSummary)\n\n"
                + "(git hooks may execute — review staged content carefully)",
            resolvedCommand: "git commit -m " + shellEscape(message)
        )
        if !approval.isApproved {
            return WriteApprovalService.formatDeniedToolResult(
                toolName: "git_commit",
                action: "the commit",
                userMessage: approval.denialMessage
            )
        }

        let commitResult = await runGit(args: ["commit", "-m", message], cwd: cwdURL.path)
        if commitResult.exitCode != 0 {
            return "Error: git commit failed (exit \(commitResult.exitCode))\n\(commitResult.output)"
        }
        let trimmed = commitResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "(commit succeeded)" : trimmed
    }

    // MARK: - git_create_branch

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
        let base = (arguments["base"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let scopedTargetIDs = parseTargetIDs(arguments["_target_ids"])
        let cwdURL = resolveURL(cwd)
        if let scopeError = await ensurePathInScope(cwdURL, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }
        guard let ctx = approvalContext(arguments: arguments) else {
            return "Error: missing approval context (_session_id / _turn_id). This tool must be invoked through ChatService."
        }

        // Resolve current HEAD when no explicit base — used for the approval
        // summary so the user sees the actual fork point, not "HEAD".
        let resolvedBase: String
        if base.isEmpty {
            let head = await runGit(args: ["rev-parse", "--abbrev-ref", "HEAD"], cwd: cwdURL.path)
            resolvedBase = head.exitCode == 0
                ? head.output.trimmingCharacters(in: .whitespacesAndNewlines)
                : "HEAD"
        } else {
            resolvedBase = base
        }

        let gitArgs: [String] = base.isEmpty
            ? ["checkout", "-b", branchName]
            : ["checkout", "-b", branchName, base]
        let resolvedCommand = (["git"] + gitArgs).map(shellEscape).joined(separator: " ")

        // **Keep requiring approval even in `.autoCommand`**: `git checkout -b`
        // runs the `post-checkout` hook, so like `git_commit` it is a path to
        // arbitrary code execution. Skipping approval is dangerous even in auto
        // mode, so always show the approval UI.
        let approval = await WriteApprovalService.shared.requestApproval(
            sessionID: ctx.sessionID,
            turnID: ctx.turnID,
            toolName: "git_create_branch",
            title: "git create branch",
            summary: "Create '\(branchName)' from \(resolvedBase) in \(cwdURL.path)",
            detail: "New branch: \(branchName)\nBase: \(resolvedBase)\n\n"
                + "(post-checkout hook may execute)",
            resolvedCommand: resolvedCommand
        )
        if !approval.isApproved {
            return WriteApprovalService.formatDeniedToolResult(
                toolName: "git_create_branch",
                action: "the branch creation",
                userMessage: approval.denialMessage
            )
        }

        let result = await runGit(args: gitArgs, cwd: cwdURL.path)
        if result.exitCode != 0 {
            return "Error: git checkout -b failed (exit \(result.exitCode))\n\(result.output)"
        }
        let trimmed = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Created and checked out branch '\(branchName)'" : trimmed
    }

    // MARK: - git_push

    private static func runGitPush(arguments: [String: Any]) async -> String {
        guard let cwd = arguments["cwd"] as? String, !cwd.isEmpty else {
            return "Error: missing required argument 'cwd'"
        }
        let remote = (arguments["remote"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "origin"
        let setUpstream = (arguments["set_upstream"] as? Bool) ?? true
        let force = (arguments["force"] as? Bool) ?? false
        let scopedTargetIDs = parseTargetIDs(arguments["_target_ids"])
        let cwdURL = resolveURL(cwd)
        if let scopeError = await ensurePathInScope(cwdURL, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }
        guard let ctx = approvalContext(arguments: arguments) else {
            return "Error: missing approval context (_session_id / _turn_id). This tool must be invoked through ChatService."
        }

        // Resolve the actual branch name to show in the approval — never push
        // to "HEAD" silently when the user asks to confirm what's going up.
        let resolvedBranch: String
        if let explicit = (arguments["branch"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            resolvedBranch = explicit
        } else {
            let head = await runGit(args: ["rev-parse", "--abbrev-ref", "HEAD"], cwd: cwdURL.path)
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
        let resolvedCommand = (["git"] + gitArgs).map(shellEscape).joined(separator: " ")

        let detailLines = [
            "Remote: \(remote)",
            "Branch: \(resolvedBranch)",
            "Set upstream: \(setUpstream)",
            "Force (--force-with-lease): \(force)",
            "",
            "(pre-push hook may execute)"
        ]
        let approval = await WriteApprovalService.shared.requestApproval(
            sessionID: ctx.sessionID,
            turnID: ctx.turnID,
            toolName: "git_push",
            title: force ? "git push (force-with-lease)" : "git push",
            summary: "Push \(resolvedBranch) → \(remote)",
            detail: detailLines.joined(separator: "\n"),
            resolvedCommand: resolvedCommand
        )
        if !approval.isApproved {
            return WriteApprovalService.formatDeniedToolResult(
                toolName: "git_push",
                action: "the push",
                userMessage: approval.denialMessage
            )
        }

        let result = await runGit(args: gitArgs, cwd: cwdURL.path)
        if result.exitCode != 0 {
            return "Error: git push failed (exit \(result.exitCode))\n\(result.output)"
        }
        let trimmed = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Pushed \(resolvedBranch) to \(remote)" : trimmed
    }

    // MARK: - gh_pr_create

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
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let head = (arguments["head"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let draft = (arguments["draft"] as? Bool) ?? false
        let scopedTargetIDs = parseTargetIDs(arguments["_target_ids"])
        let cwdURL = resolveURL(cwd)
        if let scopeError = await ensurePathInScope(cwdURL, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }
        guard let ctx = approvalContext(arguments: arguments) else {
            return "Error: missing approval context (_session_id / _turn_id). This tool must be invoked through ChatService."
        }

        // Resolve the head branch for the approval display when not explicit.
        let resolvedHead: String
        if let head { resolvedHead = head } else {
            let h = await runGit(args: ["rev-parse", "--abbrev-ref", "HEAD"], cwd: cwdURL.path)
            resolvedHead = h.exitCode == 0
                ? h.output.trimmingCharacters(in: .whitespacesAndNewlines)
                : "(current branch)"
        }

        var ghArgs: [String] = ["pr", "create", "--title", title, "--body-file", "-"]
        if let base { ghArgs.append(contentsOf: ["--base", base]) }
        if let head { ghArgs.append(contentsOf: ["--head", head]) }
        if draft { ghArgs.append("--draft") }
        let displayCommand = (["gh"] + ghArgs).map(shellEscape).joined(separator: " ")
            + " < <(body via stdin)"

        // Truncate body in the approval preview — full text still goes to gh.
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

        let approval = await WriteApprovalService.shared.requestApproval(
            sessionID: ctx.sessionID,
            turnID: ctx.turnID,
            toolName: "gh_pr_create",
            title: draft ? "gh pr create (draft)" : "gh pr create",
            summary: "Open PR: \(title)",
            detail: detailLines.joined(separator: "\n"),
            resolvedCommand: displayCommand
        )
        if !approval.isApproved {
            return WriteApprovalService.formatDeniedToolResult(
                toolName: "gh_pr_create",
                action: "creating the PR",
                userMessage: approval.denialMessage
            )
        }

        let result = await runGh(args: ghArgs, cwd: cwdURL.path, stdin: Data(body.utf8))
        if result.exitCode != 0 {
            // Surface the install hint on the most common first-run failure
            // (`gh` not on PATH); keep auth errors verbatim so the user sees
            // `gh auth login` instructions from gh itself.
            if result.output.contains("failed to launch gh") {
                return "Error: `gh` CLI not found. Install with `brew install gh` then run `gh auth login`."
            }
            return "Error: gh pr create failed (exit \(result.exitCode))\n\(result.output)"
        }
        let trimmed = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "(PR created)" : trimmed
    }

    // MARK: - Helpers

    private static func parseTargetIDs(_ value: Any?) -> [UUID] {
        guard let strings = value as? [String] else { return [] }
        return strings.compactMap(UUID.init(uuidString:))
    }

    /// Returns nil if `url` is inside one of the scoped targets, otherwise an
    /// error string suitable for return-from-tool. Empty `scopedTargetIDs`
    /// means "no targets selected for this session" — we reject in that case
    /// since write operations need an explicit scope.
    @MainActor
    private static func ensurePathInScope(_ url: URL, scopedTargetIDs: [UUID]) -> String? {
        let service = ExplorationTargetService.shared
        let candidates: [ExplorationTarget]
        if scopedTargetIDs.isEmpty {
            candidates = []
        } else {
            let idSet = Set(scopedTargetIDs)
            candidates = service.targets.filter { idSet.contains($0.id) }
        }
        if candidates.isEmpty {
            return "Error: no exploration targets selected for this session. Pick targets in the chat header before using write tools."
        }
        let target = url.standardizedFileURL.path
        for candidate in candidates {
            let basePath = URL(fileURLWithPath: PathResolver.expandTilde(candidate.path))
                .standardizedFileURL.path
            let withSlash = basePath.hasSuffix("/") ? basePath : basePath + "/"
            if target == basePath || target.hasPrefix(withSlash) {
                return nil
            }
        }
        let allowed = candidates.map { PathResolver.expandTilde($0.path) }.joined(separator: ", ")
        return "Error: path '\(url.path)' is outside the session's selected targets. Allowed roots: \(allowed)"
    }

    private static func resolveURL(_ path: String) -> URL {
        let expanded = PathResolver.expandTilde(path)
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    private static func countOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchRange = haystack.startIndex ..< haystack.endIndex
        while let found = haystack.range(of: needle, range: searchRange) {
            count += 1
            searchRange = found.upperBound ..< haystack.endIndex
        }
        return count
    }

    private struct GitResult {
        let output: String
        let exitCode: Int32
    }

    private static func runGit(args: [String], cwd: String) async -> GitResult {
        let command = (["git"] + args).map(shellEscape).joined(separator: " ")
        do {
            let result = try await ShellHelper.runShell(
                command: command,
                workingDirectory: URL(fileURLWithPath: cwd)
            )
            return GitResult(output: result.output, exitCode: result.exitCode)
        } catch {
            return GitResult(output: "failed to launch git: \(error.localizedDescription)", exitCode: -1)
        }
    }

    /// Run `gh` directly via `/usr/bin/env` (resolves on PATH) and feed
    /// stdin from `stdin` when provided. We bypass the shell so `gh pr
    /// create --body-file -` can read the body without us having to quote
    /// it or write a temp file.
    private static func runGh(args: [String], cwd: String, stdin: Data?) async -> GitResult {
        do {
            let result = try await ShellHelper.run(
                executable: "/usr/bin/env",
                arguments: ["gh"] + args,
                workingDirectory: URL(fileURLWithPath: cwd),
                standardInput: stdin
            )
            return GitResult(output: result.output, exitCode: result.exitCode)
        } catch {
            return GitResult(output: "failed to launch gh: \(error.localizedDescription)", exitCode: -1)
        }
    }

    /// Run `/usr/bin/diff -u` against two temp files holding `oldContent` and
    /// `newContent`. Returns nil when files are identical or diff fails. The
    /// `label` is shown as the path on the `---`/`+++` header lines.
    private static func generateUnifiedDiff(
        oldContent: String,
        newContent: String,
        label: String
    ) async -> String? {
        let tmpDir = FileManager.default.temporaryDirectory
        let unique = UUID().uuidString
        let oldURL = tmpDir.appendingPathComponent("lab-diff-old-\(unique)")
        let newURL = tmpDir.appendingPathComponent("lab-diff-new-\(unique)")
        defer {
            try? FileManager.default.removeItem(at: oldURL)
            try? FileManager.default.removeItem(at: newURL)
        }
        do {
            try oldContent.write(to: oldURL, atomically: true, encoding: .utf8)
            try newContent.write(to: newURL, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        let command = [
            "/usr/bin/diff",
            "-u",
            "--label", "a/" + label,
            "--label", "b/" + label,
            oldURL.path,
            newURL.path
        ].map(shellEscape).joined(separator: " ")
        do {
            let result = try await ShellHelper.runShell(command: command, workingDirectory: nil)
            // diff exits 0 when files match, 1 when they differ, >1 on actual error.
            if result.exitCode > 1 { return nil }
            let trimmed = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            return nil
        }
    }

    private static let maxDiffChars = 6000

    /// Attach a diff block to a tool result header. Truncates oversized diffs
    /// so a giant edit doesn't blow the chat / context window.
    private static func appendDiff(to header: String, diff: String?) -> String {
        guard let diff, !diff.isEmpty else { return header }
        let body: String
        if diff.count > maxDiffChars {
            body = String(diff.prefix(maxDiffChars)) + "\n... (diff truncated at \(maxDiffChars) chars)"
        } else {
            body = diff
        }
        return header + "\n\n" + body
    }

    private static func shellEscape(_ value: String) -> String {
        if value.isEmpty { return "''" }
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./=:-+@")
        if value.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - run_command

    /// Runs an arbitrary shell command via `zsh -lc`. Limited to `.command`
    /// mode and always goes through `WriteApprovalService`'s approval panel.
    /// Output is truncated to `runCommandMaxResultChars` (16KB) in head/tail
    /// form — since build logs care most about the trailing error lines, it
    /// uses a head 4KB + tail 12KB combination.
    private static let runCommandDefaultTimeoutSec = 300
    private static let runCommandMinTimeoutSec = 30
    private static let runCommandMaxTimeoutSec = 1800
    private static let runCommandMaxResultChars = 16 * 1024
    private static let runCommandHeadChars = 4 * 1024
    private static let runCommandTailChars = 12 * 1024
    /// Upper bound for the whole labeled result (exit_code + error_lines + tail
    /// + marker). Kept comfortably below the outer
    /// `BuiltinToolProvider.truncateResult` (16KB) to guarantee the trailing
    /// drill-in marker isn't cut. Significantly reduced from the old 16KB
    /// head+tail blob to curb prompt bloat on local LLMs.
    private static let runCommandLabeledMaxChars = 6 * 1024
    /// Output at or below this byte count skips the label scaffolding and is
    /// returned nearly raw with a single `exit_code` line (don't drown trivial
    /// commands in labels).
    private static let runCommandTinyOutputBytes = 1024
    /// Byte budget for the error_lines section inside the labeled result.
    private static let runCommandErrorLinesMaxBytes = 2 * 1024
    /// Byte budget for the tail section inside the labeled result.
    private static let runCommandTailMaxBytes = 3 * 1024
    /// Max characters per displayed line (prevents a huge single line from
    /// blowing the budget). Matched with `BuiltinToolProvider.maxLineChars` (500).
    private static let runCommandDisplayLineMaxChars = 500
    /// Per-call output cap for `read_command_log` (guaranteed below the outer 16KB cap).
    private static let readCommandLogMaxChars = 8 * 1024
    /// Cap on the number of retained full logs (combined with day-based retention).
    private static let runCommandLogCountCap = 200
    /// Avoid concurrent-write races: never prune logs newer than this many seconds.
    private static let runCommandLogMinPruneAgeSec: TimeInterval = 300

    /// Three-tier regexes for the error_lines prefilter. Displayed in priority
    /// order compiler marker → hard-error → warning, filling leftover budget
    /// with lower tiers. Compiled once via `static let`.
    ///
    /// `e:` / `w:` at line start (indentation allowed) are Kotlin compiler
    /// (Gradle) error / warning markers. Since their text contains no English
    /// words like error/fail, word matching alone would miss them (e.g.
    /// `e: Foo.kt:1:1 Argument type mismatch`). To avoid false-firing on
    /// Windows drive letters (`E:\\path`), a space is required right after `e:`
    /// (`E:\\` has `\\` after the `:`, so it does not match).
    ///
    /// The `e:` marker has the highest likelihood of being the true root-cause
    /// line of a compile failure, so it gets its own top-priority tier. If the
    /// hard tier were filled in line-number order, error-containing lines like
    /// dependency-resolution noise would eat the count cap / byte budget first
    /// and push out later root-cause lines (which would vanish entirely from the
    /// labeled result if they also don't make the tail).
    private static let runCommandCompilerErrorMarkerRegex = try! NSRegularExpression(
        pattern: "(?i)^\\s*e:\\s"
    )
    private static let runCommandHardErrorRegex = try! NSRegularExpression(
        pattern: "(?i)\\b(error|errors|failed|failure|fail|exception|fatal|panic|traceback|undefined reference|segmentation fault|assert(ion)? failed)\\b"
    )
    private static let runCommandWarningRegex = try! NSRegularExpression(
        pattern: "(?i)(^\\s*w:\\s|\\b(warning|warnings|warn)\\b)"
    )
    /// The resolvedCommand at the top of the approval panel is displayed
    /// compressed to a single line, so a huge command would stretch the panel
    /// too tall vertically. Even if the LLM mistakenly sends a 10KB payload,
    /// only "first 400 chars + ellipsis" is shown. The detail view (`detail`)
    /// is hosted in a ScrollView, so it allows up to 4KB.
    private static let runCommandApprovalSingleLineMax = 400
    private static let runCommandApprovalDetailMax = 4 * 1024

    // Set of command patterns that **always force the approval UI** even in
    // `.autoCommand` mode. The last line of defense that overrides LLM judgment
    // (`requires_approval`), guaranteeing the user that "even if the danger
    // assessment is wrong, no catastrophic accident results".
    //
    // Detection categories:
    // 1. **Privilege escalation** (`sudo` in command position)
    // 2. **Remote code execution** (`curl|sh`, `bash <(curl)`, `wget|sh`, etc.)
    // 3. **catastrophic recursive delete** (`rm -[rRfF...]` of root/home/wildcard)
    // 4. **raw disk / filesystem destruction** (`dd`, `mkfs*`, `diskutil eraseDisk`)
    // 5. **destructive permission change on a system path** (`chmod -R` / `chown -R` on / /System /usr /etc)
    // 6. **fork bomb**
    // 7. **inline interpreter execution** (`python -c`, `perl -e`, `ruby -e`,
    //    `node -e`, `osascript -e`, etc.) — passes arbitrary code as a string,
    //    so detection of inner sudo / rm -rf etc. doesn't work. In auto mode,
    //    require approval uniformly.
    // 8. **`env -S` / `env --split-string` argv injection** — macOS
    //    `/usr/bin/env`'s `-S "str"` splits str shell-like and injects it as
    //    **additional argv** (verified on a real machine that
    //    `env -S '-i sudo ls'` works). Absorbing it via the env prefix
    //    allowlist would completely bypass detection of `sudo` / inline
    //    interpreters, so blanket-deny on sight of `-S` / `--split-string`.
    //    Benign uses where `-S` itself carries a value
    //    (`env -S 'PRINTF=hello' printf ...` etc.) are also funneled to approval.
    //
    // Residual risk (intentionally out of scope for the deny-list):
    // - Persistent environment changes like `git config --global` are left to
    //   LLM judgment (not immediately catastrophic).
    // - Execution via a script file like `python script.py` can't be detected
    //   because its contents are invisible.
    //
    // Expand scope cautiously and based on real harm: when in doubt about
    // "should I add one more", the right move is to first defer to LLM judgment
    // (`requires_approval`).

    /// Expression for one token accepted by the `env` prefix (one directional
    /// fragment of the regex). Shared by all three sites — top-level sudo /
    /// inline interpreter / child shell wrapper — to prevent fixing only one
    /// and missing the others.
    /// Accepted forms:
    /// - assignment: `NAME=val`, `"NAME=val"`, `'NAME=val'`
    /// - value-taking short opt (allowlist): `-u NAME`, `-C dir`, `-P utilpath`.
    ///   **Also allows the attached form (`-C/tmp`, `-P/bin`) and a value-taking
    ///   opt mixed at the tail of a bundle (the trailing `C` in `-uvC /tmp`)**.
    ///   `-P` is a utilpath option (PATH override) specific to macOS
    ///   `/usr/bin/env`, so don't forget to include it.
    /// - value-taking long opt: `--unset NAME` / `--unset=NAME` etc.
    /// - general long opt: `--name` / `--name=value`
    /// - short opt bundle: `-i`, `-0`, `-iv` etc. (value-less only; does **not**
    ///   include `S`)
    /// - terminator: `--`
    ///
    /// **`-S` / `--split-string` is intentionally excluded**: macOS
    /// `/usr/bin/env`'s `-S "str"` splits str shell-like and injects it as
    /// **additional argv** (`env -S '-i sudo ls'` can launch sudo). Including it
    /// in the env prefix would create a bypass path, so it is kept out of the
    /// `envPrefixToken` allowlist and instead `alwaysDangerousPatterns`
    /// immediately denies on sight of `env -S` / `env --split-string`.
    /// Result: even if a short opt bundle `-[A-Za-z0-9-]+` contains `S`, the
    /// later `-S` deny rule fires from another part of the same command string,
    /// so it isn't a bypass.
    ///
    /// When the body starts with a token that is not an assignment / option,
    /// like `env A=1 echo sudo`, the env block stops just before it and the
    /// later regex requiring `\s+sudo` yields a false negative (i.e. the safe
    /// side).
    /// Note: alternation order matters. Unless the value-taking short opt
    /// (`-uvC /tmp` etc.) is tried first, the general short opt bundle
    /// (`-[A-RT-Za-rt-z0-9-]+`) would greedily consume all of `-uvC` and fail
    /// to consume the value (`/tmp`). The regex engine's backtracking is steered
    /// so only `-uv` remains as the short-opt prefix and `C` matches as a
    /// value-taking option.
    ///
    /// **`S` / `s` is intentionally excluded from the short opt bundle**
    /// (`-[A-RT-Za-rt-z0-9-]+`): absorbing `-S` in the env block would prevent
    /// `alwaysDangerousPatterns #8` (`env -S` blanket deny) from firing later
    /// and allow a bypass. Any short opt bundle containing `S` (`-S`, `-vS`,
    /// `-Sv`) is not accepted by the env block → the env block stops before `-S`
    /// → it flows straight into the trigger part of the env -S rule and is
    /// detected. Lowercase `s` is not a valid `/usr/bin/env` flag, but it's
    /// excluded too for symmetry (to prevent case-distinction bugs).
    private static let envPrefixToken: String = #"""
    (?:[_A-Za-z][_A-Za-z0-9]*=\S+|"[_A-Za-z][_A-Za-z0-9]*=[^"]*"|'[_A-Za-z][_A-Za-z0-9]*=[^']*'|-[A-Za-z0-9]*[uCP](?:\s+\S+|\S+)|--(?:unset|chdir)(?:=\S+|\s+\S+)|--[A-Za-z][A-Za-z0-9-]*(?:=\S+)?|-[A-RT-Za-rt-z0-9][A-RT-Za-rt-z0-9-]*|--)
    """#.trimmingCharacters(in: .whitespacesAndNewlines)

    /// Version of `envPrefixToken` with `--` (terminator) excluded. Exclusive to
    /// the `env -S` rule: when `-S` appears after `--`, like `env -- -S 'sudo'`,
    /// the shell treats everything after `--` as positional arguments (on a real
    /// machine `/usr/bin/env -- -S printf ok` becomes
    /// `env: -S: No such file or directory` and no argv injection occurs), so
    /// rule #8 should **not match**. To stop the env-block scan before `--`,
    /// this uses a variant with `--` removed from the token alternation
    /// (addresses codex 10R finding L1).
    /// The sudo / inline interpreter rules use the original `envPrefixToken`, so
    /// they are unaffected (`env -- sudo` is still detected via the sudo rule's
    /// env block).
    private static let envPrefixTokenNoTerminator: String = #"""
    (?:[_A-Za-z][_A-Za-z0-9]*=\S+|"[_A-Za-z][_A-Za-z0-9]*=[^"]*"|'[_A-Za-z][_A-Za-z0-9]*=[^']*'|-[A-Za-z0-9]*[uCP](?:\s+\S+|\S+)|--(?:unset|chdir)(?:=\S+|\s+\S+)|--[A-Za-z][A-Za-z0-9-]*(?:=\S+)?|-[A-RT-Za-rt-z0-9][A-RT-Za-rt-z0-9-]*)
    """#.trimmingCharacters(in: .whitespacesAndNewlines)

    /// Repetition of `env(?:\s+token)*\s+`. 0..N env prefixes.
    private static var envPrefixOptional: String {
        #"(?:env(?:\s+\#(envPrefixToken))*\s+)*"#
    }

    private static let alwaysDangerousPatterns: [(NSRegularExpression, String)] = {
        let raw: [(String, String)] = [
            // 1. sudo / su / doas: privilege escalation is detected only when it
            //    appears in command position (don't false-positive on a benign
            //    literal like `echo sudo`). command position = start of the
            //    string, right after `;` `&` `|` `&&` `||`, right after `(`
            //    (subshell start), right after `\` (backslash escape).
            //    The `env` prefix, via `envPrefixToken`, allows any combination
            //    of assignment + option + value-taking option + terminator:
            //    `env FOO=bar sudo` / `env -i sudo` / `env -u FOO sudo`
            //    / `env --unset=FOO sudo` / `env --unset FOO sudo` are all caught.
            //    `(sudo ls)` (subshell) and `\sudo ls` (PATH alias evasion) are
            //    also treated as command position.
            //
            //    `[\"']` (right after a quote) is intentionally **not** included:
            //    it has the side effect of false-positiving on a literal like
            //    `echo "sudo ls"`, and the `bash -c "sudo ls"` path it should
            //    cover is redundant because `childShellWrapperRegex` extracts the
            //    quoted inside and re-checks recursively (where sudo is anchored
            //    at `^`, so the command-position check applies).
            (
                #"(?i)(?:^|[;&|(]|`|\$\(|\\)\s*\#(envPrefixOptional)(?:sudo|doas|pkexec|su)(\s|$)"#,
                "Privilege escalation (`sudo` / `su` / `doas` / `pkexec`) — must be approved explicitly even in auto mode."
            ),
            // 2. Remote code execution: `curl ... | sh`, `wget ... | bash`,
            //    `bash <(curl ...)`, `eval "$(curl ...)"`, `source <(curl ...)`,
            //    `. <(curl ...)` etc. Dangerous when the pipe target is
            //    sh/bash/zsh/python/ruby/node.
            (
                #"(?i)(?:curl|wget|fetch)\s+[^|]*\|\s*(?:sh|bash|zsh|python|ruby|node|perl)(\s|$)"#,
                "Remote code execution (download piped into shell interpreter) — must be approved."
            ),
            (
                #"(?i)(?:bash|sh|zsh)\s+<\s*\(\s*(?:curl|wget|fetch)"#,
                "Remote code execution via process substitution (`<(curl ...)`) — must be approved."
            ),
            // Command substitution + eval combinations like
            // `eval "$(curl ...)"`, `eval $(curl ...)`. `source <(curl ...)` /
            // `. <(curl ...)` are the same kind (run arbitrary code in the
            // current shell). Covers `eval` / `source` / `.` (dot command) all.
            (
                #"(?i)(?:^|[\s;&|])\s*(?:eval|source|\.)\s+[^;&|]*(?:\$\(\s*(?:curl|wget|fetch)|<\s*\(\s*(?:curl|wget|fetch))"#,
                "Remote code execution via `eval`/`source`/`.` of `curl`/`wget` output — must be approved."
            ),
            // 3. Destructive rm -rf: detects, order-independently, patterns where
            //    the flag bundle contains both `r` and `f` (`-rf` / `-fr` /
            //    `-rfv` / `-Rfv` all match). Targets are root / home / wildcard.
            //    `rm -rf path/under/repo` is not false-positived.
            (
                #"(?i)\brm\s+(?:-\S*r\S*f\S*|-\S*f\S*r\S*)\b[^|;&]*\s+(/|/\*|~|~/?\*?|\$HOME|\$\{HOME\})(\s|$)"#,
                "Catastrophic recursive delete (`rm -rf` of /, ~, or $HOME) — must be approved."
            ),
            // 4. Raw disk / filesystem destruction. Even parsing `dd`'s `of=`
            //    literal path can be circumvented via a symlink
            //    (`ln -s /dev/disk0 ~/safe && dd of=~/safe`). In auto mode it's
            //    safer to require approval for all of `dd` (i.e. file-copy uses
            //    like `dd if=foo of=bar` also need approval, but auto mode is
            //    designed to choose "safety over convenience").
            (
                #"(?i)\bdd\s+"#,
                "Raw disk / file copy via `dd` — symlink bypass risk; must be approved in auto mode."
            ),
            (
                #"(?i)\bmkfs(?:\.[a-z0-9]+)?\b"#,
                "Filesystem creation (`mkfs`) — must be approved."
            ),
            (
                #"(?i)\bdiskutil\s+(?:eraseDisk|eraseVolume|secureErase|partitionDisk|reformat)\b"#,
                "Disk destruction via `diskutil eraseDisk` etc. — must be approved."
            ),
            // 5. Recursive permission change on a system path
            (
                #"(?i)\b(?:chmod|chown|chgrp)\s+(?:-\S*[rR]\S*\s+)+[^|;&]*?\s(/|/System|/usr|/etc|/Library|/bin|/sbin|/private)(?:\s|/|$)"#,
                "Recursive permission/ownership change on a system path — must be approved."
            ),
            // 6. fork bomb: self-replicating function of the `:(){ :|:& };:`
            //    kind. Simplified match.
            (
                #":\s*\(\s*\)\s*\{\s*:\s*\|\s*:\s*&\s*\}\s*;\s*:"#,
                "Fork bomb pattern — must be approved."
            ),
            // 7. Inline interpreter execution: `python -c "..."` / `perl -e "..."` /
            //    `ruby -e "..."` / `node -e "..."` / `osascript -e "..."` /
            //    `php -r "..."` / `Rscript -e "..."` etc. The argument string is
            //    an arbitrary program, so inner sudo / rm -rf / curl|sh can't be
            //    tracked by static analysis (i.e. the deny-list is neutralized).
            //    In auto mode, uniformly require approval for these launches
            //    with -c / -e / -r flags. File-based invocations like
            //    `python script.py` are a separate problem with invisible
            //    contents, out of scope for the deny-list (i.e. LLM judgment +
            //    user responsibility).
            //
            //    For bypass resistance:
            //    - The executable name allows absolute / relative paths via
            //      `(?:\S*/)?` (`/usr/bin/python3`, `/opt/homebrew/bin/python3.12` etc.)
            //    - The version suffix `[23](?:\.\d+)?` allows `python3` /
            //      `python3.12` etc.
            //    - Leading options are absorbed by
            //      `(?:(?!-[A-Za-z]*[cer][A-Za-z]*\b)-\S+(?:\s+(?:'[^']*'|"[^"]*"|[^-\s]\S*))?\s+)*`
            //      which **absorbs unbounded repetitions** of both "`-opt` alone"
            //      and "`-opt value`". The arbitrary cap (`{0,8}`) was removed
            //      (codex 10R finding H3: real-machine bypass confirmed with
            //      `python -W ignore ×9 -c '...'`).
            //      **The leading negative lookahead
            //      `(?!-[A-Za-z]*[cer][A-Za-z]*\b)` is required**: without it,
            //      the real `-c` in `python -W "-c print" -c "real"` would be
            //      greedily consumed as "the next leading option", never reaching
            //      the trigger, and bypass. The lookahead guarantees "don't enter
            //      the loop if the next token is the trigger". **The value part
            //      allows a quoted form**: so that a value that is a `-`-starting
            //      quoted string, like `python -W "-c print" -c "real"`, can be
            //      absorbed (addresses codex 9R finding H4).
            //
            //      ReDoS safety: each iteration consumes at least `-X<space>` =
            //      3 chars ⇒ total iterations are linearly bounded by
            //      string_length / 3. The lookahead is O(token_length) evaluated
            //      per iteration, but linear overall (each char is scanned only
            //      once), so the whole thing is linear.
            //    - The trailing flag `-[A-Za-z]*[cer][A-Za-z]*` detects **when the
            //      flag bundle contains c/e/r** (also catches single flag bundles
            //      like `python -uc "..."` / `perl -nle`)
            //    - The env prefix shares `envPrefixOptional`
            //      (`env A=1 python -uc "..."` / `env -i python -c "..."` /
            //      `env --unset=FOO python -c "..."` etc.)
            //    - Script-based invocations like `python script.py -c arg`
            //      **can't be absorbed as a leading option because the value is a
            //      bare token not starting with `-`** (`-\S+` requires a `-`
            //      start) → 0 loop iterations → `script.py` also doesn't start
            //      with `-[cer]` → no match, avoiding a false positive.
            //
            //    `[\"']` (right after a quote) is intentionally left out as in the
            //    sudo rule: to not false-positive on a literal like
            //    `echo "python -c print"`.
            (
                #"(?i)(?:^|[;&|(]|`|\$\(|\\)\s*\#(envPrefixOptional)(?:\S*/)?(?:python(?:[23](?:\.\d+)?)?|perl(?:5)?|ruby|node|osascript|php|Rscript|deno|bun|tclsh|lua)\s+(?:(?!-[A-Za-z]*[cer][A-Za-z]*\b)-\S+(?:\s+(?:'[^']*'|"[^"]*"|[^-\s]\S*))?\s+)*-[A-Za-z]*[cer][A-Za-z]*\b"#,
                "Inline interpreter execution (`python -c`, `perl -e`, `node -e`, etc.) — payload is opaque to deny-list, must be approved."
            ),
            // 8. `env -S` / `env --split-string` argv injection: macOS
            //    `/usr/bin/env`'s `-S "str"` splits str shell-like and injects it
            //    as additional argv. `env -S '-i sudo ls'` can launch `sudo`
            //    (verified on a real machine that `/usr/bin/env -S '-i printf foo'`
            //    works). Allowing it would completely bypass detection of sudo /
            //    inline interpreters, so blanket-deny the moment `-S` /
            //    `--split-string` appears after an `env`-family command.
            //
            //    Detection conditions:
            //    - command position (`^` / `;` / `&` / `|` / `(` / `` ` ``
            //      / `$(` / `\`) — fully aligned with the `sudo` rule. Bare `\s`
            //      is intentionally excluded (to not false-positive on a mere
            //      argument string like `echo env -S sudo`; addresses codex 9R
            //      finding L1)
            //    - `\benv` (word boundary avoids false-positiving on `genv` etc.)
            //    - from there, scan the env block with **no upper bound** via
            //      **0..N repetitions of `envPrefixTokenNoTerminator`**. An
            //      arbitrary token cap like `(?:\S+\s+){0,16}` would let an
            //      attacker bypass by simply padding with 17+ legal tokens
            //      (`-u NAME`) (verified on a real machine, codex 9R finding H1).
            //      Since the short opt bundle of `envPrefixToken` excludes `S` /
            //      `s`, `-S` isn't absorbed by the env block and always reaches
            //      the later trigger part.
            //      **`--` (terminator) is excluded from the env block token**:
            //      `env -- -S` treats `-S` as a utility name in the shell so no
            //      argv injection occurs, hence not a false positive (codex 10R
            //      finding L1)
            //    - then `-S` (short opt bundle containing `S`) or
            //      `--split-string` appears. **Allows `["']?` around the option
            //      name**: with shell quote removal, `env "-S" "..."` produces the
            //      same argv injection as `env -S ...`. Verified on a real machine
            //      that `/usr/bin/env "-S" "printf ok"` works (addresses codex 10R
            //      finding H1).
            //    - a value is **required right after** `-S`/`--split-string`
            //      (empty `-S` is meaningless, and this avoids a benign false
            //      positive)
            //
            //    Benign uses (`env -S '-i printf hi'`) are also funneled to
            //    approval: it's fundamentally dangerous as an argv-injection path,
            //    so uniformly routing through the approval UI in auto mode is the
            //    correct trade-off.
            (
                #"(?i)(?:^|[;&|(]|`|\$\(|\\)\s*\benv(?:\s+\#(envPrefixTokenNoTerminator))*\s+(?:["']?-[A-Za-z0-9]*S["']?(?:\s+\S+|\S+)|["']?--split-string["']?(?:["']?=["']?\S+|\s+\S+))"#,
                "`env -S` / `env --split-string` injects argv tokens (e.g. `env -S '-i sudo'`) — must be approved."
            )
        ]
        return raw.compactMap { pattern, reason in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, reason)
        }
    }()

    /// Simplified pattern detection to extract the quoted inside of
    /// `bash -c "..."` / `sh -c "..."` / `zsh -c "..."` and apply the deny-list
    /// recursively. Curbs bypass via a child shell launcher. A minimal defense
    /// that does not fully implement a shell parser; with multiple quotes or
    /// complex escapes it only picks up the first single/double-quote span.
    /// Still, it blocks typical bypasses like `bash -c 'sudo ls'` /
    /// `sh -c "rm -rf /"`.
    ///
    /// The env prefix shares the same `envPrefixToken` as the top-level sudo
    /// regex: it allows any combination of assignment (un-quoted / DQ / SQ),
    /// value-taking option (`-u NAME`, `-C dir`, `--unset NAME`, `--unset=NAME`
    /// etc.), general long opt, short opt, and `--`. It also catches
    /// env-prefixed wrappers like `env -i bash -c "rm -rf /"` /
    /// `env --unset=FOO bash -c "rm -rf /"`.
    ///
    /// Shell launch options (`bash -l -c`, `bash --noprofile -c`, `zsh -f -c`,
    /// `sh -euxc` etc.) are allowed in any number before requiring a short
    /// option bundle containing `-c`.
    ///
    /// **Three quote forms**:
    /// - single-quote: `'...'` (no escapes, shell standard)
    /// - double-quote: `"..."` (`$VAR` expands, but this regex only extracts the
    ///   string)
    /// - **ANSI-C quoting**: `$'...'` (bash extension interpreting escapes like
    ///   `\n` `\t`). Failing to capture forms that work on a real machine like
    ///   `bash -c $'sudo ls'` would bypass outright due to dropping `[\"']` from
    ///   the top-level sudo rule (addresses codex 9R finding H3). This regex
    ///   does not interpret inner escapes and extracts the raw string, with the
    ///   recursive deny-list applied so it also reacts to a literal string like
    ///   `\\nsudo` (erring toward false positive over false negative).
    ///
    /// **Any number of env prefixes** (uses `envPrefixOptional`): so the wrapper
    /// can be extracted even with multiple `env` wraps like
    /// `env A=1 env B=2 bash -c $'sudo ls'` (addresses codex 10R finding H2;
    /// verified on a real machine that multiple wraps work). The old
    /// `envPrefixSingleOptional`, limited to one, was retired to match the same
    /// scan strength as the top-level rules.
    private static let childShellWrapperRegex: NSRegularExpression? = {
        let pattern = #"(?i)\b\#(envPrefixOptional)(?:bash|sh|zsh|fish|ksh)(?:\s+(?:--[A-Za-z][A-Za-z0-9-]*(?:=\S+)?|-[A-Za-bd-z][A-Za-bd-z0-9-]*))*\s+-[A-Za-z]*c[A-Za-z]*\s+(?:'([^']*)'|"([^"]*)"|\$'([^']*)')"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    /// Returns a normalized version of the command string with Unicode
    /// normalization applied and invisible/zero-width characters stripped.
    /// Prevents bypasses like `s\u{200B}udo` / `s\u{FEFF}udo`. NFKC also
    /// includes compatibility normalization like `sudo` ⇔ `ｓｕｄｏ` (full-width),
    /// so the deny-list can be applied in a form closer to what the shell
    /// interprets.
    private static func normalizeForDangerCheck(_ command: String) -> String {
        let nfkc = command.precomposedStringWithCompatibilityMapping
        var result = ""
        result.reserveCapacity(nfkc.count)
        for scalar in nfkc.unicodeScalars {
            // Strip all Cf (Format) category → removes BiDi controls / zero-width
            if scalar.properties.generalCategory == .format { continue }
            // Don't exclude NBSP etc. (the shell may handle them)
            if scalar.value == 0xFEFF { continue } // BOM
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    /// Returns a reason if the command string matches any of
    /// `alwaysDangerousPatterns`. The decision that force-triggers the approval
    /// UI even in auto mode. It prioritizes the risk of a false negative (i.e.
    /// letting something dangerous through) over false positives, so the
    /// patterns are written somewhat strictly.
    ///
    /// - Step 1: normalize the string with NFKC + zero-width strip
    /// - Step 2: apply the top-level deny-list
    /// - Step 3: if a child shell wrapper (`bash -c '...'`) is detected, run the
    ///   quoted inside recursively through the deny-list (blocks bypasses like
    ///   `bash -c "sudo ls"`)
    private static func alwaysDangerousReason(forCommand command: String) -> String? {
        let normalized = normalizeForDangerCheck(command)
        if let reason = matchTopLevelDangerPattern(normalized) {
            return reason
        }
        // Recursively check the quoted inside of a child shell wrapper, one level deep.
        if let wrapperRegex = childShellWrapperRegex {
            let nsString = normalized as NSString
            let range = NSRange(location: 0, length: nsString.length)
            for match in wrapperRegex.matches(in: normalized, range: range) {
                for groupIdx in 1 ..< match.numberOfRanges {
                    let r = match.range(at: groupIdx)
                    guard r.location != NSNotFound else { continue }
                    let inner = nsString.substring(with: r)
                    if let innerReason = matchTopLevelDangerPattern(inner) {
                        return "(via child shell): \(innerReason)"
                    }
                }
            }
        }
        return nil
    }

    private static func matchTopLevelDangerPattern(_ command: String) -> String? {
        let range = NSRange(command.startIndex ..< command.endIndex, in: command)
        for (regex, reason) in alwaysDangerousPatterns {
            if regex.firstMatch(in: command, range: range) != nil {
                return reason
            }
        }
        return nil
    }

    private static func runRunCommand(arguments: [String: Any]) async -> String {
        guard let command = (arguments["command"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty
        else {
            return "Error: missing required argument 'command'"
        }
        guard let cwd = arguments["cwd"] as? String, !cwd.isEmpty else {
            return "Error: missing required argument 'cwd'"
        }
        let scopedTargetIDs = parseTargetIDs(arguments["_target_ids"])
        // **Symlink resolution (Medium-8 finding)**: a symlink placed inside the
        // scope but pointing outside (e.g. `target/scope-symlink → /etc`) would
        // cause UX spoofing where it passes as "inside scope" but the real
        // target is outside. Normalize to the real path with
        // `resolvingSymlinksInPath()` before the scope check. The approval panel
        // also displays the real path.
        let cwdURL = resolveURL(cwd).resolvingSymlinksInPath()
        if let scopeError = await ensurePathInScope(cwdURL, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }

        // The timeout is left to the model's judgment (same style as Claude
        // Code). Only the value's validity is clamped in code to guard against
        // runaway values or 0 / negatives that would immediately SIGKILL.
        // **NaN / Infinity guard (Medium-9 finding)**: `Int(Double.nan)` /
        // `Int(Double.infinity)` trap (crash the program) in Swift. JSON
        // generated by the LLM basically never contains NaN, but `as? Double`
        // could still crash on a huge value like `1.0e308`. Accept only
        // representable values via `Int(exactly:)`, falling back to the default
        // otherwise.
        let requestedTimeout: Int = {
            if let intVal = arguments["timeout_seconds"] as? Int { return intVal }
            if let doubleVal = arguments["timeout_seconds"] as? Double,
               doubleVal.isFinite,
               let asInt = Int(exactly: doubleVal.rounded()) {
                return asInt
            }
            return runCommandDefaultTimeoutSec
        }()
        let timeoutSec = max(runCommandMinTimeoutSec, min(runCommandMaxTimeoutSec, requestedTimeout))

        guard let ctx = approvalContext(arguments: arguments) else {
            return "Error: missing approval context (_session_id / _turn_id). This tool must be invoked through ChatService."
        }

        // **3-stage approval decision (auto-mode aware)**:
        // 1. **Code-side deny-list (strongest)**: `sudo` / `rm -rf /` / fork
        //    bomb always show the approval UI regardless of LLM judgment / mode
        // 2. **mode**: at `.command` or below, always approve (i.e. ignore LLM
        //    judgment and treat as `requires_approval: true`). Only `.autoCommand`
        //    follows LLM judgment
        // 3. **LLM judgment**: if the LLM specifies `requires_approval: true`,
        //    show the approval UI
        let denyListReason = alwaysDangerousReason(forCommand: command)
        let mode = sessionMode(from: arguments)
        let llmRequestedApproval = (arguments["requires_approval"] as? Bool) ?? false
        let needsApproval: Bool
        let approvalReasonNote: String?
        if let reason = denyListReason {
            needsApproval = true
            approvalReasonNote = "Forced by code-level deny-list: \(reason)"
        } else if mode == .autoCommand {
            needsApproval = llmRequestedApproval
            approvalReasonNote = llmRequestedApproval
                ? "LLM marked this command as potentially dangerous (requires_approval=true)."
                : nil
        } else {
            needsApproval = true
            approvalReasonNote = nil // .command mode default behavior
        }

        // Approval panel: concisely present three things — "command + cwd +
        // timeout". So that a command containing newlines / control characters
        // doesn't break the UI, or get overwritten by `\r` and hide the diff
        // from the actual command, the display strings substitute visualized
        // control characters.
        // `resolvedCommand` (the main display at the top of the panel) is
        // compressed to a single line; `detail` (the collapsed detail) allows
        // multiple lines but visualizes control characters the same way.
        if needsApproval {
            let displayCommandSingleLine = sanitizeForApprovalDisplay(
                command,
                singleLine: true,
                maxChars: runCommandApprovalSingleLineMax
            )
            let displayCommandMultiLine = sanitizeForApprovalDisplay(
                command,
                singleLine: false,
                maxChars: runCommandApprovalDetailMax
            )
            var detail = "Command:\n\(displayCommandMultiLine)\n\n"
                + "Working directory: \(cwdURL.path)\nTimeout: \(timeoutSec)s"
            if let note = approvalReasonNote {
                detail += "\n\nApproval reason: \(note)"
            }
            let approval = await WriteApprovalService.shared.requestApproval(
                sessionID: ctx.sessionID,
                turnID: ctx.turnID,
                toolName: "run_command",
                title: "run command",
                summary: "Run shell command in \(cwdURL.path)",
                detail: detail,
                resolvedCommand: displayCommandSingleLine
            )
            if !approval.isApproved {
                return WriteApprovalService.formatDeniedToolResult(
                    toolName: "run_command",
                    action: "this command execution",
                    userMessage: approval.denialMessage
                )
            }
        }

        let shellResult: ShellHelper.ShellResult
        do {
            shellResult = try await ShellHelper.runShell(
                command: command,
                workingDirectory: cwdURL,
                timeoutSeconds: timeoutSec
            )
        } catch let ShellHelperError.launchFailed(code) {
            // Setup failure before launch (pipe / spawnattr / posix_spawn /
            // fcntl). ENOENT is common from a `command` typo / missing PATH, so
            // include both strerror and the code number to help diagnose, plus a
            // hint on "what the LLM should do next" (check PATH / cwd). Wait
            // failures use a separate catch with distinct wording to preserve the
            // "launch error / wait error" distinction.
            let errnoMsg = String(cString: strerror(code))
            return "Error: failed to launch command (errno \(code): \(errnoMsg)). "
                + "Check that the command name is correct and on PATH, "
                + "and that cwd '\(cwdURL.path)' exists."
        } catch let ShellHelperError.waitFailed(code) {
            // Child launched but waitpid failed. ECHILD (i.e. reaped via another
            // path / SIGCHLD ignored by signal settings, etc.) is the typical
            // case. The actual harm is small (the child likely ran), but tell the
            // LLM with distinct wording.
            let errnoMsg = String(cString: strerror(code))
            return "Error: command was launched but reaping failed (errno \(code): "
                + "\(errnoMsg)). The command may or may not have completed; "
                + "check side effects manually before retrying."
        } catch {
            return "Error: failed to launch command: \(error.localizedDescription)"
        }

        // Stash the full log to a file and build a small labeled result. If
        // writing fails, degrade by falling back to the legacy head+tail blob
        // (don't throw; preserve current behavior).
        let cfg = await commandLogConfig()
        let logID = writeFullLog(
            shellResult.output,
            logsDir: cfg.logsDir,
            retentionDays: cfg.retentionDays
        )
        guard let logID else {
            return legacyRunCommandResult(
                output: shellResult.output,
                exitCode: shellResult.exitCode,
                timedOut: shellResult.timedOut,
                timeoutSec: timeoutSec
            )
        }
        return buildLabeledResult(
            fullOutput: shellResult.output,
            exitCode: shellResult.exitCode,
            timedOut: shellResult.timedOut,
            timeoutSec: timeoutSec,
            logID: logID,
            tailLines: cfg.tailLines,
            errorLineCap: cfg.errorLineCap
        )
    }

    /// Fetches run_command's output-tuning knobs + log stash directory in one
    /// shot on the MainActor. `AppSettings` is a value type (Sendable), so it
    /// can be returned safely across the actor boundary.
    @MainActor
    private static func commandLogConfig()
        -> (logsDir: URL, tailLines: Int, errorLineCap: Int, retentionDays: Int) {
        // Re-read just the run_command caps from disk so that changing
        // thresholds with `yq` during a bench takes effect without an app
        // restart (same style as bench_slug).
        AppSettingsService.shared.reloadRunCommandCapsFromDisk()
        let s = AppSettingsService.shared.settings
        return (
            PathResolver.commandLogsDirectoryURL(for: s),
            s.runCommandTailLines,
            s.runCommandErrorLineCap,
            s.runCommandLogRetentionDays
        )
    }

    /// Resolves the log file URL from `log_id` on the MainActor, for `read_command_log`.
    @MainActor
    private static func commandLogURL(forLogID logID: String) -> URL {
        PathResolver.commandLogURL(for: AppSettingsService.shared.settings, logID: logID)
    }

    /// Writes the full log to `logs/commands/cmd-<UUID>.log` and returns the
    /// `log_id` (UUID). Cleans up old logs best-effort before writing. Returns
    /// nil if directory creation / writing fails, and the caller falls back to
    /// the legacy behavior.
    private static func writeFullLog(_ output: String, logsDir: URL, retentionDays: Int) -> String? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        pruneOldCommandLogs(in: logsDir, retentionDays: retentionDays)
        let logID = UUID().uuidString
        let url = logsDir.appendingPathComponent("cmd-\(logID).log")
        do {
            try Data(output.utf8).write(to: url, options: .atomic)
            return logID
        } catch {
            return nil
        }
    }

    /// Cleans up old command logs by day count / file count. All best-effort,
    /// swallowing failures. Files within the last `runCommandLogMinPruneAgeSec`
    /// seconds are never deleted, to avoid concurrent-write races. When
    /// `retentionDays == 0`, day-based pruning is disabled.
    private static func pruneOldCommandLogs(in dir: URL, retentionDays: Int) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let logFiles = entries.filter {
            $0.lastPathComponent.hasPrefix("cmd-") && $0.pathExtension == "log"
        }
        let now = Date()
        let withDates: [(url: URL, mtime: Date)] = logFiles.compactMap { url in
            guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                  let m = vals.contentModificationDate else { return nil }
            return (url, m)
        }
        let retentionInterval = TimeInterval(retentionDays) * 86400
        for item in withDates {
            let age = now.timeIntervalSince(item.mtime)
            guard age > runCommandLogMinPruneAgeSec else { continue }
            if retentionDays > 0, age > retentionInterval {
                try? fm.removeItem(at: item.url)
            }
        }
        // Count cap: keep newest-first and delete the sufficiently-old ones among the excess.
        let sorted = withDates.sorted { $0.mtime > $1.mtime }
        if sorted.count > runCommandLogCountCap {
            for item in sorted[runCommandLogCountCap...]
                where now.timeIntervalSince(item.mtime) > runCommandLogMinPruneAgeSec {
                try? fm.removeItem(at: item.url)
            }
        }
    }

    /// Fallback when log writing fails. Returns the legacy head+tail blob format as-is.
    private static func legacyRunCommandResult(
        output: String,
        exitCode: Int32,
        timedOut: Bool,
        timeoutSec: Int
    ) -> String {
        let truncated = headTailTruncate(output)
        let body = truncated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "(no output)"
            : truncated
        if timedOut {
            return "Error: command timed out after \(timeoutSec)s and was terminated "
                + "(SIGTERM → SIGKILL). Increase `timeout_seconds` if the command "
                + "genuinely needs longer.\n\(body)"
        }
        if exitCode != 0 {
            return "Error: command exited with code \(exitCode)\n\(body)"
        }
        return body
    }

    /// Builds a deterministic labeled result. Returns exit_code / status /
    /// error_lines / tail / log_id with fixed-order labels so a local LLM can
    /// navigate by label. The whole thing fits within the
    /// `runCommandLabeledMaxChars` (6KB) budget.
    private static func buildLabeledResult(
        fullOutput: String,
        exitCode: Int32,
        timedOut: Bool,
        timeoutSec: Int,
        logID: String,
        tailLines: Int,
        errorLineCap: Int
    ) -> String {
        let totalBytes = fullOutput.utf8.count
        let status = timedOut ? "TIMEOUT" : (exitCode == 0 ? "OK" : "FAILED")
        let trimmedWhole = fullOutput.trimmingCharacters(in: .whitespacesAndNewlines)

        // Tiny output: skip the label scaffolding and return nearly raw. The
        // full text is visible, so no drill-in marker is needed either.
        if totalBytes <= runCommandTinyOutputBytes {
            var header = "exit_code: \(exitCode)"
            if timedOut { header += " (TIMEOUT after \(timeoutSec)s)" }
            if trimmedWhole.isEmpty {
                return header + "\n(no output)"
            }
            return header + "\n" + fullOutput
        }

        let lines = fullOutput.split(separator: "\n", omittingEmptySubsequences: false)
        let totalLines = lines.count

        // tail section (last N lines cut by byte budget).
        let tailCount = min(max(tailLines, 0), totalLines)
        let tailSlice = tailCount > 0 ? lines.suffix(tailCount) : []
        let tailJoined = tailSlice.joined(separator: "\n")
        let tailText = sliceUTF8Suffix(tailJoined, byteLimit: runCommandTailMaxBytes)
        let tailByteTruncated = tailText.utf8.count < tailJoined.utf8.count
        let coversAll = (tailCount == totalLines) && !tailByteTruncated

        // error_lines prefilter.
        let errors = collectErrorLines(
            lines,
            cap: errorLineCap,
            byteBudget: runCommandErrorLinesMaxBytes
        )

        var sections: [String] = []
        var header = """
        exit_code: \(exitCode)
        status: \(status)
        total_lines: \(totalLines)
        total_bytes: \(totalBytes)
        truncated: \(!coversAll)
        log_id: \(logID)
        """
        if timedOut {
            header += "\n(command was terminated after \(timeoutSec)s — SIGTERM → SIGKILL; "
                + "raise timeout_seconds if it genuinely needs longer)"
        }
        sections.append(header)

        if !errors.displayed.isEmpty {
            var block = "error_lines (\(errors.totalMatched) matched, "
                + "showing \(errors.displayed.count)):\n"
            block += errors.displayed
                .map { "  L\($0.0): \(capLine($0.1))" }
                .joined(separator: "\n")
            let hidden = errors.totalMatched - errors.displayed.count
            if hidden > 0 {
                block += "\n  ... \(hidden) more matched lines in the full log"
            }
            sections.append(block)
        }

        let tailLabel = coversAll ? "output:" : "tail (last \(tailCount) lines):"
        let tailBlock = tailLabel + "\n" + indentLines(tailText)
        sections.append(tailBlock)

        if !coversAll {
            sections.append(
                "--- full output saved to log_id \(logID) (\(totalLines) lines). "
                    + "If error_lines and tail are not enough, call "
                    + "read_command_log(log_id, filter:\"...\") or "
                    + "read_command_log(log_id, offset, limit) to read more. ---"
            )
        }

        return sections.joined(separator: "\n\n")
    }

    /// Extracts error/warning lines from the output in three tiers (compiler
    /// marker → hard-error → warning). Stops displaying once either the count
    /// cap or the byte budget is reached, but keeps counting total matches.
    private static func collectErrorLines(
        _ lines: [Substring],
        cap: Int,
        byteBudget: Int
    ) -> (displayed: [(Int, String)], totalMatched: Int) {
        guard cap > 0 else { return ([], 0) }
        var marker: [(Int, String)] = []
        var hard: [(Int, String)] = []
        var warn: [(Int, String)] = []
        for (idx, line) in lines.enumerated() {
            let s = String(line)
            let range = NSRange(s.startIndex ..< s.endIndex, in: s)
            if runCommandCompilerErrorMarkerRegex.firstMatch(in: s, range: range) != nil {
                marker.append((idx + 1, s))
            } else if runCommandHardErrorRegex.firstMatch(in: s, range: range) != nil {
                hard.append((idx + 1, s))
            } else if runCommandWarningRegex.firstMatch(in: s, range: range) != nil {
                warn.append((idx + 1, s))
            }
        }
        let totalMatched = marker.count + hard.count + warn.count
        var displayed: [(Int, String)] = []
        var usedBytes = 0
        for item in marker + hard + warn {
            if displayed.count >= cap { break }
            let rendered = "  L\(item.0): \(capLine(item.1))\n"
            let bytes = rendered.utf8.count
            if usedBytes + bytes > byteBudget, !displayed.isEmpty { break }
            displayed.append(item)
            usedBytes += bytes
        }
        return (displayed, totalMatched)
    }

    /// Trims trailing whitespace and caps the character count of one line for display.
    private static func capLine(_ line: String) -> String {
        let trimmed = line.replacingOccurrences(
            of: "[ \\t\\r]+$",
            with: "",
            options: .regularExpression
        )
        if trimmed.count <= runCommandDisplayLineMaxChars { return trimmed }
        let head = String(trimmed.prefix(runCommandDisplayLineMaxChars))
        let extra = trimmed.count - runCommandDisplayLineMaxChars
        return head + "…[+\(extra) chars]"
    }

    /// Indents each line of multi-line text by 2 spaces (for tail / output display).
    private static func indentLines(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "  " + $0 }
            .joined(separator: "\n")
    }

    private static func intArgument(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double, d.isFinite, let i = Int(exactly: d.rounded()) { return i }
        return nil
    }

    /// `read_command_log`: partially reads run_command's full log by log_id.
    /// Narrows by a substring `filter` or an `offset`/`limit` line window, and
    /// byte-caps at the `readCommandLogMaxChars` (8KB) budget.
    private static func runReadCommandLog(arguments: [String: Any]) async -> String {
        guard let logID = (arguments["log_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !logID.isEmpty
        else {
            return "Error: missing required argument 'log_id'"
        }
        // Strictly validate UUID form — reject non-UUIDs to structurally seal off path traversal.
        guard UUID(uuidString: logID) != nil else {
            return "Error: invalid log_id '\(logID)' (must be a UUID from a prior run_command result)."
        }
        let url = await commandLogURL(forLogID: logID)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return "Error: log \(logID) not found (may have been pruned; re-run the command to regenerate)."
        }
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return "Error: failed to read log \(logID)."
        }
        let allLines = content.split(separator: "\n", omittingEmptySubsequences: false)
        let totalLines = allLines.count

        let filter = (arguments["filter"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = intArgument(arguments["offset"])
        let limit = intArgument(arguments["limit"])

        var headerLines = ["log_id: \(logID)", "total_lines: \(totalLines)"]
        var selected: [(Int, Substring)] = []

        if let filter, !filter.isEmpty {
            let needle = filter.lowercased()
            let matches: [(Int, Substring)] = allLines.enumerated()
                .filter { $0.element.lowercased().contains(needle) }
                .map { ($0.offset + 1, $0.element) }
            let start = max((offset ?? 1) - 1, 0)
            let count = limit ?? matches.count
            let end = min(start + max(count, 0), matches.count)
            selected = start < end ? Array(matches[start ..< end]) : []
            headerLines.append("filter: \"\(filter)\" — \(matches.count) matching lines")
            if matches.isEmpty {
                headerLines.append("(no lines matched)")
            } else {
                headerLines.append("showing matches \(start + 1)-\(end) of \(matches.count)")
            }
        } else {
            let start = max((offset ?? 1) - 1, 0)
            let count = limit ?? totalLines
            let end = min(start + max(count, 0), totalLines)
            selected = start < end ? (start ..< end).map { ($0 + 1, allLines[$0]) } : []
            if selected.isEmpty {
                headerLines.append("(offset is past end of log)")
            } else {
                headerLines.append("showing lines \(start + 1)-\(end)")
            }
        }

        // Build the displayed lines within the byte budget.
        var body = ""
        var usedBytes = 0
        var bodyTruncated = false
        for (lineNo, text) in selected {
            let rendered = "L\(lineNo): \(capLine(String(text)))\n"
            let bytes = rendered.utf8.count
            if usedBytes + bytes > readCommandLogMaxChars, !body.isEmpty {
                bodyTruncated = true
                break
            }
            body += rendered
            usedBytes += bytes
        }
        if bodyTruncated {
            body += "... (output budget reached; narrow `filter` or use `offset`/`limit` to page) ..."
        }

        let header = headerLines.joined(separator: "\n")
        return body.isEmpty ? header : header + "\n\n" + body
    }

    /// String sanitization exclusively for approval-panel display. Visualizes
    /// newlines / tabs / other control characters, and when `singleLine`, also
    /// replaces newlines with `\n` to fold onto one line. Truncates the tail at
    /// the max character count `maxChars`.
    /// Purposes:
    /// - Prevent missing, in the approval panel, a payload that uses `\r` to
    ///   return to the start of the line and overwrite what follows (e.g.
    ///   `rm -rf /\r echo ok`)
    /// - Curb the panel UI stretching too tall vertically from a heredoc / many
    ///   newlines
    /// - Prevent control sequences like BEL / ESC from misbehaving the
    ///   terminal-like UI
    /// - **Defense against Trojan Source attacks (CVE-2021-42574)** (Medium-7
    ///   finding): invisible characters in Unicode category `Cf` (Format), such
    ///   as U+202E RIGHT-TO-LEFT OVERRIDE / U+2066 LRI, shift the interpretation
    ///   between the text a human sees in the approval panel and the text
    ///   actually passed to the shell. Zero-width characters (U+200B-200D,
    ///   U+FEFF) are likewise an invisible injection route. Escape these to
    ///   `\u{NNNN}` form so the approver can notice that "unintended characters
    ///   are mixed in".
    /// Note: the string output here is **not executed**. It's purely for human
    /// display. Execution passes the original `command` argument verbatim to
    /// `zsh -lc`.
    private static func sanitizeForApprovalDisplay(
        _ raw: String,
        singleLine: Bool,
        maxChars: Int
    ) -> String {
        var result = ""
        result.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            switch v {
            case 0x0A: // LF
                result.append(singleLine ? "\\n " : "\n")
            case 0x0D: // CR
                result.append("\\r")
            case 0x09: // TAB
                result.append(singleLine ? "\\t" : "\t")
            case 0x00 ..< 0x20: // Other C0 control characters (BEL, ESC, etc.)
                result.append(String(format: "\\x%02X", v))
            case 0x7F ... 0x9F: // DEL + C1 control characters
                result.append(String(format: "\\x%02X", v))
            default:
                if scalar.properties.generalCategory == .format {
                    // Cf category: invisible characters at the core of Trojan
                    // Source, such as BiDi controls (U+202A-202E, U+2066-2069)
                    // and zero-width (U+200B-200F, U+FEFF). Make them visible
                    // with \u{NNNN}.
                    result.append(String(format: "\\u{%04X}", v))
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        if result.count > maxChars {
            // Truncate with the marker counted in the budget. Keep the head side
            // and append "(N chars truncated)" at the tail.
            let suffix = " … (\(result.count - maxChars + 30) chars truncated for display)"
            let headLen = max(0, maxChars - suffix.count)
            return String(result.prefix(headLen)) + suffix
        }
        return result
    }

    /// Truncates `run_command` output to 16KB **bytes** in head + tail form. The
    /// cap is aligned with `BuiltinToolProvider.maxResultChars` so as not to
    /// strain the prompt-cache budget, but since build logs care most about the
    /// trailing error lines, it uses a head N + ellipsis + tail M combination
    /// rather than simple forward truncation (same style as Claude Code's Bash
    /// tool).
    ///
    /// **Computed in terms of UTF-8 bytes** (Medium-10 finding): the old
    /// implementation budgeted by `String.count` (= grapheme cluster count), but
    /// `CLAUDE.md`'s "TTFT 50s when tool result accumulation exceeds 80KB" is in
    /// terms of UTF-8 bytes on the LLM prompt. With Japanese build errors
    /// (1 char ≒ 3 bytes) or emoji (1 char = 4 bytes), the real byte length far
    /// exceeds the cap, re-firing the outer
    /// `BuiltinToolProvider.truncateResult` (16KB cap) and cutting the tail.
    ///
    /// Important: count the ellipsis marker's bytes in the budget too, to
    /// strictly enforce `head + marker + tail <= runCommandMaxResultChars`.
    private static func headTailTruncate(_ text: String) -> String {
        let textBytes = text.utf8.count
        if textBytes <= runCommandMaxResultChars { return text }
        let dropped = textBytes - runCommandHeadChars - runCommandTailChars
        // The marker is ASCII-only so char count == byte count. Include the
        // variation in marker length from the digit count of `dropped` in the budget too.
        let marker = "\n\n... (\(dropped) bytes truncated; head "
            + "\(runCommandHeadChars) + tail \(runCommandTailChars) "
            + "bytes preserved) ...\n\n"
        let markerBytes = marker.utf8.count
        let totalBudget = runCommandMaxResultChars - markerBytes
        var headBytes = runCommandHeadChars
        var tailBytes = runCommandTailChars
        if headBytes + tailBytes > totalBudget {
            // Shrink while preserving the ratio. Bias a 1-byte rounding to the tail to prioritize tail retention.
            let ratio = Double(headBytes) / Double(headBytes + tailBytes)
            headBytes = max(0, Int(Double(totalBudget) * ratio))
            tailBytes = max(0, totalBudget - headBytes)
        }
        let head = sliceUTF8Prefix(text, byteLimit: headBytes)
        let tail = sliceUTF8Suffix(text, byteLimit: tailBytes)
        return head + marker + tail
    }

    /// Slices up to `byteLimit` bytes from the start, by UTF-8 byte count. If
    /// the cut lands mid-codepoint, backs up to the preceding char boundary to
    /// keep valid UTF-8.
    private static func sliceUTF8Prefix(_ text: String, byteLimit: Int) -> String {
        let utf8 = text.utf8
        if utf8.count <= byteLimit { return text }
        // Find the UTF-8 boundary via index(_:offsetBy:). Start exactly at
        // byteLimit and back up as needed to find a valid String.Index.
        var bytesUsed = byteLimit
        while bytesUsed > 0 {
            let start = utf8.startIndex
            if let endIdx = utf8.index(start, offsetBy: bytesUsed, limitedBy: utf8.endIndex),
               let stringEnd = endIdx.samePosition(in: text) {
                return String(text[..<stringEnd])
            }
            bytesUsed -= 1
        }
        return ""
    }

    /// Slices up to `byteLimit` bytes from the end, by UTF-8 byte count. If the
    /// cut lands mid-codepoint, advances to the next char boundary to keep valid
    /// UTF-8 (i.e. rounds up in the opposite direction from prefix).
    private static func sliceUTF8Suffix(_ text: String, byteLimit: Int) -> String {
        let utf8 = text.utf8
        if utf8.count <= byteLimit { return text }
        var bytesUsed = byteLimit
        while bytesUsed > 0 {
            let end = utf8.endIndex
            if let startIdx = utf8.index(end, offsetBy: -bytesUsed, limitedBy: utf8.startIndex),
               let stringStart = startIdx.samePosition(in: text) {
                return String(text[stringStart...])
            }
            bytesUsed -= 1
        }
        return ""
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
