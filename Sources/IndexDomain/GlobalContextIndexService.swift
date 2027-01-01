import Foundation
import Model
import ServerManagement
import Utility

public enum GlobalContextIndexError: LocalizedError, Equatable, Sendable {
    case loadFailed(String)
    case saveFailed(String)
    case serverNotRunning
    case embeddingsParseFailed
    case httpError(Int)

    /// Localization hook. The app target installs an `L10n`-backed renderer at
    /// launch; this module can't reach the app's string catalog, so it ships the
    /// English text below as the fallback.
    public nonisolated(unsafe) static var messageProvider: (@Sendable (GlobalContextIndexError) -> String?)?

    public var errorDescription: String? {
        if let localized = Self.messageProvider?(self) { return localized }
        switch self {
        case let .loadFailed(detail):
            return "Failed to load global context index: \(detail)"
        case let .saveFailed(detail):
            return "Failed to save global context index: \(detail)"
        case .serverNotRunning:
            return "Semantic search server is not running"
        case .embeddingsParseFailed:
            return "Failed to parse the embeddings response"
        case let .httpError(code):
            return "HTTP \(code)"
        }
    }
}

/// Service that builds an embedding index of project-wide instruction files
/// like CLAUDE.md / AGENTS.md and preassembly-injects only the parts relevant
/// to the user prompt into that turn's system prompt.
///
/// Simply putting the whole text in the system prompt every turn would eat up
/// the local LLM's limited context, so we inject only the minimal set of
/// chunks above a relevance-score threshold.
@MainActor
public final class GlobalContextIndexService: ObservableObject {
    public static var shared: GlobalContextIndexService {
        get {
            if let instance = _shared { return instance }
            let instance = GlobalContextIndexService()
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: GlobalContextIndexService?

    public nonisolated(unsafe) static var defaultSettingsProvider: (@MainActor @Sendable () -> any AppSettingsProviding)?

    public var settingsProvider: (any AppSettingsProviding)?
    public var customEmbeddingsDirectoryURL: URL?

    public var embeddingsDirectoryURL: URL {
        if let dir = customEmbeddingsDirectoryURL { return dir }
        if let sp = settingsProvider ?? Self.defaultSettingsProvider?() {
            return PathResolver.embeddingsDirectoryURL(for: sp.settings)
        }
        return PathResolver.embeddingsDirectoryURL(for: AppSettings.default)
    }

    /// Fixed UUID tied to the global (~/.claude/) file set.
    public nonisolated static let globalScopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// Lines per chunk (smaller than for code, since CLAUDE.md is prose-leaning).
    private static let chunkLines = 30
    private static let overlapLines = 5
    private static let maxFileBytes = 200 * 1024
    private static let maxChunkChars = 12 * 1024
    public nonisolated static let supportedFileNames: [String] = ["CLAUDE.md", "AGENTS.md"]

    /// A URLSession with timeouts dedicated to the embedding server.
    /// `URLSession.shared`'s default `timeoutIntervalForResource` (7 days)
    /// would mean effectively waiting forever if the server stalls mid-response,
    /// so cut it off at 30 seconds.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    @Published public private(set) var globalIndexed: Bool = false
    @Published public private(set) var indexedTargetIDs: Set<UUID> = []
    @Published public private(set) var totalChunks: Int = 0
    @Published public private(set) var isIndexing: Bool = false
    @Published public private(set) var lastError: String?

    private var chunks: [ContextChunk] = []

    public init(
        embeddingsDirectoryURL: URL? = nil,
        settingsProvider: (any AppSettingsProviding)? = nil
    ) {
        customEmbeddingsDirectoryURL = embeddingsDirectoryURL
        self.settingsProvider = settingsProvider ?? Self.defaultSettingsProvider?()
        load()
    }

    // MARK: - Persistence

    private var storeURL: URL {
        embeddingsDirectoryURL.appendingPathComponent("global_context.json")
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return }
        do {
            let data = try Data(contentsOf: storeURL)
            let store = try JSONDecoder().decode(ContextStore.self, from: data)
            chunks = store.chunks
            recomputeAggregates()
        } catch {
            lastError = GlobalContextIndexError.loadFailed(error.localizedDescription).localizedDescription
        }
    }

    /// Like SemanticIndexService's save(), offloads JSON encoding + writing to
    /// the background. CLAUDE.md alone is small, but the index can get fairly
    /// heavy once global + many projects accumulate, so we mirror the approach
    /// to be safe.
    private func save() {
        let snapshot = chunks
        let url = storeURL
        let dir = embeddingsDirectoryURL
        Task.detached(priority: .utility) { [weak self] in
            do {
                if !FileManager.default.fileExists(atPath: dir.path) {
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                let store = ContextStore(version: 1, chunks: snapshot)
                let data = try JSONEncoder().encode(store)
                try data.write(to: url, options: .atomic)
            } catch {
                let message = GlobalContextIndexError.saveFailed(error.localizedDescription).localizedDescription
                await MainActor.run { [weak self] in
                    self?.lastError = message
                }
            }
        }
    }

    private func recomputeAggregates() {
        totalChunks = chunks.count
        indexedTargetIDs = Set(chunks.compactMap {
            if case let .project(id) = $0.scope { return id }
            return nil
        })
        globalIndexed = chunks.contains(where: { $0.scope == .global })
    }

    // MARK: - Indexing

    /// Indexes `~/.claude/CLAUDE.md` and `~/.claude/AGENTS.md`.
    /// Overwrites even if already indexed (re-index).
    public func indexGlobal() async {
        guard !isIndexing else { return }
        guard EmbeddingServerService.shared.status == .running else {
            lastError = GlobalContextIndexError.serverNotRunning.localizedDescription
            return
        }
        isIndexing = true
        defer {
            isIndexing = false
        }

        chunks.removeAll(where: { $0.scope == .global })

        let homeDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude")
        var newChunks: [ContextChunk] = []
        for fileName in Self.supportedFileNames {
            let url = homeDir.appendingPathComponent(fileName)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                let chunksFromFile = try await indexFile(fileURL: url, scope: .global, label: fileName)
                newChunks.append(contentsOf: chunksFromFile)
            } catch {
                continue
            }
        }
        chunks.append(contentsOf: newChunks)
        recomputeAggregates()
        save()
    }

    /// Indexes `<target.path>/CLAUDE.md` and `.../AGENTS.md`.
    public func indexTarget(_ target: ExplorationTarget) async {
        guard !isIndexing else { return }
        guard EmbeddingServerService.shared.status == .running else {
            lastError = GlobalContextIndexError.serverNotRunning.localizedDescription
            return
        }
        isIndexing = true
        defer {
            isIndexing = false
        }

        chunks.removeAll(where: { $0.scope == .project(target.id) })

        let root = URL(fileURLWithPath: PathResolver.expandTilde(target.path))
        var newChunks: [ContextChunk] = []
        for fileName in Self.supportedFileNames {
            let url = root.appendingPathComponent(fileName)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                let chunksFromFile = try await indexFile(
                    fileURL: url,
                    scope: .project(target.id),
                    label: "\(target.name)/\(fileName)"
                )
                newChunks.append(contentsOf: chunksFromFile)
            } catch {
                continue
            }
        }
        chunks.append(contentsOf: newChunks)
        recomputeAggregates()
        save()
    }

