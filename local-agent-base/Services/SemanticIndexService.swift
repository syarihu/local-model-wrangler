import Foundation

/// プロジェクト探索対象のコードを意味検索可能にするインデックスサービス。
///
/// チャンクごとに `EmbeddingServerService` の `/v1/embeddings` を叩いて
/// ベクトル化し、`~/.local-agent-base/embeddings/index.json` に永続化する。
/// 検索は in-memory の cosine similarity 線形スキャン (典型的な数十K-数百K
/// チャンクなら 50-200ms 程度)。
@MainActor
class SemanticIndexService: ObservableObject {
    static let shared = SemanticIndexService()

    private static let chunkLines = 50
    private static let overlapLines = 5
    private static let maxFileBytes = 500 * 1024
    /// 1 チャンクの上限文字数。embedding server (`--ctx-size 8192` 相当) を
    /// 超える長文を投げ込むとサーバーがストールするケースがあるので、
    /// minified JS / base64 / 1行数千文字のテストデータみたいな入力で
    /// indexing が固まらないよう事前にスキップする。
    private static let maxChunkChars = 12 * 1024
    nonisolated static let allowedExtensions: Set<String> = [
        "swift", "py", "ts", "tsx", "js", "jsx", "java", "kt", "go",
        "rs", "rb", "c", "h", "cpp", "hpp", "m", "mm",
        "md", "yaml", "yml", "toml", "json", "txt", "sh"
    ]

    /// embedding server 専用のタイムアウト付き URLSession。`URLSession.shared` の
    /// 既定値だと `timeoutIntervalForResource` が 7 日のため、サーバーが応答を
    /// 中途で止めると実質永久待ちになる。30 秒で打ち切れば 1 チャンク失敗の
    /// 損失で済み、indexing 全体が止まるのを防げる。
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    @Published private(set) var indexedTargetIDs: Set<UUID> = []
    @Published private(set) var totalChunks: Int = 0
    @Published private(set) var isIndexing: Bool = false
    /// FSEvents 経由の差分再 index 中フラグ。フル `indexTarget` と並走させない
    /// ためだけの内部排他で、`isIndexing` とは別系統。chat への UI 影響は無し。
    @Published private(set) var isReindexingIncremental: Bool = false
    @Published private(set) var indexingTargetName: String?
    @Published private(set) var indexingProgress: Double = 0
    /// 今 embed してるファイル (target からの相対パス)。UI で「動いてる」が
    /// 見えるようリアルタイム更新する。
    @Published private(set) var indexingCurrentFile: String?
    /// 今回の indexing run で処理したファイル数 / 全ファイル数。
    @Published private(set) var indexingFilesDone: Int = 0
    @Published private(set) var indexingFilesTotal: Int = 0
    /// 今回の run で追加したチャンク数。
    @Published private(set) var indexingChunkCount: Int = 0
    @Published private(set) var lastError: String?

    private var chunks: [IndexedChunk] = []
    private let appSettings = AppSettingsService.shared

    init() {
        load()
    }

    // MARK: - Persistence

