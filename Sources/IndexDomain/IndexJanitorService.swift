import Foundation
import Model
import Utility

/// Resident service that batches file changes detected via FSEvents and re-indexes
/// them while idle.
///
/// Design points:
/// - No immediate reindex (it would contend for CPU with chat)
/// - Accumulate into a dirty file Set and batch-process on a 30-second tick when
///   conditions are met
/// - Don't enter the next sleep while processing (the loop is serial, no
///   re-entrancy)
/// - Don't start processing during chat streaming (checked per file and paused)
/// - Wait until a fixed time has elapsed since the last event, to absorb edit
///   bursts (rapid consecutive saves)
///
/// FSEvents callbacks arrive off the MainActor, so hop with `Task @MainActor`
/// before pushing onto the dirty Set.
@MainActor
public class IndexJanitorService: ObservableObject {
    public static var shared: IndexJanitorService {
        get {
            if let instance = _shared { return instance }
            let instance = IndexJanitorService()
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: IndexJanitorService?

    public typealias TargetsProvider = @MainActor @Sendable () -> [ExplorationTarget]
    public typealias BoolProvider = @MainActor @Sendable () -> Bool
    public typealias IndexServiceProvider = @MainActor @Sendable () -> SemanticIndexService

    public nonisolated(unsafe) static var defaultTargetsProvider: TargetsProvider?
    public nonisolated(unsafe) static var defaultIsStreamingProvider: BoolProvider?
    public nonisolated(unsafe) static var defaultIsBenchRunningProvider: BoolProvider?

    public var targetsProvider: TargetsProvider
    public var isStreamingProvider: BoolProvider
    public var isBenchRunningProvider: BoolProvider
    public var indexServiceProvider: IndexServiceProvider

    /// Tick interval (seconds). If processing took a while, sleep this long after
    /// it completes.
    private static let tickInterval: TimeInterval = 30
    /// Grace period (seconds) before considering an edit burst settled. Start
    /// processing only after this many seconds have elapsed since the last event.
    private static let editSettleSeconds: TimeInterval = 5

    /// target.id → watcher. One per indexed target.
    private var watchers: [UUID: FSEventsWatcher] = [:]
    /// target.id → Set of dirty file URLs. Drained on tick.
    private var dirtyFiles: [UUID: Set<URL>] = [:]
    /// target.id → last event receipt time. Used to judge whether the edit burst
    /// has settled.
    private var lastEventAt: [UUID: Date] = [:]
    /// target.id → Set of nested worktree paths. Refreshed on tick.
    private var nestedWorktreesCache: [UUID: Set<String>] = [:]

    private var loopTask: Task<Void, Never>?

    /// Name of the target currently being incrementally reindexed (for UI display)
    @Published public private(set) var currentReindexingTarget: String?
    /// Relative path of the file currently being embedded (for UI display)
    @Published public private(set) var currentReindexingFile: String?
    /// Number of files processed in the current batch
    @Published public private(set) var currentReindexingDone: Int = 0
    /// Total number of files in the current batch
    @Published public private(set) var currentReindexingTotal: Int = 0
    /// Time the last incremental reindex completed
    @Published public private(set) var lastReindexAt: Date?
    /// Number of files processed in the last incremental reindex
    @Published public private(set) var lastReindexFileCount: Int = 0
    /// Files processed in the last incremental reindex (up to the 5 most recent)
    @Published public private(set) var lastReindexedFiles: [String] = []

    public init(
        targetsProvider: TargetsProvider? = nil,
        isStreamingProvider: BoolProvider? = nil,
        isBenchRunningProvider: BoolProvider? = nil,
        indexServiceProvider: IndexServiceProvider? = nil
    ) {
        self.targetsProvider = targetsProvider ?? Self.defaultTargetsProvider ?? { [] }
        self.isStreamingProvider = isStreamingProvider ?? Self.defaultIsStreamingProvider ?? { false }
        self.isBenchRunningProvider = isBenchRunningProvider ?? Self.defaultIsBenchRunningProvider ?? { false }
        self.indexServiceProvider = indexServiceProvider ?? { SemanticIndexService.shared }
    }

    public func start() {
        guard loopTask == nil else { return }
        reconcileWatchers()
        loopTask = Task { @MainActor [weak self] in
            await self?.runLoop()
        }
    }

    public func stop() {
        loopTask?.cancel()
        loopTask = nil
        for watcher in watchers.values {
            watcher.stop()
        }
        watchers.removeAll()
    }

    /// Call this when a target newly becomes indexed (e.g. right after
    /// `indexTarget` completes) to spin up its watcher without waiting for the next
    /// tick.
    public func refresh() {
        reconcileWatchers()
    }

    // MARK: - Loop

    private func runLoop() async {
        // Pattern A (serial loop): repeat process → sleep → check again. Designed
        // for no re-entrancy during processing, so no mutex flag is needed.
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

        let indexService = indexServiceProvider()

        // Don't touch anything at all during full indexing. It's handled on the
        // next tick after completion.
        if indexService.isIndexing { return }

        // Carry over all targets' processing during a bench run too. There's a
        // safety-net refusal on the `SemanticIndexService.reindexFiles` side too,
        // but unless the janitor stops draining itself, you get "emptied dirty,
        // then refused" → edit diffs silently discarded → "looks processed
        // (lastReindexAt updated)" accidents.
        if isBenchRunningProvider() { return }

        let now = Date()
        for target in targetsProvider() {
            if Task.isCancelled { return }
            guard indexService.indexedTargetIDs.contains(target.id) else { continue }
            let dirty = dirtyFiles[target.id] ?? []
            if dirty.isEmpty { continue }
            // Carry over to next time if the edit burst hasn't settled
            if let last = lastEventAt[target.id], now.timeIntervalSince(last) < Self.editSettleSeconds {
                continue
            }
            // Skip this time if chat is streaming; re-evaluate next tick
            if isStreamingProvider() { continue }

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
                    // Let SemanticIndexService query per file so it can abort if
                    // chat / bench has started. The guard at the top of tick
                    // normally prevents reaching here, but this insures against the
                    // race where a bench starts while `reindexFiles` is in progress.
                    guard let self else { return false }
                    if self.isStreamingProvider() { return false }
                    if self.isBenchRunningProvider() { return false }
                    return true
                },
                onProgress: { [weak self] fileURL in
                    guard let self else { return }
                    self.currentReindexingFile = Self.relativePath(from: rootURL, to: fileURL)
                    self.currentReindexingDone += 1
                }
            )
            // Return URLs left over from an abort to the dirty queue for
            // reprocessing next tick. Without this, diffs aborted by chat/bench are
            // silently dropped.
            if !unprocessed.isEmpty {
                dirtyFiles[target.id, default: []].formUnion(unprocessed)
            }
            // Update metadata. If it didn't fully complete (= unprocessed
            // remains), don't treat it as "processed" and don't touch
            // lastReindexAt. The requeued dirty is drained again via the same path
            // next tick.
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

    /// For the given target, compare the disk's current state against existing
    /// chunks' mtime to detect "changed / new / deleted" files and push them onto
    /// the dirty queue. It's heavy (full file scan), so run detached to avoid
    /// monopolizing the MainActor.
    private func scheduleStaleCheck(for target: ExplorationTarget) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let stale = await self.indexServiceProvider().detectStaleFiles(in: target)
            guard !stale.isEmpty else { return }
            for url in stale {
                self.dirtyFiles[target.id, default: []].insert(url)
            }
            // Intentionally set lastEventAt to "far enough in the past" so the
            // edit-burst settle check is skipped. Drained immediately next tick.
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
        let targets = targetsProvider()
        let indexService = indexServiceProvider()
        // Create a watcher for each indexed target that lacks one
        for target in targets {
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

            // Starting a new watch = the moment "right after app launch" or "target
            // just became indexed," so reconcile disk against saved chunks' mtime
            // and push changes FSEvents couldn't catch onto the dirty queue.
            scheduleStaleCheck(for: target)
        }
        // No longer indexed / target itself gone → stop the watcher
        let activeIDs = Set(targets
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
            // Extension filter — drop types not being watched
            let ext = url.pathExtension.lowercased()
            if !SemanticIndexService.allowedExtensions.contains(ext) { continue }
            // Drop in-progress backups, swap files, etc.
            let last = url.lastPathComponent
            if last.hasPrefix(".") { continue } // .DS_Store, .swp etc. mostly get dropped by ext, but just in case
            if last.hasSuffix("~") { continue }
            // Ignore churn under .git (intermediate states of commit / checkout / rebase etc.)
            if path.contains("/.git/") { continue }
            // Exclude nested worktrees from the parent target
            if nestedPrefixes.contains(where: { path.hasPrefix($0) }) { continue }
            // Reject paths outside root just in case (handles FSEvents sometimes returning the parent path too)
            if !path.hasPrefix(rootPrefix) { continue }
            // Build output etc. is excluded on the collect side, so align here too
            // to prevent FSEvents-originated dirty additions. When FSEvents fires
            // repeatedly for Android's `app/build/...` etc., pushing onto dirty with
            // "collect will reject it anyway" is wasted work.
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