    public func clearAll() {
        chunks.removeAll()
        recomputeAggregates()
        save()
    }

    private func indexFile(fileURL: URL, scope: ContextScope, label: String) async throws -> [ContextChunk] {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        if let size = attrs[.size] as? Int, size > Self.maxFileBytes { return [] }
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        let lines = text.components(separatedBy: "\n")
        var result: [ContextChunk] = []
        var lineStart = 0
        while lineStart < lines.count {
            try Task.checkCancellation()
            let lineEnd = min(lineStart + Self.chunkLines, lines.count)
            let chunkText = lines[lineStart ..< lineEnd].joined(separator: "\n")
            if chunkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lineStart += Self.chunkLines - Self.overlapLines
                continue
            }
            // Skip over-limit chunks since they could stall the embedding
            // server. CLAUDE.md / AGENTS.md usually aren't that long, but just
            // in case.
            if chunkText.count > Self.maxChunkChars {
                lineStart += Self.chunkLines - Self.overlapLines
                if lineEnd >= lines.count { break }
                continue
            }
            let vector = try await embed(chunkText)
            result.append(ContextChunk(
                id: UUID(),
                scope: scope,
                sourceLabel: label,
                sourcePath: fileURL.path,
                startLine: lineStart + 1,
                endLine: lineEnd,
                content: chunkText,
                vector: vector
            ))
            lineStart += Self.chunkLines - Self.overlapLines
            if lineEnd >= lines.count { break }
        }
        return result
    }

    // MARK: - Search

    /// Returns chunks relevant to the given query. Chunks below `threshold`
    /// aren't worth preassembling, so they're excluded. If `allowedTargetIDs`
    /// is specified, restrict to global + those projects. `isExcluded` drops
    /// chunks before ranking, so that others take their place in `topK`.
    public func search(
        query: String,
        topK: Int = 5,
        threshold: Float = 0.5,
        allowedTargetIDs: Set<UUID>? = nil,
        excluding isExcluded: ((ContextChunk) -> Bool)? = nil
    ) async throws -> [GlobalContextResult] {
        let candidates = Self.candidates(chunks, allowedTargetIDs: allowedTargetIDs, excluding: isExcluded)
        guard !candidates.isEmpty else { return [] }
        let queryVec = try await embed(query)
        return Self.rank(candidates, queryVector: queryVec, topK: topK, threshold: threshold)
    }

    nonisolated static func candidates(
        _ chunks: [ContextChunk],
        allowedTargetIDs: Set<UUID>?,
        excluding isExcluded: ((ContextChunk) -> Bool)?
    ) -> [ContextChunk] {
        chunks.filter { chunk in
            if let allowed = allowedTargetIDs, case let .project(id) = chunk.scope, !allowed.contains(id) {
                return false
            }
            return !(isExcluded?(chunk) ?? false)
        }
    }

    nonisolated static func rank(
        _ chunks: [ContextChunk],
        queryVector: [Float],
        topK: Int,
        threshold: Float
    ) -> [GlobalContextResult] {
        var scored: [(ContextChunk, Float)] = []
        for chunk in chunks {
            let score = cosineSimilarity(queryVector, chunk.vector)
            if score >= threshold {
                scored.append((chunk, score))
            }
        }
        scored.sort { $0.1 > $1.1 }
        return scored.prefix(topK).map { chunk, score in
            GlobalContextResult(
                score: score,
                scope: chunk.scope,
                sourceLabel: chunk.sourceLabel,
                startLine: chunk.startLine,
                endLine: chunk.endLine,
                content: chunk.content
            )
        }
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
            throw GlobalContextIndexError.httpError(http.statusCode)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataArr = json["data"] as? [[String: Any]],
              let first = dataArr.first,
              let embeddingArr = first["embedding"] as? [Double]
        else {
            throw GlobalContextIndexError.embeddingsParseFailed
        }
        return embeddingArr.map { Float($0) }
    }

    private nonisolated static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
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
}

