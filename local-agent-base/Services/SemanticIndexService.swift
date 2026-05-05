import CryptoKit
import Foundation

/// プロジェクト探索対象のコードを意味検索可能にするインデックスサービス。
///
/// チャンクごとに `EmbeddingServerService` の `/v1/embeddings` を叩いて
/// ベクトル化し、`~/.local-agent-base/embeddings/index.json` に永続化する。
/// 検索は in-memory の cosine similarity 線形スキャン (典型的な数十K-数百K
/// チャンクなら 50-200ms 程度)。
/// 高頻度に更新される progress 系の値をまとめた lightweight ObservableObject。
/// `SemanticIndexService` 本体は isIndexing 切り替え等の低頻度 boolean だけを
/// publish するので、indexing banner だけがこちらの progress を購読し、
/// ChatView 全体は本体だけ購読していれば余計な再評価が走らない。
@MainActor
final class SemanticIndexProgress: ObservableObject {
    @Published private(set) var progress: Double = 0
    @Published private(set) var filesTotal: Int = 0
    @Published private(set) var filesDone: Int = 0
    @Published private(set) var chunkCount: Int = 0
    @Published private(set) var currentFile: String?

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
class SemanticIndexService: ObservableObject {
    static let shared = SemanticIndexService()

    let progress = SemanticIndexProgress()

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
        "md", "yaml", "yml", "toml", "json", "txt", "sh",
    ]
    /// 中間ビルド成果物・依存物が入るディレクトリ名。`.gitignore` 由来でフィルタ
    /// されてくれれば良いんだけど、誤って tracked になってる / モジュール毎の
    /// `build/` がルート `.gitignore` で拾えてない等のリアルケースがあるので、
    /// パス成分に含まれてたら git 側でも fallback 側でもハードコードで除外する。
    nonisolated static let ignoredDirectoryNames: Set<String> = [
        "node_modules", "Pods", "build", "dist", "target",
        "DerivedData", "__pycache__", "vendor",
        ".gradle", ".idea", "out", // Android / IntelliJ / Kotlin 系の頻出 build 出力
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
    @Published private(set) var lastError: String?

    private var chunks: [IndexedChunk] = []
    private let appSettings = AppSettingsService.shared

    // ファイル毎・チャンク毎に @Published を直接いじると、indexing banner を観測
    // している ChatView 全体が数千〜数万回再評価されてしまう。代わりに内部値を
    // 更新して 150ms 間隔でまとめて公開し、UI 反映を ~6Hz に抑える。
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
        // ベンチ実行中は llama-server の prompt cache を温めた状態を保ちつつ
        // チャットを回すため、埋め込み API による GPU 競合を避ける。サービス側
        // でも reject することで、UI の disable 漏れがあっても二重防御になる。
        if BenchRunnerService.shared.isRunning {
            lastError = "ベンチマーク実行中はインデックス処理を開始できません"
            return
        }
        guard EmbeddingServerService.shared.status == .running else {
            lastError = "意味検索サーバーが起動していません"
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

        // 既存のチャンクから content hash → vector のキャッシュを先に作っておく。
        // ブランチ切替後の再インデックス等で、内容が同じチャンクは embed を省ける。
        let hashCache = buildHashCache()

        // 既存のチャンクを削除して再インデックス
        chunks.removeAll { $0.targetID == target.id }

        let rootURL = URL(fileURLWithPath: PathResolver.expandTilde(target.path))
        // collectFiles は git ls-files を waitUntilExit() で同期待ちするので、
        // 大規模リポだとメインスレッドが数秒固まる。バックグラウンドに逃がす。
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
        pendingFilesDone = files.count
        publishPendingProgress(force: true)

        chunks.append(contentsOf: newChunks)
        totalChunks = chunks.count
        indexedTargetIDs.insert(target.id)
        save()
        // 永続ハッシュキャッシュもまとめて永続化。次回ブランチ往復時に効く。
        EmbeddingCacheService.shared.save()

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
    /// 戻り値は「中断されて未処理のまま残った URL リスト」。`shouldContinue` が
    /// 途中で false を返したり Task.isCancelled になったりすると、その時点以降の
    /// URL を返す。呼び出し側 (janitor) はこれを dirty queue に戻して次 tick で
    /// 再処理する責務を持つ。完走時は `[]`、開始拒否時は元の `urls` をそのまま返す
    /// (= 1 件も処理してないので全件を再キュー対象にできる)。
    @discardableResult
    func reindexFiles(
        _ urls: [URL],
        in target: ExplorationTarget,
        shouldContinue: @MainActor () -> Bool = { true },
        onProgress: (@MainActor (URL) -> Void)? = nil
    ) async -> [URL] {
        guard !isIndexing, !isReindexingIncremental else { return urls }
        // ベンチ実行中は埋め込み呼び出しでの GPU 競合を避ける (= 開始しない)。
        // janitor 経由の incremental reindex は user に見えない経路だが、ベンチ
        // のサンプルを汚すので同じく拒否する。元の URL リストをそのまま返して
        // 再キューさせる。
        if BenchRunnerService.shared.isRunning { return urls }
        guard !urls.isEmpty else { return [] }
        isReindexingIncremental = true
        defer { isReindexingIncremental = false }

        // 差分 reindex でもハッシュキャッシュを使う。たとえばファイルを編集して
        // 戻した (revert) 場合、旧チャンクの hash と新チャンクの hash が一致するので
        // embed call ゼロで済む。
        let hashCache = buildHashCache()

        let rootURL = URL(fileURLWithPath: PathResolver.expandTilde(target.path))
        var produced: [IndexedChunk] = []
        var unprocessed: [URL] = []
        for (idx, fileURL) in urls.enumerated() {
            if Task.isCancelled || !shouldContinue() {
                // 残り全部を呼び出し側に返して再キューしてもらう。これがないと
                // janitor が dirty を空にした後の途中中断で、ファイル変更履歴が
                // silent に消える。
                unprocessed = Array(urls[idx...])
                break
            }
            onProgress?(fileURL)

            let relPath = relativePath(from: rootURL, to: fileURL)
            // 既存のチャンクを削除 (削除されたファイルにも対応するため、新 embed の有無に
            // 関わらず古いチャンクは必ず除去)
            chunks.removeAll { $0.targetID == target.id && $0.relativePath == relPath }

            // collect 側で除外されてるパス (build/ 配下等) は reindex でも触らない。
            // これが無いと「古い chunk は消えるけど、ファイルは disk にあるから即
            // 再 embed」という抜け道で復活してしまう。catchup が消したい意図とも
            // 合致する。
            let components = relPath.split(separator: "/").map(String.init)
            if components.contains(where: { Self.ignoredDirectoryNames.contains($0) }) {
                continue
            }

            // ファイルが残っていれば re-embed。削除されたファイルなら除去のみで終了。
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

    /// アプリ起動時 / target が再 indexed になった直後等に、ディスクの現状と保持
    /// チャンクの mtime を比較して「アプリ落ちてた間に変わった / 新しく増えた / 削除
    /// された」ファイルを検出する。実 reindex はせず、対象 URL の配列を返すので、
    /// 呼び出し側は `IndexJanitorService` の dirty queue に積んで通常の idle 経路で
    /// 処理させる。
    /// - 重い (大規模リポでファイル走査) ので detached で呼ぶこと
    func detectStaleFiles(in target: ExplorationTarget) async -> [URL] {
        guard indexedTargetIDs.contains(target.id) else { return [] }
        let rootURL = URL(fileURLWithPath: PathResolver.expandTilde(target.path))

        // target に紐付く chunks から「ファイル毎の (代表的な) mtime」を構築。
        // 同一ファイル内の chunks は同じ mtime のはずだが、整合性が崩れててもよう
        // 最大値を採用する。
        var storedMtime: [String: TimeInterval] = [:]
        for chunk in chunks where chunk.targetID == target.id {
            if let mtime = chunk.fileMtime {
                let current = storedMtime[chunk.relativePath] ?? 0
                if mtime > current { storedMtime[chunk.relativePath] = mtime }
            } else if storedMtime[chunk.relativePath] == nil {
                // mtime 未保存の旧チャンクはとにかく再評価対象なので 0 を入れて
                // 後段で必ず差分扱いにする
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
                // 取れないファイルはとりあえず差分扱いにして再 embed させる
                stale.append(fileURL)
                continue
            }
            let currentMtime = date.timeIntervalSince1970
            if let stored = snapshot[rel] {
                // mtime 一致なら未変更とみなす
                if abs(stored - currentMtime) < 0.001 { continue }
                stale.append(fileURL)
            } else {
                // 既存チャンクが無い = 新規ファイル
                stale.append(fileURL)
            }
        }

        // 削除検知: 既存チャンクのパスがディスクに無い → reindex 対象 (削除のため)
        for path in snapshot.keys where !seenPaths.contains(path) {
            stale.append(rootURL.appendingPathComponent(path))
        }
        return stale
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
            // コンテンツハッシュキャッシュ — 3 層構造:
            //   1. 引数 cache (現セッション内、現存 chunks から構築) ← 最速
            //   2. EmbeddingCacheService (永続グローバル、ブランチ往復用) ← 高速
            //   3. embedding server に問い合わせ ← 100ms/chunk
            // ブランチ切替・revert・worktree 跨ぎでヒット率が高くなる。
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

    /// 既存 chunks 全体から `contentHash → vector` の辞書を作る。`indexFile` 呼び出し
    /// 前に 1 度作って渡すと、O(N) ルックアップで embed call を skip できる。target を
    /// 跨いで共有 (別 target で同じファイル内容があれば再利用) するため target で絞らない。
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

    /// SHA256 を 16 進文字列で返す。CryptoKit は macOS 10.15+。
    nonisolated static func sha256(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Search

    /// `query` に対する関連チャンクを返す。auto-RAG 注入や semantic_search ツール
    /// から使われる。
    /// - `minScore`: 下限スコア (cosine similarity)。これ未満は捨てる。auto-RAG では
    ///   ノイズが文脈を圧迫するので、`semantic_search` ツール (デフォルト 0) と
    ///   違って厳しめにする想定。
    /// - `maxPerFile`: 同一ファイルから採用する chunk の上限。1 ファイル内の隣接
    ///   chunk が上位を独占して結果が偏るのを防ぐ。
    /// - `mergeAdjacent`: 同一ファイル内で行範囲が近接 (gap ≤ 5) する chunk を 1 件に
    ///   マージするか。auto-RAG に注入するときの件数を減らせる。
    func search(
        query: String,
        k: Int = 10,
        targetIDs: Set<UUID>? = nil,
        minScore: Float = 0,
        maxPerFile: Int = .max,
        mergeAdjacent: Bool = false
    ) async throws -> [SearchResult] {
        guard !chunks.isEmpty else { return [] }
        let queryVec = try await embed(query)

        var scored: [(IndexedChunk, Float)] = []
        for chunk in chunks {
            if let targetIDs, !targetIDs.contains(chunk.targetID) { continue }
            let score = cosineSimilarity(queryVec, chunk.vector)
            if score < minScore { continue }
            scored.append((chunk, score))
        }
        // Swift 標準 `sort` は unstable なので、score 同点時の prefix(k) 境界が
        // 実行毎にブレる。auto-RAG の再現性を確保するため
        // (score desc, absolutePath asc, startLine asc) の複合キーで安定化する。
        scored.sort(by: Self.searchOrdering)

        // 処理順は **merge → cap → prefix(k)**:
        // 隣接 chunk を merge してから per-file cap を適用しないと、`maxPerFile=1`
        // のような厳しい cap で merge 候補が最初から捨てられて mergeAdjacent が
        // 実質無効化される (codex 9 周目 High 指摘)。merge を先にしておけば、
        // 同一ファイルの隣接 chunk は 1 件の merged 結果に集約され、cap の対象は
        // 「離れた位置にある同一ファイル chunk」だけに絞れる。
        let merged = mergeAdjacent ? mergeAdjacentChunks(scored) : scored

        // 同一ファイル偏重抑制: 各ファイルで `maxPerFile` 件まで採用。`merged` は
        // 既にスコア降順なので、上位から順に拾えば各ファイル上位 N 件になる。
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

    /// 同じ `absolutePath` 内で行範囲が gap ≤ 5 で隣接する chunk をマージする。
    /// マージ後の score は構成 chunk の最大スコア (= 元の rank を保つ)、
    /// content は行順に連結し、重複行は除去する。
    private func mergeAdjacentChunks(
        _ entries: [(IndexedChunk, Float)]
    ) -> [(IndexedChunk, Float)] {
        guard !entries.isEmpty else { return entries }
        // ファイル毎にグループ化して開始行でソート → 隣接判定で連結。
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
                        // 連結する。score は max、行範囲を伸ばす、content は行ベース
                        // で重複を除いて連結。`IndexedChunk` は immutable なので新規
                        // 構築する。vector は片方を流用 (search 段階では未使用)。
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
        // merge 後は **score 降順**で並べる。元 index で並べると「低スコアの先頭
        // chunk に高スコアの後続が merge されて mergedScore が高くなったケース」で
        // 下位に再配置されてしまい、prefix(k) で本来上位のはずの merged 結果が
        // 落ちる不具合が起きる。score を直接の rank 基準にしつつ、unstable sort
        // による境界ブレを抑えるため `searchOrdering` の複合キーで安定化する。
        output.sort(by: Self.searchOrdering)
        return output
    }

    /// (score desc, absolutePath asc, startLine asc) の複合順序。Swift 標準 `sort`
    /// が unstable なので、tie のある検索結果が `prefix(k)` 境界で揺れないように
    /// 順序を完全に決定づける。auto-RAG への注入や `semantic_search` ツール経由の
    /// 出力で実行毎の再現性が要るので必須。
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

    /// 行範囲が一部重なる可能性のある 2 つの content を、行ベースで重複除去して
    /// 連結する。`firstStartLine` / `secondStartLine` は各 content の最初の行番号。
    ///
    /// 行番号の意味論は `indexFile()` と一致させる必要がある。`indexFile()` は
    /// `text.components(separatedBy: "\n")` の要素数をそのまま `endLine - startLine`
    /// に対応させて chunk を作っている (末尾改行で生まれる空文字要素も 1 行として
    /// 数える)。ここで補正すると逆に行範囲がズレて重複行を落とし損ねる。
    /// 例: ファイルが `"a\nb\n"`、indexFile はそれを `["a", "b", ""]` (3 要素) として
    /// startLine=1, endLine=3 で chunk 化する。mergeContents もそれに合わせて
    /// `firstLines.count` をそのまま使う。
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
            // gap がある場合はそのまま結合 (gap 行は失われるが、UI 表示用なので可)。
            return firstContent + "\n" + secondContent
        }
        // 重複範囲: secondStartLine ... firstEndLine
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
                    NSLocalizedDescriptionKey: "HTTP \(http.statusCode) (chars=\(text.count))\(detail)",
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
            // モジュール毎 `build/` 等が誤って tracked / .gitignore 漏れしてた
            // 場合の安全網。パス成分のいずれかが ignoredDirectoryNames に
            // 含まれていれば除外。
            let components = relPath.split(separator: "/").map(String.init)
            if components.contains(where: { Self.ignoredDirectoryNames.contains($0) }) {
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

struct IndexedChunk: Codable {
    let id: UUID
    let targetID: UUID
    let relativePath: String
    let absolutePath: String
    let startLine: Int
    let endLine: Int
    let content: String
    let vector: [Float]
    /// チャンク本文の SHA256 (16 進)。コンテンツハッシュキャッシュ用 — 同じ内容の
    /// チャンクが既に index されてれば vector 再利用で embed call 不要。古いデータ
    /// との互換のため optional。nil のチャンクは cache miss 扱いで再 embed まで保持。
    let contentHash: String?
    /// 取り込み時のファイル mtime (epoch 秒)。起動時 catchup で「アプリ落ちてた間に
    /// 変わったファイル」を検出するのに使う。古いデータとの互換のため optional。
    let fileMtime: TimeInterval?

    init(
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

    init(from decoder: Decoder) throws {
        // 古い JSON (contentHash / fileMtime なし) を decode するため、新規フィールドは
        // `decodeIfPresent` で nil 許容。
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
