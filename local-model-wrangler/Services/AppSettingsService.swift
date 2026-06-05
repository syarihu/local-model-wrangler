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
        // settings.yaml は固定位置 (`~/.local-model-wrangler/config/settings.yaml`) に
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

    /// `run_command` の出力調整ノブ (`run_command_tail_lines` /
    /// `run_command_error_line_cap` / `run_command_log_retention_days`) だけを
    /// disk から読み直して in-memory に反映する。bench 中に `yq` で閾値を A/B
    /// しても **アプリ (= llama-server) を再起動せずに** 次回 run_command から効く
    /// ようにするための専用フロー。`reloadBenchSlugFromDisk` と同じく他フィールドは
    /// 触らず、失敗時 (ファイル無い / parse エラー) は黙って no-op にする。
    /// `run_command` は高頻度ツールではないので呼び出しごとの disk 読みで十分軽い。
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

    /// `bench_slug` だけを `settings.yaml` に書き込む。`save()` で全フィールドを
    /// 再エンコードすると、ユーザーが裏で `yq` 等で編集した別フィールド (例:
    /// `tool_benchmark_mode` / `max_tool_rounds`) を in-memory snapshot で
    /// 静かに巻き戻す事故が起きる。BenchRunnerService から呼ばれる頻度の高い
    /// 経路なので、ここだけは「disk から最新を読み直して `bench_slug` のみ
    /// 差し替えて書き戻す」専用フローにする。in-memory の `settings.benchSlug`
    /// も同期更新する。
    @discardableResult
    func writeBenchSlugToDisk(_ slug: String?) -> Bool {
        ensureDirectoryStructure()
        let url = PathResolver.settingsURL(for: .default)
        let normalized: String? = (slug?.isEmpty ?? true) ? nil : slug

        // disk が存在しないケース (= 起動直後で settings.yaml がまだ書かれてない)
        // だけは、in-memory snapshot を初期値として書き込む。これは「全体保存と
        // 同じ事故」ではあるが、そもそも disk が空なら巻き戻す対象が無い。
        if !fm.fileExists(atPath: url.path) {
            var fresh = settings
            fresh.benchSlug = normalized
            return writeFresh(fresh, to: url)
        }

        // 既に disk にファイルがある場合は、disk を「正」として読み直して
        // `bench_slug` だけ差し替える。読み込み or parse に失敗したらそこで
        // 諦めて false を返す。in-memory snapshot で全体を上書きすると、外部
        // (yq 等) で編集された別フィールドを巻き戻す事故が起きるので、敢えて
        // フォールバックしない。
        //
        // 失敗パス共通: in-memory `benchSlug` を強制的に `nil` に落とす。
        // disk と乖離した古い値が残ると `AgentMetricsLogger.logStreamRound` が
        // 誤ったタグで `stream_round` を書き出してしまうので、安全側 (= 集計対象外)
        // に倒すのが優先。`reloadBenchSlugFromDisk` も parse 失敗時 no-op なので
        // ここで救う必要がある。
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            lastError = "settings.yaml の読み込み失敗 (bench_slug 書き込み中止)"
            settings.benchSlug = nil
            return false
        }
        guard var fresh = try? YAMLDecoder().decode(AppSettings.self, from: content) else {
            lastError = "settings.yaml の parse 失敗 (bench_slug 書き込み中止)"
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
            // disk と in-memory の bench_slug を一致させる。他フィールドは disk
            // 起源 (fresh) を信頼して in-memory に反映 — そうしないと次の通常
            // save() で in-memory の stale 値が再書き込みされてしまう。
            settings = fresh
            lastError = nil
            return true
        } catch {
            lastError = "settings.yaml への bench_slug 書き込み失敗: \(error.localizedDescription)"
            // write 失敗時も in-memory を安全側に倒す。stale な benchSlug で
            // 後続 stream_round が誤タグ付けされるのを防ぐ。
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
            // 用に固定位置 (= ~/.local-model-wrangler/config/settings.yaml) に置く。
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
