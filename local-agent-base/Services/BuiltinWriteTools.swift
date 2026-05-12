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
                        "description": "Absolute path of the file to write.",
                    ],
                    "content": [
                        "type": "string",
                        "description": "Full new contents of the file.",
                    ],
                ],
                "required": ["file_path", "content"],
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
                        "description": "Absolute path of the file to edit.",
                    ],
                    "old_string": [
                        "type": "string",
                        "description": "Exact text to find.",
                    ],
                    "new_string": [
                        "type": "string",
                        "description": "Replacement text.",
                    ],
                    "replace_all": [
                        "type": "boolean",
                        "default": false,
                        "description": "Replace every occurrence instead of requiring exactly one match.",
                    ],
                ],
                "required": ["file_path", "old_string", "new_string"],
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
                        "description": "Absolute path to the git repo to commit in.",
                    ],
                    "message": [
                        "type": "string",
                        "description": "Commit message.",
                    ],
                    "paths": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Optional file paths (relative to cwd) to stage before committing.",
                    ],
                ],
                "required": ["cwd", "message"],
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
                        "description": "Absolute path to the git repo.",
                    ],
                    "branch_name": [
                        "type": "string",
                        "description": "Name of the new branch.",
                    ],
                    "base": [
                        "type": "string",
                        "description": "Optional base ref (branch / commit) to fork from. Defaults to HEAD.",
                    ],
                ],
                "required": ["cwd", "branch_name"],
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
                        "description": "Absolute path to the git repo.",
                    ],
                    "remote": [
                        "type": "string",
                        "description": "Remote name. Defaults to 'origin'.",
                    ],
                    "branch": [
                        "type": "string",
                        "description": "Branch to push. Defaults to the current branch.",
                    ],
                    "set_upstream": [
                        "type": "boolean",
                        "default": true,
                        "description": "Add --set-upstream so future `git push` calls work without args.",
                    ],
                    "force": [
                        "type": "boolean",
                        "default": false,
                        "description": "Use --force-with-lease (still rejects updates the local copy hasn't seen).",
                    ],
                ],
                "required": ["cwd"],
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
                        "description": "Absolute path to the git repo.",
                    ],
                    "title": [
                        "type": "string",
                        "description": "PR title.",
                    ],
                    "body": [
                        "type": "string",
                        "description": "PR body / description (markdown).",
                    ],
                    "base": [
                        "type": "string",
                        "description": "Optional base branch. Defaults to the repo's default branch.",
                    ],
                    "head": [
                        "type": "string",
                        "description": "Optional head branch. Defaults to the current branch.",
                    ],
                    "draft": [
                        "type": "boolean",
                        "default": false,
                        "description": "Open as a draft PR.",
                    ],
                ],
                "required": ["cwd", "title", "body"],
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

            COST WARNING: output is captured as a single buffer and truncated \
            to ~16KB (head + tail) so build logs surface both early setup \
            messages and the final error tail. Avoid commands that stream MB \
            of progress (e.g. `find /` without filters) — they cost tool- \
            result budget without giving useful information. \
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
                        "description": "Shell command to run (interpreted by `zsh -lc`). Pipes, redirects, and shell substitutions are supported. Keep it minimal so the user can review it in one glance — heredocs and multi-line scripts are technically allowed but make approval harder.",
                    ],
                    "cwd": [
                        "type": "string",
                        "description": "Absolute path of the working directory at launch. MUST be inside one of the session's selected exploration targets — calls with cwd outside scope are rejected before launch, as a sanity nudge so the approval panel shows a familiar repo path. Note this is just where the process starts: the command itself is NOT confined to that path — it can `cd`, read /etc, write to ~/Documents, etc.",
                    ],
                    "timeout_seconds": [
                        "type": "integer",
                        "default": 300,
                        "description": "Wall-clock timeout in seconds (clamped to 30..1800). Pick based on command nature; see tool description for hints.",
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
                        """,
                    ],
                ],
                "required": ["command", "cwd"],
            ]
        ),
    ]

    private static let toolNames: Set<String> = Set(tools.map(\.name))

    static func handles(_ name: String) -> Bool {
        toolNames.contains(name)
    }

    static func callTool(name: String, arguments: [String: Any]) async -> String {
        // 第二防衛線: `executeToolCalls` の advertised allowlist が第一防衛線
        // でモード境界を守るが、将来別経路から callTool が直接叩かれた場合
        // にも write が `.explore` で実行されないよう、ツール入口でも
        // `_session_mode` を再チェックする。`.command` 限定のツールも併せて
        // 弾く。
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
        default:
            return "Error: unknown write tool '\(name)'"
        }
    }

    /// `_session_mode` がこのツールの最低必要モードを満たしてるかチェック。
    /// 第二防衛線として `BuiltinToolProvider.minimumSessionMode(for:)` を
    /// 単一ソースとして参照し、不足モード + メタデータ欠落の双方を
    /// fail-closed で拒否する。
    ///
    /// `BuiltinWriteTools` が扱うツールは全 write 系で `.edit` 以上が必要なので、
    /// `_session_mode` 不在 = ChatService 経由でない不正経路とみなして拒否するの
    /// が安全側 (= unit test や将来の直接呼びで `_session_mode` を渡し忘れたら
    /// すぐ気づける)。
    private static func enforceSessionMode(toolName: String, arguments: [String: Any]) -> String? {
        guard let minimum = BuiltinToolProvider.minimumSessionMode(for: toolName) else {
            // builtin として認識されないツール — 呼び出し経路のバグなので拒否する。
            return "Error: tool '\(toolName)' is not a recognized builtin tool."
        }
        // この関数は BuiltinWriteTools 入口専用なので、最低 `.edit` 以上のはず。
        // 万一 `.explore` 用ツールがここに来たら呼び出し側のバグなので素通しさせず
        // に上位で reject される想定 (BuiltinToolProvider.callTool 経路で済む)。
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

    /// 引数経由で渡された `_session_mode` を `SessionMode` に復元する。値が
    /// 不明 / 不正なら保守的に `.command` を返す (= 承認 UI 必須)。auto モードで
    /// 承認 skip するかの判断に使う。
    private static func sessionMode(from arguments: [String: Any]) -> SessionMode {
        if let raw = arguments["_session_mode"] as? String,
           let mode = SessionMode(rawValue: raw)
        {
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
        // **`.autoCommand` でも承認継続**: `git commit` は `pre-commit` /
        // `commit-msg` / `prepare-commit-msg` hook を実行するので、実態は
        // 「revert 容易なローカル操作」ではなく **任意コード実行の入口**。
        // auto モードでも承認 skip は危険なので、deny-list 経路を経由しない
        // こちらは常に承認 UI を出す。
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

        // **`.autoCommand` でも承認継続**: `git checkout -b` は `post-checkout`
        // hook を実行するので、`git_commit` と同様に任意コード実行の経路。
        // auto モードでも承認 skip は危険なので常に承認 UI を出す。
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
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        {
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
            "(pre-push hook may execute)",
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
            bodyPreview,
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
            newURL.path,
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

    /// 任意 shell コマンドを `zsh -lc` で実行する。`.command` mode 限定で、
    /// 毎回 `WriteApprovalService` の承認パネルを通る。出力は head/tail 形式で
    /// `runCommandMaxResultChars` (16KB) に切り詰める — ビルドログは末尾の
    /// エラー行が重要なので、頭 4KB + 末尾 12KB の組み合わせを採る。
    private static let runCommandDefaultTimeoutSec = 300
    private static let runCommandMinTimeoutSec = 30
    private static let runCommandMaxTimeoutSec = 1800
    private static let runCommandMaxResultChars = 16 * 1024
    private static let runCommandHeadChars = 4 * 1024
    private static let runCommandTailChars = 12 * 1024
    /// 承認パネル上部の resolvedCommand は 1 行に圧縮して表示する都合上、
    /// 巨大な command が来ると panel が縦に伸びすぎる。LLM が誤って 10KB の
    /// payload を投げても「最初の 400 字 + 中略」だけ見える形にする。
    /// 詳細表示 (`detail`) は ScrollView で受けるので 4KB まで許す。
    private static let runCommandApprovalSingleLineMax = 400
    private static let runCommandApprovalDetailMax = 4 * 1024

    // `.autoCommand` モードでも **必ず承認 UI を出す** コマンドのパターン集合。
    // LLM 判断 (`requires_approval`) を上書きする最終防衛線で、ユーザーが
    // 「危険判定をミスっても catastrophic な事故にならない」ことを保証する。
    //
    // 検出カテゴリ:
    // 1. **権限昇格** (`sudo` を command position で)
    // 2. **リモートコード実行** (`curl|sh`, `bash <(curl)`, `wget|sh` 等)
    // 3. **catastrophic recursive delete** (`rm -[rRfF...]` で root/home/wildcard)
    // 4. **raw disk / filesystem 破壊** (`dd`, `mkfs*`, `diskutil eraseDisk`)
    // 5. **system path への破壊的権限変更** (`chmod -R` / `chown -R` on / /System /usr /etc)
    // 6. **fork bomb**
    // 7. **inline interpreter 実行** (`python -c`, `perl -e`, `ruby -e`,
    //    `node -e`, `osascript -e` 等) — 任意コードを文字列で渡すので、
    //    内側の sudo / rm -rf 等の検出が効かない。auto モードでは一律承認
    //    必須にする。
    // 8. **`env -S` / `env --split-string` argv 注入** — macOS
    //    `/usr/bin/env` の `-S "str"` は str を shell-like に分割して
    //    **追加の argv** として注入する機能 (実機検証で
    //    `env -S '-i sudo ls'` が動作することを確認済み)。env プレフィックス
    //    の allowlist で吸収させると `sudo` / inline interpreter の検出を
    //    完全に bypass できるので、`-S` / `--split-string` を見た時点で
    //    blanket deny する。`-S` 自身に値を持つ benign な使い方
    //    (`env -S 'PRINTF=hello' printf ...` 等) もまとめて承認に倒す。
    //
    // 残余リスク (deny-list の意図的な範囲外):
    // - `git config --global` 等の永続的な環境改変は LLM 判断に委ねる
    //   (即時 catastrophic ではないため)。
    // - `python script.py` のようなスクリプトファイル経由の実行は中身が
    //   見えないため検出不可。
    //
    // 範囲拡大は実害ベースで慎重に: 「あと 1 つ追加するか」迷ったらまずは
    // LLM 判断 (`requires_approval`) に委ねるのが筋。

    /// `env` プレフィックスが受理する 1 token の表現 (regex の片方向断片)。
    /// top-level sudo / inline interpreter / child shell wrapper の 3 箇所
    /// から共有して、片方だけ修正漏れする事故を防ぐ。
    /// 受理する形:
    /// - assignment: `NAME=val`、`"NAME=val"`、`'NAME=val'`
    /// - value-taking short opt (allowlist): `-u NAME`、`-C dir`、`-P utilpath`。
    ///   **attached 形式 (`-C/tmp`, `-P/bin`) と、束の末尾に value-taking opt
    ///   が混ざる形 (`-uvC /tmp` の末尾 `C`) も許容**。
    ///   `-P` は macOS `/usr/bin/env` 固有の utilpath option (PATH の
    ///   override) なので忘れずに含める。
    /// - value-taking long opt: `--unset NAME` / `--unset=NAME` 等
    /// - 一般 long opt: `--name` / `--name=value`
    /// - 短 opt 束: `-i`, `-0`, `-iv` 等 (value-less のみ。`S` を **含まない**)
    /// - terminator: `--`
    ///
    /// **`-S` / `--split-string` は意図的に除外**: macOS `/usr/bin/env` の
    /// `-S "str"` は str を shell-like に分割して **追加の argv** として注入
    /// する機能 (`env -S '-i sudo ls'` で sudo を起動できる)。これを env
    /// プレフィックスに含めると bypass 経路ができてしまうので、`envPrefixToken`
    /// の allowlist には入れず、`alwaysDangerousPatterns` 側で `env -S` /
    /// `env --split-string` を見たら直ちに deny に倒す形にしている。
    /// 結果: 短 opt 束 `-[A-Za-z0-9-]+` に `S` が含まれても、後段の `-S` deny
    /// rule が同じ command 文字列の別の部分から発火するので bypass にならない。
    ///
    /// `env A=1 echo sudo` のように本体が assignment / option ではない token
    /// で始まる場合、env block はその直前で停止し、`\s+sudo` を要求する後段
    /// regex で false negative になる (= 安全側)。
    /// 注意: alternation 順序が重要。value-taking short opt (`-uvC /tmp` 等)
    /// を先に試行しないと、一般 short opt 束 (`-[A-RT-Za-rt-z0-9-]+`) が `-uvC`
    /// 全体を greedy に消費して value (`/tmp`) を消費できなくなる。regex
    /// engine の backtracking で `-uv` だけ短 opt prefix として残し、
    /// `C` で value-taking option として match する形に倒す。
    ///
    /// **短 opt 束から `S` / `s` を意図的に除外** (`-[A-RT-Za-rt-z0-9-]+`):
    /// `-S` を env block で吸収すると `alwaysDangerousPatterns #8` (`env -S`
    /// blanket deny) が後段で発火できなくなり bypass を許す。`S` を含む
    /// 任意の短 opt 束 (`-S`、`-vS`、`-Sv`) は env block で受理されず、
    /// env block が `-S` の手前で停止 → そのまま env -S rule の trigger 部分
    /// に流れて検出される。lowercase `s` は `/usr/bin/env` の有効な flag では
    /// ないが、対称性のため一緒に除外しておく (case 区別バグ予防)。
    private static let envPrefixToken: String = #"""
    (?:[_A-Za-z][_A-Za-z0-9]*=\S+|"[_A-Za-z][_A-Za-z0-9]*=[^"]*"|'[_A-Za-z][_A-Za-z0-9]*=[^']*'|-[A-Za-z0-9]*[uCP](?:\s+\S+|\S+)|--(?:unset|chdir)(?:=\S+|\s+\S+)|--[A-Za-z][A-Za-z0-9-]*(?:=\S+)?|-[A-RT-Za-rt-z0-9][A-RT-Za-rt-z0-9-]*|--)
    """#.trimmingCharacters(in: .whitespacesAndNewlines)

    /// `envPrefixToken` から `--` (terminator) を除外した版。`env -S` rule
    /// 専用: `env -- -S 'sudo'` のように `--` 後に `-S` が現れた場合、shell
    /// 上では `--` 以降が positional argument として扱われる (実機で
    /// `/usr/bin/env -- -S printf ok` は `env: -S: No such file or directory`
    /// になり argv 注入は発生しない) ので rule #8 は **match させたくない**。
    /// env block の走査を `--` の手前で停止させるため、token alternation から
    /// `--` を抜いた変種を使う (codex 10R 指摘 L1 対応)。
    /// sudo / inline interpreter rule は元の `envPrefixToken` を使うので影響
    /// なし (`env -- sudo` は引き続き sudo rule の env block 経由で検出)。
    private static let envPrefixTokenNoTerminator: String = #"""
    (?:[_A-Za-z][_A-Za-z0-9]*=\S+|"[_A-Za-z][_A-Za-z0-9]*=[^"]*"|'[_A-Za-z][_A-Za-z0-9]*=[^']*'|-[A-Za-z0-9]*[uCP](?:\s+\S+|\S+)|--(?:unset|chdir)(?:=\S+|\s+\S+)|--[A-Za-z][A-Za-z0-9-]*(?:=\S+)?|-[A-RT-Za-rt-z0-9][A-RT-Za-rt-z0-9-]*)
    """#.trimmingCharacters(in: .whitespacesAndNewlines)

    /// `env(?:\s+token)*\s+` の繰り返し。env プレフィックスが 0..N 個。
    private static var envPrefixOptional: String {
        #"(?:env(?:\s+\#(envPrefixToken))*\s+)*"#
    }

    private static let alwaysDangerousPatterns: [(NSRegularExpression, String)] = {
        let raw: [(String, String)] = [
            // 1. sudo / su / doas: 権限昇格は command position に出るときだけ
            //    検出 (`echo sudo` のような benign literal を誤検知しない)。
            //    command position = 文字列の先頭、`;` `&` `|` `&&` `||` の直後、
            //    `(` (subshell 開始) の直後、`\` (backslash escape) の直後。
            //    `env` プレフィックスは `envPrefixToken` 経由で assignment +
            //    option + value-taking option + terminator の任意組み合わせ
            //    を許容: `env FOO=bar sudo` / `env -i sudo` / `env -u FOO sudo`
            //    / `env --unset=FOO sudo` / `env --unset FOO sudo` 全部拾う。
            //    `(sudo ls)` (subshell) や `\sudo ls` (PATH エイリアス回避)
            //    も command position として扱う。
            //
            //    `[\"']` (引用符直後) は意図的に **含めない**: `echo "sudo ls"`
            //    のような literal が誤検知される副作用があり、本来カバーすべき
            //    `bash -c "sudo ls"` 経由は `childShellWrapperRegex` が引用符
            //    内側を抽出して再帰チェックする (内側では sudo が `^` 起点に
            //    なるので command position 判定が効く) ため冗長。
            (
                #"(?i)(?:^|[;&|(]|`|\$\(|\\)\s*\#(envPrefixOptional)(?:sudo|doas|pkexec|su)(\s|$)"#,
                "Privilege escalation (`sudo` / `su` / `doas` / `pkexec`) — must be approved explicitly even in auto mode."
            ),
            // 2. リモートコード実行: `curl ... | sh`, `wget ... | bash`,
            //    `bash <(curl ...)`, `eval "$(curl ...)"`, `source <(curl ...)`,
            //    `. <(curl ...)` 等。パイプ先が sh/bash/zsh/python/ruby/node
            //    なら危険。
            (
                #"(?i)(?:curl|wget|fetch)\s+[^|]*\|\s*(?:sh|bash|zsh|python|ruby|node|perl)(\s|$)"#,
                "Remote code execution (download piped into shell interpreter) — must be approved."
            ),
            (
                #"(?i)(?:bash|sh|zsh)\s+<\s*\(\s*(?:curl|wget|fetch)"#,
                "Remote code execution via process substitution (`<(curl ...)`) — must be approved."
            ),
            // `eval "$(curl ...)"`, `eval $(curl ...)` のような command
            // substitution + eval の組み合わせ。`source <(curl ...)` /
            // `. <(curl ...)` も同類 (任意コードを current shell で実行する)。
            // `eval` / `source` / `.` (dot command) を全部カバーする。
            (
                #"(?i)(?:^|[\s;&|])\s*(?:eval|source|\.)\s+[^;&|]*(?:\$\(\s*(?:curl|wget|fetch)|<\s*\(\s*(?:curl|wget|fetch))"#,
                "Remote code execution via `eval`/`source`/`.` of `curl`/`wget` output — must be approved."
            ),
            // 3. rm -rf 破壊的: フラグ束に `r` と `f` が両方含まれるパターンを
            //    順序非依存で検出 (`-rf` / `-fr` / `-rfv` / `-Rfv` 全てマッチ)。
            //    target は root / home / wildcard。`rm -rf path/under/repo` は
            //    誤検知させない。
            (
                #"(?i)\brm\s+(?:-\S*r\S*f\S*|-\S*f\S*r\S*)\b[^|;&]*\s+(/|/\*|~|~/?\*?|\$HOME|\$\{HOME\})(\s|$)"#,
                "Catastrophic recursive delete (`rm -rf` of /, ~, or $HOME) — must be approved."
            ),
            // 4. raw disk / filesystem 破壊系。`dd` は `of=` の literal path を
            //    解析しても symlink 経由 (`ln -s /dev/disk0 ~/safe && dd of=~/safe`)
            //    で迂回されうる。auto モードでは `dd` 全体を承認必須に倒す方が
            //    安全 (= file copy 用の `dd if=foo of=bar` 等も承認になるが、
            //    auto モードは「便利さより安全」を選ぶ設計)。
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
            // 5. system path への recursive 権限変更
            (
                #"(?i)\b(?:chmod|chown|chgrp)\s+(?:-\S*[rR]\S*\s+)+[^|;&]*?\s(/|/System|/usr|/etc|/Library|/bin|/sbin|/private)(?:\s|/|$)"#,
                "Recursive permission/ownership change on a system path — must be approved."
            ),
            // 6. fork bomb: `:(){ :|:& };:` 系の自己増殖関数。簡略マッチ。
            (
                #":\s*\(\s*\)\s*\{\s*:\s*\|\s*:\s*&\s*\}\s*;\s*:"#,
                "Fork bomb pattern — must be approved."
            ),
            // 7. inline interpreter 実行: `python -c "..."` / `perl -e "..."` /
            //    `ruby -e "..."` / `node -e "..."` / `osascript -e "..."` /
            //    `php -r "..."` / `Rscript -e "..."` 等。引数の文字列は任意の
            //    プログラムなので、内部の sudo / rm -rf / curl|sh は静的解析
            //    では追えない (= deny-list が無力化される)。auto モードでは
            //    これらの -c / -e / -r フラグ付き起動を一律承認必須に倒す。
            //    `python script.py` のようなファイル経由は中身が見えない別問題
            //    で、deny-list の対象外 (= LLM judgment + ユーザー責任)。
            //
            //    bypass 耐性のため:
            //    - executable 名は `(?:\S*/)?` で絶対 / 相対 path を許容
            //      (`/usr/bin/python3`, `/opt/homebrew/bin/python3.12` 等)
            //    - version suffix `[23](?:\.\d+)?` で `python3` /
            //      `python3.12` 等を許容
            //    - 前置 option は
            //      `(?:(?!-[A-Za-z]*[cer][A-Za-z]*\b)-\S+(?:\s+(?:'[^']*'|"[^"]*"|[^-\s]\S*))?\s+)*`
            //      で「`-opt` 単独」と「`-opt value`」両方を **無制限反復吸収**。
            //      arbitrary な上限 (`{0,8}`) を撤廃した (codex 10R 指摘 H3:
            //      `python -W ignore ×9 -c '...'` で実機 bypass 確認のため)。
            //      **先頭の negative lookahead `(?!-[A-Za-z]*[cer][A-Za-z]*\b)`
            //      が必須**: これがないと `python -W "-c print" -c "real"` の
            //      本物の `-c` を「次の前置 option」として greedy に消費して
            //      trigger に届かなくなり bypass する。lookahead で「次が
            //      trigger ならループに入らない」ことを保証する。**value 部分
            //      に quoted 形式を許容**: `python -W "-c print" -c "real"`
            //      のように value が `-` 開始 quoted string でも吸収できる
            //      ようにする (codex 9R 指摘 H4 対応)。
            //
            //      ReDoS 安全性: 各 iter は最低 `-X<space>` = 3 字消費 ⇒ 全
            //      iter 数は string_length / 3 で線形上限。lookahead は
            //      O(token_length) で各 iter で評価されるが、合計で
            //      O(n) (各 char は 1 回しか scan されない) なので全体線形。
            //    - 末尾 flag は `-[A-Za-z]*[cer][A-Za-z]*` で **flag 束に
            //      c/e/r が含まれていれば** 検出 (`python -uc "..."` /
            //      `perl -nle` のような単一 flag 束も拾う)
            //    - env プレフィックスは `envPrefixOptional` を共有
            //      (`env A=1 python -uc "..."` / `env -i python -c "..."` /
            //      `env --unset=FOO python -c "..."` 等)
            //    - `python script.py -c arg` のような script 経由は **value が
            //      `-` で始まらない bare token なので前置 option として吸収不可**
            //      (`-\S+` が `-` 開始要求) → loop 0 回 → `script.py` も
            //      `-[cer]` で始まらない → no match で false positive 回避。
            //
            //    `[\"']` (引用符直後) は sudo rule と同様に意図的に外す:
            //    `echo "python -c print"` のような literal を誤検知しないため。
            (
                #"(?i)(?:^|[;&|(]|`|\$\(|\\)\s*\#(envPrefixOptional)(?:\S*/)?(?:python(?:[23](?:\.\d+)?)?|perl(?:5)?|ruby|node|osascript|php|Rscript|deno|bun|tclsh|lua)\s+(?:(?!-[A-Za-z]*[cer][A-Za-z]*\b)-\S+(?:\s+(?:'[^']*'|"[^"]*"|[^-\s]\S*))?\s+)*-[A-Za-z]*[cer][A-Za-z]*\b"#,
                "Inline interpreter execution (`python -c`, `perl -e`, `node -e`, etc.) — payload is opaque to deny-list, must be approved."
            ),
            // 8. `env -S` / `env --split-string` argv 注入: macOS
            //    `/usr/bin/env` の `-S "str"` は str を shell-like に分割して
            //    追加の argv として注入する機能。`env -S '-i sudo ls'` で
            //    `sudo` を起動できる (実機で `/usr/bin/env -S '-i printf foo'`
            //    が動作することを確認済み)。これを通すと sudo / inline
            //    interpreter の検出を完全に bypass できるので、`env` 系
            //    コマンドの後に `-S` / `--split-string` が現れた時点で
            //    blanket deny に倒す。
            //
            //    検出条件:
            //    - command position (`^` / `;` / `&` / `|` / `(` / `` ` ``
            //      / `$(` / `\`) — `sudo` rule と完全に揃える。`\s` 単独は
            //      意図的に除外 (`echo env -S sudo` のような単なる引数文字列
            //      で誤検知しないため。codex 9R 指摘 L1 対応)
            //    - `\benv` (word boundary で `genv` のような誤検知回避)
            //    - そこから **`envPrefixTokenNoTerminator` の繰り返し 0..N 回**
            //      で env block を **上限なし** に走査。`(?:\S+\s+){0,16}` の
            //      ような arbitrary な token 上限を置くと、攻撃側が合法 token
            //      (`-u NAME`) を 17 個以上水増しするだけで bypass できる
            //      (codex 9R 指摘 H1 で実機検証済み)。`envPrefixToken` の
            //      短 opt 束は `S` / `s` を除外しているので、`-S` は env
            //      block で吸収されず、必ず後段の trigger 部分に到達する。
            //      **`--` (terminator) を env block tokenから除外**: `env -- -S`
            //      は shell 上で `-S` が utility 名扱いになり argv 注入が
            //      起きないので false positive にしないため (codex 10R 指摘 L1)
            //    - その後 `-S` (短 opt 束に `S` を含む) または `--split-string`
            //      が出現。**option name の周囲に `["']?` を許容**: shell の
            //      quote removal で `env "-S" "..."` も `env -S ...` と同等の
            //      argv 注入になる。実機で `/usr/bin/env "-S" "printf ok"` の
            //      動作を確認済み (codex 10R 指摘 H1 対応)。
            //    - `-S`/`--split-string` の **直後に値が必須** (空 `-S` は
            //      意味がないし、benign な誤検知を避ける)
            //
            //    benign な使い方 (`env -S '-i printf hi'`) もまとめて承認に
            //    倒す: argv 注入経路として根本的に危険なので、auto モードでは
            //    一律承認 UI を通すのが正しい trade-off。
            (
                #"(?i)(?:^|[;&|(]|`|\$\(|\\)\s*\benv(?:\s+\#(envPrefixTokenNoTerminator))*\s+(?:["']?-[A-Za-z0-9]*S["']?(?:\s+\S+|\S+)|["']?--split-string["']?(?:["']?=["']?\S+|\s+\S+))"#,
                "`env -S` / `env --split-string` injects argv tokens (e.g. `env -S '-i sudo'`) — must be approved."
            ),
        ]
        return raw.compactMap { pattern, reason in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, reason)
        }
    }()

    /// `bash -c "..."` / `sh -c "..."` / `zsh -c "..."` の引用符内側を抽出
    /// して再帰的に deny-list を適用するための簡易パターン検出。child shell
    /// launcher 経由の bypass を抑える。shell parser を完全実装するわけ
    /// ではない最小限の防衛で、引用符が複数あったり escape が複雑な場合は
    /// 最初のシングル/ダブルクォート間だけ拾う。それでも `bash -c 'sudo ls'`
    /// / `sh -c "rm -rf /"` のような典型的な bypass は塞げる。
    ///
    /// env プレフィックスは top-level sudo regex と同じ `envPrefixToken` を
    /// 共有: assignment (un-quoted / DQ / SQ)、value-taking option
    /// (`-u NAME`, `-C dir`, `--unset NAME`, `--unset=NAME` 等)、一般 long
    /// opt、短 opt、`--` の任意組み合わせを許容。`env -i bash -c "rm -rf /"`
    /// / `env --unset=FOO bash -c "rm -rf /"` のような env-prefixed wrapper
    /// も拾う。
    ///
    /// shell の起動 option (`bash -l -c`、`bash --noprofile -c`、`zsh -f -c`、
    /// `sh -euxc` 等) も任意個許容してから `-c` 含む短 option 束を要求する。
    ///
    /// 引用形式は **3 種類**:
    /// - single-quote: `'...'` (escape 不可、shell 標準)
    /// - double-quote: `"..."` (`$VAR` 展開はあるが、本regex は文字列抽出のみ)
    /// - **ANSI-C quoting**: `$'...'` (bash 拡張で `\n` `\t` 等のエスケープを解釈)。
    ///   `bash -c $'sudo ls'` のような実機で動作する形態を捕捉できないと、
    ///   top-level sudo rule から `[\"']` を外した影響でそのまま bypass する
    ///   (codex 9R 指摘 H3 対応)。本 regex では中身の escape は解釈せず raw
    ///   文字列として抽出し、再帰的 deny-list 適用で `\\nsudo` のような
    ///   literal 文字列にも反応させる方針 (false negative よりは false positive
    ///   側に倒す)。
    ///
    /// **env プレフィックスは任意個** (`envPrefixOptional` 使用): `env A=1 env
    /// B=2 bash -c $'sudo ls'` のような多重 `env` ラップでも wrapper を抽出
    /// できるようにする (codex 10R 指摘 H2 対応、実機で多重ラップが動作する
    /// ことを確認済み)。1 個までに絞っていた旧 `envPrefixSingleOptional` を
    /// 廃止して top-level rules と同じ走査強度にした。
    private static let childShellWrapperRegex: NSRegularExpression? = {
        let pattern = #"(?i)\b\#(envPrefixOptional)(?:bash|sh|zsh|fish|ksh)(?:\s+(?:--[A-Za-z][A-Za-z0-9-]*(?:=\S+)?|-[A-Za-bd-z][A-Za-bd-z0-9-]*))*\s+-[A-Za-z]*c[A-Za-z]*\s+(?:'([^']*)'|"([^"]*)"|\$'([^']*)')"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    /// command 文字列を Unicode 正規化し、不可視・zero-width 文字を取り除いた
    /// 正規化版を返す。`s\u{200B}udo` / `s\u{FEFF}udo` のような bypass を防ぐ。
    /// NFKC は `sudo` ⇔ `ｓｕｄｏ` (全角) のような互換正規化も含むので、
    /// shell が解釈するフォームに近い形で deny-list を当てられる。
    private static func normalizeForDangerCheck(_ command: String) -> String {
        let nfkc = command.precomposedStringWithCompatibilityMapping
        var result = ""
        result.reserveCapacity(nfkc.count)
        for scalar in nfkc.unicodeScalars {
            // Cf (Format) カテゴリ全部除去 → BiDi 制御 / zero-width 系を消す
            if scalar.properties.generalCategory == .format { continue }
            // 個別 zero-width / 非表示 (NBSP 等は除外しない、shell が扱える可能性)
            if scalar.value == 0xFEFF { continue } // BOM
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    /// command 文字列が `alwaysDangerousPatterns` のどれかに該当すれば理由を
    /// 返す。auto モードでも承認 UI を強制発動するための判定。誤検知より
    /// false negative (= 危険なのに通す) のリスクを優先するので、パターンは
    /// 厳密目に書いてある。
    ///
    /// - Step 1: 文字列を NFKC + zero-width strip で正規化
    /// - Step 2: top-level deny-list 適用
    /// - Step 3: child shell wrapper (`bash -c '...'`) を検出したら、引用符
    ///   内部を再帰的に deny-list に通す (`bash -c "sudo ls"` 等の bypass を塞ぐ)
    private static func alwaysDangerousReason(forCommand command: String) -> String? {
        let normalized = normalizeForDangerCheck(command)
        if let reason = matchTopLevelDangerPattern(normalized) {
            return reason
        }
        // Child shell wrapper の引用符内側を 1 階層だけ再帰チェック。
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
        // **Symlink 解決 (Medium-8 指摘)**: scope 内に置いた symlink が scope
        // 外を指しているケース (例: `target/scope-symlink → /etc`) で「scope
        // 内」と判定が通って実体は外、という UX 詐称が起きる。
        // `resolvingSymlinksInPath()` で実体パスに正規化してから scope
        // 判定する。承認パネルにも実体パスを表示する。
        let cwdURL = resolveURL(cwd).resolvingSymlinksInPath()
        if let scopeError = await ensurePathInScope(cwdURL, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }

        // timeout はモデルの judgement に委ねる方針 (Claude Code と同じ流儀)。
        // 値の妥当性だけはコード側でクランプして、暴走値や 0 / 負数で即 SIGKILL
        // にならないよう守る。
        // **NaN / Infinity ガード (Medium-9 指摘)**: `Int(Double.nan)` /
        // `Int(Double.infinity)` は Swift で trap (program crash) する。LLM が
        // 生成する JSON は基本 NaN を含まないが、`as? Double` で `1.0e308` の
        // ような巨大値を喰らった時にもクラッシュしうる。`Int(exactly:)` で
        // representable な値だけ受け取り、それ以外は default に倒す。
        let requestedTimeout: Int = {
            if let intVal = arguments["timeout_seconds"] as? Int { return intVal }
            if let doubleVal = arguments["timeout_seconds"] as? Double,
               doubleVal.isFinite,
               let asInt = Int(exactly: doubleVal.rounded())
            {
                return asInt
            }
            return runCommandDefaultTimeoutSec
        }()
        let timeoutSec = max(runCommandMinTimeoutSec, min(runCommandMaxTimeoutSec, requestedTimeout))

        guard let ctx = approvalContext(arguments: arguments) else {
            return "Error: missing approval context (_session_id / _turn_id). This tool must be invoked through ChatService."
        }

        // **承認要否の 3 段階判断 (auto モード対応)**:
        // 1. **コード側 deny-list (最強)**: `sudo` / `rm -rf /` / fork bomb は
        //    LLM 判断 / mode に関わらず必ず承認 UI を出す
        // 2. **mode**: `.command` 以下では常に承認 (= LLM 判断を無視して
        //    `requires_approval: true` 扱い)。`.autoCommand` でのみ LLM 判断
        //    に従う
        // 3. **LLM judgment**: `requires_approval: true` を LLM が指定したら
        //    承認 UI を出す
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
            approvalReasonNote = nil // .command モードのデフォルト挙動
        }

        // 承認パネル: 「コマンド + cwd + timeout」の 3 点を簡潔に提示する。
        // 改行・制御文字を含む command で UI が崩れたり、`\r` で上書きされて
        // 実コマンドとの差分が見落とされないように、表示用文字列は制御文字を
        // 可視化したものに差し替える。
        // `resolvedCommand` (パネル上部のメイン表示) は 1 行に圧縮、
        // `detail` (折り畳まれた詳細) は複数行 OK だが制御文字は同じく可視化。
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

        // 実行: `ShellHelper.runShell` の timeout 経路に流す。SIGTERM → 3 秒猶予
        // → SIGKILL は ShellHelper 側で完結。stdout / stderr は merged で 1 buffer。
        let shellResult: ShellHelper.ShellResult
        do {
            shellResult = try await ShellHelper.runShell(
                command: command,
                workingDirectory: cwdURL,
                timeoutSeconds: timeoutSec
            )
        } catch let ShellHelperError.launchFailed(code) {
            // 起動前のセットアップ失敗 (pipe / spawnattr / posix_spawn / fcntl)。
            // ENOENT は `command` の typo / PATH 不在で頻発するので、原因の
            // 切り分けがつくよう strerror と code 番号を併記し、「LLM が次に
            // 何をすべきか」のヒント (PATH / cwd の確認) も付ける。
            // wait 失敗は別 catch で文言を分けて、「launch error / wait error」
            // の区別を保つ。
            let errnoMsg = String(cString: strerror(code))
            return "Error: failed to launch command (errno \(code): \(errnoMsg)). "
                + "Check that the command name is correct and on PATH, "
                + "and that cwd '\(cwdURL.path)' exists."
        } catch let ShellHelperError.waitFailed(code) {
            // 子は起動したが waitpid で失敗。ECHILD (= 別経路で reap された /
            // signal 設定で SIGCHLD が無視されてる等) が代表例。実害は小さい
            // (子は走った可能性が高い) が、LLM には別文言で伝える。
            let errnoMsg = String(cString: strerror(code))
            return "Error: command was launched but reaping failed (errno \(code): "
                + "\(errnoMsg)). The command may or may not have completed; "
                + "check side effects manually before retrying."
        } catch {
            return "Error: failed to launch command: \(error.localizedDescription)"
        }

        let truncated = headTailTruncate(shellResult.output)
        let body = truncated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "(no output)"
            : truncated

        if shellResult.timedOut {
            return "Error: command timed out after \(timeoutSec)s and was terminated "
                + "(SIGTERM → SIGKILL). Increase `timeout_seconds` if the command "
                + "genuinely needs longer.\n\(body)"
        }
        if shellResult.exitCode != 0 {
            return "Error: command exited with code \(shellResult.exitCode)\n\(body)"
        }
        return body
    }

    /// 承認パネル表示専用の文字列サニタイズ。改行・タブ・他制御文字を可視化
    /// し、`singleLine` 時は改行も `\n` に置き換えて 1 行に畳む。最大文字数
    /// `maxChars` で末尾を truncate する。
    /// 目的:
    /// - `\r` で行頭に戻って後ろを上書きする payload (例: `rm -rf /\r echo ok`)
    ///   を承認パネルで見落とすのを防ぐ
    /// - heredoc / 大量改行で panel UI が縦に伸びすぎるのを抑える
    /// - BEL / ESC 等の制御シーケンスでターミナル風 UI が誤動作するのを防ぐ
    /// - **Trojan Source 攻撃 (CVE-2021-42574) の防御** (Medium-7 指摘):
    ///   U+202E RIGHT-TO-LEFT OVERRIDE / U+2066 LRI など Unicode カテゴリ
    ///   `Cf` (Format) の不可視文字は、承認パネルで人間が見ているテキストと
    ///   実際にシェルへ渡るテキストの解釈をズラす。zero-width 系
    ///   (U+200B-200D, U+FEFF) も同じく見えない混入経路。これらを `\u{NNNN}`
    ///   形式に escape して、承認者が「意図しない文字が紛れている」ことを
    ///   気づけるようにする。
    /// 注意: ここで出力した文字列は **実行されない**。あくまで人間向けの
    /// 表示用。実行は `command` 引数の原文がそのまま `zsh -lc` に渡る。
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
            case 0x00 ..< 0x20: // 他の C0 制御文字 (BEL, ESC, etc.)
                result.append(String(format: "\\x%02X", v))
            case 0x7F ... 0x9F: // DEL + C1 制御文字
                result.append(String(format: "\\x%02X", v))
            default:
                if scalar.properties.generalCategory == .format {
                    // Cf カテゴリ: BiDi 制御 (U+202A-202E, U+2066-2069) や
                    // zero-width (U+200B-200F, U+FEFF) など Trojan Source の
                    // 核心となる不可視文字。\u{NNNN} で見える形にする。
                    result.append(String(format: "\\u{%04X}", v))
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        if result.count > maxChars {
            // marker を予算に含めて切り詰める。head 側を残し、末尾に
            // 「(N chars truncated)」を付ける。
            let suffix = " … (\(result.count - maxChars + 30) chars truncated for display)"
            let headLen = max(0, maxChars - suffix.count)
            return String(result.prefix(headLen)) + suffix
        }
        return result
    }

    /// `run_command` 出力を head + tail 形式で 16KB **バイト** に切り詰める。
    /// プロンプトキャッシュ予算を圧迫しないために `BuiltinToolProvider.maxResultChars`
    /// と整合する上限にしているが、ビルドログは末尾のエラー行が重要なので
    /// 単純な前方切り詰めではなく head N + 中略 + tail M の組み合わせにする
    /// (Claude Code の Bash tool と同じ流儀)。
    ///
    /// **UTF-8 bytes 基準で計算する** (Medium-10 指摘): 旧実装は
    /// `String.count` (= grapheme cluster 数) で予算計算していたが、
    /// `CLAUDE.md` の「tool result 累積 80KB 超で TTFT 50s」は LLM プロンプト
    /// に乗る UTF-8 bytes 基準。日本語ビルドエラー (1 char ≒ 3 bytes) や
    /// 絵文字 (1 char = 4 bytes) で実バイト長が cap を大きく超え、外側
    /// `BuiltinToolProvider.truncateResult` (16KB cap) が再発火して tail が
    /// 削られる。
    ///
    /// 重要: 中略 marker のバイト数も予算に含めて `head + marker + tail <=
    /// runCommandMaxResultChars` を厳守する。
    private static func headTailTruncate(_ text: String) -> String {
        let textBytes = text.utf8.count
        if textBytes <= runCommandMaxResultChars { return text }
        let dropped = textBytes - runCommandHeadChars - runCommandTailChars
        // marker は ASCII のみで構成するので char 数 == byte 数。`dropped`
        // の桁数で marker 長が変動する分も予算に含める。
        let marker = "\n\n... (\(dropped) bytes truncated; head "
            + "\(runCommandHeadChars) + tail \(runCommandTailChars) "
            + "bytes preserved) ...\n\n"
        let markerBytes = marker.utf8.count
        let totalBudget = runCommandMaxResultChars - markerBytes
        var headBytes = runCommandHeadChars
        var tailBytes = runCommandTailChars
        if headBytes + tailBytes > totalBudget {
            // 比率を保ったまま縮める。1 byte ずれは tail に寄せて末尾保持を優先。
            let ratio = Double(headBytes) / Double(headBytes + tailBytes)
            headBytes = max(0, Int(Double(totalBudget) * ratio))
            tailBytes = max(0, totalBudget - headBytes)
        }
        let head = sliceUTF8Prefix(text, byteLimit: headBytes)
        let tail = sliceUTF8Suffix(text, byteLimit: tailBytes)
        return head + marker + tail
    }

    /// UTF-8 バイト数ベースで先頭から最大 `byteLimit` バイト分を切り出す。
    /// 切り口がコードポイント途中に来てしまった場合は手前の char 境界まで
    /// 戻して valid UTF-8 を保つ。
    private static func sliceUTF8Prefix(_ text: String, byteLimit: Int) -> String {
        let utf8 = text.utf8
        if utf8.count <= byteLimit { return text }
        // index(_:offsetBy:) で UTF-8 境界を探す。byteLimit ちょうどから
        // 開始して、必要なら手前に戻りながら有効な String.Index を見つける。
        var bytesUsed = byteLimit
        while bytesUsed > 0 {
            let start = utf8.startIndex
            if let endIdx = utf8.index(start, offsetBy: bytesUsed, limitedBy: utf8.endIndex),
               let stringEnd = endIdx.samePosition(in: text)
            {
                return String(text[..<stringEnd])
            }
            bytesUsed -= 1
        }
        return ""
    }

    /// UTF-8 バイト数ベースで末尾から最大 `byteLimit` バイト分を切り出す。
    /// 切り口がコードポイント途中に来た場合は次の char 境界まで進めて
    /// valid UTF-8 を保つ (= prefix と逆方向に切り上げ)。
    private static func sliceUTF8Suffix(_ text: String, byteLimit: Int) -> String {
        let utf8 = text.utf8
        if utf8.count <= byteLimit { return text }
        var bytesUsed = byteLimit
        while bytesUsed > 0 {
            let end = utf8.endIndex
            if let startIdx = utf8.index(end, offsetBy: -bytesUsed, limitedBy: utf8.startIndex),
               let stringStart = startIdx.samePosition(in: text)
            {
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
