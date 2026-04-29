import Foundation

struct ExplorationTarget: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var path: String

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case path
    }
}

struct ExplorationTargetsConfig: Codable {
    var targets: [ExplorationTarget]

    init(targets: [ExplorationTarget] = []) {
        self.targets = targets
    }
}
