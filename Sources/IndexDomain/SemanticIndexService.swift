import CryptoKit
import Foundation
import Model
import ServerManagement
import Storage
import Utility

public enum SemanticIndexError: LocalizedError, Equatable, Sendable {
    case loadFailed(String)
    case saveFailed(String)
    case benchRunning
    case serverNotRunning
    case embeddingsParseFailed
    case httpError(Int)
    case serverError(statusCode: Int, message: String)

    /// Localization hook. The app target installs an `L10n`-backed renderer at
    /// launch; this module can't reach the app's string catalog, so it ships the
    /// English text below as the fallback. Returning `nil` from the provider (for a
    /// case with no catalog entry, e.g. the bare HTTP-status ones) falls through to
    /// English.
    public nonisolated(unsafe) static var messageProvider: (@Sendable (SemanticIndexError) -> String?)?

    public var errorDescription: String? {
        if let localized = Self.messageProvider?(self) { return localized }
        switch self {
        case let .loadFailed(detail):
            return "Failed to load index: \(detail)"
        case let .saveFailed(detail):
            return "Failed to save index: \(detail)"
        case .benchRunning:
            return "Cannot start indexing while benchmark is running"
        case .serverNotRunning:
            return "Semantic search server is not running"
        case .embeddingsParseFailed:
            return "Failed to parse the embeddings response"
        case let .httpError(code):
            return "HTTP \(code)"
        case let .serverError(code, message):
            return message.isEmpty ? "HTTP \(code)" : "HTTP \(code)\(message)"
        }
    }
}

/// Index service that makes project exploration target code semantically searchable.
///
/// Each chunk is vectorized by calling `EmbeddingServerService`'s `/v1/embeddings`
/// and persisted to `~/.local-model-wrangler/embeddings/index.json`.
/// Search is an in-memory cosine similarity linear scan (typically ~50-200ms for
/// tens of thousands to hundreds of thousands of chunks).
/// Lightweight ObservableObject collecting the frequently-updated progress values.
/// The `SemanticIndexService` itself only publishes low-frequency booleans such as
/// isIndexing toggles, so only the indexing banner subscribes to this progress;
/// ChatView as a whole subscribes only to the service itself, avoiding extra re-evaluation.
@MainActor
public final class SemanticIndexProgress: ObservableObject {
    @Published public private(set) var progress: Double = 0
    @Published public private(set) var filesTotal: Int = 0
    @Published public private(set) var filesDone: Int = 0
    @Published public private(set) var chunkCount: Int = 0
    @Published public private(set) var currentFile: String?

    public init() {}

    fileprivate func reset() {
        progress = 0
        filesTotal = 0
        filesDone = 0
        chunkCount = 0
        currentFile = nil
    }

    fileprivate func update(progress: Double, filesDone: Int, chunkCount: Int, currentFile: String?) {
        self.progress = progress
        self.filesDone = filesDone
        self.chunkCount = chunkCount
        self.currentFile = currentFile
    }

    fileprivate func setFilesTotal(_ value: Int) {
        filesTotal = value
    }

    fileprivate func setFilesDone(_ value: Int) {
        filesDone = value
    }
}

