import CommandSecurity
import Darwin
import Foundation
import Utility

/// Builtin command execution tools (`run_command`, `read_command_log`).
public enum BuiltinCommandTools: BuiltinTool {
    public static let runCommandTool = MCPTool(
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
    )

    public static let readCommandLogTool = MCPTool(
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

    public static var tools: [MCPTool] {
        [runCommandTool, readCommandLogTool]
    }

    public static func minimumSessionMode(for name: String) -> SessionMode? {
        handles(name) ? .command : nil
    }

    public static func isMutating(name: String) -> Bool {
        name == "run_command"
    }

    public static func isSerial(name: String) -> Bool {
        name == "run_command"
    }

    public static func needsApproval(name: String) -> Bool {
        name == "run_command"
    }

    private static let runCommandDefaultTimeoutSec = 300
    private static let runCommandMinTimeoutSec = 30
    private static let runCommandMaxTimeoutSec = 1800
    private static let runCommandMaxResultChars = OutputCaps.runCommandMaxResultChars
    private static let runCommandHeadChars = OutputCaps.runCommandHeadChars
    private static let runCommandTailChars = OutputCaps.runCommandTailChars
    private static let runCommandTinyOutputBytes = 1024
    private static let runCommandErrorLinesMaxBytes = 2 * 1024
    private static let runCommandTailMaxBytes = 3 * 1024
    private static let runCommandDisplayLineMaxChars = OutputCaps.runCommandDisplayLineMaxChars
    private static let runCommandLogCountCap = 200
    private static let runCommandLogMinPruneAgeSec: TimeInterval = 300
    private static let readCommandLogMaxChars = OutputCaps.readCommandLogMaxChars

    // The patterns are literals, so a failure here is a programming error.
    // swiftlint:disable force_try
    private static let runCommandCompilerErrorMarkerRegex = try! NSRegularExpression(
        pattern: "(?i)^\\s*e:\\s"
    )
    private static let runCommandHardErrorRegex = try! NSRegularExpression(
        pattern: "(?i)\\b(error|errors|failed|failure|fail|exception|fatal|panic|traceback|undefined reference|segmentation fault|assert(ion)? failed)\\b"
    )
    private static let runCommandWarningRegex = try! NSRegularExpression(
        pattern: "(?i)(^\\s*w:\\s|\\b(warning|warnings|warn)\\b)"
    )
    // swiftlint:enable force_try
    private static let runCommandApprovalSingleLineMax = 400
    private static let runCommandApprovalDetailMax = 4 * 1024

    public static func callTool(name: String, arguments: [String: Any]) async -> String {
        if let modeError = ToolHelpers.enforceSessionMode(toolName: name, arguments: arguments, minimum: .command) {
            return modeError
        }

        switch name {
        case "run_command":
            return await runRunCommand(arguments: arguments)
        case "read_command_log":
            return await runReadCommandLog(arguments: arguments)
        default:
            return "Error: unsupported tool '\(name)'"
        }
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
        let scopedTargetIDs = ToolHelpers.parseTargetIDs(arguments["_target_ids"])
        let cwdURL = ToolHelpers.resolveURL(cwd).resolvingSymlinksInPath()
        if let scopeError = await ToolHelpers.ensurePathInScope(cwdURL, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }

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

        guard let ctx = ToolHelpers.approvalContext(arguments: arguments) else {
            return "Error: missing approval context (_session_id / _turn_id). This tool must be invoked through ChatService."
        }

        let denyListReason = CommandSecurityPolicy.dangerousReason(forCommand: command)
        let mode = ToolHelpers.sessionMode(from: arguments)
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
            approvalReasonNote = nil
        }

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
                "run_command",
                "run command",
                "Run shell command in \(cwdURL.path)",
                detail,
                displayCommandSingleLine
            )

