import Foundation

public struct PreassemblyContextRef: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public var scopeLabel: String // "global" or "project"
    public var sourceLabel: String
    public var startLine: Int
    public var endLine: Int
    public var score: Float

    public init(
        id: UUID = UUID(),
        scopeLabel: String,
        sourceLabel: String,
        startLine: Int,
        endLine: Int,
        score: Float
    ) {
        self.id = id
        self.scopeLabel = scopeLabel
        self.sourceLabel = sourceLabel
        self.startLine = startLine
        self.endLine = endLine
        self.score = score
    }
}
