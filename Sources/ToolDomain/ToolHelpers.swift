import Foundation
import Utility

public struct GitResult: Sendable {
    public let output: String
    public let exitCode: Int32

    public init(output: String, exitCode: Int32) {
        self.output = output
        self.exitCode = exitCode
    }
}

public enum ToolHelpers {
    public static func parseTargetIDs(_ value: Any?) -> [UUID] {
        guard let strings = value as? [String] else { return [] }
        return strings.compactMap(UUID.init(uuidString:))
    }

    public static func resolveURL(_ path: String) -> URL {
        let expanded = PathResolver.expandTilde(path)
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    /// `url` with symlinks resolved, or nil when it cannot be resolved safely.
    /// Tools that create or replace files operate on this, so the path that was
    /// checked is the path that gets written.
    public static func canonicalURL(_ url: URL) -> URL? {
        PathScope.canonicalPath(url.path).map { URL(fileURLWithPath: $0) }
    }

    /// Refusal for a path that cannot be resolved (a symlink loop, for one).
    public static func unresolvablePath(_ url: URL) -> String {
        "Error: path '\(url.path)' is outside the session's selected targets (it could not be resolved)"
    }

    /// The scope decision itself, independent of where the roots come from.
    /// ChatService recognises these messages by their wording.
    public static func scopeViolation(url: URL, allowedRoots: [String]) -> String? {
        if allowedRoots.isEmpty {
            return "Error: no exploration targets selected for this session. "
                + "Pick targets in the chat header before using this tool."
        }
        if let target = PathScope.canonicalPath(url.path) {
            for root in allowedRoots {
                guard let base = PathScope.canonicalPath(PathResolver.expandTilde(root)) else { continue }
                if PathScope.contains(root: base, path: target) { return nil }
            }
        }
        let allowed = allowedRoots.map { PathResolver.expandTilde($0) }.joined(separator: ", ")
        return "Error: path '\(url.path)' is outside the session's selected targets. Allowed roots: \(allowed)"
    }

    /// Returns `nil` when `url` is inside the session's scope, or an error string to
    /// hand back to the model when it is not.
    ///
    /// Fail closed. An unset checker means the tool environment was never installed,
    /// i.e. this call did not come through ChatService. Returning `nil` there would
    /// report "no scope violation" for *any* path and let a write escape the
    /// selected exploration targets entirely, so refuse instead.
    public static func ensurePathInScope(_ url: URL, scopedTargetIDs: [UUID]) async -> String? {
        guard let checker = ToolContext.current.scopeChecker else {
            return "Error: tool environment is not configured (no scope checker installed). "
                + "This tool must be invoked through ChatService."
        }
        return await checker(url, scopedTargetIDs)
    }

    public static func approvalContext(arguments: [String: Any]) -> (sessionID: UUID, turnID: UUID)? {
        guard let sidStr = arguments["_session_id"] as? String,
              let sessionID = UUID(uuidString: sidStr),
              let tidStr = arguments["_turn_id"] as? String,
              let turnID = UUID(uuidString: tidStr)
        else {
            return nil
        }
        return (sessionID, turnID)
    }

    public static func sessionMode(from arguments: [String: Any]) -> SessionMode {
        if let raw = arguments["_session_mode"] as? String,
           let mode = SessionMode(rawValue: raw) {
            return mode
        }
        return .command
    }

    public static func enforceSessionMode(
        toolName: String,
        arguments: [String: Any],
        minimum: SessionMode
    ) -> String? {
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

    public static func countOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchRange = haystack.startIndex ..< haystack.endIndex
        while let found = haystack.range(of: needle, range: searchRange) {
            count += 1
            searchRange = found.upperBound ..< haystack.endIndex
        }
        return count
    }

    public static func shellEscape(_ value: String) -> String {
        if value.isEmpty { return "''" }
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./=:-+@")
        // zsh expands a word that begins with `=`.
        if value.unicodeScalars.first != "=", value.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return value
        }
        // `.literal`: a quote followed by a combining mark must be escaped too.
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''", options: .literal) + "'"
    }

    /// Environment for a git or gh process started in `cwd`. Inside a folder
    /// target (`_folder_root`, set by the runtime, never by the model) git must
    /// not adopt a repository above the folder, such as one in the home
    /// directory.
    public static func gitEnvironment(cwd: String, arguments: [String: Any]) -> [String: String]? {
        guard let folder = arguments["_folder_root"] as? String,
              let path = PathScope.canonicalPath(cwd),
              PathScope.contains(root: folder, path: path)
        else { return nil }
        return ["GIT_CEILING_DIRECTORIES": URL(fileURLWithPath: folder).deletingLastPathComponent().path]
    }

    public static func runGit(args: [String], cwd: String, environment: [String: String]? = nil) async -> GitResult {
        let command = (["git"] + args).map(shellEscape).joined(separator: " ")
        do {
            let result = try await ShellHelper.runShell(
                command: command,
                workingDirectory: URL(fileURLWithPath: cwd),
                environment: environment
            )
            return GitResult(output: result.output, exitCode: result.exitCode)
        } catch {
            return GitResult(output: "failed to launch git: \(error.localizedDescription)", exitCode: -1)
        }
    }

    public static func runGh(
        args: [String],
        cwd: String,
        stdin: Data?,
        environment: [String: String]? = nil
    ) async -> GitResult {
        do {
            let result = try await ShellHelper.run(
                executable: "/usr/bin/env",
                arguments: ["gh"] + args,
                workingDirectory: URL(fileURLWithPath: cwd),
                environment: environment,
                standardInput: stdin
            )
            return GitResult(output: result.output, exitCode: result.exitCode)
        } catch {
            return GitResult(output: "failed to launch gh: \(error.localizedDescription)", exitCode: -1)
        }
    }

    public static func generateUnifiedDiff(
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
            if result.exitCode > 1 { return nil }
            let trimmed = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            return nil
        }
    }

    public static func appendDiff(to header: String, diff: String?) -> String {
        guard let diff, !diff.isEmpty else { return header }
        let maxDiffChars = OutputCaps.maxDiffChars
        let body: String
        if diff.count > maxDiffChars {
            body = String(diff.prefix(maxDiffChars)) + "\n... (diff truncated at \(maxDiffChars) chars)"
        } else {
            body = diff
        }
        return header + "\n\n" + body
    }
}
