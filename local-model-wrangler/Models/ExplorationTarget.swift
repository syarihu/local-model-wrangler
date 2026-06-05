import Foundation

struct ExplorationTarget: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var path: String
    /// The parent target's id. nil = top-level; non-nil = a sub target
    /// (worktree) auto-detected by `WorktreeRegistrarService` from
    /// `git worktree list`. Optional + decodeIfPresent keeps compatibility with
    /// older yaml.
    var parentID: UUID?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case path
        case parentID
    }

    init(id: UUID, name: String, path: String, parentID: UUID? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.parentID = parentID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        parentID = try c.decodeIfPresent(UUID.self, forKey: .parentID)
    }
}

struct ExplorationTargetsConfig: Codable {
    var targets: [ExplorationTarget]

    init(targets: [ExplorationTarget] = []) {
        self.targets = targets
    }
}
