import Foundation

public struct ExplorationTarget: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var path: String
    /// The parent target's id. nil = top-level; non-nil = a sub target
    /// (worktree) auto-detected by `WorktreeRegistrarService` from
    /// `git worktree list`. Optional + decodeIfPresent keeps compatibility with
    /// older yaml.
    public var parentID: UUID?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case path
        case parentID
    }

    public init(id: UUID, name: String, path: String, parentID: UUID? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.parentID = parentID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        parentID = try c.decodeIfPresent(UUID.self, forKey: .parentID)
    }
}

public struct ExplorationTargetsConfig: Codable, Sendable {
    public var targets: [ExplorationTarget]

    public init(targets: [ExplorationTarget] = []) {
        self.targets = targets
    }
}
