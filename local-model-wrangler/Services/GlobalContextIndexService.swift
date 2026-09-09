import Foundation

/// Service that builds an embedding index of project-wide instruction files
/// like CLAUDE.md / AGENTS.md and preassembly-injects only the parts relevant
/// to the user prompt into that turn's system prompt.
///
/// Simply putting the whole text in the system prompt every turn would eat up
/// the local LLM's limited context, so we inject only the minimal set of
/// chunks above a relevance-score threshold.
@MainActor
final class GlobalContextIndexService: ObservableObject {
    static let shared = GlobalContextIndexService()

    /// Fixed UUID tied to the global (~/.claude/) file set.
    static let globalScopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// Lines per chunk (smaller than for code, since CLAUDE.md is prose-leaning).
    private static let chunkLines = 30
    private static let overlapLines = 5
    private static let maxFileBytes = 200 * 1024
    private static let maxChunkChars = 12 * 1024
    private static let supportedFileNames: [String] = ["CLAUDE.md", "AGENTS.md"]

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

    @Published private(set) var globalIndexed: Bool = false
    @Published private(set) var indexedTargetIDs: Set<UUID> = []
    @Published private(set) var totalChunks: Int = 0
    @Published private(set) var isIndexing: Bool = false
    @Published private(set) var lastError: String?

    private var chunks: [ContextChunk] = []
    private let appSettings = AppSettingsService.shared

    init() {
        load()
    }

    // MARK: - Persistence

    private var storeURL: URL {
        PathResolver.embeddingsDirectoryURL(for: appSettings.settings)
            .appendingPathComponent("global_context.json")
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return }
        do {
            let data = try Data(contentsOf: storeURL)
            let store = try JSONDecoder().decode(ContextStore.self, from: data)
            chunks = store.chunks
            recomputeAggregates()
        } catch {
            lastError = L10n.globalContextErrorLoadFailed(error.localizedDescription)
        }
    }

    /// Like SemanticIndexService's save(), offloads JSON encoding + writing to
    /// the background. CLAUDE.md alone is small, but the index can get fairly
    /// heavy once global + many projects accumulate, so we mirror the approach
    /// to be safe.
    private func save() {
        let snapshot = chunks
        let url = storeURL
        let dir = PathResolver.embeddingsDirectoryURL(for: appSettings.settings)
        Task.detached(priority: .utility) { [weak self] in
            do {
                if !FileManager.default.fileExists(atPath: dir.path) {
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                let store = ContextStore(version: 1, chunks: snapshot)
                let data = try JSONEncoder().encode(store)
                try data.write(to: url, options: .atomic)
            } catch {
                let message = L10n.globalContextErrorSaveFailed(error.localizedDescription)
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
    func indexGlobal() async {
        guard !isIndexing else { return }
        guard EmbeddingServerService.shared.status == .running else {
            lastError = L10n.indexErrorServerNotRunning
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
    func indexTarget(_ target: ExplorationTarget) async {
        guard !isIndexing else { return }
        guard EmbeddingServerService.shared.status == .running else {
            lastError = L10n.indexErrorServerNotRunning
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

    func clearAll() {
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
    /// is specified, restrict to global + those projects.
    func search(
        query: String,
        topK: Int = 5,
        threshold: Float = 0.5,
        allowedTargetIDs: Set<UUID>? = nil
    ) async throws -> [GlobalContextResult] {
        guard !chunks.isEmpty else { return [] }
        let queryVec = try await embed(query)

        var scored: [(ContextChunk, Float)] = []
        for chunk in chunks {
            if let allowed = allowedTargetIDs, case let .project(id) = chunk.scope, !allowed.contains(id) {
                continue
            }
            let score = cosineSimilarity(queryVec, chunk.vector)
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
            throw NSError(
                domain: "GlobalContextIndexService",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataArr = json["data"] as? [[String: Any]],
              let first = dataArr.first,
              let embeddingArr = first["embedding"] as? [Double]
        else {
            throw NSError(
                domain: "GlobalContextIndexService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: L10n.indexErrorEmbeddingsParseFailed]
            )
        }
        return embeddingArr.map { Float($0) }
    }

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
}

// MARK: - Models

enum ContextScope: Codable, Hashable {
    case global
    case project(UUID)

    enum CodingKeys: String, CodingKey {
        case kind
        case targetID
    }

    enum Kind: String, Codable {
        case global
        case project
    }

    init(from decoder: Decoder) throws {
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

    func encode(to encoder: Encoder) throws {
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

struct ContextChunk: Codable {
    let id: UUID
    let scope: ContextScope
    let sourceLabel: String
    let sourcePath: String
    let startLine: Int
    let endLine: Int
    let content: String
    let vector: [Float]
}

struct GlobalContextResult {
    let score: Float
    let scope: ContextScope
    let sourceLabel: String
    let startLine: Int
    let endLine: Int
    let content: String
}

private struct ContextStore: Codable {
    let version: Int
    let chunks: [ContextChunk]
}
