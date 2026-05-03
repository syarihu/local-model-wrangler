import AppKit
import Foundation

/// Records agent-side tool calls and per-turn summaries so we can measure
/// whether prompt / RAG changes actually reduce tool round-trips and token
/// waste. Two sinks: an in-app `LogBuffer` (consumed by `LogPanelView`'s
/// "エージェント" tab) and an append-only JSONL file under
/// `~/.local-agent-base/logs/agent.jsonl` for offline analysis with `jq`.
///
/// File writes are dispatched off MainActor so the chat hot path is never
/// blocked by disk I/O. The buffer / formatters are MainActor-isolated; the
/// payload dict and target URL are captured before dispatching.
@MainActor
final class AgentMetricsLogger: ObservableObject {
    static let shared = AgentMetricsLogger()

    /// In-app rolling buffer rendered by `LogPanelView`. 500 lines is enough to
    /// cover several turns of conversation without bloating the SwiftUI tree.
    let logBuffer = LogBuffer(flushInterval: 0.15, maxLines: 500)

    private let fileWriteQueue = DispatchQueue(
        label: "AgentMetricsLogger.write",
        qos: .utility
    )

    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// `~/.local-agent-base/logs/agent.jsonl`
    var logFileURL: URL {
        AppSettingsService.shared.baseDirectoryURL
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("agent.jsonl")
    }

    // MARK: - Public API

    func logToolCall(
        turnID: UUID,
        toolName: String,
        inputBytes: Int,
        outputBytes: Int,
        durationMs: Int,
        truncated: Bool,
        isError: Bool
    ) {
        let now = Date()
        let truncFlag = truncated ? " [TRUNC]" : ""
        let errFlag = isError ? " [ERR]" : ""
        let display = "\(timeFormatter.string(from: now)) [tool] \(toolName) "
            + "in=\(inputBytes)B out=\(outputBytes)B \(durationMs)ms\(truncFlag)\(errFlag)"
        logBuffer.append(display)

        let payload: [String: Any] = [
            "ts": isoFormatter.string(from: now),
            "kind": "tool_call",
            "turn_id": turnID.uuidString,
            "name": toolName,
            "input_bytes": inputBytes,
            "output_bytes": outputBytes,
            "duration_ms": durationMs,
            "truncated": truncated,
            "is_error": isError
        ]
        appendJSONL(payload: payload)
    }

    func logTurnSummary(
        turnID: UUID,
        toolRounds: Int,
        totalInputChars: Int,
        finalAnswerChars: Int,
        totalContextTokens: Int?,
        elapsedSeconds: Double?
    ) {
        let now = Date()
        var parts: [String] = [
            "\(timeFormatter.string(from: now)) [turn] rounds=\(toolRounds)",
            "inputChars=\(totalInputChars)",
            "answerChars=\(finalAnswerChars)"
        ]
        if let totalContextTokens {
            parts.append("ctxTokens=\(totalContextTokens)")
        }
        if let elapsedSeconds {
            parts.append(String(format: "elapsed=%.1fs", elapsedSeconds))
        }
        logBuffer.append(parts.joined(separator: " "))

        var payload: [String: Any] = [
            "ts": isoFormatter.string(from: now),
            "kind": "turn_summary",
            "turn_id": turnID.uuidString,
            "tool_rounds": toolRounds,
            "total_input_chars": totalInputChars,
            "final_answer_chars": finalAnswerChars
        ]
        if let totalContextTokens {
            payload["total_context_tokens"] = totalContextTokens
        }
        if let elapsedSeconds {
            payload["elapsed_seconds"] = elapsedSeconds
        }
        appendJSONL(payload: payload)
    }

    /// Open the JSONL file in Finder so the user can inspect or copy it.
    func revealLogFileInFinder() {
        let url = logFileURL
        // If the file doesn't exist yet, fall back to its containing directory
        // so the Finder reveal still does something useful.
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        }
    }

    // MARK: - File writing (off MainActor)

    private func appendJSONL(payload: [String: Any]) {
        // Serialize on MainActor so the payload dict (non-Sendable [String: Any])
        // never crosses actor boundaries. Only Sendable values (Data + URL) get
        // captured by the off-actor closure below.
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys]
        ) else { return }
        var line = data
        line.append(0x0A) // '\n'
        let lineToWrite = line
        let url = logFileURL

        fileWriteQueue.async {
            let dir = url.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: dir.path) {
                try? FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true
                )
            }

            if FileManager.default.fileExists(atPath: url.path) {
                if let handle = try? FileHandle(forWritingTo: url) {
                    defer { try? handle.close() }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: lineToWrite)
                    return
                }
            }
            // First-time creation (or fall-through if FileHandle failed).
            try? lineToWrite.write(to: url, options: .atomic)
        }
    }
}
