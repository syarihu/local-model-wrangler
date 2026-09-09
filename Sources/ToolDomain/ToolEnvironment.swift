import Foundation
import Utility

/// Outcome of an approval request for destructive tools.
public enum ToolApprovalResult: Sendable, Equatable {
    case approved
    case denied(message: String?)

    public var isApproved: Bool {
        if case .approved = self { return true }
        return false
    }

    public var denialMessage: String? {
        if case let .denied(message) = self { return message }
        return nil
    }

    public static let userDeniedPrefix = "Error: [USER_DENIED]"
    public static let denialUserMessageMaxChars = 1000

    public static func isUserDeniedToolResult(_ text: String) -> Bool {
        text.hasPrefix(userDeniedPrefix)
    }

    public static func formatDenied(
        toolName: String,
        action: String,
        userMessage: String?
    ) -> String {
        var lines = [
            "\(userDeniedPrefix) tool=\(toolName)",
            "The user explicitly denied \(action).",
            "Do not retry this call. Wait for the user's next instruction before taking any further action."
        ]
        if let userMessage, !userMessage.isEmpty {
            let (capped, truncated) = capUserMessage(userMessage, maxChars: denialUserMessageMaxChars)
            lines.append("User's message (each line below prefixed with `> `):")
            for rawLine in capped.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append("> \(rawLine)")
            }
            if truncated {
                lines.append("(message truncated to \(denialUserMessageMaxChars) chars)")
            }
        } else {
            lines.append("User's message: (none)")
        }
        lines.append("Reminder: do not retry. Wait for the user's next instruction.")
        return lines.joined(separator: "\n")
    }

    private static func capUserMessage(_ message: String, maxChars: Int) -> (String, Bool) {
        if message.count <= maxChars {
            return (message, false)
        }
        return (String(message.prefix(maxChars)), true)
    }
}

/// Dynamic environment dependencies injected into ToolDomain at runtime.
public struct ToolEnvironment: Sendable {
    public var scopeChecker: (@Sendable (_ url: URL, _ scopedTargetIDs: [UUID]) async -> String?)?
    public var approvalHandler: (@Sendable (
        _ sessionID: UUID,
        _ turnID: UUID,
        _ toolName: String,
        _ title: String,
        _ summary: String,
        _ detail: String,
        _ resolvedCommand: String
    ) async -> ToolApprovalResult)?
    public var commandLogConfig: (@Sendable () async -> (logsDir: URL, tailLines: Int, errorLineCap: Int, retentionDays: Int))?
    public var commandLogURL: (@Sendable (_ logID: String) async -> URL)?

    public init(
        scopeChecker: (@Sendable (_ url: URL, _ scopedTargetIDs: [UUID]) async -> String?)? = nil,
        approvalHandler: (@Sendable (
            _ sessionID: UUID,
            _ turnID: UUID,
            _ toolName: String,
            _ title: String,
            _ summary: String,
            _ detail: String,
            _ resolvedCommand: String
        ) async -> ToolApprovalResult)? = nil,
        commandLogConfig: (@Sendable () async -> (logsDir: URL, tailLines: Int, errorLineCap: Int, retentionDays: Int))? = nil,
        commandLogURL: (@Sendable (_ logID: String) async -> URL)? = nil
    ) {
        self.scopeChecker = scopeChecker
        self.approvalHandler = approvalHandler
        self.commandLogConfig = commandLogConfig
        self.commandLogURL = commandLogURL
    }
}

/// Global accessor for ToolEnvironment.
public enum ToolContext {
    private static let _env = Locked(ToolEnvironment())

    public static var current: ToolEnvironment {
        get { _env.value }
        set { _env.set(newValue) }
    }
}
