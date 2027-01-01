import Foundation

/// How far a session may go in its folder target. Decided at session start.
public enum FolderGrant: Sendable, Equatable {
    case exploreOnly
    case full
}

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

    /// A one-line description of "what this mode can do" for the system prompt and
    /// human-facing display. Written to match the currently implemented effective tool set so
    /// it doesn't contradict the longer description in `capabilitySummary(for:)`.
    public var shortDescription: String {
        switch self {
        case .explore: "Read-only: file/git exploration only. No edits, commits, or remote operations."
        case .edit: "Read + write: file edits and local git commits. No remote pushes or shell commands."
        case .command: "Full access: file edits, commits, remote pushes, and approved arbitrary shell commands."
        case .autoCommand: "Auto: same as command, but most operations skip approval. Dangerous patterns and remote pushes still require approval."
        }
    }
}
