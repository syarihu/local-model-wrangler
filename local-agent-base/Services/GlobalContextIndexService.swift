import Foundation

/// CLAUDE.md / AGENTS.md などプロジェクト全体に効く指示書を埋め込み index に
/// して、ユーザープロンプトに関連する箇所だけをその turn の system prompt に
/// preassembly 注入するサービス。
///
/// 単純に全文を毎ターン system prompt に乗せるとローカル LLM の限られた
/// context を食いつぶすので、関連スコア閾値以上のチャンクだけ最小注入する。
@MainActor
final class GlobalContextIndexService: ObservableObject {
    static let shared = GlobalContextIndexService()

    /// グローバル (~/.claude/) ファイル群に紐づける固定 UUID。
    static let globalScopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// 1チャンクあたりの行数 (CLAUDE.md は会話文寄りなのでコードより小さく)。
    private static let chunkLines = 30
    private static let overlapLines = 5
    private static let maxFileBytes = 200 * 1024
    private static let maxChunkChars = 12 * 1024
    private static let supportedFileNames: [String] = ["CLAUDE.md", "AGENTS.md"]

    /// embedding server 専用のタイムアウト付き URLSession。`URLSession.shared` 既定の
    /// `timeoutIntervalForResource` (7 日) だとサーバーが応答を中途で止めたとき
    /// 実質永久待ちになるので、30 秒で打ち切る。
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
            lastError = "グローバルインデックスの読み込みに失敗: \(error.localizedDescription)"
        }
    }

    /// SemanticIndexService の save() と同じく、JSON エンコード+書き込みを
    /// バックグラウンドに逃がす。CLAUDE.md だけならサイズ小さいけど global+多数
    /// プロジェクトの index がたまるとそれなりに重くなるので念のため対称的に。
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
                let message = "グローバルインデックスの保存に失敗: \(error.localizedDescription)"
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

    /// `~/.claude/CLAUDE.md` と `~/.claude/AGENTS.md` を index する。
    /// 既に index 済みでも上書きする (再 index)。
    func indexGlobal() async {
        guard !isIndexing else { return }
        guard EmbeddingServerService.shared.status == .running else {
            lastError = "意味検索サーバーが起動していません"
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

    /// `<target.path>/CLAUDE.md` と `.../AGENTS.md` を index する。
    func indexTarget(_ target: ExplorationTarget) async {
        guard !isIndexing else { return }
        guard EmbeddingServerService.shared.status == .running else {
            lastError = "意味検索サーバーが起動していません"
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
            // 上限超のチャンクは embedding server をストールさせる可能性があるので
            // スキップ。CLAUDE.md / AGENTS.md は通常そんなに長くないが念のため。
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

    /// 与えられたクエリに対する関連チャンクを返す。`threshold` 未満のチャンクは
    /// preassembly に値しないので除外する。`allowedTargetIDs` が指定されていれば
    /// グローバル + そのプロジェクトに限定する。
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
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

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
                userInfo: [NSLocalizedDescriptionKey: "embeddings 応答パース失敗"]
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
