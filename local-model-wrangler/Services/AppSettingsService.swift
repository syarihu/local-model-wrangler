import Foundation
import Model
import Yams

@MainActor
public protocol AppSettingsProviding: AnyObject {
    var settings: AppSettings { get }
    var baseDirectoryURL: URL { get }
    var configDirectoryURL: URL { get }
    var reposDirectoryURL: URL { get }
    var modelsDirectoryURL: URL { get }
    var modelsConfigURL: URL { get }
    var reposConfigURL: URL { get }
    var explorationTargetsConfigURL: URL { get }
    var externalMCPConfigURL: URL { get }
    func ensureDirectoryStructure()
}

@MainActor
class AppSettingsService: ObservableObject, AppSettingsProviding {
    static let shared = AppSettingsService()

    @Published var settings: AppSettings = .default
    @Published var lastError: String?

    /// The `appLanguage` that was in effect when this process launched. The running
    /// process's bundle localization is fixed at launch, so comparing the current
    /// selection against this tells the UI whether a restart is needed to apply a
    /// language change. Set once during init.
    private(set) var launchAppLanguage: AppLanguage = .system

    private let fm = FileManager.default

    init() {
        loadOrCreate()
        launchAppLanguage = settings.appLanguage
    }

    /// Mirror `settings.appLanguage` into `UserDefaults` `AppleLanguages`. macOS reads
    /// `AppleLanguages` only at process launch to choose the bundle localization, so
    /// this does not change the current session's language — it takes effect on the
    /// next restart. Call at startup (to keep `UserDefaults` in sync with the persisted
    /// setting, e.g. after an out-of-band `yq` edit) and right after saving a change.
    func applyAppLanguageToUserDefaults() {
        let defaults = UserDefaults.standard
        if let value = settings.appLanguage.appleLanguagesValue {
            defaults.set(value, forKey: "AppleLanguages")
        } else {
            defaults.removeObject(forKey: "AppleLanguages")
        }
    }

    var baseDirectoryURL: URL {
        PathResolver.baseDirectoryURL(for: settings)
    }

    var configDirectoryURL: URL {
        PathResolver.configDirectoryURL(for: settings)
    }

    var reposDirectoryURL: URL {
        PathResolver.reposDirectoryURL(for: settings)
    }

    var modelsDirectoryURL: URL {
        PathResolver.modelsDirectoryURL(for: settings)
    }

    var modelsConfigURL: URL {
        PathResolver.modelsConfigURL(for: settings)
    }

    var reposConfigURL: URL {
        PathResolver.reposConfigURL(for: settings)
    }

    var explorationTargetsConfigURL: URL {
        PathResolver.explorationTargetsConfigURL(for: settings)
    }

    var externalMCPConfigURL: URL {
        PathResolver.externalMCPConfigURL(for: settings)
    }

    // MARK: - Directory Setup