@MainActor
public class SemanticIndexService: ObservableObject {
    public static var shared: SemanticIndexService {
        get {
            if let instance = _shared { return instance }
            let instance = SemanticIndexService()
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: SemanticIndexService?

    public typealias BoolProvider = @MainActor @Sendable () -> Bool

    public nonisolated(unsafe) static var defaultSettingsProvider: (@MainActor @Sendable () -> any AppSettingsProviding)?
    public nonisolated(unsafe) static var defaultIsBenchRunningProvider: BoolProvider?

    public var settingsProvider: (any AppSettingsProviding)?
    public var isBenchRunningProvider: BoolProvider
    public var customEmbeddingsDirectoryURL: URL?

    public var embeddingsDirectoryURL: URL {
        if let dir = customEmbeddingsDirectoryURL { return dir }
        if let sp = settingsProvider ?? Self.defaultSettingsProvider?() {
            return PathResolver.embeddingsDirectoryURL(for: sp.settings)
        }
        return PathResolver.embeddingsDirectoryURL(for: AppSettings.default)
    }

    public let progress = SemanticIndexProgress()

    private static let chunkLines = 50
    private static let overlapLines = 5
    private static let maxFileBytes = 500 * 1024
    /// Max characters per chunk. Throwing in text longer than the embedding server's
    /// capacity (roughly `--ctx-size 8192`) can stall the server, so skip such inputs
    /// up front (minified JS / base64 / test data with thousands of chars on one line)
    /// to keep indexing from hanging.
    private static let maxChunkChars = 12 * 1024
    public nonisolated static let allowedExtensions: Set<String> = [
        "swift", "py", "ts", "tsx", "js", "jsx", "java", "kt", "go",
        "rs", "rb", "c", "h", "cpp", "hpp", "m", "mm",
        "md", "yaml", "yml", "toml", "json", "txt", "sh"
    ]
    /// Directory names holding intermediate build artifacts/dependencies. Ideally
    /// `.gitignore` filters these out, but real cases exist where they get accidentally
    /// tracked or a per-module `build/` isn't caught by the root `.gitignore`, so if a
    /// path component contains one we hard-code its exclusion on both the git and fallback paths.
    public nonisolated static let ignoredDirectoryNames: Set<String> = [
        "node_modules", "Pods", "build", "dist", "target",
        "DerivedData", "__pycache__", "vendor",
        ".gradle", ".idea", "out" // common Android / IntelliJ / Kotlin build outputs
    ]

    /// URLSession with timeouts dedicated to the embedding server. `URLSession.shared`'s
    /// default `timeoutIntervalForResource` is 7 days, so if the server stops responding
    /// mid-stream the wait is effectively forever. Cutting off at 30s limits the loss to a
    /// single failed chunk and prevents the entire indexing from stalling.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    @Published public private(set) var indexedTargetIDs: Set<UUID> = []
    @Published public private(set) var totalChunks: Int = 0
    @Published public private(set) var isIndexing: Bool = false
    /// Flag for incremental reindex in progress via FSEvents. Internal mutex solely to
    /// keep it from running concurrently with a full `indexTarget`; separate from
    /// `isIndexing`. No UI impact on chat.
    @Published public private(set) var isReindexingIncremental: Bool = false
    @Published public private(set) var indexingTargetName: String?
    @Published public private(set) var lastError: String?

    private var chunks: [IndexedChunk] = []

    // Touching @Published directly per file/per chunk would re-evaluate the whole
    // ChatView observing the indexing banner thousands to tens of thousands of times.
    // Instead, update internal values and publish them in batches at 150ms intervals,
    // capping UI updates at ~6Hz.
    private var pendingProgress: Double = 0
    private var pendingFilesDone: Int = 0
    private var pendingChunkCount: Int = 0
    private var pendingCurrentFile: String?
    private var lastProgressPublishAt: Date = .distantPast
    private static let progressPublishInterval: TimeInterval = 0.15

    private func resetPendingProgress() {
        pendingProgress = 0
        pendingFilesDone = 0
        pendingChunkCount = 0
        pendingCurrentFile = nil
        lastProgressPublishAt = .distantPast
    }

    private func publishPendingProgress(force: Bool = false) {
        if !force, Date().timeIntervalSince(lastProgressPublishAt) < Self.progressPublishInterval {
            return
        }
        progress.update(
            progress: pendingProgress,
            filesDone: pendingFilesDone,
            chunkCount: pendingChunkCount,
            currentFile: pendingCurrentFile
        )
        lastProgressPublishAt = Date()
    }

    public init(
        embeddingsDirectoryURL: URL? = nil,
        settingsProvider: (any AppSettingsProviding)? = nil,
        isBenchRunningProvider: BoolProvider? = nil
    ) {
        customEmbeddingsDirectoryURL = embeddingsDirectoryURL
        self.settingsProvider = settingsProvider ?? Self.defaultSettingsProvider?()
        self.isBenchRunningProvider = isBenchRunningProvider ?? Self.defaultIsBenchRunningProvider ?? { false }
        load()
    }

    // MARK: - Persistence

    private var storeURL: URL {
        embeddingsDirectoryURL.appendingPathComponent("index.json")
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return }
        do {
            let data = try Data(contentsOf: storeURL)
            let store = try JSONDecoder().decode(IndexStore.self, from: data)
            chunks = store.chunks
            totalChunks = chunks.count
            indexedTargetIDs = Set(store.chunks.map(\.targetID))
        } catch {
            lastError = SemanticIndexError.loadFailed(error.localizedDescription).localizedDescription
        }
    }

    /// Encoding the huge chunks array to JSON and writing it to disk freezes the main
    /// thread for seconds at the hundreds-of-MB scale. Use a fire-and-forget approach that
    /// takes a snapshot and dispatches to the background so the UI isn't blocked. Since this
    /// runs every 100 chunks, in theory a race could let a stale snapshot win, but the
    /// immediately following save overwrites it with the correct state, so the harm is negligible.
    private func save() {
        let snapshot = chunks
        let url = storeURL
        let dir = embeddingsDirectoryURL
        Task.detached(priority: .utility) { [weak self] in
            do {
                if !FileManager.default.fileExists(atPath: dir.path) {
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                let store = IndexStore(version: 1, chunks: snapshot)
                let data = try JSONEncoder().encode(store)
                try data.write(to: url, options: .atomic)
            } catch {
                let message = SemanticIndexError.saveFailed(error.localizedDescription).localizedDescription
                await MainActor.run { [weak self] in
                    self?.lastError = message
                }
            }
        }
    }

    // MARK: - Indexing

    public func indexTarget(_ target: ExplorationTarget) async {
        guard !isIndexing else { return }
        // During benchmark runs we keep chatting while llama-server's prompt cache stays
        // warm, so avoid GPU contention from the embedding API. Rejecting here on the
        // service side provides defense-in-depth even if the UI fails to disable it.
        if isBenchRunningProvider() {
            lastError = SemanticIndexError.benchRunning.localizedDescription
            return
        }
        guard EmbeddingServerService.shared.status == .running else {
            lastError = SemanticIndexError.serverNotRunning.localizedDescription
            return
        }
        isIndexing = true
        indexingTargetName = target.name
        progress.reset()
        resetPendingProgress()
        lastError = nil
        defer {
            isIndexing = false
            indexingTargetName = nil
            progress.reset()
            resetPendingProgress()
        }

        // Build a content hash → vector cache from existing chunks up front. On a
        // reindex after a branch switch etc., chunks with identical content can skip embed.
        let hashCache = buildHashCache()

        chunks.removeAll { $0.targetID == target.id }

        let rootURL = URL(fileURLWithPath: PathResolver.expandTilde(target.path))
        // collectFiles synchronously waits on git ls-files via waitUntilExit(), which
        // freezes the main thread for seconds on large repos. Offload to the background.
        let files = await Task.detached(priority: .utility) {
            Self.collectFilesNonIsolated(under: rootURL)
        }.value

        progress.setFilesTotal(files.count)
        var newChunks: [IndexedChunk] = []
        var sinceLastSave = 0
        for (idx, fileURL) in files.enumerated() {
            if Task.isCancelled { break }
            pendingProgress = Double(idx) / Double(max(files.count, 1))
            pendingFilesDone = idx
            pendingCurrentFile = relativePath(from: rootURL, to: fileURL)
            publishPendingProgress()
            do {
                let chunksFromFile = try await indexFile(
                    fileURL: fileURL,
                    rootURL: rootURL,
                    targetID: target.id,
                    cache: hashCache
                )
                newChunks.append(contentsOf: chunksFromFile)
                pendingChunkCount += chunksFromFile.count
                sinceLastSave += chunksFromFile.count
                // Intermediate save every 100 chunks so progress survives a crash or
                // force-quit on a large repo.
                if sinceLastSave >= 100 {
                    chunks.append(contentsOf: newChunks)
                    totalChunks = chunks.count
                    indexedTargetIDs.insert(target.id)
                    save()
                    newChunks.removeAll(keepingCapacity: true)
                    sinceLastSave = 0
                }
            } catch {
                // Don't stop the whole run on a single file's failure. Record only the last error.
                lastError = "\(fileURL.lastPathComponent): \(error.localizedDescription)"
                continue
            }
        }
        pendingFilesDone = files.count
        publishPendingProgress(force: true)

        chunks.append(contentsOf: newChunks)
        totalChunks = chunks.count
        indexedTargetIDs.insert(target.id)
        save()
        // Persist the durable hash cache too. Pays off on the next branch round-trip.
        EmbeddingCacheService.shared.save()

        // Refresh so the janitor can spin up its watcher right after indexing completes.
        // Without this, up to 30 seconds of file changes could be missed.
        IndexJanitorService.shared.refresh()
    }

    /// Incremental API that reindexes only the file changes detected via FSEvents.
    /// Called by `IndexJanitorService` while idle. Mutually exclusive with a full `indexTarget`.
    /// - Parameters:
    ///   - urls: absolute paths to reindex
    ///   - target: the target they belong to
    ///   - shouldContinue: continuation check invoked just before each file is processed.
    ///     Returning `false` cancels the rest and bails out (used to detect chat streaming start).
    ///   - onProgress: notification invoked when each file's processing starts. Used for UI updates.
    /// The return value is the list of URLs left unprocessed after an interruption. If
    /// `shouldContinue` returns false partway through or Task.isCancelled becomes true, the
    /// URLs from that point onward are returned. The caller (janitor) is responsible for
    /// putting them back into the dirty queue to reprocess on the next tick. Returns `[]` on
    /// full completion, and the original `urls` unchanged when start is rejected
    /// (= nothing was processed, so all can be re-queued).
    @discardableResult
    public func reindexFiles(
        _ urls: [URL],
        in target: ExplorationTarget,
        shouldContinue: @MainActor () -> Bool = { true },
        onProgress: (@MainActor (URL) -> Void)? = nil
    ) async -> [URL] {
        guard !isIndexing, !isReindexingIncremental else { return urls }
        // During benchmark runs, avoid GPU contention from embedding calls (= don't start).
        // The janitor-driven incremental reindex is a user-invisible path, but it would
        // pollute the benchmark samples, so reject it too. Return the original URL list
        // unchanged so it gets re-queued.
        if isBenchRunningProvider() { return urls }
        guard !urls.isEmpty else { return [] }
        isReindexingIncremental = true
        defer { isReindexingIncremental = false }

        // Use the hash cache for incremental reindex too. For example, if a file is edited
        // and reverted, the old and new chunk hashes match, so zero embed calls are needed.
        let hashCache = buildHashCache()

        let rootURL = URL(fileURLWithPath: PathResolver.expandTilde(target.path))
        var produced: [IndexedChunk] = []
        var unprocessed: [URL] = []
        for (idx, fileURL) in urls.enumerated() {
            if Task.isCancelled || !shouldContinue() {
                // Return all remaining URLs to the caller for re-queuing. Without this, a
                // mid-run interruption after the janitor emptied dirty would silently drop
                // the file change history.
                unprocessed = Array(urls[idx...])
                break
            }
            onProgress?(fileURL)

            let relPath = relativePath(from: rootURL, to: fileURL)
            // Remove existing chunks (to handle deleted files too, always purge old chunks
            // regardless of whether a new embed happens).
            chunks.removeAll { $0.targetID == target.id && $0.relativePath == relPath }

            // Don't touch paths excluded by the collect side (e.g. under build/) during
            // reindex either. Without this, there's a loophole where the old chunk is removed
            // but the file is still on disk, so it immediately re-embeds and revives. This also
            // matches what catchup intends to remove.
            let components = relPath.split(separator: "/").map(String.init)
            if components.contains(where: { Self.ignoredDirectoryNames.contains($0) }) {
                continue
            }

            // Re-embed if the file still exists. For a deleted file, finish after removal only.
            guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            do {
                let chunksFromFile = try await indexFile(
                    fileURL: fileURL,
                    rootURL: rootURL,
                    targetID: target.id,
                    cache: hashCache
                )
                produced.append(contentsOf: chunksFromFile)
            } catch {
                lastError = "\(fileURL.lastPathComponent): \(error.localizedDescription)"
                continue
            }
        }

        chunks.append(contentsOf: produced)
        totalChunks = chunks.count
        save()
        EmbeddingCacheService.shared.save()
        return unprocessed
    }

    /// On app launch / right after a target is reindexed, compare the current disk state
    /// against the held chunks' mtimes to detect files that changed while the app was down,
    /// were newly added, or were deleted. Does no actual reindex; returns the array of target
    /// URLs so the caller can enqueue them into `IndexJanitorService`'s dirty queue to be
    /// processed via the normal idle path.
    /// - Heavy (scans files on large repos), so call it detached.
    public func detectStaleFiles(in target: ExplorationTarget) async -> [URL] {
        guard indexedTargetIDs.contains(target.id) else { return [] }
        let rootURL = URL(fileURLWithPath: PathResolver.expandTilde(target.path))

        // Build a per-file (representative) mtime from the chunks tied to this target.
        // Chunks within the same file should share an mtime, but adopt the max value so it
        // holds up even if consistency is broken.
        var storedMtime: [String: TimeInterval] = [:]
        for chunk in chunks where chunk.targetID == target.id {
            if let mtime = chunk.fileMtime {
                let current = storedMtime[chunk.relativePath] ?? 0
                if mtime > current { storedMtime[chunk.relativePath] = mtime }
            } else if storedMtime[chunk.relativePath] == nil {
                // Old chunks without a stored mtime are reevaluation candidates regardless,
                // so insert 0 to force them to be treated as changed downstream.
                storedMtime[chunk.relativePath] = 0
            }
        }

        let snapshot = storedMtime
        let files = await Task.detached(priority: .utility) {
            Self.collectFilesNonIsolated(under: rootURL)
        }.value

        var stale: [URL] = []
        var seenPaths: Set<String> = []
        for fileURL in files {
            let rel = relativePath(from: rootURL, to: fileURL)
            seenPaths.insert(rel)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                  let date = attrs[.modificationDate] as? Date
            else {
                // For files whose attributes can't be read, treat as changed and re-embed.
                stale.append(fileURL)
                continue
            }
            let currentMtime = date.timeIntervalSince1970
            if let stored = snapshot[rel] {
                // Matching mtime means unchanged.
                if abs(stored - currentMtime) < 0.001 { continue }
                stale.append(fileURL)
            } else {
                // No existing chunk = new file.
                stale.append(fileURL)
            }
        }

        // Deletion detection: an existing chunk's path is no longer on disk → reindex (to delete).
        for path in snapshot.keys where !seenPaths.contains(path) {
            stale.append(rootURL.appendingPathComponent(path))
        }
        return stale
    }

    /// Targets with at least one chunk; `indexedTargetIDs` also holds targets
    /// whose indexing produced nothing.
    public var targetIDsWithChunks: Set<UUID> {
        Set(chunks.lazy.map(\.targetID))
    }

    public func removeTarget(_ target: ExplorationTarget) {
        chunks.removeAll { $0.targetID == target.id }
        indexedTargetIDs.remove(target.id)
        totalChunks = chunks.count
        save()
    }

    public func clearAll() {
        chunks.removeAll()
        indexedTargetIDs.removeAll()
        totalChunks = 0
        save()
    }

    private func indexFile(
        fileURL: URL,
        rootURL: URL,
        targetID: UUID,
        cache: [String: [Float]] = [:]
    ) async throws -> [IndexedChunk] {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        if let size = attrs[.size] as? Int, size > Self.maxFileBytes { return [] }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970

        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        // Binary detection (skip if a NUL byte appears in the first 8KB).
        let head = data.prefix(8192)
        if head.contains(0) { return [] }
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        let lines = text.components(separatedBy: "\n")
        let relPath = relativePath(from: rootURL, to: fileURL)

        var chunks: [IndexedChunk] = []
        var lineStart = 0
        while lineStart < lines.count {
            try Task.checkCancellation()
            let lineEnd = min(lineStart + Self.chunkLines, lines.count)
            let chunkLines = Array(lines[lineStart ..< lineEnd])
            let chunkText = chunkLines.joined(separator: "\n")
            if chunkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lineStart += Self.chunkLines - Self.overlapLines
                continue
            }
            // Chunks over the limit (minified JS / base64 etc.) can stall the embedding
            // server, so skip them. Prioritize protecting the indexing as a whole.
            if chunkText.count > Self.maxChunkChars {
                lineStart += Self.chunkLines - Self.overlapLines
                if lineEnd >= lines.count { break }
                continue
            }
            // Content hash cache — 3-tier:
            //   1. argument cache (within current session, built from existing chunks) ← fastest
            //   2. EmbeddingCacheService (persistent global, for branch round-trips) ← fast
            //   3. query the embedding server ← 100ms/chunk
            // Hit rate is high across branch switches, reverts, and worktrees.
            let hash = Self.sha256(chunkText)
            let vector: [Float]
            if let cached = cache[hash] {
                vector = cached
            } else if let persisted = EmbeddingCacheService.shared.get(hash) {
                vector = persisted
            } else {
                vector = try await embed(chunkText)
                EmbeddingCacheService.shared.put(hash, vector: vector)
            }
            let chunk = IndexedChunk(
                id: UUID(),
                targetID: targetID,
                relativePath: relPath,
                absolutePath: fileURL.path,
                startLine: lineStart + 1,
                endLine: lineEnd,
                content: chunkText,
                vector: vector,
                contentHash: hash,
                fileMtime: mtime
            )
            chunks.append(chunk)
            lineStart += Self.chunkLines - Self.overlapLines
            if lineEnd >= lines.count { break }
        }
        return chunks
    }

    /// Build a `contentHash → vector` dictionary from all existing chunks. Building it once
    /// and passing it before calling `indexFile` lets embed calls be skipped via O(N) lookup.
    /// Not filtered by target so it can be shared across targets (reused when another target
    /// has the same file content).
    private func buildHashCache() -> [String: [Float]] {
        var cache: [String: [Float]] = [:]
        cache.reserveCapacity(chunks.count)
        for chunk in chunks {
            guard let hash = chunk.contentHash else { continue }
            if cache[hash] == nil {
                cache[hash] = chunk.vector
            }
        }
        return cache
    }

    /// Returns SHA256 as a hex string. CryptoKit requires macOS 10.15+.
    public nonisolated static func sha256(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Search

    /// Returns chunks relevant to `query`. Used by auto-RAG injection and the
    /// semantic_search tool.
    /// - `minScore`: lower-bound score (cosine similarity). Anything below is discarded. In
    ///   auto-RAG, noise crowds out the context, so this is meant to be stricter than the
    ///   `semantic_search` tool (default 0).
    /// - `maxPerFile`: cap on chunks adopted from the same file. Prevents adjacent chunks
    ///   within one file from monopolizing the top and skewing results.
    /// - `mergeAdjacent`: whether to merge chunks with nearby line ranges (gap ≤ 5) within
    ///   the same file into one. Reduces the count when injecting into auto-RAG.
    /// - `excluding`: drops chunks before ranking, so that others take their place in `k`.
    public func search(
        query: String,
        k: Int = 10,
        targetIDs: Set<UUID>? = nil,
        minScore: Float = 0,
        maxPerFile: Int = .max,
        mergeAdjacent: Bool = false,
        excluding isExcluded: ((IndexedChunk) -> Bool)? = nil
    ) async throws -> [SearchResult] {
        guard !chunks.isEmpty else { return [] }
        let queryVec = try await embed(query)

        var scored: [(IndexedChunk, Float)] = []
        for chunk in chunks {
            if let targetIDs, !targetIDs.contains(chunk.targetID) { continue }
            if let isExcluded, isExcluded(chunk) { continue }
            let score = cosineSimilarity(queryVec, chunk.vector)
            if score < minScore { continue }
            scored.append((chunk, score))
        }
        // Swift's standard `sort` is unstable, so the prefix(k) boundary wobbles per run
        // when scores tie. To ensure auto-RAG reproducibility, stabilize with a composite
        // key of (score desc, absolutePath asc, startLine asc).
        scored.sort(by: Self.searchOrdering)

        // Processing order is **merge → cap → prefix(k)**:
        // If the per-file cap is applied before merging adjacent chunks, a strict cap like
        // `maxPerFile=1` discards merge candidates from the start, effectively disabling
        // mergeAdjacent. Merging first collapses adjacent chunks of the same file into one
        // merged result, narrowing the cap's targets to just "same-file chunks at distant positions".
        let merged = mergeAdjacent ? mergeAdjacentChunks(scored) : scored

        // Suppress same-file dominance: adopt up to `maxPerFile` per file. `merged` is
        // already score-descending, so picking from the top yields each file's top N.
        var perFileCount: [String: Int] = [:]
        var capped: [(IndexedChunk, Float)] = []
        for entry in merged {
            let cnt = perFileCount[entry.0.absolutePath] ?? 0
            if cnt >= maxPerFile { continue }
            perFileCount[entry.0.absolutePath] = cnt + 1
            capped.append(entry)
            if capped.count >= k { break }
        }

        let top = capped.prefix(k)
        return top.map { chunk, score in
            SearchResult(
                score: score,
                relativePath: chunk.relativePath,
                absolutePath: chunk.absolutePath,
                startLine: chunk.startLine,
                endLine: chunk.endLine,
                content: chunk.content
            )
        }
    }

    /// Merges chunks within the same `absolutePath` whose line ranges are adjacent (gap ≤ 5).
    /// The merged score is the max score of the constituent chunks (= preserves original rank);
    /// content is concatenated in line order with duplicate lines removed.
    private func mergeAdjacentChunks(
        _ entries: [(IndexedChunk, Float)]
    ) -> [(IndexedChunk, Float)] {
        guard !entries.isEmpty else { return entries }
        // Group by file, sort by start line, then concatenate based on adjacency check.
        var byPath: [String: [(IndexedChunk, Float)]] = [:]
        for entry in entries {
            byPath[entry.0.absolutePath, default: []].append(entry)
        }
        var output: [(IndexedChunk, Float)] = []
        for (_, group) in byPath {
            let sorted = group.sorted { $0.0.startLine < $1.0.startLine }
            var current: (IndexedChunk, Float)?
            for next in sorted {
                if let cur = current {
                    let gap = next.0.startLine - cur.0.endLine - 1
                    if gap <= 5, next.0.startLine >= cur.0.startLine {
                        // Concatenate: score is the max, extend the line range, concatenate
                        // content line-wise with duplicates removed. `IndexedChunk` is
                        // immutable, so build a new one. Reuse one side's vector (unused at
                        // the search stage).
                        let mergedScore = max(cur.1, next.1)
                        let mergedEndLine = max(cur.0.endLine, next.0.endLine)
                        let mergedContent = mergeContents(
                            firstContent: cur.0.content,
                            firstStartLine: cur.0.startLine,
                            secondContent: next.0.content,
                            secondStartLine: next.0.startLine
                        )
                        let merged = IndexedChunk(
                            id: cur.0.id,
                            targetID: cur.0.targetID,
                            relativePath: cur.0.relativePath,
                            absolutePath: cur.0.absolutePath,
                            startLine: cur.0.startLine,
                            endLine: mergedEndLine,
                            content: mergedContent,
                            vector: cur.0.vector,
                            contentHash: cur.0.contentHash,
                            fileMtime: cur.0.fileMtime
                        )
                        current = (merged, mergedScore)
                    } else {
                        output.append(cur)
                        current = next
                    }
                } else {
                    current = next
                }
            }
            if let cur = current {
                output.append(cur)
            }
        }
        // After merging, order by **score descending**. Ordering by original index causes a
        // bug where a low-score leading chunk that absorbed a high-score follower (raising
        // mergedScore) gets placed lower and the merged result that should rank high is
        // dropped by prefix(k). Use score directly as the rank basis, and stabilize with
        // `searchOrdering`'s composite key to suppress unstable-sort boundary wobble.
        output.sort(by: Self.searchOrdering)
        return output
    }

    /// Composite ordering of (score desc, absolutePath asc, startLine asc). Since Swift's
    /// standard `sort` is unstable, this fully determines the order so tied search results
    /// don't waver at the `prefix(k)` boundary. Required because per-run reproducibility is
    /// needed for auto-RAG injection and `semantic_search` tool output.
    private static func searchOrdering(
        _ lhs: (IndexedChunk, Float),
        _ rhs: (IndexedChunk, Float)
    ) -> Bool {
        if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
        if lhs.0.absolutePath != rhs.0.absolutePath {
            return lhs.0.absolutePath < rhs.0.absolutePath
        }
        return lhs.0.startLine < rhs.0.startLine
    }

    /// Concatenates two contents that may partially overlap in line range, deduplicating
    /// line-wise. `firstStartLine` / `secondStartLine` are each content's first line number.
    ///
    /// The line-number semantics must match `indexFile()`. `indexFile()` builds chunks by
    /// mapping the element count of `text.components(separatedBy: "\n")` directly to
    /// `endLine - startLine` (counting the empty-string element produced by a trailing
    /// newline as one line too). Correcting for that here would instead misalign the line
    /// range and fail to drop duplicate lines.
    /// Example: for a file `"a\nb\n"`, indexFile chunks it as `["a", "b", ""]` (3 elements)
    /// with startLine=1, endLine=3. mergeContents matches that by using `firstLines.count` as is.
    private func mergeContents(
        firstContent: String,
        firstStartLine: Int,
        secondContent: String,
        secondStartLine: Int
    ) -> String {
        let firstLines = firstContent.components(separatedBy: "\n")
        let secondLines = secondContent.components(separatedBy: "\n")
        let firstEndLine = firstStartLine + firstLines.count - 1
        if secondStartLine > firstEndLine {
            // If there's a gap, just join (the gap lines are lost, but that's fine for UI display).
            return firstContent + "\n" + secondContent
        }
        // Overlap range: secondStartLine ... firstEndLine
        let dropFromSecond = firstEndLine - secondStartLine + 1
        guard dropFromSecond < secondLines.count else { return firstContent }
        let tail = secondLines.dropFirst(dropFromSecond).joined(separator: "\n")
        return firstContent + "\n" + tail
    }

    // MARK: - Embedding HTTP API

    private func embed(_ text: String) async throws -> [Float] {
        let url = URL(string: "http://127.0.0.1:\(EmbeddingServerService.port)/v1/embeddings")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["input": text, "model": "embedding"]
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        let (data, response) = try await Self.session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
            // On a 500, llama-server includes a concrete reason in the response body
            // (e.g. `exceeds maximum context size`), so extract it and show it to the user.
            // Makes root-causing far easier.
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            let reason = extractServerErrorReason(from: bodyText) ?? bodyText.prefix(200).description
            let detail = reason.isEmpty ? "" : ": \(reason)"
            throw SemanticIndexError.serverError(statusCode: http.statusCode, message: " (chars=\(text.count))\(detail)")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataArr = json["data"] as? [[String: Any]],
              let first = dataArr.first,
              let embeddingArr = first["embedding"] as? [Double]
        else {
            throw SemanticIndexError.embeddingsParseFailed
        }
        return embeddingArr.map { Float($0) }
    }

    /// Extracts the `message` field from llama-server's 500 JSON error body.
    /// Example: `{"error":{"code":500,"message":"...","type":"..."}}`
    private func extractServerErrorReason(from body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
            return msg
        }
        if let msg = json["message"] as? String { return msg }
        return nil
    }

    // MARK: - Helpers

    private func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        var na: Float = 0
        var nb: Float = 0
        for i in 0 ..< a.count {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let denom = sqrt(na) * sqrt(nb)
        return denom > 0 ? dot / denom : 0
    }

    private func relativePath(from root: URL, to file: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let filePath = file.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if filePath.hasPrefix(prefix) {
            return String(filePath.dropFirst(prefix.count))
        }
        return filePath
    }

    /// Version callable from both the main thread and the background. Marked nonisolated
    /// since it touches no global state, so it can be called from Task.detached.
    public nonisolated static func collectFilesNonIsolated(under root: URL) -> [URL] {
        // Worktrees nested under the parent repo (e.g. `.claude/worktrees/feature-x`) are
        // meant to be indexed independently as separate targets, so exclude them when
        // collecting the parent repo. Including them would explode embeds to (worktree count
        // × the same file content).
        let nestedWorktrees = nestedWorktreePathsNonIsolated(under: root)
        if let gitFiles = gitTrackedFilesNonIsolated(under: root, excluding: nestedWorktrees) {
            return gitFiles
        }
        return fallbackFileWalkNonIsolated(under: root, excluding: nestedWorktrees)
    }

    /// Runs `git worktree list --porcelain` and returns, as a Set, the paths of worktrees
    /// nested under `root`. `root` itself is of course excluded.
    /// Example output:
    /// ```
    /// worktree /Users/x/myrepo
    /// HEAD abc123
    /// branch refs/heads/main
    ///
    /// worktree /Users/x/myrepo/.claude/worktrees/feature-x
    /// HEAD def456
    /// branch refs/heads/feature-x
    /// ```
    public nonisolated static func nestedWorktreePathsNonIsolated(under root: URL) -> Set<String> {
        let gitDir = root.appendingPathComponent(".git")
        guard FileManager.default.fileExists(atPath: gitDir.path) else { return [] }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["-C", root.path, "worktree", "list", "--porcelain"]
        let stdout = Pipe()
        proc.standardOutput = stdout
        proc.standardError = Pipe()

        do {
            try proc.run()
        } catch {
            return []
        }
        // As with `git ls-files`, read first then wait for exit to avoid a Pipe deadlock.
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return [] }
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        let rootPath = root.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var result: Set<String> = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            // Pick up only the leading `worktree <path>` line of each worktree block.
            guard line.hasPrefix("worktree ") else { continue }
            let path = String(line.dropFirst("worktree ".count))
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            if standardized == rootPath { continue } // exclude self
            if standardized.hasPrefix(rootPrefix) {
                result.insert(standardized)
            }
        }
        return result
    }

    /// Gets the list of "tracked + untracked but not gitignored" files via
    /// `git ls-files -co --exclude-standard`. Respects .gitignore / .git/info/exclude /
    /// global gitignore all. Files under paths in `excluding` are excluded (nested worktrees etc.).
    public nonisolated static func gitTrackedFilesNonIsolated(under root: URL, excluding: Set<String> = []) -> [URL]? {
        let gitDir = root.appendingPathComponent(".git")
        guard FileManager.default.fileExists(atPath: gitDir.path) else { return nil }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["-C", root.path, "ls-files", "-co", "--exclude-standard"]
        let stdout = Pipe()
        proc.standardOutput = stdout
        proc.standardError = Pipe()

        do {
            try proc.run()
        } catch {
            return nil
        }
        // Calling `waitUntilExit()` first causes the classic deadlock: the moment git's
        // output exceeds the Pipe buffer (64KB), git blocks on write while we block waiting
        // for exit. This reliably reproduces on repos with thousands of files, so drain via
        // `readDataToEndOfFile()` first, then wait for exit.
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }

        guard let text = String(data: data, encoding: .utf8) else { return nil }

        // Build path prefixes for nested worktrees (with a trailing `/`). Always insert the
        // `/` so the `hasPrefix` check doesn't falsely match `/Users/x/repo-foo` as a prefix
        // of `/Users/x/repo`.
        let excludePrefixes = excluding.map { $0.hasSuffix("/") ? $0 : $0 + "/" }

        var files: [URL] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let relPath = String(line)
            let url = root.appendingPathComponent(relPath)
            let ext = url.pathExtension.lowercased()
            guard Self.allowedExtensions.contains(ext) else { continue }
            // Skip under nested worktrees since they're meant to be handled as separate targets.
            let stdPath = url.standardizedFileURL.path
            if excludePrefixes.contains(where: { stdPath.hasPrefix($0) }) {
                continue
            }
            // Safety net for cases where a per-module `build/` etc. got accidentally tracked
            // or missed by .gitignore. Exclude if any path component is in ignoredDirectoryNames.
            let components = relPath.split(separator: "/").map(String.init)
            if components.contains(where: { Self.ignoredDirectoryNames.contains($0) }) {
                continue
            }
            // `git ls-files -o` can also return untracked submodule paths, so check actual
            // file existence just in case.
            if FileManager.default.fileExists(atPath: url.path) {
                files.append(url)
            }
        }
        return files
    }

    public nonisolated static func fallbackFileWalkNonIsolated(under root: URL, excluding: Set<String> = []) -> [URL] {
        // Skip the entire subtree when a path in `excluding` is reached. Normalize by trailing `/`.
        let excludePaths: Set<String> = Set(excluding.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 })
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var files: [URL] = []
        while let url = enumerator.nextObject() as? URL {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if values?.isDirectory == true {
                let stdPath = url.standardizedFileURL.path
                if Self.ignoredDirectoryNames.contains(url.lastPathComponent) || excludePaths.contains(stdPath) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            let ext = url.pathExtension.lowercased()
            if Self.allowedExtensions.contains(ext) {
                files.append(url)
            }
        }
        return files
    }
}

