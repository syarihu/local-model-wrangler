import AppKit
import Foundation

/// Records agent-side tool calls and per-turn summaries so we can measure
/// whether prompt / RAG changes actually reduce tool round-trips and token
/// waste. Two sinks: an in-app `LogBuffer` (consumed by `LogPanelView`'s
/// "エージェント" tab) and an append-only JSONL file under
/// `~/.local-model-wrangler/logs/agent.jsonl` for offline analysis with `jq`.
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

    /// ID identifying a single bench-execution unit, set by `BenchRunnerService`
    /// only while a bench is running. Since `bench_slug` cannot be distinguished
    /// from a past run with the same slug, we also write `bench_run_id` in the
    /// `stream_round` JSONL so `BenchAnalyzer` can isolate "only the runs emitted
    /// via this button path". A process-local value, so disk hot-reload is
    /// unnecessary (it completes within the same process as the bench driver).
    var currentBenchRunID: UUID?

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

    /// `~/.local-model-wrangler/logs/agent.jsonl`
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
        isError: Bool,
        suppressedReason: String? = nil
    ) {
        let now = Date()
        let truncFlag = truncated ? " [TRUNC]" : ""
        let suppressedFlag = suppressedReason.map { " [SUPPRESSED:\($0)]" } ?? ""
        // A suppression event is something "mechanically skipped", different in
        // cause from "the tool returned an Error", so use a separate marker in
        // the display to avoid confusion.
        let errFlag = (isError && suppressedReason == nil) ? " [ERR]" : ""
        let display = "\(timeFormatter.string(from: now)) [tool] \(toolName) "
            + "in=\(inputBytes)B out=\(outputBytes)B \(durationMs)ms\(truncFlag)\(errFlag)\(suppressedFlag)"
        logBuffer.append(display)

        var payload: [String: Any] = [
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
        if let suppressedReason {
            payload["suppressed_reason"] = suppressedReason
        }
        appendJSONL(payload: payload)
    }

    /// Classification of code Auto-RAG skip reasons. A key for later
    /// cross-referencing against `turn_summary` to see why a
    /// `code_auto_rag_injected` event was not emitted.
    enum CodeAutoRAGSkipReason: String {
        case featureDisabled = "feature_disabled"
        case noTargets = "no_targets"
        case noIndex = "no_index"
        case indexingInProgress = "indexing_in_progress"
        case embeddingServerOff = "embedding_server_off"
        case emptyUserMessage = "empty_user_message"
        case noSession = "no_session"
        case searchError = "search_error"
        /// Search results were returned but none fit within the char limit.
        case truncatedToZero = "truncated_to_zero"
    }

    /// Records why `buildCodeAutoRAGPreassembly` early-returned. Cross-referenced
    /// with turn_summary, it shows "how many extra rounds each skip reason
    /// causes".
    func logCodeAutoRAGSkipped(turnID: UUID, reason: CodeAutoRAGSkipReason, detail: String? = nil) {
        let now = Date()
        var parts = [
            "\(timeFormatter.string(from: now)) [auto_rag_skip] reason=\(reason.rawValue)"
        ]
        if let detail { parts.append("detail=\(detail)") }
        logBuffer.append(parts.joined(separator: " "))

        var payload: [String: Any] = [
            "ts": isoFormatter.string(from: now),
            "kind": "code_auto_rag_skipped",
            "turn_id": turnID.uuidString,
            "reason": reason.rawValue
        ]
        if let detail {
            payload["detail"] = detail
        }
        appendJSONL(payload: payload)
    }

    /// Records the code Auto-RAG injection result at the start of each turn. A
    /// hook for later aggregation of how many chunks were injected at what
    /// length, or whether it was skipped with zero hits. Tied to turnID so it
    /// can be correlated with `exit_reason` / `last_finish_reason`.
    /// `isFallback` flags the "rescue mode where the top 1 item was truncated
    /// from the head and injected because it did not fit the normal char limit".
    /// It is a mechanism to rescue cases that would be fully skipped via
    /// `truncated_to_zero`; later aggregating "how often fallback fires" serves
    /// as a signal for tuning chunk size / cap.
    func logCodeAutoRAGInjected(
        turnID: UUID,
        chunkCount: Int,
        charCount: Int,
        topScore: Float?,
        truncated: Bool,
        isFallback: Bool = false
    ) {
        let now = Date()
        var parts: [String] = [
            "\(timeFormatter.string(from: now)) [auto_rag] chunks=\(chunkCount)",
            "chars=\(charCount)"
        ]
        if let topScore {
            parts.append(String(format: "top=%.2f", topScore))
        }
        if truncated { parts.append("truncated") }
        if isFallback { parts.append("fallback") }
        logBuffer.append(parts.joined(separator: " "))

        var payload: [String: Any] = [
            "ts": isoFormatter.string(from: now),
            "kind": "code_auto_rag_injected",
            "turn_id": turnID.uuidString,
            "chunk_count": chunkCount,
            "char_count": charCount,
            "truncated": truncated,
            "is_fallback": isFallback
        ]
        if let topScore {
            payload["top_score"] = Double(topScore)
        }
        appendJSONL(payload: payload)
    }

    /// Records the fact that an auto-resume was triggered after detecting
    /// "empty response + finish_reason=stop". Called at the moment a retry is
    /// triggered to rescue the pattern where the model stops returning anything
    /// after the agent loop ran a tool at least once. The recurrence frequency
    /// is measured later as a signal for prompt improvement / model evaluation.
    /// `retryEventID` is a UUID for matching against the `_resolved` event of the
    /// same retry cycle. `triggerRound` is aligned with the key name on the
    /// `_resolved` side.
    func logEmptyResponseAutoRetry(
        turnID: UUID,
        retryEventID: UUID,
        triggerRound: Int
    ) {
        let now = Date()
        logBuffer.append(
            "\(timeFormatter.string(from: now)) [auto_retry] empty_response round=\(triggerRound)"
        )
        let payload: [String: Any] = [
            "ts": isoFormatter.string(from: now),
            "kind": "empty_response_auto_retry",
            "turn_id": turnID.uuidString,
            "retry_event_id": retryEventID.uuidString,
            "trigger_round": triggerRound
        ]
        appendJSONL(payload: payload)
    }

    /// Records how an auto-retry landed at turn end. A counterpart event to
    /// `logEmptyResponseAutoRetry`, which only captured the firing, so the
    /// recovery outcome (final_answer / empty_again / cancelled / error /
    /// max_rounds) can be aggregated later.
    ///
    /// `retryEventID` is shared with the firing side
    /// (`empty_response_auto_retry`) so both events can be joined 1:1 even in
    /// cross-turn aggregation. `retryRecovered` represents "whether the retry
    /// itself worked" independent of the outcome (turn-end path). Even with
    /// `outcome == .maxRounds`, if `retryRecovered == true` we can tell "the
    /// retry recovered but the loop ran long and hit the limit".
    /// `resolvedRound` may be passed as `nil` (e.g. cancel / maxRounds where the
    /// recovery round never even started) — in that case the `resolved_round`
    /// key itself is omitted from the JSONL to make "not started" explicit.
    func logEmptyResponseAutoRetryResolved(
        turnID: UUID,
        retryEventID: UUID,
        triggerRound: Int,
        resolvedRound: Int?,
        resolvedAssistantID: UUID?,
        outcome: String,
        retryRecovered: Bool
    ) {
        let now = Date()
        var displayParts = [
            "\(timeFormatter.string(from: now)) [auto_retry] resolved",
            "trigger=\(triggerRound)",
            "resolved=\(resolvedRound.map(String.init) ?? "-")",
            "outcome=\(outcome)",
            "recovered=\(retryRecovered)"
        ]
        if let resolvedAssistantID {
            displayParts.append("assistant=\(resolvedAssistantID.uuidString.prefix(8))")
        }
        logBuffer.append(displayParts.joined(separator: " "))

        var payload: [String: Any] = [
            "ts": isoFormatter.string(from: now),
            "kind": "empty_response_auto_retry_resolved",
            "turn_id": turnID.uuidString,
            "retry_event_id": retryEventID.uuidString,
            "trigger_round": triggerRound,
            "outcome": outcome,
            "retry_recovered": retryRecovered
        ]
        if let resolvedRound {
            payload["resolved_round"] = resolvedRound
        }
        if let resolvedAssistantID {
            payload["resolved_assistant_id"] = resolvedAssistantID.uuidString
        }
        appendJSONL(payload: payload)
    }

    /// Records the fact that the per-turn dedup history was fully cleared, on
    /// success of a mutating tool (Write / Edit / git_commit) or on a failure
    /// conservatively treated as a mutation. A hook for later aggregation of
    /// "whether suppression came right after a clear", "whether clear frequency
    /// is abnormally high", and "the fraction of conservative clears that were
    /// precondition-only with zero actual harm".
    /// `wasError` is a flag separating "success clear" and "conservative error
    /// clear" in one bit; `reason` is the sub-classification of an error clear
    /// (e.g. `precondition_failed` / `user_rejected` /
    /// `commit_failed_after_possible_mutation`).
    func logToolHistoryCleared(
        turnID: UUID,
        byToolName: String,
        wasError: Bool = false,
        reason: String? = nil
    ) {
        let now = Date()
        var displayParts = [
            "\(timeFormatter.string(from: now)) [history_cleared]",
            "by=\(byToolName)"
        ]
        if wasError { displayParts.append("error=true") }
        if let reason { displayParts.append("reason=\(reason)") }
        logBuffer.append(displayParts.joined(separator: " "))

        var payload: [String: Any] = [
            "ts": isoFormatter.string(from: now),
            "kind": "tool_history_cleared",
            "turn_id": turnID.uuidString,
            "by_tool": byToolName,
            "was_error": wasError
        ]
        if let reason {
            payload["reason"] = reason
        }
        appendJSONL(payload: payload)
    }

    /// Classification of turn-end paths. `rounds` alone could not distinguish
    /// "hit the limit" from "got an empty response on the 30th round and
    /// early-returned", so we emit this explicitly.
    enum TurnExitReason: String {
        /// Exited at the `while rounds < maxToolRounds` boundary (= hit limit).
        case maxRounds = "max_rounds"
        /// Normal end where the model returned a final answer as text rather than
        /// a tool call.
        case finalAnswer = "final_answer"
        /// The model returned nothing (content="" && tool_calls=[]).
        case emptyResponse = "empty_response"
        /// Communication error originating from SSE / HTTP.
        case streamError = "stream_error"
        /// Cancelled via `cancelStreaming()` etc.
        case cancelled
    }

    func logTurnSummary(
        turnID: UUID,
        toolRounds: Int,
        configuredMaxToolRounds: Int,
        exitReason: TurnExitReason,
        lastFinishReason: String?,
        totalInputChars: Int,
        finalAnswerChars: Int,
        totalContextTokens: Int?,
        elapsedSeconds: Double?
    ) {
        let now = Date()
        var parts: [String] = [
            "\(timeFormatter.string(from: now)) [turn] rounds=\(toolRounds)/\(configuredMaxToolRounds)",
            "exit=\(exitReason.rawValue)"
        ]
        if let lastFinishReason {
            parts.append("finish=\(lastFinishReason)")
        }
        parts.append("inputChars=\(totalInputChars)")
        parts.append("answerChars=\(finalAnswerChars)")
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
            "configured_max_tool_rounds": configuredMaxToolRounds,
            "exit_reason": exitReason.rawValue,
            "total_input_chars": totalInputChars,
            "final_answer_chars": finalAnswerChars
        ]
        if let lastFinishReason {
            // The `finish_reason` llama-server returned on the last round
            // (`stop` / `length` / `tool_calls` etc.). Combined with
            // `exit_reason: empty_response`, distinguishes "context-length
            // truncation" from "cut off at stop".
            payload["last_finish_reason"] = lastFinishReason
        }
        if let totalContextTokens {
            payload["total_context_tokens"] = totalContextTokens
        }
        if let elapsedSeconds {
            payload["elapsed_seconds"] = elapsedSeconds
        }
        appendJSONL(payload: payload)
    }

    /// Stream measurement for one round. Whereas `logTurnSummary` aggregates the
    /// whole turn, this is a sample tied to a single `streamOnce` call. Added to
    /// correlate "how much the tool-definition length affects prompt processing
    /// time" via `tools_bytes` × `first_byte_ms` in PoC #1 (dynamic tool
    /// loading). `prompt_bytes` is the byte count of the whole request body
    /// (messages + tools) and can also be used to judge prompt cache hit/miss
    /// (if it drops sharply on round 2+, cache hit; if unchanged, cache miss).
    func logStreamRound(
        turnID: UUID,
        round: Int,
        toolsCount: Int,
        toolsBytes: Int,
        promptBytes: Int,
        preassemblyPayloadOverheadBytes: Int,
        userBytes: Int,
        toolResultBytesTotal: Int,
        lastToolResultBytes: Int,
        messageCount: Int,
        payloadMessageCount: Int,
        payloadHash: String,
        payloadMessages: [[String: Any]],
        nudgePresent: Bool,
        firstByteMs: Int?
    ) {
        let now = Date()
        var parts = [
            "\(timeFormatter.string(from: now)) [stream] round=\(round)",
            "tools=\(toolsCount)",
            "toolsB=\(toolsBytes)",
            "promptB=\(promptBytes)",
            "preB=\(preassemblyPayloadOverheadBytes)",
            "userB=\(userBytes)",
            "trTotalB=\(toolResultBytesTotal)",
            "trLastB=\(lastToolResultBytes)",
            "msgs=\(messageCount)"
        ]
        if nudgePresent {
            parts.append("nudge=1")
        }
        if let firstByteMs {
            parts.append("ttft=\(firstByteMs)ms")
        }
        logBuffer.append(parts.joined(separator: " "))

        var payload: [String: Any] = [
            "ts": isoFormatter.string(from: now),
            "kind": "stream_round",
            "turn_id": turnID.uuidString,
            "round": round,
            "tools_count": toolsCount,
            "tools_bytes": toolsBytes,
            "prompt_bytes": promptBytes,
            // Overhead computed as "user msg byte count incl. override" - "raw
            // user msg byte count". It also includes the wrapper bytes
            // (`[TURN-LOCAL CONTEXT]\n...\n[END CONTEXT]\n\n`), so it slightly
            // diverges from "pure preassembly text length". The name makes that
            // explicit.
            "preassembly_payload_overhead_bytes": preassemblyPayloadOverheadBytes,
            // Size of the latest user msg's original text (before override).
            "user_bytes": userBytes,
            // Total bytes of tool results contained in this round's payload.
            // Used to see the weight of tool output accumulated within the turn.
            "tool_result_bytes_total": toolResultBytesTotal,
            // Content bytes of the single tool message at the tail of history.
            // **Not necessarily the tool result generated in the immediately
            // preceding round** (it just looks at the last `.tool` in history, so
            // if the latest round contains no tool call it points to the previous
            // round's). Used as an immediate value for whether a huge tool result
            // is directly bloating the prefix.
            "last_tool_result_bytes": lastToolResultBytes,
            "message_count": messageCount,
            // Count actually placed in the payload after dropLast and after
            // excluding empty assistants. The delta from the whole
            // session.messages (`message_count`) reveals "how many were
            // excluded/dropped".
            "payload_message_count": payloadMessageCount,
            // SHA-256 short hash of the sortedKeys-normalized payload (=
            // bodyData). For whole-payload match checks when diffing adjacent
            // rounds.
            "payload_hash": payloadHash,
            // Per-message digest of each message placed in the payload (for
            // measurement). Looking at the first index where the hash sequence
            // diverges between adjacent rounds immediately reveals where and in
            // what component cache prefix divergence occurred.
            "payload_messages": payloadMessages,
            // Whether the empty_response auto-retry nudge is at the tail.
            "nudge_present": nudgePresent
        ]
        if let firstByteMs {
            payload["first_byte_ms"] = firstByteMs
        }
        // Tag for the benchmark run. Attached only when `AppSettings.benchSlug`
        // is set. Intended to be filtered with jq via
        // `select(.bench_slug == "bench-shallow")`. Kept on a separate field
        // path because mixing it into the user payload would pollute
        // `user_bytes`. Re-reading from disk every round is for the requirement
        // "switch slug without restarting the app" (a restart also restarts
        // llama-server and loses the warmup KV cache). settings.yaml is a few
        // hundred bytes, so the read cost is negligible.
        // bench_slug resolution order: runtime channel first → disk fallback.
        //   1) If `BenchRunnerService.activeBenchSlug` is set, adopt it.
        //      = the in-app button-driven bench holds the canonical slug.
        //   2) If nil, look at `settings.yaml`'s `bench_slug` as before.
        //      = CLI-path fallback such as `yq -i '.bench_slug = "..."'`.
        // This ordering means that even if a disk write fails at BenchRunner end
        // (cleanup) and a stale slug remains on disk, no mis-tagging occurs as
        // long as the runtime value was cleared to nil via `defer`.
        AppSettingsService.shared.reloadBenchSlugFromDisk()
        let runtimeSlug = BenchRunnerService.shared.activeBenchSlug
        let diskSlug = AppSettingsService.shared.settings.benchSlug
        if let slug = runtimeSlug ?? diskSlug, !slug.isEmpty {
            payload["bench_slug"] = slug
        }
        // `bench_run_id` is issued in BenchRunnerService.start and cleared on all
        // end / cancel / error paths. Viewed together with slug, it isolates a
        // single bench execution from past runs (= BenchAnalyzer's aggregation
        // boundary).
        if let runID = currentBenchRunID {
            payload["bench_run_id"] = runID.uuidString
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

    /// Block until every write enqueued so far has hit the file. Writes are
    /// dispatched async on a serial queue, so a separate process (e.g. a
    /// `lmw -p` reader that exits the moment it sees turn_done) could otherwise
    /// race ahead of this turn's stream_round / turn_summary lines landing on
    /// disk. The CLI bridge calls this right before announcing turn_done. A sync
    /// barrier on the serial queue drains all prior async writes; the bytes are
    /// then in the page cache and visible to other processes' reads.
    func flushPendingWrites() {
        fileWriteQueue.sync {}
    }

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
