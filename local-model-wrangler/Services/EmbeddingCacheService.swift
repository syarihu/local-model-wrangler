import Foundation

/// Global persistent cache from a chunk content's SHA256 to its embedding vector.
///
/// Purpose: drive re-embedding to zero in scenarios that "return to previously
/// embedded content" such as branch round-trips, stash pops, and reverts. The
/// hashCache inside `SemanticIndexService` alone is lost when chunks are
/// physically deleted (= re-embedding is required), so this side manages it
/// separately and keeps it long-lived.
///
/// Embedding is deterministic — the same text + same model yields the same
/// vector — so it can be safely shared across targets. Switching EmbeddingGemma
/// to a different model variant can change the vector dimension and cause a
/// mismatch, so in that case the cache is expected to be cleared manually
/// (or on detecting a settings change).
@MainActor
class EmbeddingCacheService {
    static let shared = EmbeddingCacheService()

    /// Max entry count for LRU eviction. 100K is ~120MB on disk (1 vector ≈ 1.2KB).
    private static let maxEntries = 100_000
    /// Fraction to drop at once on eviction (10% = 10K entries). This lowers
    /// amortized cost versus dropping one entry at a time right at the limit.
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

    /// Returns the vector for the given hash. Also updates lastUsed for LRU.
    func get(_ hash: String) -> [Float]? {
        guard var entry = cache[hash] else { return nil }
        entry.lastUsed = Date().timeIntervalSince1970
        cache[hash] = entry
        dirty = true
        return entry.vector
    }

    /// Stores hash → vector. On exceeding the limit, evicts 10% via LRU.
    func put(_ hash: String, vector: [Float]) {
        cache[hash] = Entry(vector: vector, lastUsed: Date().timeIntervalSince1970)
        if cache.count > Self.maxEntries {
            evict()
        }
        dirty = true
    }

    /// If dirty, takes a snapshot and saves on a detached task.
    /// Intended to be called at the end of indexTarget / reindexFiles.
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
                // Ignore: a failure here doesn't affect cache behavior itself.
            }
        }
    }

    /// Synchronous version, for applicationWillTerminate. Avoids a detached task racing app shutdown.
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

    /// Clears everything (e.g. on model variant switch).
    func clear() {
        cache.removeAll()
        dirty = true
    }

    private func evict() {
        // Drop `evictBatch` entries oldest-last-access first. This is N log N,
        // but eviction itself is rare (only at the limit), so it's acceptable.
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
            // Ignore a corrupt file and rebuild from empty; the next save overwrites it.
            cache = [:]
        }
    }
}
