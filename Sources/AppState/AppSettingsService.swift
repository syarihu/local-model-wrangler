import Foundation
import Model
import Utility
import Yams

public enum AppSettingsError: LocalizedError, Equatable, Sendable {
    case loadFailed(String)
    case saveFailed(String)
    case benchSlugReadFailed
    case benchSlugParseFailed
    case benchSlugWriteFailed(String)

    /// Localization hook. The app target installs an `L10n`-backed renderer at
    /// launch; this module can't reach the app's string catalog, so it ships the
    /// English text below as the fallback.
    public nonisolated(unsafe) static var messageProvider: (@Sendable (AppSettingsError) -> String?)?

    public var errorDescription: String? {
        if let localized = Self.messageProvider?(self) { return localized }
        switch self {
        case let .loadFailed(detail): return "Failed to load settings: \(detail)"
        case let .saveFailed(detail): return "Failed to save settings: \(detail)"
        case .benchSlugReadFailed: return "Failed to read bench slug from settings"
        case .benchSlugParseFailed: return "Failed to parse bench slug from settings"
        case let .benchSlugWriteFailed(detail): return "Failed to write bench slug to settings: \(detail)"
        }
    }
}

@MainActor
public final class AppSettingsService: ObservableObject, AppSettingsProviding {
    public static var shared: AppSettingsService {
        get {
            if let instance = _shared { return instance }
            let instance = AppSettingsService()
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: AppSettingsService?

    @Published public var settings: AppSettings = .default
    @Published public var lastError: String?

    /// The `appLanguage` that was in effect when this process launched. The running
    /// process's bundle localization is fixed at launch, so comparing the current
    /// selection against this tells the UI whether a restart is needed to apply a
    /// language change. Set once during init.
    public private(set) var launchAppLanguage: AppLanguage = .system

    private let fm = FileManager.default

    public init() {
        loadOrCreate()
        launchAppLanguage = settings.appLanguage
    }

    /// Mirror `settings.appLanguage` into `UserDefaults` `AppleLanguages`. macOS reads
    /// `AppleLanguages` only at process launch to choose the bundle localization, so
    /// this does not change the current session's language — it takes effect on the
    /// next restart. Call at startup (to keep `UserDefaults` in sync with the persisted
    /// setting, e.g. after an out-of-band `yq` edit) and right after saving a change.
    public func applyAppLanguageToUserDefaults() {
        let defaults = UserDefaults.standard
        if let value = settings.appLanguage.appleLanguagesValue {
            defaults.set(value, forKey: "AppleLanguages")
        } else {
            defaults.removeObject(forKey: "AppleLanguages")
        }
    }

    public var baseDirectoryURL: URL {
        PathResolver.baseDirectoryURL(for: settings)
    }

    public var configDirectoryURL: URL {
        PathResolver.configDirectoryURL(for: settings)
    }

    public var reposDirectoryURL: URL {
        PathResolver.reposDirectoryURL(for: settings)
    }

    public var modelsDirectoryURL: URL {
        PathResolver.modelsDirectoryURL(for: settings)
    }

    public var modelsConfigURL: URL {
        PathResolver.modelsConfigURL(for: settings)
    }

    public var reposConfigURL: URL {
        PathResolver.reposConfigURL(for: settings)
    }

    public var explorationTargetsConfigURL: URL {
        PathResolver.explorationTargetsConfigURL(for: settings)
    }

    public var externalMCPConfigURL: URL {
        PathResolver.externalMCPConfigURL(for: settings)
    }

    // MARK: - Directory Setup

    public func ensureDirectoryStructure() {
        let dirs = [
            baseDirectoryURL,
            configDirectoryURL,
            reposDirectoryURL,
            modelsDirectoryURL,
            PathResolver.configDirectoryURL(for: .default)
        ]
        for dir in dirs {
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
        }
    }

    // MARK: - Load / Save

    private func loadOrCreate() {
        let settingsURL = settingsFileURL
        if fm.fileExists(atPath: settingsURL.path) {
            load(from: settingsURL)
        } else {
            settings = .default
        }
    }

    private var settingsFileURL: URL {
        PathResolver.settingsURL(for: .default)
    }

    /// Reload `settings.yaml` and update only `benchSlug`.
    public func reloadBenchSlugFromDisk() {
        let url = settingsFileURL
        guard fm.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8),
              let parsed = try? YAMLDecoder().decode(AppSettings.self, from: content)
        else { return }
        if settings.benchSlug != parsed.benchSlug {
            settings.benchSlug = parsed.benchSlug
        }
    }

    /// Re-read only the `run_command` output-tuning knobs
    public func reloadRunCommandCapsFromDisk() {
        let url = settingsFileURL
        guard fm.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8),
              let parsed = try? YAMLDecoder().decode(AppSettings.self, from: content)
        else { return }
        if settings.runCommandTailLines != parsed.runCommandTailLines {
            settings.runCommandTailLines = parsed.runCommandTailLines
        }
        if settings.runCommandErrorLineCap != parsed.runCommandErrorLineCap {
            settings.runCommandErrorLineCap = parsed.runCommandErrorLineCap
        }
        if settings.runCommandLogRetentionDays != parsed.runCommandLogRetentionDays {
            settings.runCommandLogRetentionDays = parsed.runCommandLogRetentionDays
        }
    }

    /// Write only `bench_slug` to `settings.yaml`.
    @discardableResult
    public func writeBenchSlugToDisk(_ slug: String?) -> Bool {
        ensureDirectoryStructure()
        let url = PathResolver.settingsURL(for: .default)
        let normalized: String? = (slug?.isEmpty ?? true) ? nil : slug

        if !fm.fileExists(atPath: url.path) {
            var fresh = settings
            fresh.benchSlug = normalized
            return writeFresh(fresh, to: url)
        }

        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            lastError = AppSettingsError.benchSlugReadFailed.errorDescription
            settings.benchSlug = nil
            return false
        }
        guard var fresh = try? YAMLDecoder().decode(AppSettings.self, from: content) else {
            lastError = AppSettingsError.benchSlugParseFailed.errorDescription
            settings.benchSlug = nil
            return false
        }
        fresh.benchSlug = normalized
        return writeFresh(fresh, to: url)
    }

    private func writeFresh(_ fresh: AppSettings, to url: URL) -> Bool {
        do {
            let yaml = try YAMLEncoder().encode(fresh)
            try yaml.write(to: url, atomically: true, encoding: .utf8)
            settings = fresh
            lastError = nil
            return true
        } catch {
            lastError = AppSettingsError.benchSlugWriteFailed(error.localizedDescription).errorDescription
            settings.benchSlug = nil
            return false
        }
    }

    private func load(from url: URL) {
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            let decoder = YAMLDecoder()
            settings = try decoder.decode(AppSettings.self, from: content)
            lastError = nil
        } catch {
            lastError = AppSettingsError.loadFailed(error.localizedDescription).errorDescription
            settings = .default
        }
    }

    @discardableResult
    public func save() -> Bool {
        ensureDirectoryStructure()
        do {
            let encoder = YAMLEncoder()
            let yamlString = try encoder.encode(settings)
            let url = PathResolver.settingsURL(for: .default)
            try yamlString.write(to: url, atomically: true, encoding: .utf8)
            lastError = nil
            return true
        } catch {
            lastError = AppSettingsError.saveFailed(error.localizedDescription).errorDescription
            return false
        }
    }
}
