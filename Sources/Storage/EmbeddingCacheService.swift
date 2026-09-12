import Foundation
import Model
import Utility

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
public final class EmbeddingCacheService {
    public static var shared: EmbeddingCacheService {
        get {
            if let instance = _shared { return instance }
            let instance = if let provider = defaultSettingsProvider?() {
                EmbeddingCacheService(settingsProvider: provider)
            } else {
                EmbeddingCacheService(
                    storeURL: PathResolver.embeddingsDirectoryURL(for: AppSettings.default)
                        .appendingPathComponent("vector_cache.json")
                )
            }
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: EmbeddingCacheService?

    /// Settings source used when `shared` has to create the instance itself.
    /// See `ConfigService.defaultSettingsProvider` for why this exists.
    public nonisolated(unsafe) static var defaultSettingsProvider: (@MainActor @Sendable () -> any AppSettingsProviding)?

    /// Max entry count for LRU eviction. 100K is ~120MB on disk (1 vector ≈ 1.2KB).
    private static let maxEntries = 100_000
    /// Fraction to drop at once on eviction (10% = 10K entries). This lowers
    /// amortized cost versus dropping one entry at a time right at the limit.
    private static let evictBatch = maxEntries / 10

    private var cache: [String: Entry] = [:]
    private var dirty = false

    public let storeURL: URL
    private let directoryURL: URL

    public struct Entry: Codable, Sendable {
        public let vector: [Float]
        public var lastUsed: TimeInterval

        public init(vector: [Float], lastUsed: TimeInterval) {
            self.vector = vector
            self.lastUsed = lastUsed
        }
    }

    public init(storeURL: URL) {
        self.storeURL = storeURL
        directoryURL = storeURL.deletingLastPathComponent()
        load()
    }

    public convenience init(settingsProvider: any AppSettingsProviding) {
        let dir = PathResolver.embeddingsDirectoryURL(for: settingsProvider.settings)
        let url = dir.appendingPathComponent("vector_cache.json")
        self.init(storeURL: url)
    }

    public var count: Int {
        cache.count
    }

    /// Returns the vector for the given hash. Also updates lastUsed for LRU.
    public func get(_ hash: String) -> [Float]? {
        guard var entry = cache[hash] else { return nil }
        entry.lastUsed = Date().timeIntervalSince1970
        cache[hash] = entry
        dirty = true
        return entry.vector
    }

    /// Stores hash → vector. On exceeding the limit, evicts 10% via LRU.
    public func put(_ hash: String, vector: [Float]) {
        cache[hash] = Entry(vector: vector, lastUsed: Date().timeIntervalSince1970)
        if cache.count > Self.maxEntries {
            evict()
        }
        dirty = true
    }

    /// If dirty, takes a snapshot and saves on a detached task.
    /// Intended to be called at the end of indexTarget / reindexFiles.
    public func save() {
        guard dirty else { return }
        let snapshot = cache
        dirty = false
        let url = storeURL
        let dir = directoryURL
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
    public func saveSync() {
        guard dirty else { return }
        dirty = false
        let dir = directoryURL
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        do {
            let data = try JSONEncoder().encode(cache)
            try data.write(to: storeURL, options: .atomic)
        } catch {}
    }

    /// Clears everything (e.g. on model variant switch).
    public func clear() {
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
