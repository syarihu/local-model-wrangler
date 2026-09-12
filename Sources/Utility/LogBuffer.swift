import Combine
import Foundation

/// Dedicated ObservableObject that decouples high-frequency log lines from
/// the host service's subscribers. Upper-level Views like `ChatView` /
/// `ServerManagementView` often only want to observe low-frequency values
/// such as status, so we confine log publishing to this buffer and let only
/// the log-display View subscribe to it.
/// Shared by single-stream uses (`ProcessManager` / `EmbeddingServerService`).
@MainActor
public final class LogBuffer: ObservableObject {
    @Published public private(set) var logLines: [String] = []

    private var pendingLogLines: [String] = []
    private var logFlushTask: Task<Void, Never>?
    private let flushInterval: TimeInterval
    private let maxLines: Int

    public init(flushInterval: TimeInterval = 0.15, maxLines: Int = 200) {
        self.flushInterval = flushInterval
        self.maxLines = maxLines
    }

    /// Splits `text` by newlines, skips empty lines and lines matching the
    /// exclusion patterns, and queues the rest into pending. Publishes them
    /// together after `flushInterval`.
    public func append(_ text: String, dropContaining: [String] = []) {
        let lines = text.components(separatedBy: .newlines)
        for line in lines where !line.isEmpty {
            if dropContaining.contains(where: { line.contains($0) }) { continue }
            pendingLogLines.append(line)
        }
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard logFlushTask == nil else { return }
        logFlushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.flushInterval * 1_000_000_000))
            self.logFlushTask = nil
            self.flush()
        }
    }

    public func flush() {
        logFlushTask?.cancel()
        logFlushTask = nil
        guard !pendingLogLines.isEmpty else { return }
        var merged = logLines
        merged.append(contentsOf: pendingLogLines)
        if merged.count > maxLines {
            merged = Array(merged.suffix(maxLines))
        }
        logLines = merged
        pendingLogLines.removeAll(keepingCapacity: true)
    }
}

/// Dict-keyed variant that holds a line array per repoID. Used when one
/// service aggregates multiple log streams, like `MCPServerManager.serverLogs`
/// / `RepoService.buildLog`. Separating observation lets upper Views subscribe
/// to only the log of interest.
@MainActor
public final class KeyedLogBuffer: ObservableObject {
    @Published public private(set) var logs: [String: [String]] = [:]

    private var pendingLogs: [String: [String]] = [:]
    private var logFlushTask: Task<Void, Never>?
    private let flushInterval: TimeInterval
    private let maxLinesPerKey: Int

    public init(flushInterval: TimeInterval = 0.15, maxLinesPerKey: Int = 500) {
        self.flushInterval = flushInterval
        self.maxLinesPerKey = maxLinesPerKey
    }

    public func logs(for key: String) -> [String] {
        logs[key] ?? []
    }

    /// Splits and appends `text` into the queue for the given key. Publishes
    /// them together after `flushInterval`.
    public func append(key: String, text: String) {
        let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }
        pendingLogs[key, default: []].append(contentsOf: lines)
        scheduleFlush()
    }

    public func reset(key: String) {
        pendingLogs[key] = nil
        if logs[key] != nil {
            logs[key] = []
        }
    }

    private func scheduleFlush() {
        guard logFlushTask == nil else { return }
        logFlushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.flushInterval * 1_000_000_000))
            self.logFlushTask = nil
            self.flush()
        }
    }

    public func flush() {
        logFlushTask?.cancel()
        logFlushTask = nil
        guard !pendingLogs.isEmpty else { return }
        // Repeating `logs[key] = ...` per key would fire @Published once per
        // key, causing Views that subscribe to the whole object (LogPanelView /
        // ServerEditSheet) to be re-evaluated multiple times per flush. Merge
        // locally first, then assign to self.logs exactly once at the end.
        var next = logs
        for (key, newLines) in pendingLogs {
            var existing = next[key] ?? []
            existing.append(contentsOf: newLines)
            if existing.count > maxLinesPerKey {
                existing = Array(existing.suffix(maxLinesPerKey))
            }
            next[key] = existing
        }
        pendingLogs.removeAll(keepingCapacity: true)
        logs = next
    }
}
