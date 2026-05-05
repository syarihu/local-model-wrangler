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

    /// `BenchRunnerService` がベンチ実行中だけ立てる、その実行単位を識別する ID。
    /// `bench_slug` は同じ slug の過去 run と区別がつかないので、`stream_round` の
    /// JSONL に `bench_run_id` を併記して、`BenchAnalyzer` が「今回のボタン経路で
    /// 出した run だけ」を切り出せるようにする。process-local な値で disk
    /// hot-reload は不要 (ベンチ駆動と同じプロセス内で完結)。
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
        isError: Bool,
        suppressedReason: String? = nil
    ) {
        let now = Date()
        let truncFlag = truncated ? " [TRUNC]" : ""
        let suppressedFlag = suppressedReason.map { " [SUPPRESSED:\($0)]" } ?? ""
        // 抑止イベントは「機械的にスキップ」したもので「ツールが Error を返した」
        // のとは原因が違うので、表示でも別マーカーにして混同を避ける。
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
            "is_error": isError,
        ]
        if let suppressedReason {
            payload["suppressed_reason"] = suppressedReason
        }
        appendJSONL(payload: payload)
    }

    /// コード Auto-RAG の skip 理由分類。`code_auto_rag_injected` イベントが
    /// 出ない理由を後段で `turn_summary` と突き合わせるためのキー。
    enum CodeAutoRAGSkipReason: String {
        case featureDisabled = "feature_disabled"
        case noTargets = "no_targets"
        case noIndex = "no_index"
        case indexingInProgress = "indexing_in_progress"
        case embeddingServerOff = "embedding_server_off"
        case emptyUserMessage = "empty_user_message"
        case noSession = "no_session"
        case searchError = "search_error"
        /// 検索結果は出たが char limit で 1 件も入らなかった場合。
        case truncatedToZero = "truncated_to_zero"
    }

    /// `buildCodeAutoRAGPreassembly` が早期 return した理由を記録する。
    /// turn_summary と突き合わせると「どの skip 理由でどれくらいラウンドが
    /// 増えてるか」が見える。
    func logCodeAutoRAGSkipped(turnID: UUID, reason: CodeAutoRAGSkipReason, detail: String? = nil) {
        let now = Date()
        var parts = [
            "\(timeFormatter.string(from: now)) [auto_rag_skip] reason=\(reason.rawValue)",
        ]
        if let detail { parts.append("detail=\(detail)") }
        logBuffer.append(parts.joined(separator: " "))

        var payload: [String: Any] = [
            "ts": isoFormatter.string(from: now),
            "kind": "code_auto_rag_skipped",
            "turn_id": turnID.uuidString,
            "reason": reason.rawValue,
        ]
        if let detail {
            payload["detail"] = detail
        }
        appendJSONL(payload: payload)
    }

    /// 各ターン開始時のコード Auto-RAG 注入結果を記録する。何件のチャンクが
    /// どれくらいの長さで注入されたか、ヒットゼロで skip されたかを後段で
    /// 集計するためのフック。`exit_reason` / `last_finish_reason` と関連付け
    /// 可能な turnID 紐付き。
    /// `isFallback` は「通常の char limit に乗らなかったので、トップ 1 件を頭から
    /// 切り詰めて注入した救済モード」フラグ。`truncated_to_zero` で完全 skip して
    /// しまうケースを救うための仕組みで、後段で「fallback がどれくらい発火してるか」
    /// を集計してチャンクサイズ / cap の調整シグナルにする。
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
            "chars=\(charCount)",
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
            "is_fallback": isFallback,
        ]
        if let topScore {
            payload["top_score"] = Double(topScore)
        }
        appendJSONL(payload: payload)
    }

    /// 「空応答 + finish_reason=stop」を検出して自動再開した事実を記録する。
    /// agent loop が tool を 1 回でも走らせた後にモデルが何も返さず止まるパターンを
    /// 救済するための retry をトリガしたタイミングで呼ぶ。再現頻度を後段で計測し、
    /// プロンプト改善 / モデル評価のシグナルにする。
    /// `retryEventID` は同じ retry サイクルの `_resolved` イベントと突き合わせ
    /// できる UUID。`triggerRound` は `_resolved` 側のキー名と揃えてある。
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
            "trigger_round": triggerRound,
        ]
        appendJSONL(payload: payload)
    }

    /// auto-retry が turn 終了時にどう着地したかを記録する。`logEmptyResponseAutoRetry`
    /// で発火だけ捕えていた状態に対して、復帰の有無 (final_answer / empty_again /
    /// cancelled / error / max_rounds) を後段で集計可能にするための対サイドイベント。
    ///
    /// `retryEventID` は発火側 (`empty_response_auto_retry`) と共通で、両イベントを
    /// turn を跨いだ集計でも 1:1 に join できる。`retryRecovered` は「retry 自身が
    /// 機能したか」を outcome (turn 終了経路) と独立して表す。`outcome == .maxRounds`
    /// でも `retryRecovered == true` なら「retry は復帰したが loop が長く回って
    /// 上限到達」と判別できる。
    /// `resolvedRound` は `nil` のまま渡される場合がある (cancel / maxRounds で
    /// 復帰 round が一度も開始されなかった等) — その時は JSONL から `resolved_round`
    /// キー自体を省略して「未開始」を明示する (codex N-1)。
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
            "recovered=\(retryRecovered)",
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
            "retry_recovered": retryRecovered,
        ]
        if let resolvedRound {
            payload["resolved_round"] = resolvedRound
        }
        if let resolvedAssistantID {
            payload["resolved_assistant_id"] = resolvedAssistantID.uuidString
        }
        appendJSONL(payload: payload)
    }

    /// Mutating ツール (Write / Edit / git_commit) の成功時、または保守的に
    /// mutation 扱いした失敗時に per-turn dedup 履歴を全クリアした事実を記録
    /// する。後段で「clear 直後に抑止が来たか」「clear 頻度が異常に高くないか」
    /// 「保守的 clear のうち precondition だけで実害ゼロだった割合」を集計
    /// できるようにするためのフック。
    /// `wasError` は「成功 clear」と「保守的 error clear」を 1 ビットで分ける
    /// フラグ、`reason` は error clear の細分類 (例: `precondition_failed`
    /// / `user_rejected` / `commit_failed_after_possible_mutation`)。
    func logToolHistoryCleared(
        turnID: UUID,
        byToolName: String,
        wasError: Bool = false,
        reason: String? = nil
    ) {
        let now = Date()
        var displayParts = [
            "\(timeFormatter.string(from: now)) [history_cleared]",
            "by=\(byToolName)",
        ]
        if wasError { displayParts.append("error=true") }
        if let reason { displayParts.append("reason=\(reason)") }
        logBuffer.append(displayParts.joined(separator: " "))

        var payload: [String: Any] = [
            "ts": isoFormatter.string(from: now),
            "kind": "tool_history_cleared",
            "turn_id": turnID.uuidString,
            "by_tool": byToolName,
            "was_error": wasError,
        ]
        if let reason {
            payload["reason"] = reason
        }
        appendJSONL(payload: payload)
    }

    /// ターン終了経路の分類。`rounds` だけでは「上限到達」と「30 回目で空応答が
    /// 来て早期 return」が判別できなかったので、明示的に出すようにした。
    enum TurnExitReason: String {
        /// `while rounds < maxToolRounds` の境界で抜けた (= 上限到達)。
        case maxRounds = "max_rounds"
        /// モデルが tool 呼び出しではなくテキストで最終回答を返した正常終了。
        case finalAnswer = "final_answer"
        /// モデルが何も返さなかった (content="" && tool_calls=[])。
        case emptyResponse = "empty_response"
        /// SSE / HTTP 由来の通信エラー。
        case streamError = "stream_error"
        /// `cancelStreaming()` 等でキャンセルされた。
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
            "exit=\(exitReason.rawValue)",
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
            "final_answer_chars": finalAnswerChars,
        ]
        if let lastFinishReason {
            // 最後のラウンドで llama-server が返した `finish_reason`
            // (`stop` / `length` / `tool_calls` 等)。`exit_reason: empty_response`
            // と組み合わせて「context length 切り捨て」「stop で打ち切り」を判別。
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

    /// 1 ラウンド分のストリーム計測。`logTurnSummary` がターン全体の集計なのに対し、
    /// こちらは 1 回の `streamOnce` 呼び出しに紐づくサンプル。
    /// PoC #1 (動的ツールロード) で「ツール定義の長さが prompt processing 時間に
    /// どれだけ効いているか」を `tools_bytes` × `first_byte_ms` で相関分析するため
    /// に追加した。`prompt_bytes` はリクエスト body 全体 (messages + tools) の
    /// バイト数で、prompt cache の hit/miss 判定にも使える (round 2+ で急に減れば
    /// cache hit、変わらなければ cache miss)。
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
            "msgs=\(messageCount)",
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
            // 「override 込みの user msg バイト数」 - 「原文 user msg バイト数」 で
            // 算出した overhead。ラッパー (`[TURN-LOCAL CONTEXT]\n...\n[END
            // CONTEXT]\n\n`) のバイトも含むので「純粋な preassembly text 長」
            // とは少しズレる。命名でそのことを明示する。
            "preassembly_payload_overhead_bytes": preassemblyPayloadOverheadBytes,
            // 直近 user msg の原文 (override 適用前) サイズ。
            "user_bytes": userBytes,
            // この round の payload に含まれる tool result の合計バイト。
            // turn 内累積したツール出力の重さを見るのに使う。
            "tool_result_bytes_total": toolResultBytesTotal,
            // 履歴末尾にある tool message 1 件の content バイト。**直前 round で
            // 生成された tool result とは限らない** (履歴中の最後の `.tool` を見るだけ
            // で、最新 round が tool 呼び出しを含まない場合は前 round のものを指す)。
            // 巨大 tool result が prefix を直接膨らませてるかの即値として使う。
            "last_tool_result_bytes": lastToolResultBytes,
            "message_count": messageCount,
            // dropLast 後・空 assistant 除外後に実際 payload に載った件数。
            // session.messages 全体 (`message_count`) との差分で「除外/落下が
            // 何件あったか」が分かる。
            "payload_message_count": payloadMessageCount,
            // sortedKeys で正規化した payload (= bodyData) の SHA-256 short hash。
            // 隣接 round 間で diff したいときの全体一致判定用。
            "payload_hash": payloadHash,
            // payload に乗った各メッセージの per-message digest (計測用)。
            // 隣接 round で hash 列が食い違う最初の index を見れば cache prefix
            // divergence の発生位置と成分が即座に分かる。
            "payload_messages": payloadMessages,
            // empty_response auto-retry の nudge が末尾に乗ってるか。
            "nudge_present": nudgePresent,
        ]
        if let firstByteMs {
            payload["first_byte_ms"] = firstByteMs
        }
        // ベンチマーク run のタグ。`AppSettings.benchSlug` が設定されてる時だけ
        // 乗せる。jq で `select(.bench_slug == "bench-shallow")` でフィルタする
        // 想定。user payload に混ぜると `user_bytes` を汚すので別フィールド経路。
        // 毎ラウンド disk から再読込するのは「アプリ再起動なしで slug を切り替え
        // たい」要件のため (再起動すると llama-server も再起動して warmup の
        // KV cache が消える)。settings.yaml は数百バイトで read コストは無視可能。
        // bench_slug の解決順は runtime channel 優先 → disk フォールバック。
        //   1) `BenchRunnerService.activeBenchSlug` が立っていればそれを採用。
        //      = アプリ内ボタン経由のベンチが正規の slug を持っている状態。
        //   2) nil なら従来どおり `settings.yaml` の `bench_slug` を見る。
        //      = `yq -i '.bench_slug = "..."'` などの CLI 経路フォールバック。
        // この優先順により、BenchRunner 終了時 (cleanup) に disk write が失敗して
        // 古い slug が disk に残ったままでも、runtime 値が `defer` で nil に
        // クリアされていれば誤タグ付けが起きない。
        AppSettingsService.shared.reloadBenchSlugFromDisk()
        let runtimeSlug = BenchRunnerService.shared.activeBenchSlug
        let diskSlug = AppSettingsService.shared.settings.benchSlug
        if let slug = runtimeSlug ?? diskSlug, !slug.isEmpty {
            payload["bench_slug"] = slug
        }
        // `bench_run_id` は BenchRunnerService.start で発行・終了 / cancel / error
        // 全経路でクリアされる。slug と組で見れば、ベンチ実行 1 回ぶんを過去 run
        // から切り出せる (= BenchAnalyzer の集計境界)。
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