// MARK: - Models

public enum ContextScope: Codable, Hashable, Sendable {
    case global
    case project(UUID)

    public enum CodingKeys: String, CodingKey {
        case kind
        case targetID
    }

    public enum Kind: String, Codable {
        case global
        case project
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .global:
            self = .global
        case .project:
            let id = try container.decode(UUID.self, forKey: .targetID)
            self = .project(id)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .global:
            try container.encode(Kind.global, forKey: .kind)
        case let .project(id):
            try container.encode(Kind.project, forKey: .kind)
            try container.encode(id, forKey: .targetID)
        }
    }
}

public struct ContextChunk: Codable, Sendable {
    public let id: UUID
    public let scope: ContextScope
    public let sourceLabel: String
    public let sourcePath: String
    public let startLine: Int
    public let endLine: Int
    public let content: String
    public let vector: [Float]

    public init(
        id: UUID,
        scope: ContextScope,
        sourceLabel: String,
        sourcePath: String,
        startLine: Int,
        endLine: Int,
        content: String,
        vector: [Float]
    ) {
        self.id = id
        self.scope = scope
        self.sourceLabel = sourceLabel
        self.sourcePath = sourcePath
        self.startLine = startLine
        self.endLine = endLine
        self.content = content
        self.vector = vector
    }
}

public struct GlobalContextResult: Sendable {
    public let score: Float
    public let scope: ContextScope
    public let sourceLabel: String
    public let startLine: Int
    public let endLine: Int
    public let content: String

    public init(
        score: Float,
        scope: ContextScope,
        sourceLabel: String,
        startLine: Int,
        endLine: Int,
        content: String
    ) {
        self.score = score
        self.scope = scope
        self.sourceLabel = sourceLabel
        self.startLine = startLine
        self.endLine = endLine
        self.content = content
    }
}

private struct ContextStore: Codable {
    let version: Int
    let chunks: [ContextChunk]
}
