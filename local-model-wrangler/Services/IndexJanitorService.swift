import Foundation

/// FSEvents で検知したファイル変更を idle 時にまとめて再 index する常駐サービス。
///
/// 設計の要点:
/// - 即時 reindex はしない (chat と CPU 食い合うので)
/// - dirty file Set に蓄積しておき、30 秒ティックで条件を見てバッチ処理
/// - 処理中は次の sleep に入らない (ループは直列、重複起動なし)
/// - chat ストリーミング中は処理開始しない (ファイル単位で都度チェックして pause)
/// - 編集の波 (短時間に連続保存) を吸収するため、最終イベントから一定時間経過するまで待つ
///
/// FSEvents コールバックは MainActor 外から飛んでくるので、`Task @MainActor` で
/// hop してから dirty Set に積む。
@MainActor
class IndexJanitorService: ObservableObject {
    static let shared = IndexJanitorService()

    /// ティック間隔 (秒)。処理に時間がかかった場合は処理完了後にこの時間 sleep する。
    private static let tickInterval: TimeInterval = 30
    /// 編集の波が落ち着いたとみなす猶予 (秒)。最終イベントからこの秒数経過してから処理開始。
    private static let editSettleSeconds: TimeInterval = 5

    /// target.id → watcher。indexed な target ごとに 1 つ。
    private var watchers: [UUID: FSEventsWatcher] = [:]
    /// target.id → dirty file URL の Set。tick で drain する。
    private var dirtyFiles: [UUID: Set<URL>] = [:]
    /// target.id → 最終イベント受信時刻。編集の波の落ち着き判定に使う。
    private var lastEventAt: [UUID: Date] = [:]
    /// target.id → ネストされた worktree のパス Set。tick 時に refresh。
    private var nestedWorktreesCache: [UUID: Set<String>] = [:]

    private var loopTask: Task<Void, Never>?

    private let targetService = ExplorationTargetService.shared
    private let indexService = SemanticIndexService.shared
    private let chatService = ChatService.shared

    /// 現在差分 reindex 中の target 名 (UI 表示用)
    @Published private(set) var currentReindexingTarget: String?
    /// 現在 embed 中のファイルの相対パス (UI 表示用)
    @Published private(set) var currentReindexingFile: String?
    /// 現バッチで処理済みのファイル数
    @Published private(set) var currentReindexingDone: Int = 0
    /// 現バッチの総ファイル数
    @Published private(set) var currentReindexingTotal: Int = 0
    /// 最後に差分 reindex を完了した時刻
    @Published private(set) var lastReindexAt: Date?
    /// 最後の差分 reindex で処理した件数
    @Published private(set) var lastReindexFileCount: Int = 0
    /// 最後の差分 reindex で処理したファイル (最新側 5 件まで)
    @Published private(set) var lastReindexedFiles: [String] = []

