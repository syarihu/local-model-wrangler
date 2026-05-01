import AppKit
import Foundation

/// Write-side builtin tools (`Write`, `Edit`, `git_commit`) that complement the
/// read-only `BuiltinToolProvider` / `BuiltinShellTools`. All three are scoped
/// to the chat session's selected exploration targets — the LLM can only touch
/// files inside paths the user explicitly opted into for this conversation.
///
/// Naming follows Claude Code (PascalCase `Write` / `Edit`) so skills authored
/// for Claude Code can reuse the same tool names. `git_commit` is a destructive
/// operation that must surface a confirmation sheet on the main thread before
/// running.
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
            Stage paths and create a git commit. Surfaces a confirmation \
            sheet showing the staged diff before running — the user must \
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
    ]

    private static let toolNames: Set<String> = Set(tools.map(\.name))

    static func handles(_ name: String) -> Bool {
        toolNames.contains(name)
    }

    static func callTool(name: String, arguments: [String: Any]) async -> String {
        switch name {
        case "Write":
            return await runWrite(arguments: arguments)
        case "Edit":
            return await runEdit(arguments: arguments)
        case "git_commit":
            return await runGitCommit(arguments: arguments)
        default:
            return "Error: unknown write tool '\(name)'"
        }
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

        let approved = await WriteApprovalService.shared.requestApproval(
            title: "git commit",
            summary: "Commit in \(cwdURL.path)",
            detail: "Message:\n\(message)\n\nStaged changes:\n\(stagedSummary)"
        )
        if !approved {
            return "Error: user rejected the commit"
        }

        let commitResult = await runGit(args: ["commit", "-m", message], cwd: cwdURL.path)
        if commitResult.exitCode != 0 {
            return "Error: git commit failed (exit \(commitResult.exitCode))\n\(commitResult.output)"
        }
        let trimmed = commitResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "(commit succeeded)" : trimmed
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
}
