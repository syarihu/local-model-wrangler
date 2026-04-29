import Foundation
import Yams

@MainActor
class ExplorationTargetService: ObservableObject {
    static let shared = ExplorationTargetService()

    @Published var targets: [ExplorationTarget] = []
    @Published var lastError: String?

    private let appSettings = AppSettingsService.shared

    init() {
        load()
    }

    @discardableResult
    func load() -> Bool {
        let url = appSettings.explorationTargetsConfigURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            targets = []
            lastError = nil
            return true
        }
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            let decoder = YAMLDecoder()
            let config = try decoder.decode(ExplorationTargetsConfig.self, from: content)
            targets = config.targets
            lastError = nil
            return true
        } catch {
            lastError = "exploration_targets.yaml の読み込みに失敗: \(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func save() -> Bool {
        appSettings.ensureDirectoryStructure()
        do {
            let config = ExplorationTargetsConfig(targets: targets)
            let encoder = YAMLEncoder()
            let yamlString = try encoder.encode(config)
            try yamlString.write(to: appSettings.explorationTargetsConfigURL, atomically: true, encoding: .utf8)
            lastError = nil
            return true
        } catch {
            lastError = "exploration_targets.yaml の保存に失敗: \(error.localizedDescription)"
            return false
        }
    }

    func add(_ target: ExplorationTarget) {
        targets.append(target)
        save()
    }

    func update(_ target: ExplorationTarget) {
        guard let idx = targets.firstIndex(where: { $0.id == target.id }) else { return }
        targets[idx] = target
        save()
    }

    func delete(id: UUID) {
        targets.removeAll(where: { $0.id == id })
        save()
    }

    func target(id: UUID) -> ExplorationTarget? {
        targets.first(where: { $0.id == id })
    }
}