// MARK: - Models

public struct IndexedChunk: Codable, Sendable {
    public let id: UUID
    public let targetID: UUID
    public let relativePath: String
    public let absolutePath: String
    public let startLine: Int
    public let endLine: Int
    public let content: String
    public let vector: [Float]
    /// SHA256 (hex) of the chunk body. For the content hash cache — if a chunk with
    /// identical content is already indexed, the vector is reused and no embed call is
    /// needed. Optional for compatibility with old data; nil chunks are treated as a cache
    /// miss and kept until re-embedded.
    public let contentHash: String?
    /// The file's mtime at ingest time (epoch seconds). Used by launch-time catchup to detect
    /// files that changed while the app was down. Optional for compatibility with old data.
    public let fileMtime: TimeInterval?

    public init(
        id: UUID,
        targetID: UUID,
        relativePath: String,
        absolutePath: String,
        startLine: Int,
        endLine: Int,
        content: String,
        vector: [Float],
        contentHash: String? = nil,
        fileMtime: TimeInterval? = nil
    ) {
        self.id = id
        self.targetID = targetID
        self.relativePath = relativePath
        self.absolutePath = absolutePath
        self.startLine = startLine
        self.endLine = endLine
        self.content = content
        self.vector = vector
        self.contentHash = contentHash
        self.fileMtime = fileMtime
    }

