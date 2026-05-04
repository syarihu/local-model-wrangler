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

    /// `settings.yaml` を再読込して `benchSlug` だけ更新する。ベンチマーク用 slug は
    /// 「アプリを再起動せずに切り替えたい」要件 (再起動すると llama-server も巻き
    /// 添えで再起動して KV cache が消え、warmup が無意味になる) があるので、
    /// `AgentMetricsLogger.logStreamRound` から毎ラウンド呼ばれる前提で「`benchSlug`
    /// 以外のフィールドには触らない」設計にしている。他フィールド (例:
    /// `toolBenchmarkMode`) を runtime 反映したくなったら同じパターンで個別追加する。
    /// 失敗時 (ファイル無い / parse エラー) は黙って no-op にする — 通常運用では
    /// `benchSlug` を弄らないので毎回読みに行ってもログが汚れないように。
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