    func start() {
        guard loopTask == nil else { return }
        reconcileWatchers()
        loopTask = Task { @MainActor [weak self] in
            await self?.runLoop()
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        for watcher in watchers.values {
            watcher.stop()
        }
        watchers.removeAll()
    }

    /// `indexTarget` 完了直後等、target が新しく indexed 状態になったタイミングで
    /// 呼ぶと、次のティックを待たずに watcher を立ち上げられる。
    func refresh() {
        reconcileWatchers()
    }

    // MARK: - Loop

    private func runLoop() async {
        // パターン A (直列ループ): 処理 → sleep → また確認 を繰り返す。処理中に
        // 重複起動しない設計なので排他フラグ不要。
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(Self.tickInterval))
            } catch {
                return
            }
            await tick()
        }
    }

    private func tick() async {
        reconcileWatchers()

        // フル indexing 走行中はそもそも触らない。完了後の次ティックで処理される。
        if indexService.isIndexing { return }

        // ベンチ実行中も全 target の処理を持ち越す。`SemanticIndexService.reindexFiles`
        // 側にも safety net としての拒否を入れているが、janitor で drain 自体を
        // 止めないと「dirty を空にしたあと拒否される」→ 編集差分が黙って捨てられて
        // 「処理したように見える (lastReindexAt が更新される)」事故になる。
        if BenchRunnerService.shared.isRunning { return }

        let now = Date()
        for target in targetService.targets {
            if Task.isCancelled { return }
            guard indexService.indexedTargetIDs.contains(target.id) else { continue }
            let dirty = dirtyFiles[target.id] ?? []
            if dirty.isEmpty { continue }
            // 編集の波が落ち着いてないなら次回まで持ち越し
            if let last = lastEventAt[target.id], now.timeIntervalSince(last) < Self.editSettleSeconds {
                continue
            }
            // chat ストリーミング中なら今回はスキップ。次ティックで再評価
            if chatService.isStreaming { continue }

            // drain
            dirtyFiles[target.id] = []
            let urls = Array(dirty)
            currentReindexingTarget = target.name
            currentReindexingFile = nil
            currentReindexingTotal = urls.count
            currentReindexingDone = 0
            let rootURL = URL(fileURLWithPath: PathResolver.expandTilde(target.path))
            let unprocessed = await indexService.reindexFiles(
                urls,
                in: target,
                shouldContinue: { [weak self] in
                    // ファイル毎に「chat / ベンチ開始してたら中断」できるよう
                    // SemanticIndexService 側から問い合わせさせる。tick 冒頭の
                    // ガードで通常は到達しないが、`reindexFiles` 進行中に
                    // ベンチが開始する race の保険。
                    guard let self else { return false }
                    if self.chatService.isStreaming { return false }
                    if BenchRunnerService.shared.isRunning { return false }
                    return true
                },
                onProgress: { [weak self] fileURL in
                    guard let self else { return }
                    self.currentReindexingFile = Self.relativePath(from: rootURL, to: fileURL)
                    self.currentReindexingDone += 1
                }
            )
            // 中断で残った URL は dirty queue に戻して次 tick で再処理。これが
            // 無いと chat/bench で中断された差分が silent drop される。
            if !unprocessed.isEmpty {
                dirtyFiles[target.id, default: []].formUnion(unprocessed)
            }
            // メタ情報を更新。完走しなかった場合 (= unprocessed が残った場合) は
            // 「処理した」とみなさず lastReindexAt も触らない。再キューした dirty
            // は次 tick の同経路で改めて drain される。
            if unprocessed.isEmpty {
                let processed = urls.map { Self.relativePath(from: rootURL, to: $0) }
                lastReindexAt = Date()
                lastReindexFileCount = processed.count
                lastReindexedFiles = Array(processed.prefix(5))
            }
            currentReindexingTarget = nil
            currentReindexingFile = nil
            currentReindexingTotal = 0
            currentReindexingDone = 0
        }
    }

    /// 指定 target に対して、ディスクの現状と既存チャンクの mtime を比較して
    /// 「変わった / 新規 / 削除」のファイルを検出し、dirty queue に積む。
    /// 重い処理 (全ファイル走査) なので detached で動かして MainActor を専有しない。
    private func scheduleStaleCheck(for target: ExplorationTarget) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let stale = await self.indexService.detectStaleFiles(in: target)
            guard !stale.isEmpty else { return }
            for url in stale {
                self.dirtyFiles[target.id, default: []].insert(url)
            }
            // 編集の波 settle 判定をスキップさせるため、lastEventAt は意図的に
            // 「十分過去」に倒す。次の tick で即 drain される。
            self.lastEventAt[target.id] = Date(timeIntervalSinceNow: -3600)
        }
    }

    private static func relativePath(from root: URL, to file: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let filePath = file.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if filePath.hasPrefix(prefix) {
            return String(filePath.dropFirst(prefix.count))
        }
        return filePath
    }

    // MARK: - Watcher reconciliation

    private func reconcileWatchers() {
        // indexed な target に watcher 無ければ作る
        for target in targetService.targets {
            guard indexService.indexedTargetIDs.contains(target.id) else { continue }
            if watchers[target.id] != nil { continue }
            let rootPath = PathResolver.expandTilde(target.path)
            let nested = SemanticIndexService.nestedWorktreePathsNonIsolated(
                under: URL(fileURLWithPath: rootPath)
            )
            nestedWorktreesCache[target.id] = nested
            let targetID = target.id
            let watcher = FSEventsWatcher(path: rootPath) { [weak self] urls in
                Task { @MainActor [weak self] in
                    self?.handleEvents(urls, targetID: targetID, rootPath: rootPath)
                }
            }
            watcher.start()
            watchers[target.id] = watcher

            // 新しく watch を始める = 「アプリ起動直後」or「target が今 indexed になった」
            // タイミングなので、ディスクと保存済みチャンクの mtime を突き合わせて、
            // FSEvents が拾えなかった変更を dirty queue に積む。
            scheduleStaleCheck(for: target)
        }
        // indexed じゃなくなった / target 自体消えた → watcher 停止
        let activeIDs = Set(targetService.targets
            .filter { indexService.indexedTargetIDs.contains($0.id) }
            .map(\.id))
        for (id, watcher) in watchers where !activeIDs.contains(id) {
            watcher.stop()
            watchers[id] = nil
            dirtyFiles[id] = nil
            lastEventAt[id] = nil
            nestedWorktreesCache[id] = nil
        }
    }

    // MARK: - Event filtering & accumulation

    private func handleEvents(_ urls: [URL], targetID: UUID, rootPath: String) {
        let nested = nestedWorktreesCache[targetID] ?? []
        let nestedPrefixes = nested.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var added = 0
        for url in urls {
            let path = url.standardizedFileURL.path
            // 拡張子フィルタ — 監視対象タイプ以外は捨てる
            let ext = url.pathExtension.lowercased()
            if !SemanticIndexService.allowedExtensions.contains(ext) { continue }
            // 編集中バックアップ・swap 等は捨てる
            let last = url.lastPathComponent
            if last.hasPrefix(".") { continue } // .DS_Store, .swp 等は ext で大体落ちるが念のため
            if last.hasSuffix("~") { continue }
            // .git 配下の churn は無視 (commit / checkout / rebase 等の中間状態)
            if path.contains("/.git/") { continue }
            // ネストされた worktree は親 target からは除外
            if nestedPrefixes.contains(where: { path.hasPrefix($0) }) { continue }
            // root 外は念のため弾く (FSEvents が parent path も時々返すケース対策)
            if !path.hasPrefix(rootPrefix) { continue }
            // ビルド出力等は collect 側で除外してるので、ここでも揃えて FSEvents
            // 由来の dirty 追加を防ぐ。Android の `app/build/...` 等で FSEvents が
            // 連発したとき、dirty に積んで「どうせ collect で弾く」では無駄な仕事になる。
            let relPath = String(path.dropFirst(rootPrefix.count))
            let components = relPath.split(separator: "/").map(String.init)
            if components.contains(where: { SemanticIndexService.ignoredDirectoryNames.contains($0) }) {
                continue
            }

            dirtyFiles[targetID, default: []].insert(url)
            added += 1
        }
        if added > 0 {
            lastEventAt[targetID] = Date()
        }
    }
}
