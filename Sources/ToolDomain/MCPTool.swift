import Foundation

public struct MCPTool: @unchecked Sendable, Equatable {
    public let name: String
    public let description: String?
    public let inputSchema: [String: Any]

    public init(name: String, description: String? = nil, inputSchema: [String: Any] = [:]) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }

    public static func == (lhs: MCPTool, rhs: MCPTool) -> Bool {
        lhs.name == rhs.name && lhs.description == rhs.description
    }
}