            if !approval.isApproved {
                return ToolApprovalResult.formatDenied(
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
            let errnoMsg = String(cString: strerror(code))
            return "Error: failed to launch command (errno \(code): \(errnoMsg)). "
                + "Check that the command name is correct and on PATH, "
                + "and that cwd '\(cwdURL.path)' exists."
        } catch let ShellHelperError.waitFailed(code) {
            let errnoMsg = String(cString: strerror(code))
            return "Error: command was launched but reaping failed (errno \(code): "
                + "\(errnoMsg)). The command may or may not have completed; "
                + "check side effects manually before retrying."
        } catch {
            return "Error: failed to launch command: \(error.localizedDescription)"
        }

        let cfg: (logsDir: URL, tailLines: Int, errorLineCap: Int, retentionDays: Int)
        if let provider = ToolContext.current.commandLogConfig {
            cfg = await provider()
        } else {
            let fallbackDir = FileManager.default.temporaryDirectory.appendingPathComponent("command-logs")
            cfg = (fallbackDir, 50, 20, 7)
        }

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
        let sorted = withDates.sorted { $0.mtime > $1.mtime }
        if sorted.count > runCommandLogCountCap {
            for item in sorted[runCommandLogCountCap...]
                where now.timeIntervalSince(item.mtime) > runCommandLogMinPruneAgeSec {
                try? fm.removeItem(at: item.url)
            }
        }
    }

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

        let tailCount = min(max(tailLines, 0), totalLines)
        let tailSlice = tailCount > 0 ? lines.suffix(tailCount) : []
        let tailJoined = tailSlice.joined(separator: "\n")
        let tailText = sliceUTF8Suffix(tailJoined, byteLimit: runCommandTailMaxBytes)
        let tailByteTruncated = tailText.utf8.count < tailJoined.utf8.count
        let coversAll = (tailCount == totalLines) && !tailByteTruncated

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

    private static func runReadCommandLog(arguments: [String: Any]) async -> String {
        guard let logID = (arguments["log_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !logID.isEmpty
        else {
            return "Error: missing required argument 'log_id'"
        }
        guard UUID(uuidString: logID) != nil else {
            return "Error: invalid log_id '\(logID)' (must be a UUID from a prior run_command result)."
        }

        let url: URL
        if let resolver = ToolContext.current.commandLogURL {
            url = await resolver(logID)
        } else {
            let fallbackDir = FileManager.default.temporaryDirectory.appendingPathComponent("command-logs")
            url = fallbackDir.appendingPathComponent("cmd-\(logID).log")
        }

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
            case 0x0A:
                result.append(singleLine ? "\\n " : "\n")
            case 0x0D:
                result.append("\\r")
            case 0x09:
                result.append(singleLine ? "\\t" : "\t")
            case 0x00 ..< 0x20:
                result.append(String(format: "\\x%02X", v))
            case 0x7F ... 0x9F:
                result.append(String(format: "\\x%02X", v))
            default:
                if scalar.properties.generalCategory == .format {
                    result.append(String(format: "\\u{%04X}", v))
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        if result.count > maxChars {
            let suffix = " … (\(result.count - maxChars + 30) chars truncated for display)"
            let headLen = max(0, maxChars - suffix.count)
            return String(result.prefix(headLen)) + suffix
        }
        return result
    }

    private static func headTailTruncate(_ text: String) -> String {
        let textBytes = text.utf8.count
        if textBytes <= runCommandMaxResultChars { return text }
        let dropped = textBytes - runCommandHeadChars - runCommandTailChars
        let marker = "\n\n... (\(dropped) bytes truncated; head "
            + "\(runCommandHeadChars) + tail \(runCommandTailChars) "
            + "bytes preserved) ...\n\n"
        let markerBytes = marker.utf8.count
        let totalBudget = runCommandMaxResultChars - markerBytes
        var headBytes = runCommandHeadChars
        var tailBytes = runCommandTailChars
        if headBytes + tailBytes > totalBudget {
            let ratio = Double(headBytes) / Double(headBytes + tailBytes)
            headBytes = max(0, Int(Double(totalBudget) * ratio))
            tailBytes = max(0, totalBudget - headBytes)
        }
        let head = sliceUTF8Prefix(text, byteLimit: headBytes)
        let tail = sliceUTF8Suffix(text, byteLimit: tailBytes)
        return head + marker + tail
    }

    private static func sliceUTF8Prefix(_ text: String, byteLimit: Int) -> String {
        let utf8 = text.utf8
        if utf8.count <= byteLimit { return text }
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