    func ensureDirectoryStructure() {
        // settings.yaml is written to a fixed location
        // (`~/.local-model-wrangler/config/settings.yaml`), so always create its
        // parent directory too. A guard so that even if the user changes
        // base_directory, save()'s write doesn't fail because the destination
        // doesn't exist. Idempotent: if settings.baseDirectory is still default it
        // just duplicates the same URL.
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

    /// Reload `settings.yaml` and update only `benchSlug`. The benchmark slug has a
    /// "switch without restarting the app" requirement (restarting also restarts
    /// llama-server, wiping the KV cache and making warmup meaningless), so this is
    /// designed to "touch no fields other than `benchSlug`," assuming it's called
    /// every round from `AgentMetricsLogger.logStreamRound`. If you later want to
    /// reflect another field (e.g. `toolBenchmarkMode`) at runtime, add it
    /// individually with the same pattern. On failure (no file / parse error) it's
    /// silently a no-op — in normal operation `benchSlug` isn't touched, so reading
    /// every time doesn't pollute logs.
    func reloadBenchSlugFromDisk() {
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
    /// (`run_command_tail_lines` / `run_command_error_line_cap` /
    /// `run_command_log_retention_days`) from disk and reflect them in memory. A
    /// dedicated flow so that A/B-ing the thresholds with `yq` during a bench takes
    /// effect from the next run_command **without restarting the app
    /// (= llama-server)**. Like `reloadBenchSlugFromDisk`, it touches no other
    /// fields and is a silent no-op on failure (no file / parse error).
    /// `run_command` isn't a high-frequency tool, so a per-call disk read is light
    /// enough.
    func reloadRunCommandCapsFromDisk() {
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

    /// Write only `bench_slug` to `settings.yaml`. Re-encoding all fields via
    /// `save()` can quietly revert other fields the user edited out-of-band (via
    /// `yq` etc., e.g. `tool_benchmark_mode` / `max_tool_rounds`) from the
    /// in-memory snapshot. Since this is a high-frequency path called from
    /// BenchRunnerService, only here use a dedicated flow that "re-reads the latest
    /// from disk, swaps only `bench_slug`, and writes it back." The in-memory
    /// `settings.benchSlug` is updated in sync too.
    @discardableResult
    func writeBenchSlugToDisk(_ slug: String?) -> Bool {
        ensureDirectoryStructure()
        let url = PathResolver.settingsURL(for: .default)
        let normalized: String? = (slug?.isEmpty ?? true) ? nil : slug

        // Only in the case where disk doesn't exist (= right after launch, before
        // settings.yaml has been written) do we write the in-memory snapshot as the
        // initial value. This is "the same accident as a full save," but if disk is
        // empty there's nothing to revert in the first place.
        if !fm.fileExists(atPath: url.path) {
            var fresh = settings
            fresh.benchSlug = normalized
            return writeFresh(fresh, to: url)
        }

        // If a file already exists on disk, re-read disk as the source of truth and
        // swap only `bench_slug`. If read or parse fails, give up there and return
        // false. Overwriting the whole thing from the in-memory snapshot would
        // revert other fields edited externally (via yq etc.), so deliberately
        // don't fall back.
        //
        // Common to failure paths: force in-memory `benchSlug` to `nil`. If a stale
        // value diverging from disk remains, `AgentMetricsLogger.logStreamRound`
        // would write `stream_round` with the wrong tag, so it's prioritized to
        // fall to the safe side (= excluded from aggregation).
        // `reloadBenchSlugFromDisk` is also a no-op on parse failure, so we need to
        // rescue it here.
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            lastError = L10n.settingsErrorBenchSlugReadFailed
            settings.benchSlug = nil
            return false
        }
        guard var fresh = try? YAMLDecoder().decode(AppSettings.self, from: content) else {
            lastError = L10n.settingsErrorBenchSlugParseFailed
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
            // Make disk and in-memory bench_slug agree. Trust the disk-origin
            // (fresh) for other fields and reflect them in memory — otherwise the
            // next ordinary save() would rewrite in-memory stale values.
            settings = fresh
            lastError = nil
            return true
        } catch {
            lastError = L10n.settingsErrorBenchSlugWriteFailed(error.localizedDescription)
            // Fall to the safe side in memory on write failure too. Prevents a
            // stale benchSlug from mis-tagging subsequent stream_rounds.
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
            lastError = L10n.settingsErrorLoadFailed(error.localizedDescription)
            settings = .default
        }
    }

    @discardableResult
    func save() -> Bool {
        ensureDirectoryStructure()
        do {
            let encoder = YAMLEncoder()
            let yamlString = try encoder.encode(settings)
            // The settings file location must match the load side
            // (`settingsFileURL`), so fix it with `for: .default`. Using
            // `for: settings` would make the save destination right after changing
            // `base_directory` diverge from the load source on next launch, a bug
            // where the change never reaches runtime. base_directory is limited to
            // controlling where repos/ / models/ etc. live; the settings file
            // itself sits at a fixed location for bootstrap
            // (= ~/.local-model-wrangler/config/settings.yaml).
            let url = PathResolver.settingsURL(for: .default)
            try yamlString.write(to: url, atomically: true, encoding: .utf8)
            lastError = nil
            return true
        } catch {
            lastError = L10n.settingsErrorSaveFailed(error.localizedDescription)
            return false
        }
    }
}
