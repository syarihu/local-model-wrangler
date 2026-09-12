import Foundation
import Utility

public extension PathResolver {
    static func baseDirectoryURL(for settings: AppSettings) -> URL {
        URL(fileURLWithPath: expandTilde(settings.baseDirectory))
    }

    static func configDirectoryURL(for settings: AppSettings) -> URL {
        baseDirectoryURL(for: settings).appendingPathComponent("config")
    }

    static func reposDirectoryURL(for settings: AppSettings) -> URL {
        baseDirectoryURL(for: settings).appendingPathComponent("repos")
    }

    static func modelsDirectoryURL(for settings: AppSettings) -> URL {
        baseDirectoryURL(for: settings).appendingPathComponent("models")
    }

    static func embeddingsDirectoryURL(for settings: AppSettings) -> URL {
        baseDirectoryURL(for: settings).appendingPathComponent("embeddings")
    }

    static func embeddingModelURL(for settings: AppSettings) -> URL {
        embeddingsDirectoryURL(for: settings).appendingPathComponent(settings.embeddingModelVariant.fileName)
    }

    static func auxiliaryModelsDirectoryURL(for settings: AppSettings) -> URL {
        baseDirectoryURL(for: settings).appendingPathComponent("auxiliary-models")
    }

    static func auxiliaryModelURL(for settings: AppSettings) -> URL {
        auxiliaryModelsDirectoryURL(for: settings)
            .appendingPathComponent(settings.auxiliaryModelVariant.fileName)
    }

    static func logsDirectoryURL(for settings: AppSettings) -> URL {
        baseDirectoryURL(for: settings).appendingPathComponent("logs")
    }

    /// Destination for `run_command` full-log offloading (`~/.local-model-wrangler/logs/commands`).
    /// Labeled results carry only the bare `log_id`, and `read_command_log`
    /// resolves `cmd-<log_id>.log` from here.
    static func commandLogsDirectoryURL(for settings: AppSettings) -> URL {
        logsDirectoryURL(for: settings).appendingPathComponent("commands")
    }

    /// Builds the individual log file URL from a `log_id` (UUID string). The
    /// caller must validate that `log_id` is in UUID form before passing it
    /// here (to prevent path traversal).
    static func commandLogURL(for settings: AppSettings, logID: String) -> URL {
        commandLogsDirectoryURL(for: settings).appendingPathComponent("cmd-\(logID).log")
    }

    static func modelsConfigURL(for settings: AppSettings) -> URL {
        configDirectoryURL(for: settings).appendingPathComponent("models.yaml")
    }

    static func reposConfigURL(for settings: AppSettings) -> URL {
        configDirectoryURL(for: settings).appendingPathComponent("repos.yaml")
    }

    static func explorationTargetsConfigURL(for settings: AppSettings) -> URL {
        configDirectoryURL(for: settings).appendingPathComponent("exploration_targets.yaml")
    }

    static func externalMCPConfigURL(for settings: AppSettings) -> URL {
        configDirectoryURL(for: settings).appendingPathComponent("external_mcp.yaml")
    }

    static func settingsURL(for settings: AppSettings) -> URL {
        configDirectoryURL(for: settings).appendingPathComponent("settings.yaml")
    }

    static func ensureDirectoryStructure(for settings: AppSettings) {
        let fm = FileManager.default
        let dirs = [
            baseDirectoryURL(for: settings),
            configDirectoryURL(for: settings),
            reposDirectoryURL(for: settings),
            modelsDirectoryURL(for: settings),
            embeddingsDirectoryURL(for: settings),
            auxiliaryModelsDirectoryURL(for: settings),
            logsDirectoryURL(for: settings),
            commandLogsDirectoryURL(for: settings)
        ]
        for dir in dirs {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
