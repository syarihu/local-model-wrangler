import Foundation
@_exported import Model

/// Unified protocol for all builtin tools.
/// Conforming types declare their tool definitions, required session modes,
/// execution traits (mutating, serial, requires approval), and execution handler.
public protocol BuiltinTool: Sendable {
    /// Tools exposed by this provider.
    static var tools: [MCPTool] { get }

    /// Checks if this provider handles the tool with the given name.
    static func handles(_ name: String) -> Bool

    /// Minimum session mode required to call this tool.
    /// Returns nil if the tool name is not recognized by this provider.
    static func minimumSessionMode(for name: String) -> SessionMode?

    /// Whether this tool mutates disk, git repo, or external state.
    /// Used for deduplication cache invalidation.
    static func isMutating(name: String) -> Bool

    /// Whether parallel execution is forbidden for this tool.
    static func isSerial(name: String) -> Bool

    /// Whether this tool requires user approval before execution.
    static func needsApproval(name: String) -> Bool

    /// Executes the tool call and returns the raw output string (or Error prefix).
    static func callTool(name: String, arguments: [String: Any]) async -> String
}

public extension BuiltinTool {
    static func handles(_ name: String) -> Bool {
        tools.contains { $0.name == name }
    }

    static func isSerial(name: String) -> Bool {
        isMutating(name: name) || needsApproval(name: name)
    }
}
