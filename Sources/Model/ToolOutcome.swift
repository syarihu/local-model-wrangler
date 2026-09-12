import Foundation

/// Outcome of executing a single tool invocation.
public struct ToolOutcome: Sendable, Equatable, Hashable, Codable {
    public let callID: String
    public let text: String
    public let isError: Bool

    public init(callID: String, text: String, isError: Bool) {
        self.callID = callID
        self.text = text
        self.isError = isError
    }
}
