import Foundation

/// chunk content の SHA256 → embedding vector のグローバル永続キャッシュ。
///
/// 役割: ブランチ往復・stash pop・revert 等で「以前 embed した内容に戻る」
/// シナリオで再 embed を 0 にする。`SemanticIndexService` 内の hashCache だけだと
/// chunks が物理削除されると失われる (= 戻り embed が必要) ので、こちら側で
/// 別管理して長生きさせる。
///
/// embedding は同じテキスト + 同じモデルで同じ vector が出る決定的処理なので、
/// target を跨いで安全に共有できる。EmbeddingGemma を別 model variant に切り替
/// えたときは vector の次元数が変わって不整合になりうるので、その時は手動
/// (or 設定変更検知) でクリアする想定。
@MainActor
class EmbeddingCacheService {
    static let shared = EmbeddingCacheService()

    /// LRU eviction の上限エントリ数。100K で ~120MB ディスク (1 vector ≈ 1.2KB)。
    private static let maxEntries = 100_000
    /// eviction 時に一度に削る割合 (10% = 10K 件)。これを上限ぎりぎりで毎回
    /// 1 件ずつ削るより償却コストが下がる。
    private static let evictBatch = maxEntries / 10

    private var cache: [String: Entry] = [:]
    private var dirty = false

    private let appSettings = AppSettingsService.shared

    struct Entry: Codable {
        let vector: [Float]
        var lastUsed: TimeInterval
    }

    init() {
        load()
    }

    private var storeURL: URL {
        PathResolver.embeddingsDirectoryURL(for: appSettings.settings)
            .appendingPathComponent("vector_cache.json")
    }

    var count: Int {
        cache.count
    }

    /// hash に対応する vector を返す。LRU 用に lastUsed も更新する。
    func get(_ hash: String) -> [Float]? {
        guard var entry = cache[hash] else { return nil }
        entry.lastUsed = Date().timeIntervalSince1970
        cache[hash] = entry
        dirty = true
        return entry.vector
    }

    /// hash → vector を保存。上限超過時は LRU で 10% を eviction。
    func put(_ hash: String, vector: [Float]) {
        cache[hash] = Entry(vector: vector, lastUsed: Date().timeIntervalSince1970)
        if cache.count > Self.maxEntries {
            evict()
        }
        dirty = true
    }

    /// dirty が立ってれば snapshot を取って detached に save。
    /// indexTarget / reindexFiles の終わりで呼ぶ想定。
    func save() {
        guard dirty else { return }
        let snapshot = cache
        dirty = false
        let url = storeURL
        let dir = PathResolver.embeddingsDirectoryURL(for: appSettings.settings)
        Task.detached(priority: .utility) {
            do {
                if !FileManager.default.fileExists(atPath: dir.path) {
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {
                // 失敗してもキャッシュ動作自体には影響しないので無視
            }
        }
    }

    /// 同期版 — applicationWillTerminate 用。アプリ終了で detached が race するのを避ける。
    func saveSync() {
        guard dirty else { return }
        dirty = false
        let dir = PathResolver.embeddingsDirectoryURL(for: appSettings.settings)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        do {
            let data = try JSONEncoder().encode(cache)
            try data.write(to: storeURL, options: .atomic)
        } catch {}
    }

    /// 全削除 (model variant 切替時等)。
    func clear() {
        cache.removeAll()
        dirty = true
    }

    private func evict() {
        // 最終アクセスが古いもの順で `evictBatch` 件を削る。N log N だが、
        // eviction 自体が稀 (上限到達時のみ) なので妥協。
        let sortedByAge = cache.sorted { $0.value.lastUsed < $1.value.lastUsed }
        for (key, _) in sortedByAge.prefix(Self.evictBatch) {
            cache.removeValue(forKey: key)
        }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return }
        do {
            let data = try Data(contentsOf: storeURL)
            cache = try JSONDecoder().decode([String: Entry].self, from: data)
        } catch {
            // 破損ファイルは無視して空から再構築。次回 save で上書きされる。
            cache = [:]
        }
    }
}
