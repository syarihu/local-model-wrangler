import Foundation

/// Defines permission levels for builtin and external tools in a chat session.
public enum SessionMode: String, Codable, CaseIterable, Comparable, Sendable {
    /// Read-only. File exploration, semantic_search, and read-only gh/git subcommands only.
    /// No file edits, no commit/push, no command execution.
    case explore
    /// Read + write. Allows up to `Write` / `Edit` / `git_commit` / `git_create_branch`.
    /// No `git_push` / `gh_pr_create` / arbitrary command execution.
    case edit
    /// All of the above + `git_push` / `gh_pr_create` / `run_command`. Destructive operations
    /// always go through inline approval.
    case command
    /// Same permissions as `.command`, but auto-execution of `run_command` by default for safe commands.
    case autoCommand = "auto_command"

    private var rank: Int {
        switch self {
        case .explore: 0
        case .edit: 1
        case .command: 2
        case .autoCommand: 3
        }
    }

    public static func < (lhs: SessionMode, rhs: SessionMode) -> Bool {
        lhs.rank < rhs.rank
    }
}