    public init(from decoder: Decoder) throws {
        // To decode old JSON (without contentHash / fileMtime), allow nil for the new fields
        // via `decodeIfPresent`.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        targetID = try c.decode(UUID.self, forKey: .targetID)
        relativePath = try c.decode(String.self, forKey: .relativePath)
        absolutePath = try c.decode(String.self, forKey: .absolutePath)
        startLine = try c.decode(Int.self, forKey: .startLine)
        endLine = try c.decode(Int.self, forKey: .endLine)
        content = try c.decode(String.self, forKey: .content)
        vector = try c.decode([Float].self, forKey: .vector)
        contentHash = try c.decodeIfPresent(String.self, forKey: .contentHash)
        fileMtime = try c.decodeIfPresent(TimeInterval.self, forKey: .fileMtime)
    }
}

public struct SearchResult: Sendable {
    public let score: Float
    public let relativePath: String
    public let absolutePath: String
    public let startLine: Int
    public let endLine: Int
    public let content: String

    public init(
        score: Float,
        relativePath: String,
        absolutePath: String,
        startLine: Int,
        endLine: Int,
        content: String
    ) {
        self.score = score
        self.relativePath = relativePath
        self.absolutePath = absolutePath
        self.startLine = startLine
        self.endLine = endLine
        self.content = content
    }
}

private struct IndexStore: Codable {
    let version: Int
    let chunks: [IndexedChunk]
}
