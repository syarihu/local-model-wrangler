import Foundation

enum PathResolver {
    static func expandTilde(_ path: String) -> String {
        if path.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(String(path.dropFirst(2)))
                .path
        }
        return path
    }

    static func resolve(_ path: String, relativeTo base: URL) -> URL {
        let expanded = expandTilde(path)
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded)
        }
        return base.appendingPathComponent(expanded)
    }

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

    /// `run_command` のフルログ退避先 (`~/.local-model-wrangler/logs/commands`)。
    /// labeled 結果には bare `log_id` だけを渡し、`read_command_log` がここから
    /// `cmd-<log_id>.log` を解決する。
    static func commandLogsDirectoryURL(for settings: AppSettings) -> URL {
        logsDirectoryURL(for: settings).appendingPathComponent("commands")
    }

    /// `log_id` (UUID 文字列) から個別ログファイル URL を組む。`log_id` は
    /// 呼び出し側で UUID 形式を検証してからここに渡すこと (path traversal 防止)。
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

    static func settingsURL(for settings: AppSettings) -> URL {
        configDirectoryURL(for: settings).appendingPathComponent("settings.yaml")
    }
}