    private var storeURL: URL {
        PathResolver.embeddingsDirectoryURL(for: appSettings.settings)
            .appendingPathComponent("index.json")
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
            lastError = "インデックスの読み込みに失敗: \(error.localizedDescription)"
        }
    }

    /// 巨大な chunks 配列を JSON にエンコードしてディスクに書く処理は数百MB
    /// 規模になるとメインスレッドを数秒固める。snapshot をとってバックグラウンド
    /// に投げる fire-and-forget 方式にし、UI を止めない。100 チャンクごとに
    /// 走るので一部 race して旧 snapshot が後勝ちする可能性は理論上あるが、
    /// 直後の save がすぐ正しい状態を上書きするので実害は無視できる。
    private func save() {
        let snapshot = chunks
        let url = storeURL
        let dir = PathResolver.embeddingsDirectoryURL(for: appSettings.settings)
        Task.detached(priority: .utility) { [weak self] in
            do {
                if !FileManager.default.fileExists(atPath: dir.path) {
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                let store = IndexStore(version: 1, chunks: snapshot)
                let data = try JSONEncoder().encode(store)
                try data.write(to: url, options: .atomic)
            } catch {
                let message = "インデックスの保存に失敗: \(error.localizedDescription)"
                await MainActor.run { [weak self] in
                    self?.lastError = message
                }
            }
        }
    }

    // MARK: - Indexing

    func indexTarget(_ target: ExplorationTarget) async {
        guard !isIndexing else { return }
        guard EmbeddingServerService.shared.status == .running else {
            lastError = "意味検索サーバーが起動していません"
            return
        }
        isIndexing = true
        indexingTargetName = target.name
        indexingProgress = 0
        indexingCurrentFile = nil
        indexingFilesDone = 0
        indexingFilesTotal = 0
        indexingChunkCount = 0
        lastError = nil
        defer {
            isIndexing = false
            indexingTargetName = nil
            indexingProgress = 0
            indexingCurrentFile = nil
            indexingFilesDone = 0
            indexingFilesTotal = 0
            indexingChunkCount = 0
        }

        // 既存のチャンクを削除して再インデックス
        chunks.removeAll { $0.targetID == target.id }

        let rootURL = URL(fileURLWithPath: PathResolver.expandTilde(target.path))
        // collectFiles は git ls-files を waitUntilExit() で同期待ちするので、
        // 大規模リポだとメインスレッドが数秒固まる。バックグラウンドに逃がす。
        let files = await Task.detached(priority: .utility) {
            Self.collectFilesNonIsolated(under: rootURL)
        }.value

        indexingFilesTotal = files.count
        var newChunks: [IndexedChunk] = []
        var sinceLastSave = 0
        for (idx, fileURL) in files.enumerated() {
            if Task.isCancelled { break }
            indexingProgress = Double(idx) / Double(max(files.count, 1))
            indexingFilesDone = idx
            indexingCurrentFile = relativePath(from: rootURL, to: fileURL)
            do {
                let chunksFromFile = try await indexFile(
                    fileURL: fileURL,
                    rootURL: rootURL,
                    targetID: target.id
                )
                newChunks.append(contentsOf: chunksFromFile)
                indexingChunkCount += chunksFromFile.count
                sinceLastSave += chunksFromFile.count
                // 大規模リポでクラッシュ / 強制終了しても進捗が消えないよう、
                // 100 チャンクごとに中間 save。
                if sinceLastSave >= 100 {
                    chunks.append(contentsOf: newChunks)
                    totalChunks = chunks.count
                    indexedTargetIDs.insert(target.id)
                    save()
                    newChunks.removeAll(keepingCapacity: true)
                    sinceLastSave = 0
                }
            } catch {
                // 1ファイルの失敗で全体を止めない。最後のエラーだけ記録。
                lastError = "\(fileURL.lastPathComponent): \(error.localizedDescription)"
                continue
            }
        }
        indexingFilesDone = files.count

        chunks.append(contentsOf: newChunks)
        totalChunks = chunks.count
        indexedTargetIDs.insert(target.id)
        save()

        // index 完了直後に janitor が watcher を立ち上げられるよう refresh。
        // これが無いと最大 30 秒分のファイル変更を取りこぼす可能性がある。
        IndexJanitorService.shared.refresh()
    }

    /// FSEvents 経由で検知されたファイル変更分だけ再 index する差分 API。
    /// `IndexJanitorService` が idle 時に呼ぶ。フル `indexTarget` と排他。
    /// - Parameters:
    ///   - urls: 再 index 対象の絶対パス
    ///   - target: それらが属する target
    ///   - shouldContinue: ファイル毎の処理直前に呼ばれる継続チェック。`false` を
    ///     返すと残りをキャンセルして打ち切る (chat ストリーミング開始検知用)
    ///   - onProgress: ファイル毎の処理開始時に呼ばれる通知。UI 表示更新用
    func reindexFiles(
        _ urls: [URL],
        in target: ExplorationTarget,
        shouldContinue: @MainActor () -> Bool = { true },
        onProgress: (@MainActor (URL) -> Void)? = nil
    ) async {
        guard !isIndexing, !isReindexingIncremental else { return }
        guard !urls.isEmpty else { return }
        isReindexingIncremental = true
        defer { isReindexingIncremental = false }

        let rootURL = URL(fileURLWithPath: PathResolver.expandTilde(target.path))
        var produced: [IndexedChunk] = []
        for fileURL in urls {
            if Task.isCancelled { break }
            if !shouldContinue() { break }
            onProgress?(fileURL)

            let relPath = relativePath(from: rootURL, to: fileURL)
            // 既存のチャンクを削除 (削除されたファイルにも対応するため、新 embed の有無に
            // 関わらず古いチャンクは必ず除去)
            chunks.removeAll { $0.targetID == target.id && $0.relativePath == relPath }

            // ファイルが残っていれば re-embed。削除されたファイルなら除去のみで終了。
            guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            do {
                let chunksFromFile = try await indexFile(
                    fileURL: fileURL,
                    rootURL: rootURL,
                    targetID: target.id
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
    }

    func removeTarget(_ target: ExplorationTarget) {
        chunks.removeAll { $0.targetID == target.id }
        indexedTargetIDs.remove(target.id)
        totalChunks = chunks.count
        save()
    }

    func clearAll() {
        chunks.removeAll()
        indexedTargetIDs.removeAll()
        totalChunks = 0
        save()
    }

    private func indexFile(fileURL: URL, rootURL: URL, targetID: UUID) async throws -> [IndexedChunk] {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        if let size = attrs[.size] as? Int, size > Self.maxFileBytes { return [] }

        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        // バイナリ検出 (頭8KBに NUL byte があれば skip)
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
            // 上限超のチャンク (minified JS / base64 等) は embedding server を
            // ストールさせる原因になるのでスキップ。indexing 全体を守る方を優先。
            if chunkText.count > Self.maxChunkChars {
                lineStart += Self.chunkLines - Self.overlapLines
                if lineEnd >= lines.count { break }
                continue
            }
            // 埋め込み生成
            let vector = try await embed(chunkText)
            let chunk = IndexedChunk(
                id: UUID(),
                targetID: targetID,
                relativePath: relPath,
                absolutePath: fileURL.path,
                startLine: lineStart + 1,
                endLine: lineEnd,
                content: chunkText,
                vector: vector
            )
            chunks.append(chunk)
            lineStart += Self.chunkLines - Self.overlapLines
            if lineEnd >= lines.count { break }
        }
        return chunks
    }

    // MARK: - Search

    func search(query: String, k: Int = 10, targetIDs: Set<UUID>? = nil) async throws -> [SearchResult] {
        guard !chunks.isEmpty else { return [] }
        let queryVec = try await embed(query)

        var scored: [(IndexedChunk, Float)] = []
        for chunk in chunks {
            if let targetIDs, !targetIDs.contains(chunk.targetID) { continue }
            let score = cosineSimilarity(queryVec, chunk.vector)
            scored.append((chunk, score))
        }
        scored.sort { $0.1 > $1.1 }
        let top = scored.prefix(k)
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
            // llama-server は 500 のときレスポンスボディに具体的な理由
            // (`exceeds maximum context size` 等) を入れてくれるので、
            // それを抜き出してユーザーに見せる。原因切り分けが格段に楽になる。
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            let reason = extractServerErrorReason(from: bodyText) ?? bodyText.prefix(200).description
            let detail = reason.isEmpty ? "" : ": \(reason)"
            throw NSError(
                domain: "SemanticIndexService",
                code: http.statusCode,
                userInfo: [
                    NSLocalizedDescriptionKey: "HTTP \(http.statusCode) (chars=\(text.count))\(detail)"
                ]
            )
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataArr = json["data"] as? [[String: Any]],
              let first = dataArr.first,
              let embeddingArr = first["embedding"] as? [Double]
        else {
            throw NSError(
                domain: "SemanticIndexService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "embeddings 応答パース失敗"]
            )
        }
        return embeddingArr.map { Float($0) }
    }

    /// llama-server の 500 レスポンスから、JSON エラー本文の `message` フィールド
    /// を取り出す。例: `{"error":{"code":500,"message":"...","type":"..."}}`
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

    /// メインスレッドからもバックグラウンドからも呼べる版。グローバル状態を
    /// 触らないので nonisolated にして Task.detached から呼べるようにする。
    nonisolated static func collectFilesNonIsolated(under root: URL) -> [URL] {
        // 親リポ配下にネストされた worktree (例: `.claude/worktrees/feature-x`) は
        // 別 target として独立 index する想定なので、親リポ収集時には除外する。
        // 含めると同じ内容のファイルが worktree 数 × embed されて爆発する。
        let nestedWorktrees = nestedWorktreePathsNonIsolated(under: root)
        if let gitFiles = gitTrackedFilesNonIsolated(under: root, excluding: nestedWorktrees) {
            return gitFiles
        }
        return fallbackFileWalkNonIsolated(under: root, excluding: nestedWorktrees)
    }

    /// `git worktree list --porcelain` を実行して、`root` 配下にネストされている
    /// worktree のパスを Set で返す。`root` 自身は当然除外する。
    /// 出力例:
    /// ```
    /// worktree /Users/x/myrepo
    /// HEAD abc123
    /// branch refs/heads/main
    ///
    /// worktree /Users/x/myrepo/.claude/worktrees/feature-x
    /// HEAD def456
    /// branch refs/heads/feature-x
    /// ```
    nonisolated static func nestedWorktreePathsNonIsolated(under root: URL) -> Set<String> {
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
        // `git ls-files` と同じく Pipe デッドロック回避で先に読んでから exit 待ち。
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return [] }
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        let rootPath = root.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var result: Set<String> = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            // 各 worktree ブロックの先頭行 `worktree <path>` だけ拾う
            guard line.hasPrefix("worktree ") else { continue }
            let path = String(line.dropFirst("worktree ".count))
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            if standardized == rootPath { continue } // 自分自身は除外
            if standardized.hasPrefix(rootPrefix) {
                result.insert(standardized)
            }
        }
        return result
    }

    /// `git ls-files -co --exclude-standard` で「追跡 + 未追跡だが gitignore 対象外」の
    /// ファイル一覧を取得。.gitignore / .git/info/exclude / グローバル gitignore すべて尊重。
    /// `excluding` に含まれるパス配下のファイルは除外する (ネストされた worktree 等)。
    nonisolated static func gitTrackedFilesNonIsolated(under root: URL, excluding: Set<String> = []) -> [URL]? {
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
        // `waitUntilExit()` を先に呼ぶと、git の出力が Pipe バッファ (64KB) を
        // 超えた瞬間 git が write でブロックし、こちらは exit 待ちでブロック、
        // 古典的なデッドロックになる。数千ファイルあるリポでは確実に再現する
        // ので `readDataToEndOfFile()` で先に吸い出してから exit を待つ。
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }

        guard let text = String(data: data, encoding: .utf8) else { return nil }

        // ネストされた worktree のパス prefix を組み立て (末尾 `/` 付け)。`hasPrefix`
        // 判定するときに `/Users/x/repo-foo` が `/Users/x/repo` の prefix で誤マッチ
        // しないよう、必ず `/` を挟む。
        let excludePrefixes = excluding.map { $0.hasSuffix("/") ? $0 : $0 + "/" }

        var files: [URL] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let relPath = String(line)
            let url = root.appendingPathComponent(relPath)
            let ext = url.pathExtension.lowercased()
            guard Self.allowedExtensions.contains(ext) else { continue }
            // ネストされた worktree 配下は別 target で扱う前提なのでスキップ
            let stdPath = url.standardizedFileURL.path
            if excludePrefixes.contains(where: { stdPath.hasPrefix($0) }) {
                continue
            }
            // `git ls-files -o` は untracked submodule path も返すことがあるので
            // 実ファイル存在チェックを念のため
            if FileManager.default.fileExists(atPath: url.path) {
                files.append(url)
            }
        }
        return files
    }

    nonisolated static func fallbackFileWalkNonIsolated(under root: URL, excluding: Set<String> = []) -> [URL] {
        let ignored: Set = [
            "node_modules", "Pods", "build", "dist", "target",
            "DerivedData", "__pycache__", "vendor"
        ]
        // `excluding` のパスに到達したら subtree ごとスキップする。`/` 終端で正規化。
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
                if ignored.contains(url.lastPathComponent) || excludePaths.contains(stdPath) {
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

struct IndexedChunk: Codable {
    let id: UUID
    let targetID: UUID
    let relativePath: String
    let absolutePath: String
    let startLine: Int
    let endLine: Int
    let content: String
    let vector: [Float]
}

struct SearchResult {
    let score: Float
    let relativePath: String
    let absolutePath: String
    let startLine: Int
    let endLine: Int
    let content: String
}

private struct IndexStore: Codable {
    let version: Int
    let chunks: [IndexedChunk]
}
