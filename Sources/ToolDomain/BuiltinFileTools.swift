import Foundation
import Utility

/// Builtin file write tools (`Write`, `Edit`).
/// Scoped to the session's selected exploration targets.
public enum BuiltinFileTools: BuiltinTool {
    public static let writeTool = MCPTool(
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
    )

    public static let editTool = MCPTool(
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
    )

    public static var tools: [MCPTool] {
        [writeTool, editTool]
    }

    public static func minimumSessionMode(for name: String) -> SessionMode? {
        handles(name) ? .edit : nil
    }

    public static func isMutating(name: String) -> Bool {
        handles(name)
    }

    public static func isSerial(name: String) -> Bool {
        handles(name)
    }

    public static func needsApproval(name _: String) -> Bool {
        false
    }

    public static func callTool(name: String, arguments: [String: Any]) async -> String {
        if let modeError = ToolHelpers.enforceSessionMode(toolName: name, arguments: arguments, minimum: .edit) {
            return modeError
        }

        switch name {
        case "Write":
            return await runWrite(arguments: arguments)
        case "Edit":
            return await runEdit(arguments: arguments)
        default:
            return "Error: unsupported tool '\(name)'"
        }
    }

    private static func runWrite(arguments: [String: Any]) async -> String {
        guard let filePath = arguments["file_path"] as? String, !filePath.isEmpty else {
            return "Error: missing required argument 'file_path'"
        }
        guard let content = arguments["content"] as? String else {
            return "Error: missing required argument 'content'"
        }
        let scopedTargetIDs = ToolHelpers.parseTargetIDs(arguments["_target_ids"])
        let requested = ToolHelpers.resolveURL(filePath)
        // Writing atomically replaces a final symlink instead of following it,
        // so work on the resolved path that the scope check sees.
        // `requested` is what messages name.
        guard let resolved = ToolHelpers.canonicalURL(requested) else {
            return ToolHelpers.unresolvablePath(requested)
        }
        if let scopeError = await ToolHelpers.ensurePathInScope(resolved, scopedTargetIDs: scopedTargetIDs) {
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
            let header = "\(action) \(requested.path) (\(content.count) chars)"
            let diff = await ToolHelpers.generateUnifiedDiff(
                oldContent: oldContent,
                newContent: content,
                label: requested.lastPathComponent
            )
            return ToolHelpers.appendDiff(to: header, diff: diff)
        } catch {
            return "Error: failed to write file: \(error.localizedDescription)"
        }
    }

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
        let scopedTargetIDs = ToolHelpers.parseTargetIDs(arguments["_target_ids"])
        let requested = ToolHelpers.resolveURL(filePath)
        // Writing atomically replaces a final symlink instead of following it,
        // so work on the resolved path that the scope check sees.
        // `requested` is what messages name.
        guard let resolved = ToolHelpers.canonicalURL(requested) else {
            return ToolHelpers.unresolvablePath(requested)
        }
        if let scopeError = await ToolHelpers.ensurePathInScope(resolved, scopedTargetIDs: scopedTargetIDs) {
            return scopeError
        }
        guard FileManager.default.fileExists(atPath: resolved.path) else {
            return "Error: file does not exist: \(requested.path)"
        }
        do {
            let original = try String(contentsOf: resolved, encoding: .utf8)
            let occurrences = ToolHelpers.countOccurrences(of: oldString, in: original)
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
            let header = "Edited \(requested.path) (\(replacedCount) replacement\(replacedCount == 1 ? "" : "s"))"
            let diff = await ToolHelpers.generateUnifiedDiff(
                oldContent: original,
                newContent: updated,
                label: requested.lastPathComponent
            )
            return ToolHelpers.appendDiff(to: header, diff: diff)
        } catch {
            return "Error: failed to edit file: \(error.localizedDescription)"
        }
    }
}
