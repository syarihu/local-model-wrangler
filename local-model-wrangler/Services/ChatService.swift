import Combine
import CryptoKit
import Foundation
import NaturalLanguage

@MainActor
class ChatService: ObservableObject {
    static let shared = ChatService()

    @Published var sessions: [ChatSession] = []
    @Published var currentSessionID: UUID?
    @Published var isStreaming: Bool = false
    @Published var lastError: String?

    /// Subscribes to `AuxiliaryLLMService.status` and, on the transition to
    /// `.running`, bulk-backfills the sessions still pending in `.queued`. This
    /// is the core of the codex review (H2) design that "retroactively fills in
    /// title generation dropped while the server was not yet running".
    private var auxiliaryStatusSubscription: AnyCancellable?

    private var streamTask: Task<Void, Never>?
    /// Generation ID of the in-flight turn. A token that prevents an old turn
    /// cancelled by `cancelStreaming()` — which keeps running asynchronously —
    /// from overwriting the newly started turn's session state
    /// (`awaitingFirstByteSince` / `currentTurnStartedAt` / `lastTurnElapsed`)
    /// or `isStreaming`. A new UUID is assigned at the start of each turn, and
    /// cleanup-style writes only run "when they match my turn". On cancellation
    /// it is set to `nil` to invalidate the old turn's defer.
    private var activeTurnID: UUID?
    /// Issued tool-call signature → result text, within a turn. A per-turn dedup
    /// table to suppress the behavior of repeating the same call over and over
    /// and melting the context. Local LLMs cheerfully retry failed or
    /// empty-handed calls (measured: list_directory empty result x4 /
    /// search_files "No matches" x7), so from the second call onward we don't
    /// execute it and return an "already called" error to nudge the model to
    /// change course. `startTurn()` creates the entry for a new turnID and
    /// `finishTurn()` removes it so memory doesn't balloon even in long-lived
    /// conversations.
    private var toolCallHistory: [UUID: [String: String]] = [:]
    /// Number of tool-call rounds allowed in one turn (user utterance → final
    /// answer). Read from `AppSettings.maxToolRounds` each time — setting changes
    /// take effect immediately. Lets it be widened or narrowed by hand to match
    /// local LLM quirks.
    var maxToolRounds: Int {
        AppSettingsService.shared.settings.maxToolRounds
    }

    init() {
        // Monitor the auxiliary LLM (title generation etc.) status. On the
        // `.running` transition, retroactively generate pending titles. The
        // call runs on `MainActor`, so the subscriber needs no RunLoop.main
        // scheduling ($status fires under @MainActor isolation).
        auxiliaryStatusSubscription = AuxiliaryLLMService.shared.$status
            .sink { [weak self] status in
                guard let self else { return }
                if case .running = status {
                    self.backfillQueuedTitles()
                }
            }
    }

    /// `select: false` creates the session without making it the app UI's
    /// current selection — used by the CLI bridge so a terminal-initiated
    /// session doesn't yank the chat window away from what the user is viewing.
    @discardableResult
    func newSession(mode: SessionMode? = nil, select: Bool = true) -> UUID {
        // If a mode is passed explicitly, use it; otherwise snapshot the default
        // from AppSettings **only at this moment**. Never read
        // `defaultSessionMode` directly from `runConversation` or `ChatView`: if
        // a setting change took effect retroactively on an existing session, it
        // would break the in-flight prompt cache prefix and the permission
        // boundary at once, producing a TTFT spike.
        let resolvedMode = mode ?? AppSettingsService.shared.settings.defaultSessionMode
        let session = ChatSession(
            id: UUID(),
            title: L10n.chatSessionDefaultTitle,
            createdAt: Date(),
            messages: [],
            targetIDs: [],
            mode: resolvedMode
        )
        sessions.insert(session, at: 0)
        if select {
            currentSessionID = session.id
        }
        return session.id
    }

    func session(id: UUID) -> ChatSession? {
        sessions.first(where: { $0.id == id })
    }

    func deleteSession(id: UUID) {
        sessions.removeAll(where: { $0.id == id })
        if currentSessionID == id {
            currentSessionID = sessions.first?.id
        }
        // Release any approval continuation suspended on behalf of this
        // session so its Task can finish (otherwise the LLM stream is left
        // waiting on a panel the user can no longer reach).
        WriteApprovalService.shared.cancelPending(sessionID: id)
    }

    func toggleTarget(sessionID: UUID, targetID: UUID) {
        guard let session = session(id: sessionID) else { return }
        if let tIdx = session.targetIDs.firstIndex(of: targetID) {
            session.targetIDs.remove(at: tIdx)
        } else {
            session.targetIDs.append(targetID)
        }
    }

    func clearTargets(sessionID: UUID) {
        guard let session = session(id: sessionID) else { return }
        session.targetIDs.removeAll()
    }

    /// `sessionID` is only used to release a pending approval; it defaults to
    /// the app UI's current selection. The CLI bridge passes its own session
    /// (and only calls this while its own turn is the one streaming).
    func cancelStreaming(sessionID: UUID? = nil) {
        streamTask?.cancel()
        streamTask = nil
        // If a new turn starts while the old one is still running asynchronously,
        // the old defer's cleanup could overwrite the new turn's state. Set
        // activeTurnID to nil so the old turn's in-defer guard
        // (`activeTurnID == turnID`) fails.
        activeTurnID = nil
        isStreaming = false
        // If a mutating tool was running, a Task suspended on the approval panel
        // is left behind, so release it as a denial (Task.cancel should fire
        // onCancel, but do it explicitly to be safe).
        if let sid = sessionID ?? currentSessionID {
            WriteApprovalService.shared.cancelPending(sessionID: sid)
        }
    }

    /// Explicitly release the SSE URLSession's connections and internal queue at
    /// app termination. Other long-lived resources (child processes, embedding
    /// server, etc.) are stopped in `applicationWillTerminate`, so this handles
    /// the SSE session here to keep it from slipping through lifecycle
    /// management.
    nonisolated func shutdown() {
        Self.sseSession.invalidateAndCancel()
    }

    /// `sessionID` defaults to the app UI's current selection. The CLI bridge
    /// passes its own session explicitly so a terminal turn is independent of
    /// what the app window has selected.
    @discardableResult
    func send(
        message: String,
        displayContent: String? = nil,
        baseURL: URL,
        modelName: String,
        targets: [ExplorationTarget],
        sessionID: UUID? = nil
    ) -> UUID? {
        guard let sessionID = sessionID ?? currentSessionID, !isStreaming else { return nil }

        appendUserMessage(sessionID: sessionID, content: message, displayContent: displayContent)
        let turnID = startTurn(sessionID: sessionID)

        // Set isStreaming before spawning the Task, so that if something external
        // (BenchRunnerService etc.) polls isStreaming in the gap before
        // runConversation starts running, it isn't misjudged as "not started".
        // `runConversation` also sets `isStreaming = true` at its top, but under
        // MainActor synchronization that's just an idempotent assignment.
        isStreaming = true
        lastError = nil

        streamTask = Task { @MainActor [weak self] in
            await self?.runConversation(
                sessionID: sessionID,
                turnID: turnID,
                baseURL: baseURL,
                modelName: modelName,
                targets: targets
            )
        }
        return turnID
    }

    @discardableResult
    func continueConversation(
        baseURL: URL,
        modelName: String,
        targets: [ExplorationTarget],
        sessionID: UUID? = nil
    ) -> UUID? {
        guard let sessionID = sessionID ?? currentSessionID, !isStreaming else { return nil }

        let turnID = startTurn(sessionID: sessionID)

        isStreaming = true
        lastError = nil

        streamTask = Task { @MainActor [weak self] in
            await self?.runConversation(
                sessionID: sessionID,
                turnID: turnID,
                baseURL: baseURL,
                modelName: modelName,
                targets: targets
            )
        }
        return turnID
    }

    private func setPendingContinuation(sessionID: UUID, value: Bool) {
        guard let session = session(id: sessionID) else { return }
        session.turnState.pendingContinuation = value
    }

    @discardableResult
    private func startTurn(sessionID: UUID) -> UUID {
        let turnID = UUID()
        activeTurnID = turnID
        toolCallHistory[turnID] = [:]
        guard let session = session(id: sessionID) else { return turnID }
        session.turnState.currentTurnStartedAt = Date()
        session.turnState.lastTurnElapsed = nil
        BackendStatsService.shared.startTurn()
        return turnID
    }

    /// Run cleanup only when it matches my turn. A guard so that a cancelled old
    /// turn's defer, or a delayed write after switching to a new turn, doesn't
    /// corrupt the current state.
    private func finishTurn(sessionID: UUID, turnID: UUID) {
        // The dedup table alone is always cleaned regardless of "whether my turn
        // is still alive". Even when activeTurnID became nil via cancellation,
        // leaving the old turnID's entry behind leaks across every long-lived
        // conversation.
        toolCallHistory.removeValue(forKey: turnID)
        guard activeTurnID == turnID else { return }
        guard let session = session(id: sessionID) else { return }
        if let startedAt = session.turnState.currentTurnStartedAt {
            session.turnState.lastTurnElapsed = Date().timeIntervalSince(startedAt)
        }
        session.turnState.currentTurnStartedAt = nil
        activeTurnID = nil
    }

    private func failConversation(sessionID: UUID, content: String) {
        guard let msg = appendAssistantPlaceholder(sessionID: sessionID) else { return }
        msg.content = content
        msg.completedAt = Date()
        lastError = content
    }

    // MARK: - Message helpers

    private func appendUserMessage(sessionID: UUID, content: String, displayContent: String? = nil) {
        guard let session = session(id: sessionID) else { return }
        let msg = ChatMessage(
            id: UUID(),
            role: .user,
            content: content,
            createdAt: Date(),
            displayContent: displayContent
        )
        session.messages.append(msg)

        if session.messages.filter({ $0.role == .user }).count == 1 {
            session.title = String((displayContent ?? content).prefix(40))
        }
    }

    /// Dispatcher for sidebar title generation, called when the first turn
    /// completes.
    ///
    /// State transitions are managed by `TitleGenerationState`.
    /// - `.done` / `.inFlight` / `.failed` sessions return immediately (terminal)
    /// - Sessions whose auxiliary LLM is not `.running` transition to `.queued`
    ///   and wait
    /// - If already running, transition to `.inFlight` and issue the request
    ///
    /// `.failed` was made **terminal** (codex review observation 5): if it
    /// auto-retried every turn after a failure, when the auxiliary LLM is broken
    /// requests would keep flowing periodically and the side effects become hard
    /// to notice. When you want to retry, go through the UI that explicitly
    /// resets to `.idle` via `resetTitleGenerationState(sessionID:)`.
    ///
    /// Does **not** touch the main chat server (port 8080) at all: title
    /// generation is handled by a separate process on a separate port via the
    /// auxiliary LLM server (`AuxiliaryLLMService`), so it doesn't pollute the
    /// main chat's KV cache (codex review M2).
    func generateSessionTitleIfNeeded(sessionID: UUID) {
        guard let session = session(id: sessionID) else { return }
        switch session.titleGenerationState {
        case .done, .inFlight, .failed: return
        case .idle, .queued: break
        }
        guard let firstUser = session.messages.first(where: { $0.role == .user }) else { return }
        let userContent = firstUser.displayContent ?? firstUser.content
        let trimmed = userContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // If the auxiliary LLM isn't running, queue it (codex review H2). When
        // the startup-complete notification arrives, `backfillQueuedTitles()`
        // re-enters and actually issues it.
        guard let baseURL = AuxiliaryLLMService.shared.currentBaseURL() else {
            session.titleGenerationState = .queued
            return
        }
        let modelAlias = AuxiliaryLLMService.shared.currentModelAlias()
        // Raise to `.inFlight` synchronously so that, in the gap before the Task
        // starts, `regenerateSessionTitle` etc. don't dispatch it twice.
        session.titleGenerationState = .inFlight

        Task { @MainActor [weak self] in
            await self?.executeTitleRequest(
                sessionID: sessionID,
                baseURL: baseURL,
                modelAlias: modelAlias,
                userMessage: trimmed
            )
        }
    }

