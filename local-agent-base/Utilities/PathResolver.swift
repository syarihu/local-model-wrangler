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
