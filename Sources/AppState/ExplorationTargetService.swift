import Foundation
import Model
import Utility
import Yams

public enum ExplorationTargetError: LocalizedError, Equatable, Sendable {
    case loadFailed(String)
    case saveFailed(String)

    /// Localization hook. The app target installs an `L10n`-backed renderer at
    /// launch; this module can't reach the app's string catalog, so it ships the
    /// English text below as the fallback.
    public nonisolated(unsafe) static var messageProvider: (@Sendable (ExplorationTargetError) -> String?)?

    public var errorDescription: String? {
        if let localized = Self.messageProvider?(self) { return localized }
        switch self {
        case let .loadFailed(detail):
            return "Failed to load exploration targets: \(detail)"
        case let .saveFailed(detail):
            return "Failed to save exploration targets: \(detail)"
        }
    }
}

@MainActor
public final class ExplorationTargetService: ObservableObject {
    public static var shared: ExplorationTargetService {
        get {
            if let instance = _shared { return instance }
            let instance = ExplorationTargetService()
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: ExplorationTargetService?

    @Published public var targets: [ExplorationTarget] = []
    @Published public var lastError: String?

    public var settingsProvider: any AppSettingsProviding

    public init(settingsProvider: any AppSettingsProviding = AppSettingsService.shared) {
        self.settingsProvider = settingsProvider
        load()
    }

    @discardableResult
    public func load() -> Bool {
        let url = settingsProvider.explorationTargetsConfigURL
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
            lastError = ExplorationTargetError.loadFailed(error.localizedDescription).errorDescription
            return false
        }
    }

    @discardableResult
    public func save() -> Bool {
        settingsProvider.ensureDirectoryStructure()
        do {
            let config = ExplorationTargetsConfig(targets: targets)
            let encoder = YAMLEncoder()
            let yamlString = try encoder.encode(config)
            try yamlString.write(to: settingsProvider.explorationTargetsConfigURL, atomically: true, encoding: .utf8)
            lastError = nil
            return true
        } catch {
            lastError = ExplorationTargetError.saveFailed(error.localizedDescription).errorDescription
            return false
        }
    }

    public func add(_ target: ExplorationTarget) {
        targets.append(target)
        save()
    }

    public func update(_ target: ExplorationTarget) {
        guard let idx = targets.firstIndex(where: { $0.id == target.id }) else { return }
        targets[idx] = target
        save()
    }

    public func delete(id: UUID) {
        targets.removeAll(where: { $0.id == id })
        save()
    }

    public func target(id: UUID) -> ExplorationTarget? {
        targets.first(where: { $0.id == id })
    }
}
