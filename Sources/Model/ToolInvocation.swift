import Foundation

public struct ToolInvocation: Identifiable, Hashable, Sendable, Codable {
    public var id: String // tool_call_id from the LLM
    public var name: String
    public var arguments: String // JSON string
    public var resultText: String?
    public var isError: Bool

    public init(
        id: String,
        name: String,
        arguments: String,
        resultText: String? = nil,
        isError: Bool = false
    ) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.resultText = resultText
        self.isError = isError
    }
}