    /// Called when the auxiliary LLM server transitions to `.running`. Picks up
    /// the sessions pending in `.queued` **one at a time** and issues the actual
    /// generation requests. On failure it merely falls to `.failed` and does not
    /// retry infinitely each time startup completes (`.failed` is terminal at the
    /// entry of `generateSessionTitleIfNeeded`, so it isn't retried unless
    /// explicitly reset to `.idle` via `resetTitleGenerationState(sessionID:)`).
    ///
    /// Reason for serialization (codex review observation: backfill burst):
    /// llama-server defaults to roughly `--parallel 1`, so firing them all at
    /// once right after startup with multiple `.queued` entries piled up clogs
    /// the server and raises timeouts / failure rate. Awaiting each request's
    /// completion before moving to the next levels out the load.
    func backfillQueuedTitles() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let queuedIDs = self.sessions
                .filter { $0.titleGenerationState == .queued }
                .map(\.id)
            for sessionID in queuedIDs {
                // Another path (manual regenerate etc.) may have advanced the
                // state in the meantime, so re-check that it's still `.queued`
                // on each iteration.
                guard let session = self.session(id: sessionID) else { continue }
                guard session.titleGenerationState == .queued else { continue }
                guard let firstUser = session.messages.first(where: { $0.role == .user }) else { continue }
                let userContent = firstUser.displayContent ?? firstUser.content
                let trimmed = userContent.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                // The server may stop mid-backfill (e.g. the user `decline()`s
                // the auxiliary LLM), so re-fetch the base URL each time.
                guard let baseURL = AuxiliaryLLMService.shared.currentBaseURL() else { return }
                let modelAlias = AuxiliaryLLMService.shared.currentModelAlias()
                session.titleGenerationState = .inFlight
                await self.executeTitleRequest(
                    sessionID: sessionID,
                    baseURL: baseURL,
                    modelAlias: modelAlias,
                    userMessage: trimmed
                )
            }
        }
    }

    /// Internal helper that only sends the actual request and reflects the
    /// result. It assumes the caller has already handled the entry-state guard,
    /// and suspends with await while `.inFlight`.
    ///
    /// Title handling on failure (revised because codex review's 2nd pass
    /// flagged it as "too destructive"):
    /// - If `lastGeneratedTitle` remains, re-adopt it (= prevents a clean title
    ///   the LLM gave earlier from disappearing due to a transient regeneration
    ///   failure)
    /// - For sessions that have never succeeded, fall back to the first user
    ///   message's `prefix(40)`
    /// The failure itself is visually signaled by the `.failed` state plus the
    /// badge on the `SessionRow` side.
    private func executeTitleRequest(
        sessionID: UUID,
        baseURL: URL,
        modelAlias: String,
        userMessage: String
    ) async {
        let generated = await Self.requestSessionTitle(
            baseURL: baseURL,
            modelName: modelAlias,
            userMessage: userMessage,
            originalUserMessage: userMessage
        )
        guard let session = session(id: sessionID) else { return }
        if let title = generated {
            session.title = title
            session.lastGeneratedTitle = title
            session.titleGenerationState = .done
        } else {
            if let previous = session.lastGeneratedTitle {
                // If there's a previously successful title, revert to it.
                session.title = previous
            } else if let firstUser = session.messages.first(where: { $0.role == .user }) {
                // Fall back to prefix(40) only for sessions that never succeeded.
                let fallback = firstUser.displayContent ?? firstUser.content
                session.title = String(fallback.prefix(40))
            }
            session.titleGenerationState = .failed
        }
    }

    /// Manual regeneration API called from the sidebar's "regenerate title"
    /// button. Even when the state is `.done` / `.failed`, it forcibly resets to
    /// `.idle` and resubmits. While `.inFlight` it does nothing to avoid a
    /// duplicate launch (once a response returns it auto-falls to `.done` or
    /// `.failed`, so the user can press it again afterward).
    func regenerateSessionTitle(sessionID: UUID) {
        guard let session = session(id: sessionID) else { return }
        guard session.titleGenerationState != .inFlight else { return }
        session.titleGenerationState = .idle
        generateSessionTitleIfNeeded(sessionID: sessionID)
    }

    /// Manual reset API called via the UI's "try again" action for sessions in
    /// the `.failed` state. It only resets the state to `.idle`; regeneration
    /// runs at the next `generateSessionTitleIfNeeded(sessionID:)` call. Not used
    /// for `.done` sessions (title overwrite is expected to go through a
    /// separate API).
    func resetTitleGenerationState(sessionID: UUID) {
        guard let session = session(id: sessionID) else { return }
        guard session.titleGenerationState == .failed else { return }
        session.titleGenerationState = .idle
        // If the auxiliary LLM is running, resubmit on the spot; if not, wait for
        // backfill again via `.queued`.
        generateSessionTitleIfNeeded(sessionID: sessionID)
    }

    /// Generates a one-line title with a short single `/v1/chat/completions`
    /// request. Doesn't use streaming, and limits `max_tokens` to return fast.
    /// Returns nil on failure. Uses `URLSession.shared`, separate from the main
    /// chat sseSession, so the sidebar's auxiliary call doesn't drag along the
    /// SSE long-connection timeout settings.
    private nonisolated static func requestSessionTitle(
        baseURL: URL,
        modelName: String,
        userMessage: String,
        // Pass the original input string so the sanitize stage can reject "output
        // that just echoes the user input" (codex review observation: even 4B
        // still has lingering format-collapse cases, so verbatim-copy detection
        // is the last line of defense).
        originalUserMessage: String
    ) async -> String? {
        // If the input is too long the summarization cost balloons, so pass only
        // the beginning.
        let snippet = String(userMessage.prefix(800))
        // Generate the title in the same language the user wrote in, matching the
        // chat reply-language policy. Detect from the request text; the Japanese
        // branch keeps the prompt tuned on-device for the 4B title model, and
        // anything else falls back to a concise English prompt.
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(snippet)
        let systemPrompt: String
        if recognizer.dominantLanguage == .japanese {
            systemPrompt = """
            あなたはチャットセッションのタイトル生成器です。
            ユーザーの最初の依頼内容から、最大20文字の簡潔な日本語タイトルを 1 行だけ返してください。
            - 記号・絵文字・かぎ括弧・前置き・末尾の句読点は付けない
            - 体言止めで、依頼の主題が分かるようにする
            - 出力はタイトル本体のみ
            """
        } else {
            systemPrompt = """
            You are a chat session title generator.
            From the user's first request, return a single concise English title of at most 5 words on one line.
            - No symbols, emoji, quotes, preamble, or trailing punctuation
            - Use a short noun phrase that conveys the topic of the request
            - Output only the title text
            """
        }
        let body: [String: Any] = [
            "max_tokens": 40,
            "messages": [
                ["content": systemPrompt, "role": "system"],
                ["content": snippet, "role": "user"]
            ],
            "model": modelName,
            "stream": false,
            "temperature": 0.2
        ]
        // CLAUDE.md convention: pin dict key order with `.sortedKeys`.
        guard let bodyData = try? JSONSerialization.data(
            withJSONObject: body,
            options: [.sortedKeys]
        ) else { return nil }

        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData
        request.timeoutInterval = 30

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let message = first["message"] as? [String: Any],
                  let content = message["content"] as? String else { return nil }
            return sanitizeGeneratedTitle(content, originalUserMessage: originalUserMessage)
        } catch {
            return nil
        }
    }

    /// Cleans the string the LLM returned into a one-line title of at most 30
    /// characters with no extraneous symbols. On failure (empty, format
    /// collapse, verbatim input copy, etc.) returns nil and treats it as
    /// `.failed`.
    ///
    /// Guards to stamp out the format-collapse patterns that remained in the
    /// real-device evaluation of the 4B model (2026-05-17):
    /// - Output that contains a newline and starts with a Markdown heading or
    ///   emphasis symbol is treated as format collapse
    /// - Output that contains nearly all of `originalUserMessage` is a
    ///   summarization failure (verbatim input copy)
    /// - Output that contains characteristic words from the system prompt
    ///   ("タイトル生成器", "チャットボット", "依頼内容", etc.) is treated as
    ///   prompt leakage
    private nonisolated static func sanitizeGeneratedTitle(
        _ raw: String,
        originalUserMessage: String
    ) -> String? {
        // Remove the reasoning block for models that emit `<think>...</think>`.
        var text = raw
        while let openRange = text.range(of: "<think>"),
              let closeRange = text.range(of: "</think>") {
            text.removeSubrange(openRange.lowerBound ..< closeRange.upperBound)
        }

        // Format-collapse detection: Markdown headings or explanatory-text-like
        // output can't be salvaged. The 4B evaluation #14 observed output like
        // `## チャットセッションタイトル生成器\n\n...`, so reject patterns that
        // are multi-line and start with a Markdown symbol.
        let trimmedRaw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNewline = trimmedRaw.contains("\n")
        let startsLikeMarkdown = trimmedRaw.hasPrefix("##") ||
            trimmedRaw.hasPrefix("**") ||
            trimmedRaw.hasPrefix("# ") ||
            trimmedRaw.hasPrefix("---")
        if hasNewline, startsLikeMarkdown { return nil }

        // System-prompt leakage detection: observed cases on both 4B/1B where
        // characteristic words from the system prompt bleed into the output.
        // Detection words are narrowed to only the "unique phrases" that appear
        // nowhere but the system prompt (codex review fix 7): putting general
        // words like "チャットボット" or "依頼内容を" on the blacklist would drop
        // legitimate titles ("チャットボット改善", "依頼内容を整理", etc.) to
        // `.failed`. Markdown-heading-derived leakage is caught by the heading
        // detection above.
        //
        // Further codex review fix 9: judge the marker by a **compound
        // condition**, not a bare substring. Cases where it appears as part of a
        // legitimate title like "タイトル生成器の改善" are fine to let through;
        // treat it as leakage only when "タイトル生成器" appears standalone, as a
        // prefix match, or in multi-line output.
        let promptLeakageMarkers = [
            "タイトル生成器",
            "簡潔な日本語タイトル",
            // English-prompt equivalents (the title prompt now has an English variant).
            "title generator",
            "concise English title"
        ]
        for marker in promptLeakageMarkers where trimmedRaw.contains(marker) {
            let isLeakage = trimmedRaw == marker
                || trimmedRaw.hasPrefix(marker)
                || hasNewline
            if isLeakage { return nil }
        }

        // Take the first non-empty line.
        let firstLine = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        // Strip leading text and symbols.
        let strip = CharacterSet(charactersIn: "「」『』\"'`*_# 　：:。、.")
        var trimmed = firstLine.trimmingCharacters(in: strip)
        // Strip a "タイトル: xxx" / "Title: xxx" style prefix.
        if let colon = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }),
           trimmed.distance(from: trimmed.startIndex, to: colon) <= 6 {
            trimmed = String(trimmed[trimmed.index(after: colon)...])
                .trimmingCharacters(in: strip)
        }
        guard !trimmed.isEmpty else { return nil }

        // Verbatim-input detection: 4B/1B evaluation #3 had cases that echoed the
        // input as-is. If "overlap between the title candidate and the input /
        // input length" is 80% or more, regard summarization as failed (short
        // inputs are easy to misjudge, so skip those under 12 chars).
        let normalizedInput = originalUserMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedInput.count >= 12, trimmed.count >= 12 {
            let inputPrefix = String(normalizedInput.prefix(min(trimmed.count, normalizedInput.count)))
            if trimmed.hasPrefix(inputPrefix) { return nil }
        }

        if trimmed.count > 30 {
            trimmed = String(trimmed.prefix(30))
        }
        return trimmed
    }

    private func ensureSystemPrompt(sessionID: UUID, targets: [ExplorationTarget], mode: SessionMode) {
        guard let session = session(id: sessionID) else { return }
        let prompt = systemPrompt(for: targets, mode: mode)
        if let firstSystemIdx = session.messages.firstIndex(where: { $0.role == .system }) {
            session.messages[firstSystemIdx].content = prompt
        } else {
            let msg = ChatMessage(id: UUID(), role: .system, content: prompt, createdAt: Date())
            session.messages.insert(msg, at: 0)
        }
    }

    private func systemPrompt(for targets: [ExplorationTarget], mode: SessionMode) -> String {
        var lines: [String] = []

        // Pin the mode line at the top. The mode is locked after the session
        // starts, so this string is stable across turns and doesn't break the
        // prompt cache prefix. If tools[] and the description don't match, the
        // local LLM tends to hallucinate unadvertised tools via text fallback,
        // so the capability description is generated from here.
        lines.append("Session mode: \(mode.rawValue.uppercased()) — \(mode.shortDescription)")
        lines.append("")

        if !targets.isEmpty {
            lines.append("You are a code exploration assistant. The user selected the following repositories to explore:")
            for target in targets {
                lines.append("- \(target.name): \(target.path)")
            }
            lines.append("")
            lines.append(capabilitySummary(for: mode))
            lines.append("")
            lines.append("IMPORTANT: Use ONLY the function tools provided to you via the function-calling API for this turn.")
            lines.append("Do NOT print tool names, JSON, or any tool_calls block as plain text — the runtime executes function calls automatically.")
            lines.append("Do NOT invent tool names that are not in the provided tools list — the runtime rejects unknown names.")
            lines.append("")
            lines.append("CRITICAL — DO NOT STOP EARLY:")
            lines.append("- The user's request often requires MULTIPLE tool calls in sequence (read several files, edit several files, then verify).")
            lines.append("- After each tool result, ask yourself: \"Have I fully completed everything the user asked for?\" If the answer is no or unclear, CALL ANOTHER TOOL — do not write a final reply yet.")
            lines.append("- A final reply (no tool call) means \"I am done.\" Only do this once every part of the request is actually finished.")
            lines.append("- If the user said \"edit these 4 files\", you must edit all 4 before replying. If they said \"investigate X and fix Y\", you must finish both before replying.")
            lines.append("- Default behaviour when in doubt: call one more tool to make progress, instead of writing a wrap-up message.")
            lines.append("")
            lines.append("PATH RULES:")
            lines.append("- ALWAYS pass an ABSOLUTE path that is one of the listed paths above or a subpath under them.")
            lines.append("- NEVER pass relative paths like \".\", \"./src\", \"src/foo.swift\", or just a filename. Tools will reject them.")
            lines.append("- Do not guess at paths outside the listed targets. The user only granted access to the listed paths; reaching outside (e.g. ~/Desktop, ~/Documents) will fail with a macOS permission prompt and waste tool rounds.")
            lines.append("")
            lines.append("TOOL SELECTION RULES (follow strictly to save tool rounds and tokens):")
            lines.append(
                "1. CONCEPTUAL queries (\"auth flow\", \"where errors are logged\", "
                    + "\"ログ出してる場所\", \"how does X work\") → call `semantic_search` FIRST. "
                    + "It returns ranked snippets in one shot, often eliminating follow-up reads."
            )
            lines.append(
                "2. EXACT-IDENTIFIER queries (known function name, error message, type name) "
                    + "→ use `grep` for the literal string."
            )
            lines.append(
                "3. `read_file` is a LAST RESORT — first narrow the target with `semantic_search` "
                    + "or `grep`. Reading large files blindly burns context."
            )
            lines.append(
                "3a. When you do call `read_file`, prefer `offset` (1-indexed start line) and "
                    + "`limit` (line count) to fetch ONLY the lines you need. Re-reading the same "
                    + "file in full from multiple rounds is the single biggest source of prompt "
                    + "bloat in long sessions."
            )
            lines.append(
                "4. If `semantic_search` is not in your available tools (embedding server off "
                    + "or index empty), fall back to `grep` for both case 1 and case 2."
            )
        }

        // Reply in whatever language the user writes in, instead of a fixed
        // language. This is a static instruction (it doesn't depend on the actual
        // message), so it stays identical across turns/sessions and never perturbs
        // the prompt-cache prefix.
        lines.append("Reply to the user concisely, in the same language the user writes in.")

        // The local LLM doesn't know the current date due to its training
        // cutoff, so put a date that updates every turn at the end. It's at the
        // end rather than the start to match how llama-server / mlx_lm.server's
        // prompt cache only reuses "the range where the prefix matches" — placing
        // the date at the start would full-prefill the entire system prompt +
        // conversation history every time the day changes. With day-level
        // granularity the prompt cache stays valid all day. When second-level
        // exact time is needed the `current_datetime` tool returns it, so this is
        // deliberately rounded to day granularity here.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd EEEE"
        lines.append("Today's date: \(formatter.string(from: Date()))")
        return lines.joined(separator: "\n")
    }

    /// Mode-linked capability description. Aligns the wording with the effective
    /// set passed in `tools[]` to suppress the local LLM hallucinating
    /// unadvertised tool names. In `.explore` it deliberately states "edit /
    /// commit are unavailable in this session" so the system can present a
    /// consistent rejection reason when the model tries to call `Write` from its
    /// prior knowledge.
    private func capabilitySummary(for mode: SessionMode) -> String {
        switch mode {
        case .explore:
            return "Available capabilities: file exploration "
                + "(list_directory, read_file, search_files, search_files_regex, grep), "
                + "semantic_search (when indexed), local git inspection (git), "
                + "GitHub via the gh CLI (gh), and live web lookups via web_search "
                + "(Gemini-grounded Google Search; rate-limited per session — use sparingly) "
                + "— all read-only. "
                + "File edits, git commits, pushes, and shell command execution "
                + "are NOT available in this session."
        case .edit:
            return "Available capabilities: file exploration tools (read-only) plus "
                + "write operations scoped to the listed paths — Write to create/overwrite "
                + "a file, Edit to replace exact text in a file, git_commit to stage and "
                + "commit, git_create_branch to start a branch. "
                + "git_commit / git_create_branch surface an inline approval panel before "
                + "running. Live web lookups via web_search (Gemini-grounded Google Search; "
                + "rate-limited per session) are also available. "
                + "Remote pushes (git_push, gh_pr_create) and shell command "
                + "execution are NOT available."
        case .command:
            return "Available capabilities: full read + write toolset, plus remote "
                + "operations (git_push, gh_pr_create), live web lookups via web_search "
                + "(Gemini-grounded Google Search; rate-limited per session), web_fetch "
                + "(approval-required URL fetch with sandbox + SSRF block + size cap), and "
                + "arbitrary shell command execution (run_command). Every shell command "
                + "and every web_fetch invocation surfaces an inline approval panel before "
                + "running — pick `timeout_seconds` to fit the command's nature "
                + "(default 300, builds typically 600-1800). "
                + "Use run_command only when no more specific tool fits — prefer "
                + "Write/Edit/git_* for file and git operations."
        case .autoCommand:
            return "Available capabilities: same as command mode (full read + write + "
                + "shell + web_search + web_fetch), but `run_command` invocations that you "
                + "mark as safe will execute without asking the user. "
                + "web_fetch STILL requires approval in this mode (every URL fetch the user "
                + "must confirm) because it fans out to arbitrary remote hosts. "
                + "Write / Edit are auto-approved as "
                + "in other modes. `git_commit` / `git_create_branch` STILL require "
                + "approval in this mode because git hooks (`pre-commit`, "
                + "`commit-msg`, `post-checkout`) can run arbitrary code. "
                + "`git_push` / `gh_pr_create` STILL require approval because they "
                + "publish to a remote. For `run_command`, you decide: pass "
                + "`requires_approval: true` for anything potentially dangerous "
                + "(rm -rf of meaningful directories, package installs that run "
                + "postinstall scripts, force pushes, modifying files outside the "
                + "listed targets, network side effects, etc.); pass `false` (or omit) "
                + "for safe diagnostic / build / test commands. The runtime "
                + "additionally forces approval for sudo / rm -rf of root-or-home / "
                + "remote code execution (curl|sh / bash <(curl)) / raw disk writes "
                + "(dd / mkfs / diskutil eraseDisk) / recursive permission changes on "
                + "system paths / fork bombs, regardless of your hint. Be "
                + "conservative — when in doubt, set requires_approval to true."
        }
    }

    /// Stores the turn-scoped preassembly text (Global Context + Code Auto-RAG)
    /// into session.messages "**prepended to the most recent user message's
    /// `payloadContentOverride`**". The old implementation
    /// (`appendPreassemblyMessage`) inserted a new system message at index 1 and
    /// removed it at turn end, but with that approach every new turn shifted all
    /// token positions after 970 (= end of the system prompt), so llama.cpp's KV
    /// cache discarded everything past the pos=970 checkpoint, and as a result
    /// re-evaluated 30K tokens of history at the start of turn 2, causing TTFT
    /// spikes over 3 minutes (measured).
    /// The new approach binds preassembly to the user msg of the turn it
    /// occurred in and keeps it immutable thereafter: past turns' user msgs stay
    /// in history retaining their `payloadContentOverride`, so the cache prefix
    /// is stable and a new turn's re-evaluation range is just the few hundred
    /// tokens of "new user msg + new preassembly".
    /// Old search results remain in history, but since they're tied to a past
    /// user msg the LLM interprets them as "context specific to a past question",
    /// which is safer than staying as a system instruction (the old approach).
    /// Does nothing when preassembly is `nil` / empty / the session is absent /
    /// no user msg exists.
    private func applyPreassemblyToLastUser(sessionID: UUID, text: String?) {
        guard let text, !text.isEmpty else { return }
        guard let session = session(id: sessionID) else { return }
        guard let userMsg = session.messages.last(where: { $0.role == .user }) else { return }
        // If an override is already set, skip before overwriting to stay
        // idempotent. Prevents the accident of duplicate prepending when build
        // runs two or more times within the same turn.
        if userMsg.payloadContentOverride != nil { return }
        let wrapped = "[TURN-LOCAL CONTEXT]\n\(text)\n[END CONTEXT]\n\n\(userMsg.content)"
        userMsg.payloadContentOverride = wrapped
    }

    /// Generic helper that removes the message with the given ID from
    /// `session.messages`. The old preassembly removal path became unnecessary
    /// after migrating to `applyPreassemblyToLastUser`'s persistence approach,
    /// but this is still used by other turn-scoped message removals such as the
    /// `emptyResponseNudge` turn-end cleanup.
    private func removeMessage(sessionID: UUID, messageID: UUID) {
        guard let session = session(id: sessionID) else { return }
        session.messages.removeAll { $0.id == messageID }
    }

    /// Turn-scoped nudge message used for the single automatic retry when "the
    /// previous round returned an empty response (`finish_reason: stop` +
    /// content="") and there was at least one tool execution before it". Its
    /// role is to correct the model's misunderstanding of "empty response =
    /// stop", nudging it to either write a final answer or call one more tool.
    /// Placed at the **end** of session.messages (= right after the most recent
    /// tool result). This way, in the payload from
    /// `buildPayloadMessages(messages: ...dropLast())` that drops the next
    /// assistant placeholder, the nudge remains as the last element and acts as a
    /// strong recency instruction. Always removed in the turn-end defer (same
    /// lifetime management as preassembly).
    ///
    /// The stored role stays `.system` (the UI auto-hides it in messagesArea),
    /// but `transportRoleOverride = .user` is attached so it's sent with the user
    /// role in the payload. History: in a past session (2026-05-04) a
    /// system-role nudge didn't recover, but when the user manually sent a
    /// "continue" user message it succeeded. The hypothesis is "a system message
    /// at the end is weak against a local LLM already in 'done mode', while the
    /// user role is a stronger 'continue the conversation' signal". The wording
    /// is shaped to explicitly state "continue the same task / not a new task /
    /// don't surface this text".
    private func appendEmptyResponseNudge(sessionID: UUID) -> UUID? {
        guard let session = session(id: sessionID) else { return nil }
        let id = UUID()
        let nudge = "Continue the SAME task using the tool results above. "
            + "This is an internal continuation request, not a new user task. "
            + "Do not mention this message in your reply. "
            + "Either provide the missing final answer for the user, "
            + "or call the next necessary tool to keep working."
        let msg = ChatMessage(
            id: id,
            role: .system,
            content: nudge,
            createdAt: Date(),
            transportRoleOverride: .systemAsUser
        )
        session.messages.append(msg)
        return id
    }

    /// Appends a new assistant placeholder message at the end and returns its
    /// class reference. By letting the caller do token append during streaming
    /// (`message.content += text`) directly against the ref, this eliminates the
    /// cost of linearly scanning the entire history with
    /// `messages.firstIndex(where:)` on every flush. Turns the per-call O(N)
    /// flush — which got worse as the history count grew — into O(1).
    @discardableResult
    private func appendAssistantPlaceholder(sessionID: UUID) -> ChatMessage? {
        guard let session = session(id: sessionID) else { return nil }
        let msg = ChatMessage(id: UUID(), role: .assistant, content: "", createdAt: Date())
        session.messages.append(msg)
        return msg
    }

    private func appendToolPlaceholder(sessionID: UUID, callID: String) -> UUID {
        let id = UUID()
        guard let session = session(id: sessionID) else { return id }
        let msg = ChatMessage(
            id: id,
            role: .tool,
            content: "",
            createdAt: Date(),
            toolCallID: callID
        )
        session.messages.append(msg)
        return id
    }

    private func updateToolMessage(sessionID: UUID, messageID: UUID, content: String) {
        guard let session = session(id: sessionID),
              let msgIdx = session.messages.firstIndex(where: { $0.id == messageID })
        else { return }
        session.messages[msgIdx].content = content
        session.messages[msgIdx].completedAt = Date()
    }

    private func attachToolResult(sessionID: UUID, assistantID: UUID, callID: String, result: String, isError: Bool) {
        guard let session = session(id: sessionID),
              let msgIdx = session.messages.firstIndex(where: { $0.id == assistantID })
        else { return }
        guard var calls = session.messages[msgIdx].toolCalls,
              let callIdx = calls.firstIndex(where: { $0.id == callID })
        else { return }
        calls[callIdx].resultText = result
        calls[callIdx].isError = isError
        session.messages[msgIdx].toolCalls = calls
    }

    // MARK: - Text-format tool call fallback

    /// Parse tool calls that the model wrote as plain text (markdown JSON / <tool_call> tags)
    /// instead of using the tool_calls API field.
    static func extractToolCallsFromText(_ text: String) -> [ToolInvocation] {
        var calls: [ToolInvocation] = []

        // Markdown code fences: ```json ... ``` or ``` ... ```
        let fencePattern = "```(?:json|tool_call|tool_calls)?\\s*\\n([\\s\\S]*?)```"
        if let regex = try? NSRegularExpression(pattern: fencePattern) {
            let nsText = text as NSString
            let range = NSRange(location: 0, length: nsText.length)
            for match in regex.matches(in: text, range: range) where match.numberOfRanges >= 2 {
                let block = nsText.substring(with: match.range(at: 1))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let data = block.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) {
                    calls.append(contentsOf: extractCalls(from: parsed))
                }
            }
        }

        // <tool_call>{...}</tool_call> tags
        let xmlPattern = "<tool_call>\\s*([\\s\\S]*?)\\s*</tool_call>"
        if let regex = try? NSRegularExpression(pattern: xmlPattern) {
            let nsText = text as NSString
            let range = NSRange(location: 0, length: nsText.length)
            for match in regex.matches(in: text, range: range) where match.numberOfRanges >= 2 {
                let inner = nsText.substring(with: match.range(at: 1))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let data = inner.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) {
                    calls.append(contentsOf: extractCalls(from: parsed))
                }
            }
        }

        return calls
    }

    private static func extractCalls(from object: Any) -> [ToolInvocation] {
        if let array = object as? [[String: Any]] {
            return array.compactMap { makeToolInvocation(from: $0) }
        }
        if let dict = object as? [String: Any] {
            if let toolCalls = dict["tool_calls"] as? [[String: Any]] {
                return toolCalls.compactMap { makeToolInvocation(from: $0) }
            }
            if let call = makeToolInvocation(from: dict) {
                return [call]
            }
        }
        return []
    }

    private static func makeToolInvocation(from dict: [String: Any]) -> ToolInvocation? {
        // Names appear under several different keys depending on the model.
        let nestedFunction = dict["function"] as? [String: Any]
        guard let name = (dict["name"] as? String)
            ?? (dict["tool"] as? String)
            ?? (nestedFunction?["name"] as? String)
        else { return nil }

        var argsJSON = "{}"
        let argsValue = dict["arguments"] ?? dict["parameters"] ?? dict["args"] ?? nestedFunction?["arguments"]
        if let argsDict = argsValue as? [String: Any] {
            // CLAUDE.md convention: JSONSerialization must always use
            // `.sortedKeys`. If key order varies for the same arguments, the
            // `assistant.toolCalls[].arguments` history bytes aren't stable
            // across turns and break the prompt cache prefix.
            if let data = try? JSONSerialization.data(withJSONObject: argsDict, options: [.sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                argsJSON = str
            }
        } else if let argsStr = argsValue as? String {
            argsJSON = argsStr
        }

        let id = (dict["id"] as? String) ?? "call_fallback_\(UUID().uuidString.prefix(8))"
        return ToolInvocation(
            id: id,
            name: name,
            arguments: argsJSON,
            resultText: nil,
            isError: false
        )
    }

    // MARK: - Core conversation loop

    private func runConversation(
        sessionID: UUID,
        turnID: UUID,
        baseURL: URL,
        modelName: String,
        targets: [ExplorationTarget]
    ) async {
        // Guard against the early-cancel race: if `cancelStreaming()` is called
        // right after send() set `isStreaming = true` + spawned the Task but
        // before the Task starts running, `activeTurnID` is set to nil and
        // `isStreaming` falls to false. Coming here as-is would re-light the
        // state, but the defer's `activeTurnID == turnID` guard can't reset
        // `isStreaming = false` and it sticks. Early-return to leave without
        // touching state.
        guard activeTurnID == turnID else { return }
        isStreaming = true
        lastError = nil
        setPendingContinuation(sessionID: sessionID, value: false)
        let turnStart = Date()
        let configuredMaxToolRounds = maxToolRounds
        var rounds = 0
        var lastFinalAnswer = ""
        // Default is cancelled. Each return path / loop end overwrites it with
        // the appropriate value before returning / exiting. The defer feeds this
        // final value into turn_summary.
        var exitReason: AgentMetricsLogger.TurnExitReason = .cancelled
        // Holds the finish_reason the last streamOnce returned, for turn_summary.
        var lastFinishReason: String?
        // Whether at least one tool ran during the turn. Used to judge the
        // empty_response auto-retry firing condition "there was a tool execution
        // just before". So that a completely empty dialogue (the user just said
        // hello) doesn't retry even if an empty response comes back.
        var ranAnyToolThisTurn = false
        // Number of empty_response auto-retry firings. Allowed only once; beyond
        // that, fall to the normal empty_response path (infinite-loop
        // prevention).
        var emptyResponseRetries = 0
        // The nudge system message ID for empty_response retry. Always removed in
        // the turn-end defer so it doesn't pollute history.
        var emptyResponseNudgeID: UUID?
        // Per-turn event log for auto-retry. The source for firing, recovery
        // projection, and JSONL output. Held as an array to leave room for a
        // future increase of the retry limit (currently max 1).
        var autoRetryEvents: [AutoRetryEvent] = []
        // ID of the event that is "currently firing and whose outcome isn't yet
        // determined". Each time the recovery-side assistant is newly created,
        // recoveryMetadata is transferred; at turn end (defer) the outcome is
        // determined from exitReason and dropped to JSONL.
        var pendingRetryEventID: UUID?
        defer {
            // Drop isStreaming only while my turn is still alive. Prevents the old
            // defer from mistakenly stopping a new turn via `isStreaming = false`
            // when a new turn started right after a cancellation.
            if activeTurnID == turnID {
                isStreaming = false
            }
            finishTurn(sessionID: sessionID, turnID: turnID)
            // Always remove the empty_response retry nudge at the end so it isn't
            // carried over to the next turn.
            if let id = emptyResponseNudgeID {
                removeMessage(sessionID: sessionID, messageID: id)
            }
            // Determine any unresolved auto-retry event from exitReason and drop
            // it to JSONL. recoveryMetadata was already attached to the assistant
            // at projection time (placeholder creation), but the outcome was nil
            // then. Re-insert it here with the determined value so the
            // UI/transcript-export side can read the outcome too.
            if let eventID = pendingRetryEventID,
               let idx = autoRetryEvents.firstIndex(where: { $0.id == eventID }) {
                let outcome: AutoRetryOutcome = {
                    switch exitReason {
                    case .finalAnswer: return .finalAnswer
                    case .emptyResponse: return .emptyAgain
                    case .cancelled: return .cancelled
                    case .streamError: return .error
                    case .maxRounds: return .maxRounds
                    }
                }()
                autoRetryEvents[idx].outcome = outcome
                let event = autoRetryEvents[idx]
                // If the associated assistant still remains in session.messages,
                // replace it with metadata that includes the outcome. The
                // outcome that was nil at projection time is filled in here with
                // the determined value.
                if let resolvedID = event.resolvedAssistantID,
                   let assistant = session(id: sessionID)?.messages.first(where: { $0.id == resolvedID }) {
                    assistant.recoveryMetadata = RecoveryMetadata(
                        eventID: event.id,
                        triggerRound: event.triggerRound,
                        outcome: outcome
                    )
                }
                // Pass `resolvedRound` as nil: leave the case where it ended
                // before the recovery round began (cancel/maxRounds) in JSONL as
                // "not started", so the `rounds` interpolation that shares
                // `turn_id` doesn't shift the timeline by one round.
                AgentMetricsLogger.shared.logEmptyResponseAutoRetryResolved(
                    turnID: turnID,
                    retryEventID: event.id,
                    triggerRound: event.triggerRound,
                    resolvedRound: event.resolvedRound,
                    resolvedAssistantID: event.resolvedAssistantID,
                    outcome: outcome.rawValue,
                    retryRecovered: event.retryRecovered
                )
                pendingRetryEventID = nil
            }
            // Measurement: always emit a turn summary on either the
            // completion or interruption path. `displayedTotalContext` is the
            // latest value based on the LLM side's usage report.
            let totalInputChars = session(id: sessionID)
                .map { $0.messages.reduce(0) { $0 + $1.content.count } } ?? 0
            AgentMetricsLogger.shared.logTurnSummary(
                turnID: turnID,
                toolRounds: rounds,
                configuredMaxToolRounds: configuredMaxToolRounds,
                exitReason: exitReason,
                lastFinishReason: lastFinishReason,
                totalInputChars: totalInputChars,
                finalAnswerChars: lastFinalAnswer.count,
                totalContextTokens: BackendStatsService.shared.displayedTotalContext,
                elapsedSeconds: Date().timeIntervalSince(turnStart)
            )

            // When the first assistant response is finalized, have the LLM
            // briefly summarize the sidebar session title. Title generation goes
            // through `AuxiliaryLLMService` (a separate process running on ports
            // 8082-8090), so it doesn't touch the main chat's KV cache at all
            // (codex review M2). If the auxiliary LLM isn't running / not
            // enabled, it's queued in `.queued` and retroactively generated on
            // the startup-complete notification (`backfillQueuedTitles`) (codex
            // review H2).
            if !lastFinalAnswer.isEmpty {
                generateSessionTitleIfNeeded(sessionID: sessionID)
            }
        }

        // In the case "the most recent user msg already has
        // payloadContentOverride" = "a continuation turn after preassembly was
        // actually injected in the previous turn", skip rebuilding. Even if
        // rebuilt, the override idempotency guard prevents overwrite, so it would
        // only pay the embedding/search cost and throw the result away — so don't
        // build at all.
        // Note: "whether it's a continuation turn" and "whether override is
        // already set" don't fully coincide: if preassembly was empty in the
        // previous turn (= no targets selected / Auto-RAG disabled etc.), the
        // override continues as nil and a rebuild runs here. That's correct
        // behavior (if the reason it was empty last time is resolved, load it
        // this time), so build rather than skip.
        // The path for wanting new preassembly is when the user sends a new user
        // msg.
        let alreadyHasOverride: Bool = {
            guard let session = session(id: sessionID),
                  let userMsg = session.messages.last(where: { $0.role == .user })
            else {
                return false
            }
            return userMsg.payloadContentOverride != nil
        }()

        // Pull related chunks of Global Context (CLAUDE.md / AGENTS.md etc.)
        // against the latest user utterance and add them as a system prompt for
        // this turn only. For unrelated queries nothing is injected, so it
        // doesn't consume ctx.
        let preassembled: PreassemblyResult = alreadyHasOverride
            ? PreassemblyResult(text: nil, contexts: [])
            : await buildGlobalContextPreassembly(sessionID: sessionID, targets: targets)
        let globalPreassembly = preassembled.text
        let preassemblyContexts = preassembled.contexts

        // Code Auto-RAG: pull related code chunks from
        // SemanticIndexService and inject them as a system message. The aim is to
        // reduce the number of steps the LLM spends exploring with tools. nil if
        // `enableCodeAutoRAG` is off / no index / no targets selected.
        let codeAutoRAG = alreadyHasOverride
            ? nil
            : await buildCodeAutoRAGPreassembly(
                sessionID: sessionID,
                turnID: turnID,
                targets: targets
            )

        // Combine the two streams of preassembly text into a single system
        // message. The order is CLAUDE.md/AGENTS.md instructions → code body,
        // giving a "rules → concrete examples" flow. If both are nil, don't send
        // preassembly at all.
        let preassembly: String?
        switch (globalPreassembly, codeAutoRAG) {
        case let (lhs?, rhs?):
            preassembly = lhs + "\n\n" + rhs
        case let (lhs?, nil):
            preassembly = lhs
        case let (nil, rhs?):
            preassembly = rhs
        case (nil, nil):
            preassembly = nil
        }

        // Snapshot the session's permission mode here. It assumes the mode
        // doesn't change across turns (the `ChatView` side disables the picker
        // after the first user msg), so one turn's effective tool set and system
        // prompt are completely fixed.
        let sessionMode: SessionMode = session(id: sessionID)?.mode ?? .explore

        // Always build the system prompt regardless of whether exploration
        // targets exist (to include the current date / mode line).
        ensureSystemPrompt(sessionID: sessionID, targets: targets, mode: sessionMode)

        // Persist preassembly "**prepended to the most recent user message's
        // `payloadContentOverride`**". `buildPayloadMessages` prefers the
        // override when building the payload, so it's naturally included in every
        // round's send. The old implementation (insert a system message at index
        // 1 → remove at turn end) shifted token positions every new turn,
        // breaking the KV cache prefix and causing TTFT spikes over 3 minutes.
        // The new approach binds to the user msg and is immutable thereafter, so
        // the prefix is preserved across turns and the cache stays alive.
        applyPreassemblyToLastUser(sessionID: sessionID, text: preassembly)

        // Always expose "target-independent" tools like current_datetime.
        var definitions: [[String: Any]] = BuiltinToolProvider.alwaysOnToolDefinitions()
        let alwaysOnNames: Set<String> = Set(
            BuiltinToolProvider.alwaysOnTools.map(\.name)
        )
        // Accumulate the advertised MCP tool names for use by the later
        // allowlist.
        var advertisedMCPNames: Set<String> = []
        let semanticEnabled = AppSettingsService.shared.settings.semanticSearchState == .enabled
            && EmbeddingServerService.shared.status == .running
            && SemanticIndexService.shared.totalChunks > 0
            && !SemanticIndexService.shared.isIndexing
        if !targets.isEmpty {
            definitions.append(contentsOf: BuiltinToolProvider.openAIToolDefinitions(
                includingSemanticSearch: semanticEnabled
            ))
        }

        // Optionally fold in any registered MCP servers — independent of the
        // exploration-target gate above, because external MCPs (task trackers,
        // docs, analytics) are useful in chats with no repo selected. We don't
        // fail the conversation when MCP is unavailable.
        //
        // MCP tools are of unknown origin (can't guarantee read-only vs
        // write-only), so don't advertise them outside `.command` mode.
        // Advertising them in `.explore` / `.edit` would let the boundary
        // the mode promised be crossed via MCP. The mode gate also means we
        // don't spawn stdio servers for sessions that can't use them.
        if sessionMode >= .command {
            let client = MCPRegistry.shared
            if !client.isInitialized {
                _ = await client.setup()
            }
            if client.isInitialized, !client.tools.isEmpty {
                let builtinNames = Set(BuiltinToolProvider.tools.map(\.name))
                // Stable-sort by function name before appending. The MCP
                // server's `tools/list` return order isn't fixed by spec, and
                // if it varies on each connection the `tools[]` array bytes
                // change and break llama.cpp's prompt cache prefix.
                let mcpDefs = client.openAIToolDefinitions()
                    .filter { def in
                        guard let function = def["function"] as? [String: Any],
                              let name = function["name"] as? String
                        else { return true }
                        return !builtinNames.contains(name)
                    }
                    .sorted { lhs, rhs in
                        let lname = (lhs["function"] as? [String: Any])?["name"] as? String ?? ""
                        let rname = (rhs["function"] as? [String: Any])?["name"] as? String ?? ""
                        return lname < rname
                    }
                for def in mcpDefs {
                    if let function = def["function"] as? [String: Any],
                       let name = function["name"] as? String {
                        advertisedMCPNames.insert(name)
                    }
                }
                definitions.append(contentsOf: mcpDefs)
            }
        }

        // Mode filter: narrow to the builtin set allowed in `.explore` / `.edit`
        // / `.command`. always-on (`current_datetime`) passes regardless of mode.
        let modeAllowedBuiltin = BuiltinToolProvider.allowedBuiltinNames(
            in: sessionMode,
            semanticSearchEnabled: semanticEnabled
        )
        definitions = definitions.filter { def in
            guard let function = def["function"] as? [String: Any],
                  let name = function["name"] as? String
            else { return false }
            if alwaysOnNames.contains(name) { return true }
            if BuiltinToolProvider.handles(name) {
                return modeAllowedBuiltin.contains(name)
            }
            // For MCP, pass only the set already accumulated into
            // advertisedMCPNames (empty set if the `.command` guard above
            // rejected it).
            return advertisedMCPNames.contains(name)
        }

        // PoC #1: further narrow `tools[]` according to tool_benchmark_mode. A
        // temporary switch to verify "whether the total volume of tool
        // definitions affects first-token latency" before introducing dynamic
        // tool loading. `.full` is production behavior; the others are used only
        // to gather TTFT samples, on the premise that chat behavior breaks.
        let benchmarkMode = AppSettingsService.shared.settings.toolBenchmarkMode
        if benchmarkMode != .full {
            let allowed: Set<String> = {
                switch benchmarkMode {
                case .full:
                    return [] // unreachable
                case .coreOnly:
                    return [
                        "read_file",
                        "search_files",
                        "search_files_regex",
                        "grep",
                        "Write",
                        "Edit",
                        "semantic_search",
                        "current_datetime"
                    ]
                case .minimal:
                    return ["read_file"]
                }
            }()
            definitions = definitions.filter { def in
                guard let function = def["function"] as? [String: Any],
                      let name = function["name"] as? String
                else { return false }
                return allowed.contains(name)
            }
        }

        // The set of tool names advertised in this turn. Used as the allowlist to
        // reject before dispatch when the model hallucinates "a tool not
        // advertised in this turn" via the `executeToolCalls` / text-fallback
        // path. This is the heart of the mode boundary (= merely removing a tool
        // name from tools[] lets it slip through via text-fallback
        // hallucination, so reject by name at execution time).
        let advertisedToolNames: Set<String> = Set(
            definitions.compactMap { def -> String? in
                guard let function = def["function"] as? [String: Any] else { return nil }
                return function["name"] as? String
            }
        )

        let toolDefinitions: [[String: Any]]? = definitions.isEmpty ? nil : definitions

        while rounds < configuredMaxToolRounds {
            rounds += 1

            if Task.isCancelled {
                exitReason = .cancelled
                return
            }

            guard let assistantMessage = appendAssistantPlaceholder(sessionID: sessionID) else {
                exitReason = .cancelled
                return
            }
            let assistantID = assistantMessage.id
            // Attach the preassembly chip reference only to the first round's
            // assistant. Attaching it to tool-continuation rounds too would make
            // the conversation view verbose.
            if rounds == 1, !preassemblyContexts.isEmpty {
                assistantMessage.preassemblyContexts = preassemblyContexts
            }

            // Attach the auto-retry recovery badge to "the placeholder right
            // after retry" **only once**. Subsequent tool-call rounds and the
            // final answer are normal conversation flow, so project only when
            // `resolvedAssistantID` is unset, to keep the badge from moving /
            // multiplying. This way exactly one assistant within a turn carries
            // recoveryMetadata.
            // (Previously it was stripped from the front and re-attached every
            //  round, but simplified after a user report of "the badge keeps
            //  showing on all assistants after retry".)
            if let eventID = pendingRetryEventID,
               let idx = autoRetryEvents.firstIndex(where: { $0.id == eventID }),
               autoRetryEvents[idx].resolvedAssistantID == nil {
                let event = autoRetryEvents[idx]
                assistantMessage.recoveryMetadata = RecoveryMetadata(
                    eventID: event.id,
                    triggerRound: event.triggerRound,
                    outcome: nil
                )
                autoRetryEvents[idx].resolvedAssistantID = assistantID
                autoRetryEvents[idx].resolvedRound = rounds
            }

            // Record whether the nudge is included in this round's payload. After
            // streamOnce, "the nudge has done its job" so remove it immediately.
            // With defer removal alone, if the retry round chose a tool call the
            // nudge would linger throughout the turn and become a permanent
            // instruction.
            let nudgeWasPresent = emptyResponseNudgeID != nil

            // preassembly is already inserted into session.messages as a
            // turn-scoped system message, so it's not passed to streamOnce
            // (=nil). buildPayloadMessages naturally picks it up when converting
            // session.messages.
            let result = await streamOnce(
                sessionID: sessionID,
                turnID: turnID,
                round: rounds,
                nudgePresent: nudgeWasPresent,
                assistantMessage: assistantMessage,
                baseURL: baseURL,
                modelName: modelName,
                toolDefinitions: toolDefinitions
            )
            // Round-local finish_reason. The retry judgment looks only at this
            // round's value (prevents a previous round's "stop" from lingering
            // and misfiring). The `lastFinishReason` for turn_summary is
            // maintained as rolling-last-non-nil.
            let currentRoundFinishReason = result.finishReason
            if let reason = currentRoundFinishReason {
                lastFinishReason = reason
            }

            // The nudge rode in the payload and has finished its role of
            // correcting this round's output. Don't let it linger into
            // subsequent rounds.
            if nudgeWasPresent, let id = emptyResponseNudgeID {
                removeMessage(sessionID: sessionID, messageID: id)
                emptyResponseNudgeID = nil
            }

            // If a retry is pending and this round "produced something" (=
            // non-empty content or tool_calls present), set retryRecovered.
            // Reflect it early here so "whether the retry itself worked" can be
            // aggregated independently of the outcome (the turn's overall exit
            // path). Even in cases that exit via max_rounds, the later stage can
            // tell whether the retry had recovered.
            if let eventID = pendingRetryEventID,
               let idx = autoRetryEvents.firstIndex(where: { $0.id == eventID }),
               !autoRetryEvents[idx].retryRecovered {
                let producedContent = !assistantMessage.content
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let producedToolCalls = !result.toolCalls.isEmpty
                if producedContent || producedToolCalls {
                    autoRetryEvents[idx].retryRecovered = true
                }
            }

            if assistantMessage.completedAt == nil {
                assistantMessage.completedAt = Date()
                // Pre-cache Markdown parsing in the background. So that no
                // synchronous parse / AttributedString construction runs when the
                // user scrolls up in history and this line is realized again
                // after a while.
                MarkdownText.prewarm(content: assistantMessage.content)
            }

            if Task.isCancelled {
                exitReason = .cancelled
                return
            }
            if let err = result.error {
                lastError = err
                exitReason = .streamError
                return
            }

            var calls = result.toolCalls
            if calls.isEmpty {
                // Fallback: some local models emit tool calls as text instead of using
                // the proper tool_calls field. Try to recover them from the assistant content.
                calls = Self.extractToolCallsFromText(assistantMessage.content)
            }

            if calls.isEmpty {
                // Treat a whitespace-only response like just `\n` as "effectively
                // empty" too. With a plain `.isEmpty` it would flow into the
                // final_answer path and become hard to observe as an anomalous
                // turn with small `final_answer_chars`.
                let assistantContentEmpty = assistantMessage.content
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                // Auto-retry conditions:
                //   - content is empty (includes whitespace-only)
                //   - at least one tool ran just before (= the model likely
                //     "stopped" early)
                //   - finish_reason="stop" came back in **this round**
                //     (length truncation / nil = stream interrupt / error is a
                //     separate path)
                //   - no retry has happened yet in this turn
                // Local LLMs sometimes misjudge "I'm done" right after issuing one
                // Edit and stop with an empty response (measured: occurred on a
                // 350-second turn). Rescue it by "emitting one nudge to prompt a
                // re-answer".
                let shouldAutoRetry =
                    assistantContentEmpty
                        && ranAnyToolThisTurn
                        && currentRoundFinishReason == "stop"
                        && emptyResponseRetries < 1
                if shouldAutoRetry {
                    emptyResponseRetries += 1
                    // Register the event as pending. recoveryMetadata is projected
                    // when the next round's placeholder is created, and at turn
                    // end the outcome is determined and dropped to JSONL
                    // `..._resolved`.
                    let event = AutoRetryEvent(
                        id: UUID(),
                        triggerRound: rounds,
                        resolvedRound: nil,
                        resolvedAssistantID: nil,
                        outcome: nil,
                        retryRecovered: false
                    )
                    autoRetryEvents.append(event)
                    pendingRetryEventID = event.id
                    AgentMetricsLogger.shared.logEmptyResponseAutoRetry(
                        turnID: turnID,
                        retryEventID: event.id,
                        triggerRound: rounds
                    )
                    // Remove the still-empty assistant placeholder. Leaving it
                    // piles up "empty assistant turns" in history and confuses the
                    // model/UI.
                    removeMessage(sessionID: sessionID, messageID: assistantID)
                    // Insert the nudge only once. It's removed immediately after
                    // the next round's streamOnce.
                    if emptyResponseNudgeID == nil {
                        emptyResponseNudgeID = appendEmptyResponseNudge(sessionID: sessionID)
                    }
                    continue
                }
                lastFinalAnswer = assistantMessage.content
                // Distinguish "normal completion" from "the model returned
                // nothing" by whether content is empty. The latter can happen
                // from context saturation or llama-server behavior, and if it
                // can't be distinguished from a mere "final answer", root-cause
                // analysis becomes hard.
                exitReason = assistantContentEmpty ? .emptyResponse : .finalAnswer
                return
            }

            assistantMessage.toolCalls = calls
            ranAnyToolThisTurn = true
            await executeToolCalls(
                sessionID: sessionID,
                turnID: turnID,
                assistantID: assistantID,
                calls: calls,
                advertisedToolNames: advertisedToolNames,
                sessionMode: sessionMode
            )
        }

        // Loop exited due to maxToolRounds — tool calls remain pending.
        exitReason = .maxRounds
        setPendingContinuation(sessionID: sessionID, value: true)
    }

    private struct StreamResult {
        var toolCalls: [ToolInvocation] = []
        var error: String?
        /// The `finish_reason` (`stop` / `length` / `tool_calls` etc.) returned by
        /// llama-server / mlx_proxy. Held so the later stage can tell whether an
        /// exit via the `empty_response` path was a "length truncation" or a
        /// "stop cutoff". nil if it didn't arrive before SSE completion.
        var finishReason: String?
        /// The time the first SSE data chunk arrived. Used by the `stream_round`
        /// metric to compute the `request sent → first byte` time (TTFT). nil if
        /// it ended without data arriving (e.g. HTTP error).
        var firstByteAt: Date?
    }

    /// One cycle's worth of an auto-retry event. It lives only in a local array
    /// inside `runConversation` and ends by being dropped to JSONL
    /// `empty_response_auto_retry_resolved` at turn end. It's projected to the UI
    /// side via `ChatMessage.recoveryMetadata`. Held as an array to leave room
    /// for when we want multiple firings within one turn (currently capped at 1
    /// by `emptyResponseRetries < 1`). `AutoRetryOutcome` itself is placed in
    /// `Models/ChatSession.swift` because `RecoveryMetadata` also references it.
    fileprivate struct AutoRetryEvent {
        let id: UUID
        let triggerRound: Int
        var resolvedRound: Int?
        var resolvedAssistantID: UUID?
        var outcome: AutoRetryOutcome?
        /// Represents "whether the retry itself worked", independent of `outcome`
        /// (the turn exit path). `true` if any round after retry firing produced
        /// non-empty content or tool_calls. Even with `outcome == .maxRounds`, if
        /// `retryRecovered == true` you can tell it's "the retry recovered but the
        /// loop ran long and hit the limit".
        var retryRecovered: Bool
    }

    /// semantic_searches GlobalContextIndexService against the latest user
    /// utterance and returns only the chunks exceeding the relevance score
    /// threshold, formatted system-prompt-style. If nothing matches, `text` is
    /// nil and `contexts` is an empty array.
    private struct PreassemblyResult {
        let text: String?
        let contexts: [PreassemblyContextRef]
    }

    /// Max injected character count for Code Auto-RAG. Beyond this, subsequent
    /// chunks are dropped. A hard cap to avoid over-consuming the LLM's context.
    private static let codeAutoRAGCharLimit = 4000

    /// Calls `SemanticIndexService.search` with the latest user utterance and
    /// assembles the related code chunks into a system message in
    /// `<relevant_code path=... lines=...>` form. Injects nothing and returns
    /// `nil` in cases like `enableCodeAutoRAG` off, semantic search disabled, no
    /// targets, etc.
    /// Recommended parameters: `k=6, minScore=0.5, maxPerFile=1,
    /// mergeAdjacent=true`, and always narrow by target (= prevents pulling in
    /// out-of-scope chunks).
    private func buildCodeAutoRAGPreassembly(
        sessionID: UUID,
        turnID: UUID,
        targets: [ExplorationTarget]
    ) async -> String? {
        let logger = AgentMetricsLogger.shared
        guard AppSettingsService.shared.settings.enableCodeAutoRAG else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .featureDisabled)
            return nil
        }
        guard !targets.isEmpty else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .noTargets)
            return nil
        }
        let semantic = SemanticIndexService.shared
        guard semantic.totalChunks > 0 else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .noIndex)
            return nil
        }
        guard !semantic.isIndexing else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .indexingInProgress)
            return nil
        }
        guard EmbeddingServerService.shared.status == .running else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .embeddingServerOff)
            return nil
        }

        guard let session = sessions.first(where: { $0.id == sessionID }) else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .noSession)
            return nil
        }
        guard let lastUser = session.messages.reversed().first(where: { $0.role == .user })?.content,
              !lastUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .emptyUserMessage)
            return nil
        }

        // Always narrow to the current session's selected targets. Prevents
        // unrelated repo code from leaking into other sessions when multiple
        // worktrees are indexed.
        let allowedIDs = Set(targets.map(\.id))
        let results: [SearchResult]
        do {
            results = try await semantic.search(
                query: lastUser,
                k: 6,
                targetIDs: allowedIDs,
                minScore: 0.5,
                maxPerFile: 1,
                mergeAdjacent: true
            )
        } catch {
            // `error.localizedDescription` may include the body string the
            // embedding server returned on a 500 (see SemanticIndexService.embed).
            // To avoid leaving sensitive info or input fragments in JSONL,
            // normalize down to domain + code here. When the raw message is
            // needed, it's surfaced in the UI via `lastError`, so check there.
            let nsError = error as NSError
            logger.logCodeAutoRAGSkipped(
                turnID: turnID,
                reason: .searchError,
                detail: "\(nsError.domain)#\(nsError.code)"
            )
            return nil
        }
        // Record 0 hits via the injected path as "attempted, chunkCount=0". This
        // is the information "searched but no match", not a skip.
        guard !results.isEmpty else {
            logger.logCodeAutoRAGInjected(
                turnID: turnID,
                chunkCount: 0,
                charCount: 0,
                topScore: nil,
                truncated: false
            )
            return nil
        }

        // Drop the excess once over the char cap. Naively "break the moment it
        // first exceeds" would, when top1 alone is huge, drag down subsequent
        // small useful chunks too, so scan with `continue` to "pick only those
        // that fit", recording merely the fact that some chunks were skipped via
        // the truncated flag.
        var lines: [String] = []
        lines.append("Relevant code chunks for the user's question (auto-retrieved by semantic search; cite the path/lines when you use them):")
        var totalChars = lines[0].count
        var includedCount = 0
        var truncated = false
        for match in results {
            let header = "--- \(match.relativePath) L\(match.startLine)-\(match.endLine) (score \(String(format: "%.2f", match.score))) ---"
            // header + newline + content + newline
            let chunkChars = header.count + 1 + match.content.count + 1
            if totalChars + chunkChars > Self.codeAutoRAGCharLimit {
                truncated = true
                continue
            }
            lines.append(header)
            lines.append(match.content)
            totalChars += chunkChars
            includedCount += 1
        }

        // If top1 alone exceeds the cap and no other chunk could be picked, emit
        // a fallback that at least injects top1 truncated from the head. Since
        // top1 itself was too large to fit, `truncated` is true and
        // `includedCount == 0`. If a fitting chunk was picked from top2+, don't
        // force-add an excerpt (balance of information volume and consistency).
        if includedCount == 0, let top = results.first {
            return buildTruncatedFallback(turnID: turnID, top: top)
        }

        // The case where top1 alone exceeded the cap but other chunks could be
        // picked. The main RAG goal is achieved, so don't add an excerpt. Leave
        // only the fact "there was a high-score candidate that couldn't be
        // picked" in the log via `truncated=true`.
        let text = lines.joined(separator: "\n")
        logger.logCodeAutoRAGInjected(
            turnID: turnID,
            chunkCount: includedCount,
            charCount: text.count,
            topScore: results.first?.score,
            truncated: truncated
        )
        return text
    }

    /// Fallback for when only chunks larger than `codeAutoRAGCharLimit` could be
    /// picked. Injects the top hit truncated to "the first `fallbackHeadLines`
    /// lines + first `fallbackHeadChars` chars". Marks `[head excerpt only]` in
    /// the header so the LLM side knows "this is a head excerpt". Recorded via
    /// the injected path as a rescue for `truncated_to_zero` (`isFallback:
    /// true`).
    private func buildTruncatedFallback(
        turnID: UUID,
        top: SearchResult
    ) -> String? {
        let headChars = Self.codeAutoRAGFallbackHeadChars
        let headLines = Self.codeAutoRAGFallbackHeadLines
        let truncatedContent = Self.headExcerpt(
            top.content, maxLines: headLines, maxChars: headChars
        )
        let header = "--- \(top.relativePath) L\(top.startLine)-\(top.endLine) "
            + "(score \(String(format: "%.2f", top.score)), head excerpt only) ---"
        let intro = "Relevant code chunks for the user's question "
            + "(auto-retrieved by semantic search, the top hit was too large so only "
            + "its first \(headLines) lines are shown; call read_file for the rest):"
        let text = [intro, header, truncatedContent].joined(separator: "\n")
        AgentMetricsLogger.shared.logCodeAutoRAGInjected(
            turnID: turnID,
            chunkCount: 1,
            charCount: text.count,
            topScore: top.score,
            truncated: true,
            isFallback: true
        )
        return text
    }

    /// Truncates a string from the head by **whichever is shorter** of `maxLines`
    /// lines / `maxChars` chars and returns it. A double limit to keep the
    /// fallback injection size on the safe side.
    private static func headExcerpt(_ content: String, maxLines: Int, maxChars: Int) -> String {
        let lines = content.components(separatedBy: "\n")
        let head = Array(lines.prefix(maxLines))
        var headText = head.joined(separator: "\n")
        if headText.count > maxChars {
            headText = String(headText.prefix(maxChars))
        }
        return headText
    }

    /// Head-excerpt cap for fallback injection (line count / char count). N=80
    /// lines overcrowds the LLM context, so adopt a value in the 40-60 lines +
    /// 1500-2500 chars range.
    private static let codeAutoRAGFallbackHeadLines = 50
    private static let codeAutoRAGFallbackHeadChars = 2000

    private func buildGlobalContextPreassembly(
        sessionID: UUID,
        targets: [ExplorationTarget]
    ) async -> PreassemblyResult {
        let service = GlobalContextIndexService.shared
        guard service.totalChunks > 0 else { return PreassemblyResult(text: nil, contexts: []) }
        guard EmbeddingServerService.shared.status == .running else {
            return PreassemblyResult(text: nil, contexts: [])
        }

        guard let session = sessions.first(where: { $0.id == sessionID }) else {
            return PreassemblyResult(text: nil, contexts: [])
        }
        guard let lastUser = session.messages.reversed().first(where: { $0.role == .user })?.content,
              !lastUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return PreassemblyResult(text: nil, contexts: []) }

        // Passing an empty Set means "take no project chunks at all (global
        // only)". Passing nil would mean "no filter = mix in every project's
        // instructions too" on the service side, becoming a bug where an
        // unrelated project's CLAUDE.md (e.g. my-app) leaks into other
        // sessions.
        let allowedIDs = Set(targets.map(\.id))
        do {
            let results = try await service.search(
                query: lastUser,
                topK: 5,
                threshold: 0.5,
                allowedTargetIDs: allowedIDs
            )
            guard !results.isEmpty else { return PreassemblyResult(text: nil, contexts: []) }
            var lines: [String] = []
            lines.append("Relevant context from project instructions (use this to inform your answer; cite if you draw on it):")
            var contexts: [PreassemblyContextRef] = []
            for match in results {
                let scope = match.scope == .global ? "global" : "project"
                let score = String(format: "%.2f", match.score)
                lines.append("--- [\(scope)] \(match.sourceLabel) L\(match.startLine)-\(match.endLine) (relevance \(score)) ---")
                lines.append(match.content)
                contexts.append(PreassemblyContextRef(
                    scopeLabel: scope,
                    sourceLabel: match.sourceLabel,
                    startLine: match.startLine,
                    endLine: match.endLine,
                    score: match.score
                ))
            }
            return PreassemblyResult(text: lines.joined(separator: "\n"), contexts: contexts)
        } catch {
            return PreassemblyResult(text: nil, contexts: [])
        }
    }

    private func streamOnce(
        sessionID: UUID,
        turnID: UUID,
        round: Int,
        nudgePresent: Bool,
        assistantMessage: ChatMessage,
        baseURL: URL,
        modelName: String,
        toolDefinitions: [[String: Any]]?
    ) async -> StreamResult {
        var output = StreamResult()

        guard let session = session(id: sessionID) else { return output }
        let payloadMessages = buildPayloadMessages(messages: session.messages.dropLast())

        var body: [String: Any] = [
            "model": modelName,
            "messages": payloadMessages,
            "stream": true,
            "stream_options": ["include_usage": true]
        ]
        if let tools = toolDefinitions, !tools.isEmpty {
            body["tools"] = tools
        }
        // Per-request generation cap. The model config's `max_tokens` only fed
        // the server launch arg (`--max-tokens`), which does NOT bound a single
        // completion — a runaway/looping generation could otherwise emit tens of
        // thousands of tokens (observed: one round decoded ~30k tokens over 45
        // minutes before the user cancelled). Sending it in the request body
        // caps each round's generation. It's a sampling param, not prompt
        // content, so it doesn't affect the KV-cache prefix; it's static per
        // model and `.sortedKeys` keeps the bytes stable.
        if let maxTokens = ConfigService.shared.selectedModel()?.maxTokens {
            body["max_tokens"] = maxTokens
        }

        // Make sure maxContext is known before the first response arrives so
        // the stats bar has a denominator to render.
        let stats = BackendStatsService.shared
        if stats.maxContext == nil {
            await stats.refreshMaxContext(serverURL: baseURL, model: ConfigService.shared.selectedModel())
        }

        // Fix the dict key ordering with `.sortedKeys`. Swift's `[String: Any]`
        // can change order in an implementation-dependent way, so even the same
        // logical content can emit different bytes each time, which becomes a
        // cause of breaking llama.cpp's prompt cache prefix matching. The cost of
        // making it static is just "the cache breaks once on the first time";
        // after that it's stable.
        guard let bodyData = try? JSONSerialization.data(
            withJSONObject: body,
            options: [.sortedKeys]
        ) else {
            output.error = L10n.chatErrorRequestBuildFailed
            return output
        }

        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = bodyData

        // PoC #1 measurement: hold the time right before sending the request and
        // log the difference from the first SSE data arrival time (`firstByteAt`)
        // as TTFT. The purpose is to gather samples to verify "whether the length
        // of tool definitions really affects first-token latency" before
        // introducing a dynamic tool loading design.
        let requestSentAt = Date()
        let toolsBytes: Int = {
            guard let tools = toolDefinitions, !tools.isEmpty else { return 0 }
            // CLAUDE.md convention: pin dict key order with `.sortedKeys`. The
            // actual send payload side (`bodyData`) is also built with
            // sortedKeys, so the measured value matches it and is reproducible
            // across turns.
            return (try? JSONSerialization.data(withJSONObject: tools, options: [.sortedKeys]).count) ?? 0
        }()

        // A flag to visualize the wait until the first byte arrives as
        // "recomputing" on the UI side. After a session switch discards the KV
        // cache this can take tens of seconds, so this prevents the user from
        // mistaking it for a freeze. Guard with turnID so that, after a new turn
        // set session.awaitingFirstByteSince while the old turn runs
        // asynchronously, this side doesn't overwrite / clear it.
        if activeTurnID == turnID {
            session.turnState.awaitingFirstByteSince = Date()
        }

        // Move the SSE consumption loop off MainActor. The old implementation had
        // streamOnce itself run on MainActor via `@MainActor` inheritance, so
        // every time `for await` yielded, the main actor resumed to execute
        // `pendingText += text` etc., which on token-dense models contended with
        // UI input / scrolling and stuttered. The detached task below runs the
        // accumulator off the main actor, and reflects to the UI
        // (assistantMessage.content / Stats / awaitingFirstByteSince) by batching
        // a single flush via MainActor.run once every 30ms.
        let captureTurnID = turnID
        let captureSessionID = sessionID
        let consumed = await Self.consumeStream(
            request: request,
            assistantMessage: assistantMessage,
            sessionID: captureSessionID,
            turnID: captureTurnID,
            service: self
        )
        output.error = consumed.error
        output.toolCalls = consumed.toolCalls
        output.finishReason = consumed.finishReason

        // Even in cases where the stream ends empty (e.g. immediate finish on
        // HTTP error), always clear so the UI isn't left in the "waiting" state.
        // But don't touch it if it switched to a new turn (race guard).
        if activeTurnID == turnID {
            session.turnState.awaitingFirstByteSince = nil
        }
        output.firstByteAt = consumed.firstByteAt

        // PoC #1: emit {tools_count, tools_bytes, prompt_bytes, first_byte_ms}
        // per round to JSONL. The intent is to later filter with `jq -c
        // 'select(.kind == "stream_round")'` to see TTFT distributions by round /
        // by tools_bytes.
        let firstByteMs: Int? = consumed.firstByteAt.map {
            Int($0.timeIntervalSince(requestSentAt) * 1000)
        }
        // To visualize the preassembly effect, record the byte count of the
        // current turn's last user msg's payloadContentOverride that exceeds
        // `content`, as "override overhead". Also includes the wrapper string
        // bytes (`[TURN-LOCAL CONTEXT]\n...\n[END CONTEXT]\n\n`).
        let lastUserMsg = session.messages.last(where: { $0.role == .user })
        let preassemblyOverheadBytes: Int = {
            guard let userMsg = lastUserMsg,
                  let override = userMsg.payloadContentOverride else { return 0 }
            return max(0, override.utf8.count - userMsg.content.utf8.count)
        }()
        let userBytes = lastUserMsg?.content.utf8.count ?? 0
        // Total content bytes of the tool messages lined up in this round's
        // payload. Lets the weight of accumulated tool output be tracked across
        // round transitions.
        let toolMessages = session.messages.filter { $0.role == .tool }
        let toolResultBytesTotal = toolMessages.reduce(0) { $0 + $1.content.utf8.count }
        let lastToolResultBytes = toolMessages.last?.content.utf8.count ?? 0
        // Take per-message hashes + a whole-payload hash for diffing
        // later. bodyData is the whole payload including messages + tools + other
        // fields.
        let payloadHash = Self.shortHash(of: bodyData)
        let payloadMessageDigests = Self.payloadMessageDigests(payloadMessages)
        AgentMetricsLogger.shared.logStreamRound(
            turnID: turnID,
            round: round,
            toolsCount: toolDefinitions?.count ?? 0,
            toolsBytes: toolsBytes,
            promptBytes: bodyData.count,
            preassemblyPayloadOverheadBytes: preassemblyOverheadBytes,
            userBytes: userBytes,
            toolResultBytesTotal: toolResultBytesTotal,
            lastToolResultBytes: lastToolResultBytes,
            messageCount: session.messages.count,
            payloadMessageCount: payloadMessages.count,
            payloadHash: payloadHash,
            payloadMessages: payloadMessageDigests,
            nudgePresent: nudgePresent,
            firstByteMs: firstByteMs
        )

        return output
    }

    /// Consumes SSE events off MainActor and reflects text append, token stats,
    /// and the first-byte-arrived flag to MainActor in 30ms batches. Suppresses
    /// the cost of the old implementation that returned to the main actor per
    /// token, making it less likely to contend with UI operations (scroll,
    /// input) during streaming.
    private nonisolated static func consumeStream(
        request: URLRequest,
        assistantMessage: ChatMessage,
        sessionID: UUID,
        turnID: UUID,
        service: ChatService
    ) async -> StreamResult {
        var output = StreamResult()
        var accumulating: [Int: ToolInvocation] = [:]
        var pendingText = ""
        var pendingTokens = 0
        var lastFlushAt = Date()
        var clearedFirstByte = false
        let flushInterval: TimeInterval = 0.030

        func flush(force: Bool = false) async {
            let textToFlush = pendingText
            let tokensToFlush = pendingTokens
            let needsClearFirstByte = !clearedFirstByte
            if textToFlush.isEmpty, tokensToFlush == 0, !needsClearFirstByte, !force {
                return
            }
            pendingText = ""
            pendingTokens = 0
            // For PoC measurement: confirm firstByteAt only on "the first flush
            // accompanied by real data". The old code toppled clearedFirstByte on
            // an empty force-flush caused by usage etc., clearing
            // `awaitingFirstByteSince` early, so keep that behavior as-is but
            // limit confirming firstByteAt to "real byte arrival" (to make it a
            // meaningful TTFT value).
            let hadData = !textToFlush.isEmpty || tokensToFlush > 0
            if output.firstByteAt == nil, hadData {
                output.firstByteAt = Date()
            }
            await MainActor.run {
                if !textToFlush.isEmpty {
                    // ChatMessage is a class, so append directly via the ref. No
                    // array linear scan & take MainActor only once per 30ms.
                    assistantMessage.content += textToFlush
                }
                if tokensToFlush > 0 {
                    BackendStatsService.shared.recordOutputTokens(count: tokensToFlush)
                }
                if needsClearFirstByte,
                   service.activeTurnID == turnID,
                   let session = service.session(id: sessionID),
                   session.turnState.awaitingFirstByteSince != nil {
                    session.turnState.awaitingFirstByteSince = nil
                }
            }
            clearedFirstByte = true
            lastFlushAt = Date()
        }

        let events = streamSSE(request: request)
        for await event in events {
            if Task.isCancelled { break }
            switch event {
            case let .contentDelta(text):
                pendingText += text
                pendingTokens += 1
            case let .toolCallDelta(deltas):
                for call in deltas {
                    var existing = accumulating[call.index] ?? ToolInvocation(
                        id: "",
                        name: "",
                        arguments: "",
                        resultText: nil,
                        isError: false
                    )
                    if let id = call.id { existing.id = id }
                    if let name = call.function?.name { existing.name = name }
                    if let args = call.function?.arguments { existing.arguments += args }
                    accumulating[call.index] = existing
                }
                pendingTokens += 1
            case let .usage(prompt, completion, total):
                // Flush the buffered token count first too; otherwise the final
                // confirmed turnOutputTokens value diverges from the counter the
                // user sees.
                await flush(force: true)
                await MainActor.run {
                    BackendStatsService.shared.setUsage(
                        promptTokens: prompt,
                        completionTokens: completion,
                        totalTokens: total
                    )
                }
            case let .finishReason(reason):
                // Only the last finishReason is meaningful (no intermediate
                // finish_reason is expected during tool calls, but overwrite to
                // be safe).
                output.finishReason = reason
            case let .error(message):
                output.error = message
                await flush(force: true)
                output.toolCalls = accumulating.keys.sorted()
                    .compactMap { accumulating[$0] }
                    .filter { !$0.id.isEmpty && !$0.name.isEmpty }
                return output
            }

            if Date().timeIntervalSince(lastFlushAt) >= flushInterval {
                await flush()
            }
        }
        await flush(force: true)

        // Finalize tool calls in original index order
        output.toolCalls = accumulating.keys.sorted()
            .compactMap { accumulating[$0] }
            .filter { !$0.id.isEmpty && !$0.name.isEmpty }
        return output
    }

    // MARK: - SSE consumption (off MainActor)

    fileprivate enum StreamEvent {
        case contentDelta(String)
        case toolCallDelta([StreamChunk.ToolCallDelta])
        case usage(prompt: Int, completion: Int, total: Int)
        case finishReason(String)
        case error(String)
    }

    /// A dedicated URLSession for SSE. With `URLSession.shared`'s default 60s, it
    /// can't wait out the long prompt re-evaluation after a session switch
    /// discards the KV cache (no data flows until the first token) and fails with
    /// a connection error. `timeoutIntervalForRequest` is "max silent time until
    /// the next byte arrives", and `timeoutIntervalForResource` is the cap for
    /// the whole request.
    private nonisolated static let sseSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config)
    }()

    /// Runs SSE byte reading and JSON decoding off MainActor. If you `for await`
    /// the returned AsyncStream on the MainActor side, only the decode results
    /// come back to MainActor.
    private nonisolated static func streamSSE(request: URLRequest) -> AsyncStream<StreamEvent> {
        AsyncStream { continuation in
            let task = Task.detached {
                do {
                    let (bytes, response) = try await sseSession.bytes(for: request)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        continuation.yield(.error(L10n.chatErrorHTTP(http.statusCode)))
                        continuation.finish()
                        return
                    }

                    let decoder = JSONDecoder()
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data: ") else { continue }
                        let payload = String(line.dropFirst(6))
                        if payload == "[DONE]" { break }
                        guard let data = payload.data(using: .utf8) else { continue }
                        guard let chunk = try? decoder.decode(StreamChunk.self, from: data) else { continue }

                        if let usage = chunk.usage {
                            continuation.yield(.usage(
                                prompt: usage.prompt_tokens,
                                completion: usage.completion_tokens,
                                total: usage.total_tokens
                            ))
                        }

                        guard let choice = chunk.choices.first else { continue }

                        if let delta = choice.delta?.content, !delta.isEmpty {
                            continuation.yield(.contentDelta(delta))
                        }
                        if let calls = choice.delta?.tool_calls, !calls.isEmpty {
                            continuation.yield(.toolCallDelta(calls))
                        }
                        if let reason = choice.finish_reason, !reason.isEmpty {
                            continuation.yield(.finishReason(reason))
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.yield(.error(L10n.chatErrorNetwork(error.localizedDescription)))
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func executeToolCalls(
        sessionID: UUID,
        turnID: UUID,
        assistantID: UUID,
        calls: [ToolInvocation],
        advertisedToolNames: Set<String>,
        sessionMode: SessionMode
    ) async {
        let client = MCPRegistry.shared
        let mcpReady = client.isInitialized

        // Snapshot the chat session's selected exploration targets so
        // semantic_search is scoped to what the user picked in this chat
        // (otherwise the in-memory index returns chunks across all indexed
        // repos including ones the user didn't select).
        let scopedTargetIDs: Set<UUID> = sessions
            .first(where: { $0.id == sessionID })
            .map { Set($0.targetIDs) } ?? []

        // Per-turn dedup: if a call with the same name + args already ran,
        // short-circuit and return an error to the model. Measurements confirmed
        // behavior of repeating list_directory empty results or search_files "No
        // matches found." 4-7 times and melting the context, so from the second
        // call onward we don't execute it and tell it to "stop".
        // Drop before submission by checking both:
        // - the history of past rounds (`historyForTurn`), and
        // - signatures already detected earlier in the same batch
        //   (`seenThisBatch`).
        // The former alone can't prevent same-round duplicates like "3 of the
        // same read_file in parallel" (already observed in measurements).
        var historyForTurn = toolCallHistory[turnID] ?? [:]
        var sigByCallID: [String: String] = [:]
        var nameByCallID: [String: String] = [:]
        var seenThisBatch: Set<String> = []
        var dupOutcomes: [(call: ToolInvocation, outcome: ToolOutcome)] = []
        var toExecute: [ToolInvocation] = []
        for call in calls {
            let signature = canonicalToolSignature(name: call.name, argumentsJSON: call.arguments)
            sigByCallID[call.id] = signature
            nameByCallID[call.id] = call.name

            // The heart of the mode boundary: reject names not advertised in
            // `tools[]` this turn before dispatch. Merely removing from tools[]
            // lets a call the model hallucinated in its body via text-fallback
            // (`extractToolCallsFromText`) reach BuiltinToolProvider / MCPClient
            // as-is, so put an allowlist check here as the first line of defense
            // (the tool side's sessionID-based re-check is the second line).
            if !advertisedToolNames.contains(call.name) {
                let modeLabel = sessionMode.rawValue.uppercased()
                let msg = "Error: tool '\(call.name)' is not available in this session "
                    + "(mode = \(modeLabel)). Available tools were provided in this turn's "
                    + "function-calling list — use only those names. Do NOT invent or guess "
                    + "tool names that are not in that list."
                let outcome = ToolOutcome(callID: call.id, text: msg, isError: true)
                dupOutcomes.append((call: call, outcome: outcome))
                AgentMetricsLogger.shared.logToolCall(
                    turnID: turnID,
                    toolName: call.name,
                    inputBytes: call.arguments.utf8.count,
                    outputBytes: msg.count,
                    durationMs: 0,
                    truncated: false,
                    isError: true,
                    suppressedReason: "tool_not_advertised"
                )
                continue
            }

            let priorFromHistory = historyForTurn[signature]
            let inSameBatch = seenThisBatch.contains(signature)
            if priorFromHistory != nil || inSameBatch {
                let scope = inSameBatch
                    ? "earlier in this same parallel batch"
                    : "earlier in this turn"
                let priorChars = priorFromHistory?.count ?? 0
                let priorChunk = priorChars > 0 ? " (prior result was \(priorChars) chars)" : ""
                let guidance = dedupGuidance(name: call.name, argumentsJSON: call.arguments)
                let msg = "Error: this exact \(call.name) call was already issued \(scope)"
                    + "\(priorChunk). Repeating the identical call returns the same result. "
                    + guidance
                let outcome = ToolOutcome(callID: call.id, text: msg, isError: true)
                dupOutcomes.append((call: call, outcome: outcome))
            } else {
                seenThisBatch.insert(signature)
                toExecute.append(call)
            }
        }

        // A mixed batch (mutating + non-mutating) becomes completion-order
        // dependent: e.g. when `[Edit(X), read_file(X)]` are submitted in
        // parallel, even if Edit finishes first and clears history, the
        // later-completing read_file may have read the pre-Edit state. Writing
        // that stale outcome to history would wrongly suppress the same read_file
        // next round as a "duplicate" and return the old value. Erring on the
        // safe side, the policy is to not keep non-mutating outcomes in history
        // for "a batch containing a mutation" (= allow re-execution next round).
        let batchHasMutation = toExecute.contains {
            Self.mutatingToolNames.contains($0.name)
        }

        // Append placeholders sequentially so the visual order matches the call order.
        var placeholders: [String: UUID] = [:]
        for call in calls {
            placeholders[call.id] = appendToolPlaceholder(sessionID: sessionID, callID: call.id)
        }

        // Resolve duplicate outcomes immediately (no actual tool work). Logged
        // with `suppressed_reason: "duplicate_tool_call"` so jq can isolate
        // dedup events from genuine tool errors.
        for entry in dupOutcomes {
            if let mid = placeholders[entry.outcome.callID] {
                updateToolMessage(sessionID: sessionID, messageID: mid, content: entry.outcome.text)
                attachToolResult(
                    sessionID: sessionID,
                    assistantID: assistantID,
                    callID: entry.outcome.callID,
                    result: entry.outcome.text,
                    isError: true
                )
            }
            AgentMetricsLogger.shared.logToolCall(
                turnID: turnID,
                toolName: entry.call.name,
                inputBytes: 0,
                outputBytes: entry.outcome.text.count,
                durationMs: 0,
                truncated: false,
                isError: true,
                suppressedReason: "duplicate_tool_call"
            )
        }

        // Split into a parallel lane (concurrency-safe) and a serial lane
        // (must run one-at-a-time). Two reasons:
        //   1. Approval-required tools (`git_commit`, `git_push`, `web_fetch`,
        //      ...) await a single shared `WriteApprovalService.pending` slot.
        //      Running them in parallel would let the second request overwrite
        //      the first's `pending` while the first's continuation is still
        //      suspended.
        //   2. Mutating ops have order-dependent side effects (e.g.
        //      create_branch → push → pr_create) that the LLM emits in
        //      source order; preserving that order is the whole point of
        //      issuing them as separate tool calls.
        // `serializedToolNames` is used here because it covers both kinds.
        // `mutatingToolNames` (a strict subset) is reserved for dedup history
        // invalidation — `web_fetch` should NOT invalidate dedup since it
        // doesn't change local state.
        let parallelCalls = toExecute.filter { !Self.serializedToolNames.contains($0.name) }
        let serialCalls = toExecute.filter { Self.serializedToolNames.contains($0.name) }

        let runOne: @Sendable (ToolInvocation) async -> ToolOutcome = { call in
            let argsData = call.arguments.data(using: .utf8) ?? Data()
            var args = (try? JSONSerialization.jsonObject(with: argsData) as? [String: Any]) ?? [:]

            // Scope semantic_search and write tools to the chat session's
            // selected targets so the LLM can only operate on what the
            // user explicitly opted into for this conversation.
            let scopedNames: Set = [
                "semantic_search",
                "Write",
                "Edit",
                "git_commit",
                "git_create_branch",
                "git_push",
                "gh_pr_create",
                "run_command"
            ]
            if scopedNames.contains(call.name), !scopedTargetIDs.isEmpty {
                args["_target_ids"] = scopedTargetIDs.map(\.uuidString)
            }
            // Always inject `_session_id` / `_session_mode` into builtin tools.
            // Passing `_session_id` only to approval tools would leave `Write` /
            // `Edit` unable to get the session context when re-checking the mode,
            // so apply it uniformly to all builtins. The MCP tool side isn't
            // guaranteed by spec to understand `_session_*`, so don't add it
            // there.
            if BuiltinToolProvider.handles(call.name) {
                args["_session_id"] = sessionID.uuidString
                args["_session_mode"] = sessionMode.rawValue
            } else if Self.approvalToolNames.contains(call.name) {
                // As a safety valve in case a path requiring approval outside
                // builtin handles is ever added in the future, keep `_session_id`
                // on the approval tool group as before.
                args["_session_id"] = sessionID.uuidString
            }

            // Builtin tools self-log via AgentMetricsLogger (consumes
            // `_turn_id`); MCP tools are logged here after the call.
            if BuiltinToolProvider.handles(call.name) {
                args["_turn_id"] = turnID.uuidString
                let result = await BuiltinToolProvider.callTool(name: call.name, arguments: args)
                let isError = result.hasPrefix("Error:")
                return ToolOutcome(callID: call.id, text: result, isError: isError)
            }

            let mcpInputBytes = call.arguments.utf8.count
            let mcpStart = Date()
            guard mcpReady else {
                let err = "ツール '\(call.name)' を提供する MCP サーバーが起動していません"
                await AgentMetricsLogger.shared.logToolCall(
                    turnID: turnID,
                    toolName: call.name,
                    inputBytes: mcpInputBytes,
                    outputBytes: err.count,
                    durationMs: Int(Date().timeIntervalSince(mcpStart) * 1000),
                    truncated: false,
                    isError: true
                )
                return ToolOutcome(callID: call.id, text: err, isError: true)
            }
            do {
                let result = try await client.callTool(name: call.name, arguments: args)
                await AgentMetricsLogger.shared.logToolCall(
                    turnID: turnID,
                    toolName: call.name,
                    inputBytes: mcpInputBytes,
                    outputBytes: result.count,
                    durationMs: Int(Date().timeIntervalSince(mcpStart) * 1000),
                    truncated: false,
                    isError: false
                )
                return ToolOutcome(callID: call.id, text: result, isError: false)
            } catch {
                let msg = Self.toolResultErrorText(error)
                await AgentMetricsLogger.shared.logToolCall(
                    turnID: turnID,
                    toolName: call.name,
                    inputBytes: mcpInputBytes,
                    outputBytes: msg.count,
                    durationMs: Int(Date().timeIntervalSince(mcpStart) * 1000),
                    truncated: false,
                    isError: true
                )
                return ToolOutcome(callID: call.id, text: msg, isError: true)
            }
        }

        let applyOutcome: (ToolOutcome) -> Void = { outcome in
            let toolName = nameByCallID[outcome.callID]
            let isMutating = toolName.map(Self.mutatingToolNames.contains) ?? false
            let didMutateState = Self.didMutateState(
                toolName: toolName,
                isError: outcome.isError,
                outputText: outcome.text
            )

            // When a state-changing tool succeeds, or when a tool that can have
            // side effects even on failure (like `git_commit`) returns an error,
            // the results of same-args `read_file` or `git status` can change, so
            // the dedup history before that can't be trusted. The outcome's own
            // signature is re-recorded right after this, so consecutive execution
            // is still blocked.
            if didMutateState {
                historyForTurn.removeAll(keepingCapacity: true)
                let reason = Self.clearReason(
                    toolName: toolName,
                    isError: outcome.isError,
                    outputText: outcome.text
                )
                AgentMetricsLogger.shared.logToolHistoryCleared(
                    turnID: turnID,
                    byToolName: toolName ?? "?",
                    wasError: outcome.isError,
                    reason: reason
                )
            }

            // For a mixed batch, don't persist non-mutating outcomes: the
            // parallel lane runs before the mutating one, so the result is a
            // pre-mutation value, and using it for next round's dedup
            // short-circuit can't return the post-mutation true value. The
            // mutating tool's own result is post-mutation and trustworthy.
            if let sig = sigByCallID[outcome.callID] {
                if !batchHasMutation || isMutating {
                    historyForTurn[sig] = outcome.text
                }
            }
            guard let mid = placeholders[outcome.callID] else { return }
            self.updateToolMessage(sessionID: sessionID, messageID: mid, content: outcome.text)
            self.attachToolResult(
                sessionID: sessionID,
                assistantID: assistantID,
                callID: outcome.callID,
                result: outcome.text,
                isError: outcome.isError
            )
        }

        // Parallel lane: builtins run synchronously off the MainActor (closure
        // body is non-isolated); MCP calls await URLSession, releasing the
        // MainActor for parallel HTTP roundtrips.
        if !parallelCalls.isEmpty {
            // Buffer only successful read_file outcomes (so a multi-read burst can
            // be budgeted before it hits one prefill); everything else applies as
            // it completes, preserving incremental streaming for grep /
            // semantic_search / MCP results.
            var readBuffer: [ToolOutcome] = []
            await withTaskGroup(of: ToolOutcome.self) { group in
                for call in parallelCalls {
                    group.addTask { await runOne(call) }
                }
                for await outcome in group {
                    if nameByCallID[outcome.callID] == "read_file", !outcome.isError {
                        readBuffer.append(outcome)
                    } else {
                        applyOutcome(outcome)
                    }
                }
            }
            // Flatten the read burst (cache-safe: these results are new this
            // round; a lone read keeps its full 16KB — only ≥2 over budget trim),
            // then apply in original call order so history/logging stay
            // deterministic. The parallel lane has no mutating tools, so apply
            // order has no correctness effect.
            let budgeted = Self.applyRoundReadBudget(readBuffer)
            let callOrder = Dictionary(
                uniqueKeysWithValues: parallelCalls.enumerated().map { ($1.id, $0) }
            )
            for outcome in budgeted.sorted(by: {
                (callOrder[$0.callID] ?? 0) < (callOrder[$1.callID] ?? 0)
            }) {
                applyOutcome(outcome)
            }
        }

        // Serial lane: each call awaits the previous to complete so approval
        // prompts queue up in source order and side effects layer predictably.
        // The LLM emitted them in this order on purpose. Includes both
        // mutating tools and approval-required-but-non-mutating tools
        // (e.g. `web_fetch`).
        for call in serialCalls {
            let outcome = await runOne(call)
            applyOutcome(outcome)
        }

        toolCallHistory[turnID] = historyForTurn
    }

    /// OptionSet of tool-specific attributes. Each trait represents an
    /// **orthogonal** axis. The old implementation expressed this with three
    /// approximate sets `mutatingToolNames` / `serializedToolNames` /
    /// `approvalToolNames`, but adding a new tool required re-figuring "which of
    /// the 3 sets to put what in" each time, and the inclusion relationships
    /// weren't documented. Making it an OptionSet lets you declare from a single
    /// source "`.mutating` disables dedup, `.serial` forbids parallel execution,
    /// `.requiresApproval` injects the approval slot". A new tool just adds one
    /// line to `toolTraits`.
    struct ToolTrait: OptionSet {
        let rawValue: Int
        /// Can change filesystem / git state. Target of dedup history
        /// invalidation (read via the `didMutateState` path).
        static let mutating = ToolTrait(rawValue: 1 << 0)
        /// Parallel execution forbidden. Needs to go to the serial lane due to
        /// either order-dependent side effects or approval slot contention.
        static let serial = ToolTrait(rawValue: 1 << 1)
        /// Shows an inline approval UI before launch (via
        /// `WriteApprovalService`). Target of `_session_id` auto-injection.
        static let requiresApproval = ToolTrait(rawValue: 1 << 2)
    }

    /// Enumeration of builtin tool names that carry traits. **When adding a new
    /// tool, add one case here** + one line to the `traits` switch below. Using
    /// an enum makes string-literal typos (e.g. `"Wirte"`) get rejected as
    /// compile errors. `rawValue` must match the tool name coming from the LLM.
    enum BuiltinToolName: String, CaseIterable {
        case write = "Write"
        case edit = "Edit"
        case gitCommit = "git_commit"
        case gitCreateBranch = "git_create_branch"
        case gitPush = "git_push"
        case ghPRCreate = "gh_pr_create"
        case runCommand = "run_command"
        case webFetch = "web_fetch"

        var traits: ToolTrait {
            // `mutating` is also `serial` (mutation can't be parallelized due to
            // order dependence + approval slot contention), but write both
            // explicitly to favor readability. The OptionSet naturally expresses
            // that `web_fetch` is `serial + requiresApproval` but not `mutating`
            // (it reads externally, so it doesn't change local state).
            switch self {
            case .write, .edit:
                return [.mutating, .serial]
            case .gitCommit, .gitCreateBranch, .gitPush, .ghPRCreate:
                return [.mutating, .serial, .requiresApproval]
            case .runCommand:
                // Can change anything depending on the content (rm, mv, build
                // artifact generation, CI trigger, etc.). Err conservative on
                // dedup history invalidation.
                return [.mutating, .serial, .requiresApproval]
            case .webFetch:
                // Only reads an external URL, so not mutating. But it requires
                // approval, so it's serial to avoid single-slot contention on
                // `WriteApprovalService.pending`.
                return [.serial, .requiresApproval]
            }
        }
    }

    /// Tool name → trait. Auto-generated from `BuiltinToolName`'s `CaseIterable`,
    /// preserving single-source-ness: forget to add a case to the enum and it
    /// won't be in the set; add it and it's automatically reflected in all
    /// derived sets.
    private nonisolated static let toolTraits: [String: ToolTrait] = {
        var map: [String: ToolTrait] = [:]
        for tool in BuiltinToolName.allCases {
            map[tool.rawValue] = tool.traits
        }
        return map
    }()

    /// Set of tool names targeted by `dedup history invalidation` (= those with
    /// `.mutating`). Referenced from `didMutateState`.
    private nonisolated static let mutatingToolNames: Set<String> = Set(
        toolTraits.compactMap { $0.value.contains(.mutating) ? $0.key : nil }
    )

    /// Set of tool names that forbid parallel execution (= those with `.serial`).
    /// Referenced in `executeToolCalls`'s parallel / serial split.
    private nonisolated static let serializedToolNames: Set<String> = Set(
        toolTraits.compactMap { $0.value.contains(.serial) ? $0.key : nil }
    )

    /// Set of tool names that show an approval UI (= those with
    /// `.requiresApproval`). Referenced in the `_session_id` auto-injection path.
    /// `nonisolated` because
    /// `executeToolCalls` reads it from an `@Sendable` task closure that runs
    /// off the MainActor.
    private nonisolated static let approvalToolNames: Set<String> = Set(
        toolTraits.compactMap { $0.value.contains(.requiresApproval) ? $0.key : nil }
    )

    /// Determines whether a tool call "actually changed disk / git state". A
    /// plain `isMutating && !isError` falls into `git_commit`'s pitfall:
    /// - When `paths` is specified, it first changes the index via `git add` then
    ///   tries `commit`, so even on `user rejected` / `commit failed` it returns
    ///   `Error:` while the index is already changed.
    /// - Even with empty `paths`, if a pre-commit hook reformats / re-stages
    ///   while `git commit` is running and then exits non-zero, `Error:` is
    ///   returned with the index/worktree already changed.
    /// A strict judgment would need structured results from the `runGitCommit`
    /// side, but here we err conservative and treat any `git_commit` error
    /// uniformly as a mutation. A misjudgment (= an unnecessary clear) only
    /// misses one dedup opportunity next round and doesn't lose logical
    /// correctness (a false positive is low cost, a false negative carries a high
    /// risk of failing stale suppression). `Write` / `Edit` write with
    /// `atomically:true`, so on `isError == true` no actual write happened (no
    /// filesystem side effect), so leaving it as `!isError` is fine.
    ///
    /// **The `run_command` `[USER_DENIED]` special case**:
    /// `BuiltinWriteTools.runCommand` returns **without launching the shell at
    /// all** when denied in the approval panel, so the denial path alone is
    /// definitively side-effect-free. Returning false on seeing the `Error:
    /// [USER_DENIED]` prefix avoids an unnecessary dedup history clear. The
    /// `git_commit` side doesn't get this special case because `git add` may run
    /// before denial (the index may already be changed).
    /// Renders a thrown error as the text of a failed tool result.
    ///
    /// Deliberately avoids `localizedDescription`: tool results go into the prompt,
    /// and Foundation localizes system errors (`URLError` and friends) to the
    /// system language, so a Japanese Mac would hand the model Japanese while an
    /// English one gets English — the same failure producing different prompt bytes.
    /// `MCPError` renders through its own English `llmDescription`; anything else
    /// falls back to the domain/code pair, which no locale rewrites.
    private nonisolated static func toolResultErrorText(_ error: Error) -> String {
        if let mcpError = error as? MCPError {
            return mcpError.llmDescription
        }
        let nsError = error as NSError
        return "\(nsError.domain) error \(nsError.code)"
    }

    private static func didMutateState(toolName: String?, isError: Bool, outputText: String) -> Bool {
        guard let toolName, mutatingToolNames.contains(toolName) else { return false }
        if !isError { return true }
        // Only run_command's denial is definitively a no-op, so false.
        if toolName == "run_command", WriteApprovalService.isUserDeniedToolResult(outputText) {
            return false
        }
        // git_commit's state can change on error via either the git add or
        // pre-commit hook path, so return true conservatively.
        // run_command's content is a black box (`rm`, build artifact generation,
        // partial change then non-zero exit, etc.), so treat error as mutation
        // conservatively too.
        return toolName == "git_commit" || toolName == "run_command"
    }

    /// Classifies the `reason` attached to the `tool_history_cleared` event. On
    /// success it's `nil` (= readable from the log as "a clear after a normal
    /// mutation"). A `git_commit` error is split into 3 levels by whether there
    /// was actual harm:
    /// - `precondition_failed`: neither `git add` nor `git commit` ran, so
    ///   actually no state change. The clear is a false positive, usable in the
    ///   later aggregation to measure how often it was "too conservative".
    /// - `user_rejected`: the user rejected in the approval dialog. With `paths`,
    ///   `git add` ran, so the index may already be changed.
    /// - `commit_failed_after_possible_mutation`: `git commit` itself exited
    ///   non-zero. If a pre-commit hook reformatted / re-staged before failing,
    ///   the index/worktree is already changed.
    /// Mutating-tool errors other than `git_commit` don't reach this function
    /// (because with the current Write/Edit, `didMutateState` returns false), but
    /// considering future extension, return the fallback
    /// `tool_error_conservative`.
    private static func clearReason(
        toolName: String?,
        isError: Bool,
        outputText: String
    ) -> String? {
        if !isError { return nil }
        guard toolName == "git_commit" else { return "tool_error_conservative" }

        // Corresponds to the error message prefixes of
        // BuiltinWriteTools.runGitCommit (the order is runGitCommit's return
        // order):
        if outputText.hasPrefix("Error: missing required argument") { return "precondition_failed" }
        if outputText.contains("no exploration targets selected") { return "precondition_failed" }
        if outputText.contains("is outside the session's selected targets") { return "precondition_failed" }
        if outputText.contains("no staged changes to commit") { return "precondition_failed" }
        if outputText.hasPrefix("Error: git add failed") { return "commit_failed_after_possible_mutation" }
        // Judging the approval-UI rejection path. Look at the `Error:
        // [USER_DENIED] tool=...` prefix returned by
        // `WriteApprovalService.formatDeniedToolResult`. The old format (`Error:
        // user rejected the commit`) is fully replaced, but keep the wording
        // match too for log compatibility.
        if WriteApprovalService.isUserDeniedToolResult(outputText) { return "user_rejected" }
        if outputText.contains("user rejected the commit") { return "user_rejected" }
        if outputText.hasPrefix("Error: git commit failed") { return "commit_failed_after_possible_mutation" }
        return "git_commit_error_unclassified"
    }

    /// To prevent the situation where semantically identical tool calls "look
    /// different due to JSON formatting differences", decode arguments once and
    /// re-sort the keys before making the signature. Internal metadata
    /// (`_turn_id` / `_target_ids`) is injected later by ChatService and isn't
    /// controlled by the LLM, so exclude it.
    /// Tailored advice appended to a dedup error. Weak local models often re-issue
    /// the identical call (e.g. measured: read_file without `offset` repeated 6–17x
    /// while the model's own text said "I'll use offset"). A generic "refer to the
    /// prior result" doesn't help a model that can't translate that intent into the
    /// structured args, so for read_file we hand it a copy-pasteable `offset`/`limit`
    /// example built from the actual path.
    private func dedupGuidance(name: String, argumentsJSON: String) -> String {
        if name == "read_file" {
            let path = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)))
                .flatMap { ($0 as? [String: Any])?["path"] as? String } ?? "<path>"
            return "To read MORE of this file you MUST add `offset` (1-indexed start line) "
                + "and `limit` (line count) to the arguments — the same args without `offset` "
                + "always return the same chunk. Example: "
                + "{\"path\":\"\(path)\",\"offset\":201,\"limit\":200}. "
                + "The prior result's header shows which lines you already have."
        }
        return "Do NOT repeat — refer to the prior tool result above. "
            + "If you need different information, change the arguments or pick a different tool."
    }

    private func canonicalToolSignature(name: String, argumentsJSON: String) -> String {
        let argsData = argumentsJSON.data(using: .utf8) ?? Data()
        if var parsed = try? JSONSerialization.jsonObject(with: argsData) as? [String: Any] {
            parsed.removeValue(forKey: "_turn_id")
            parsed.removeValue(forKey: "_target_ids")
            if let canon = try? JSONSerialization.data(withJSONObject: parsed, options: [.sortedKeys]),
               let str = String(data: canon, encoding: .utf8) {
                return "\(name)::\(str)"
            }
        }
        return "\(name)::\(argumentsJSON)"
    }

    private struct ToolOutcome {
        let callID: String
        let text: String
        let isError: Bool
    }

    /// Combined byte budget for `read_file` results landing in the SAME round.
    /// A single read_file is already capped at 16KB, but several parallel reads
    /// pile their bytes into one prefill and spike that round's TTFT. Kept above
    /// one full 16KB read so a lone read is never trimmed — shrinking single
    /// reads regressed badly in bench (the model can't reliably re-target on a
    /// weak local model); this only flattens the concentration of a read burst.
    private static let roundReadResultBudget = 24 * 1024

    /// Smallest body a trimmed read is allowed to keep. Guarantees `trimReadResult`
    /// always has room for its header + footer (so the result stays ≤ its
    /// allocation) and that a trimmed read still carries useful content even in a
    /// dense burst — at the cost of slightly overshooting the budget when many
    /// large reads land at once (an acceptable trade vs. emitting useless stubs).
    private static let minTrimmedReadBytes = 4 * 1024

    /// Max-min fair trim of a round's successful `read_file` outcomes to
    /// `roundReadResultBudget`: smallest results are kept whole and the largest
    /// are head-truncated. Caller passes ONLY successful read_file outcomes.
    /// No-op unless ≥2 of them combine past the budget, so the model's read
    /// decisions and single reads are untouched — only a multi-read burst's
    /// prefill spike is flattened. The trimmed text is brand-new this round, so
    /// this never rewrites an existing message (the KV cache prefix stays intact).
    private static func applyRoundReadBudget(_ reads: [ToolOutcome]) -> [ToolOutcome] {
        let total = reads.reduce(0) { $0 + $1.text.utf8.count }
        guard reads.count >= 2, total > roundReadResultBudget else { return reads }

        var result = reads
        var remaining = roundReadResultBudget
        var left = reads.count
        // Allocate to the smallest results first so they stay whole and the
        // budget concentrates on trimming the large ones.
        for idx in reads.indices.sorted(by: { reads[$0].text.utf8.count < reads[$1].text.utf8.count }) {
            let size = reads[idx].text.utf8.count
            let alloc = min(size, max(remaining / left, minTrimmedReadBytes))
            if size > alloc {
                result[idx] = ToolOutcome(
                    callID: reads[idx].callID,
                    text: trimReadResult(reads[idx].text, toBytes: alloc),
                    isError: false
                )
            }
            remaining -= alloc
            left -= 1
        }
        return result
    }

    /// Parse a `read_file` slice header line like
    /// `[read_file slice: lines 12–45 of 800 ...]` into (startLine, totalLines?).
    private static func parseSliceHeader(_ line: String) -> (start: Int, total: Int?)? {
        guard let lr = line.range(of: "lines ") else { return nil }
        guard let start = Int(line[lr.upperBound...].prefix(while: \.isNumber)) else { return nil }
        let total = line.range(of: " of ").flatMap {
            Int(line[$0.upperBound...].prefix(while: \.isNumber))
        }
        return (start, total)
    }

    /// Head-truncate a `read_file` result to ~`maxBytes`, keeping whole lines and
    /// re-emitting an ACCURATE slice header + a concrete next-offset hint. The
    /// original chunk's "lines 1–X" header / trailing hint are dropped and
    /// regenerated against the lines actually kept, so a follow-up offset/limit
    /// read continues from the right line (not the pre-trim X). `maxBytes` is
    /// guaranteed ≥ `minTrimmedReadBytes` by the caller, leaving room for the
    /// header + footer.
    private static func trimReadResult(_ text: String, toBytes maxBytes: Int) -> String {
        if text.utf8.count <= maxBytes { return text }
        var lines = text.components(separatedBy: "\n")
        var start = 1
        var total: Int?
        if let first = lines.first, first.hasPrefix("[read_file slice:"),
           let parsed = parseSliceHeader(first) {
            start = parsed.start
            total = parsed.total
            lines.removeFirst()
        }
        // Drop the original chunk's trailing hint + blank lines so they aren't
        // counted as body — otherwise endLine/nextOffset would run past the real
        // last line and reintroduce the offset-skip the header fix prevents.
        while let last = lines.last, last.isEmpty || last.hasPrefix("... (truncated") {
            lines.removeLast()
        }

        let reserve = 280 // room for the regenerated header + footer
        let bodyBudget = max(0, maxBytes - reserve)
        var used = 0
        var kept = 0
        for line in lines {
            let len = line.utf8.count + 1 // +1 for the newline
            if kept > 0, used + len > bodyBudget { break }
            used += len
            kept += 1
        }
        var body = lines[0 ..< kept].joined(separator: "\n")
        // A single pathological long line is kept (kept >= 1) even if it alone
        // exceeds the budget; hard-cap it at a UTF-8 boundary so the result still
        // honors maxBytes. offset/limit can't sub-line, so the model re-reads the
        // same line next time (with a full 16KB budget it usually then fits).
        var lineTruncated = false
        if body.utf8.count > bodyBudget {
            body = String(decoding: Array(body.utf8.prefix(bodyBudget)), as: UTF8.self)
            lineTruncated = true
        }
        let endLine = start + kept - 1
        // If the last kept line was cut mid-line, point back at it rather than the
        // next line so its tail isn't skipped.
        let nextOffset = lineTruncated ? endLine : endLine + 1
        let totalDesc = total.map(String.init) ?? "?"
        let truncNote = lineTruncated ? "; last line truncated" : ""
        let header = "[read_file slice: lines \(start)–\(endLine) of \(totalDesc) "
            + "(trimmed to fit this round's combined read_file budget\(truncNote))]\n"
        let footer = "\n\n... (truncated for the round read budget. Continue with read_file "
            + "offset/limit, e.g. {\"offset\":\(nextOffset),\"limit\":200}.)"
        return header + body + footer
    }

    // MARK: - Payload conversion

    /// Measurement: per-message metadata that lets you later diff "which
    /// component changed" from each message on the payload. Running a JSON diff
    /// on this array between adjacent stream_rounds immediately identifies the
    /// message index and component where the KV cache's prefix divergence
    /// occurred.
    /// - Each entry: index/role/serialized_bytes/content_bytes/tool_calls_count/
    ///   tool_call_args_bytes/content_hash/tool_calls_hash/full_hash
    /// - hash is SHA-256 truncated to 16 hex digits (collision probability is
    ///   practically zero and it's human-readable)
    static func payloadMessageDigests(_ messages: [[String: Any]]) -> [[String: Any]] {
        messages.enumerated().map { index, msg in
            let role = (msg["role"] as? String) ?? "?"
            let content = (msg["content"] as? String) ?? ""
            let toolCallsArr = msg["tool_calls"] as? [[String: Any]]
            let toolCallsCount = toolCallsArr?.count ?? 0
            let toolCallArgsBytes: Int = {
                guard let toolCallsArr else { return 0 }
                return toolCallsArr.reduce(0) { acc, call in
                    let fn = call["function"] as? [String: Any]
                    let args = (fn?["arguments"] as? String) ?? ""
                    return acc + args.utf8.count
                }
            }()
            let serializedBytes: Int = {
                guard let data = try? JSONSerialization.data(
                    withJSONObject: msg,
                    options: [.sortedKeys]
                ) else { return 0 }
                return data.count
            }()
            let contentHash = shortHash(of: content)
            let toolCallsHash: String? = {
                guard let toolCallsArr,
                      let data = try? JSONSerialization.data(
                          withJSONObject: toolCallsArr,
                          options: [.sortedKeys]
                      )
                else { return nil }
                return shortHash(of: data)
            }()
            let fullHash: String = {
                guard let data = try? JSONSerialization.data(
                    withJSONObject: msg,
                    options: [.sortedKeys]
                ) else { return "" }
                return shortHash(of: data)
            }()
            var entry: [String: Any] = [
                "i": index,
                "role": role,
                "ser_bytes": serializedBytes,
                "content_bytes": content.utf8.count,
                "tool_calls_count": toolCallsCount,
                "tool_call_args_bytes": toolCallArgsBytes,
                "content_hash": contentHash,
                "full_hash": fullHash
            ]
            if let toolCallsHash {
                entry["tool_calls_hash"] = toolCallsHash
            }
            return entry
        }
    }

    private static func shortHash(of string: String) -> String {
        shortHash(of: Data(string.utf8))
    }

    private static func shortHash(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        // 8 bytes = 16 hex chars. Collision probability 2^-64 is practically
        // sufficient, and it's a log-friendly length.
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func buildPayloadMessages(messages: ArraySlice<ChatMessage>) -> [[String: Any]] {
        var result: [[String: Any]] = []
        for msg in messages {
            // Don't put an empty assistant (content trimmed empty + no
            // tool_calls) on the payload. We've observed that when "a single
            // empty assistant" left by the empty_response auto-retry's
            // retry-exhausted path lands in the middle, chat templates like Qwen3
            // emit a special token sequence equivalent to
            // `<|im_start|>assistant<|im_end|>` and the cross-turn KV cache prefix
            // breaks (measured: 16K tokens of cache miss / 116s spike at turn 4
            // round 1). Semantically it's a no-op too, so dropping it from the
            // payload is fine.
            if msg.role == .assistant {
                let trimmedEmpty = msg.content
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty
                let noToolCalls = msg.toolCalls?.isEmpty ?? true
                if trimmedEmpty, noToolCalls {
                    continue
                }
            }
            switch msg.role {
            case .system, .user:
                // If `transportRoleOverride` is specified, rewrite the role on
                // the payload according to the restricting marker. The
                // role/override combination is already asserted in
                // `ChatMessage.init`, so here it suffices to pull out the
                // determined value per case.
                let effectiveRole: String = {
                    guard let override = msg.transportRoleOverride else {
                        return msg.role.rawValue
                    }
                    switch override {
                    case .systemAsUser:
                        return ChatRole.user.rawValue
                    }
                }()
                // Prefer the version with preassembly prepended to the user msg
                // (`payloadContentOverride`) if present. The original `content`
                // is kept for UI display.
                let payloadContent = msg.payloadContentOverride ?? msg.content
                result.append([
                    "role": effectiveRole,
                    "content": payloadContent
                ])
            case .assistant:
                var entry: [String: Any] = [
                    "role": "assistant",
                    "content": msg.content
                ]
                if let calls = msg.toolCalls, !calls.isEmpty {
                    entry["tool_calls"] = calls.map { call -> [String: Any] in
                        [
                            "id": call.id,
                            "type": "function",
                            "function": [
                                "name": call.name,
                                "arguments": call.arguments
                            ]
                        ]
                    }
                }
                result.append(entry)
            case .tool:
                var entry: [String: Any] = [
                    "role": "tool",
                    "content": msg.content
                ]
                if let id = msg.toolCallID { entry["tool_call_id"] = id }
                result.append(entry)
            }
        }
        return result
    }

    // MARK: - Stream Chunk

    fileprivate struct StreamChunk: Decodable {
        let choices: [Choice]
        let usage: Usage?

        struct Usage: Decodable {
            let prompt_tokens: Int
            let completion_tokens: Int
            let total_tokens: Int
        }

        struct Choice: Decodable {
            let delta: Delta?
            let finish_reason: String?
        }

        struct Delta: Decodable {
            let content: String?
            let tool_calls: [ToolCallDelta]?
        }

        struct ToolCallDelta: Decodable {
            let index: Int
            let id: String?
            let function: FunctionDelta?
        }

        struct FunctionDelta: Decodable {
            let name: String?
            let arguments: String?
        }
    }
}
