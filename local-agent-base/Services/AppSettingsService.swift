import Foundation
import Yams

@MainActor
class AppSettingsService: ObservableObject {
    static let shared = AppSettingsService()

    @Published var settings: AppSettings = .default
    @Published var lastError: String?

    private let fm = FileManager.default

    init() {
        loadOrCreate()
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

    // MARK: - Directory Setup

    func ensureDirectoryStructure() {
        // settings.yaml は固定位置 (`~/.local-agent-base/config/settings.yaml`) に
        // 書くので、その親ディレクトリも必ず作成しておく。base_directory が
        // ユーザによって変更されても save() の write で先が無いエラーにならないように
        // するためのガード。settings.baseDirectory が default のままなら同一 URL で
        // 重複するだけなので冪等。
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

    private func load(from url: URL) {
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            let decoder = YAMLDecoder()
            settings = try decoder.decode(AppSettings.self, from: content)
            lastError = nil
        } catch {
            lastError = "設定の読み込みに失敗: \(error.localizedDescription)"
            settings = .default
        }
    }

    @discardableResult
    func save() -> Bool {
        ensureDirectoryStructure()
        do {
            let encoder = YAMLEncoder()
            let yamlString = try encoder.encode(settings)
            // settings ファイルの場所は load 側 (`settingsFileURL`) と一致させる
            // 必要があるので、`for: .default` で固定する。`for: settings` を使うと、
            // `base_directory` を変えた直後の保存先と次回起動時の読み込み元がズレ、
            // 変更が runtime に届かない不具合になる。base_directory は repos/ /
            // models/ 等の置き場の制御に限定し、設定ファイル本体はブートストラップ
            // 用に固定位置 (= ~/.local-agent-base/config/settings.yaml) に置く。
            let url = PathResolver.settingsURL(for: .default)
            try yamlString.write(to: url, atomically: true, encoding: .utf8)
            lastError = nil
            return true
        } catch {
            lastError = "設定の保存に失敗: \(error.localizedDescription)"
            return false
        }
    }
}
