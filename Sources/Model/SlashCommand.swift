import Foundation

public struct SlashCommand: Identifiable, Hashable, Sendable {
    public let name: String
    public let namespace: String?
    public let scope: Scope
    public let description: String?
    public let argumentHint: String?
    public let allowedTools: [String]
    public let body: String
    public let sourcePath: String

    public enum Scope: Hashable, Sendable {
        case global
        case project(UUID)
    }

    public init(
        name: String,
        namespace: String? = nil,
        scope: Scope,
        description: String? = nil,
        argumentHint: String? = nil,
        allowedTools: [String] = [],
        body: String,
        sourcePath: String
    ) {
        self.name = name
        self.namespace = namespace
        self.scope = scope
        self.description = description
        self.argumentHint = argumentHint
        self.allowedTools = allowedTools
        self.body = body
        self.sourcePath = sourcePath
    }

    public var id: String {
        "\(scopeKey):\(slashName)"
    }

    public var slashName: String {
        if let ns = namespace { return "\(ns):\(name)" }
        return name
    }

    public var scopeLabel: String {
        switch scope {
        case .global: return "global"
        case .project: return "project"
        }
    }

    private var scopeKey: String {
        switch scope {
        case .global: return "global"
        case let .project(id): return "project:\(id.uuidString)"
        }
    }
}
