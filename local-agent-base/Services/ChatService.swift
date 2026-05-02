import Foundation

@MainActor
class ChatService: ObservableObject {
    static let shared = ChatService()

    @Published var sessions: [ChatSession] = []
    @Published var currentSessionID: UUID?
    @Published var isStreaming: Bool = false
    @Published var lastError: String?

    private var streamTask: Task<Void, Never>?
    /// 1 ターン (ユーザー発話 → 最終回答) で許容するツール呼び出しラウンド数。
    /// `AppSettings.maxToolRounds` から都度読む — 設定変更が即時反映される。
    /// ローカル LLM のクセに合わせて手動で広げたり縮めたりできるようにする。
    var maxToolRounds: Int {
        AppSettingsService.shared.settings.maxToolRounds
    }

    @discardableResult
    func newSession() -> UUID {
        let session = ChatSession(
            id: UUID(),
            title: "新しいチャット",
            createdAt: Date(),
            messages: [],
            targetIDs: []
        )
        sessions.insert(session, at: 0)
        currentSessionID = session.id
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
    }

    func toggleTarget(sessionID: UUID, targetID: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        if let tIdx = sessions[idx].targetIDs.firstIndex(of: targetID) {
            sessions[idx].targetIDs.remove(at: tIdx)
        } else {
            sessions[idx].targetIDs.append(targetID)
        }
    }

    func clearTargets(sessionID: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[idx].targetIDs.removeAll()
    }

    func cancelStreaming() {
        streamTask?.cancel()
        streamTask = nil
        isStreaming = false
    }

    func send(
        message: String,
        displayContent: String? = nil,
        baseURL: URL,
        modelName: String,
        targets: [ExplorationTarget]
    ) {
        guard let sessionID = currentSessionID, !isStreaming else { return }

        appendUserMessage(sessionID: sessionID, content: message, displayContent: displayContent)
        startTurn(sessionID: sessionID)

        streamTask = Task { @MainActor [weak self] in
            await self?.runConversation(
                sessionID: sessionID,
                baseURL: baseURL,
                modelName: modelName,
                targets: targets
            )
        }
    }

    func continueConversation(baseURL: URL, modelName: String, targets: [ExplorationTarget]) {
        guard let sessionID = currentSessionID, !isStreaming else { return }

        startTurn(sessionID: sessionID)

        streamTask = Task { @MainActor [weak self] in
            await self?.runConversation(
                sessionID: sessionID,
                baseURL: baseURL,
                modelName: modelName,
                targets: targets
            )
        }
    }

    private func setPendingContinuation(sessionID: UUID, value: Bool) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[idx].pendingContinuation = value
    }

    private func startTurn(sessionID: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[idx].currentTurnStartedAt = Date()
        sessions[idx].lastTurnElapsed = nil
        BackendStatsService.shared.startTurn()
    }

    private func finishTurn(sessionID: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        if let startedAt = sessions[idx].currentTurnStartedAt {
            sessions[idx].lastTurnElapsed = Date().timeIntervalSince(startedAt)
        }
        sessions[idx].currentTurnStartedAt = nil
    }

    private func failConversation(sessionID: UUID, content: String) {
        let id = appendAssistantPlaceholder(sessionID: sessionID)
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }),
              let mIdx = sessions[idx].messages.firstIndex(where: { $0.id == id })
        else { return }
        sessions[idx].messages[mIdx].content = content
        sessions[idx].messages[mIdx].completedAt = Date()
        lastError = content
    }

    // MARK: - Message helpers

    private func appendUserMessage(sessionID: UUID, content: String, displayContent: String? = nil) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let msg = ChatMessage(
            id: UUID(),
            role: .user,
            content: content,
            createdAt: Date(),
            displayContent: displayContent
        )
        sessions[idx].messages.append(msg)

        if sessions[idx].messages.filter({ $0.role == .user }).count == 1 {
            sessions[idx].title = String((displayContent ?? content).prefix(40))
        }
    }

    private func ensureSystemPrompt(sessionID: UUID, targets: [ExplorationTarget]) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let prompt = systemPrompt(for: targets)
        if let firstSystemIdx = sessions[idx].messages.firstIndex(where: { $0.role == .system }) {
            sessions[idx].messages[firstSystemIdx].content = prompt
        } else {
            let msg = ChatMessage(id: UUID(), role: .system, content: prompt, createdAt: Date())
            sessions[idx].messages.insert(msg, at: 0)
        }
    }

    private func systemPrompt(for targets: [ExplorationTarget]) -> String {
        var lines: [String] = []

        if !targets.isEmpty {
            lines.append("You are a code exploration assistant. The user selected the following repositories to explore:")
            for target in targets {
                lines.append("- \(target.name): \(target.path)")
            }
            lines.append("")
            lines.append("You have access to function tools for file exploration (list_directory, read_file, search_files, search_files_regex, grep), local git inspection (git), GitHub via the gh CLI (gh), and write operations scoped to the listed paths (Write to create/overwrite a file, Edit to replace exact text in a file, git_commit to stage and commit — git_commit prompts the user before running).")
            lines.append("")
            lines.append("IMPORTANT: When you need to use a tool, invoke it through the function-calling API.")
            lines.append("Do NOT print the tool name, JSON, or any tool_calls block as plain text — the runtime executes function calls automatically.")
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
        }

        lines.append("Reply to the user concisely in Japanese.")

        // ローカル LLM は学習カットオフで現在日時を知らないので、毎ターン更新される
        // 日付を末尾に載せておく。冒頭ではなく末尾にしてあるのは llama-server /
        // mlx_lm.server の prompt cache が「prefix が一致する範囲」だけ再利用される
        // 性質に合わせるため — 日付を冒頭に置くと日が変わるたびに system prompt
        // 全体 + 会話履歴がフル prefill される。日粒度にしてあるので prompt cache
        // は同日中ずっと有効。秒単位の正確な時刻が要るときは `current_datetime`
        // ツールが返してくれるので、ここではあえて日粒度に丸めてある。
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd EEEE"
        lines.append("Today's date: \(formatter.string(from: Date()))")
        return lines.joined(separator: "\n")
    }

    private func appendAssistantPlaceholder(sessionID: UUID) -> UUID {
        let id = UUID()
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return id }
        let msg = ChatMessage(id: id, role: .assistant, content: "", createdAt: Date())
        sessions[idx].messages.append(msg)
        return id
    }

    private func appendToolPlaceholder(sessionID: UUID, callID: String) -> UUID {
        let id = UUID()
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return id }
        let msg = ChatMessage(
            id: id,
            role: .tool,
            content: "",
            createdAt: Date(),
            toolCallID: callID
        )
        sessions[idx].messages.append(msg)
        return id
    }

    private func updateToolMessage(sessionID: UUID, messageID: UUID, content: String) {
        guard let sessionIdx = sessions.firstIndex(where: { $0.id == sessionID }),
              let msgIdx = sessions[sessionIdx].messages.firstIndex(where: { $0.id == messageID })
        else { return }
        sessions[sessionIdx].messages[msgIdx].content = content
        sessions[sessionIdx].messages[msgIdx].completedAt = Date()
    }

    private func attachToolCalls(sessionID: UUID, messageID: UUID, calls: [ToolInvocation]) {
        guard let sessionIdx = sessions.firstIndex(where: { $0.id == sessionID }),
              let msgIdx = sessions[sessionIdx].messages.firstIndex(where: { $0.id == messageID })
        else { return }
        sessions[sessionIdx].messages[msgIdx].toolCalls = calls
    }

    private func attachToolResult(sessionID: UUID, assistantID: UUID, callID: String, result: String, isError: Bool) {
        guard let sessionIdx = sessions.firstIndex(where: { $0.id == sessionID }),
              let msgIdx = sessions[sessionIdx].messages.firstIndex(where: { $0.id == assistantID })
        else { return }
        guard var calls = sessions[sessionIdx].messages[msgIdx].toolCalls,
              let callIdx = calls.firstIndex(where: { $0.id == callID })
        else { return }
        calls[callIdx].resultText = result
        calls[callIdx].isError = isError
        sessions[sessionIdx].messages[msgIdx].toolCalls = calls
    }

    private func markCompleted(sessionID: UUID, messageID: UUID) {
        guard let sessionIdx = sessions.firstIndex(where: { $0.id == sessionID }),
              let msgIdx = sessions[sessionIdx].messages.firstIndex(where: { $0.id == messageID })
        else { return }
        if sessions[sessionIdx].messages[msgIdx].completedAt == nil {
            sessions[sessionIdx].messages[msgIdx].completedAt = Date()
        }
    }

    private func appendToAssistantMessage(sessionID: UUID, messageID: UUID, text: String) {
        guard let sessionIdx = sessions.firstIndex(where: { $0.id == sessionID }),
              let msgIdx = sessions[sessionIdx].messages.firstIndex(where: { $0.id == messageID })
        else { return }
        sessions[sessionIdx].messages[msgIdx].content += text
    }

    private func assistantContent(sessionID: UUID, messageID: UUID) -> String {
        guard let sessionIdx = sessions.firstIndex(where: { $0.id == sessionID }),
              let msgIdx = sessions[sessionIdx].messages.firstIndex(where: { $0.id == messageID })
        else { return "" }
        return sessions[sessionIdx].messages[msgIdx].content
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
            if let data = try? JSONSerialization.data(withJSONObject: argsDict),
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
        baseURL: URL,
        modelName: String,
        targets: [ExplorationTarget]
    ) async {
        isStreaming = true
        lastError = nil
        setPendingContinuation(sessionID: sessionID, value: false)
        defer {
            isStreaming = false
            finishTurn(sessionID: sessionID)
        }

        // CLAUDE.md / AGENTS.md など Global Context の関連チャンクを最新ユーザー
        // 発話に対して引いて、この turn だけ system prompt として追加する。
        // 関係ないクエリでは何も注入されないので ctx を消費しない。
        let preassembled = await buildGlobalContextPreassembly(sessionID: sessionID, targets: targets)
        let preassembly = preassembled.text
        let preassemblyContexts = preassembled.contexts

        // 探索対象の有無に関わらず system prompt を常に作る (現在日時を載せるため)。
        ensureSystemPrompt(sessionID: sessionID, targets: targets)

        // current_datetime のような「対象に依存しない」ツールは常時 expose する。
        var definitions: [[String: Any]] = BuiltinToolProvider.alwaysOnToolDefinitions()
        if !targets.isEmpty {
            let semanticEnabled = AppSettingsService.shared.settings.semanticSearchState == .enabled
                && EmbeddingServerService.shared.status == .running
                && SemanticIndexService.shared.totalChunks > 0
                && !SemanticIndexService.shared.isIndexing

            definitions.append(contentsOf: BuiltinToolProvider.openAIToolDefinitions(
                includingSemanticSearch: semanticEnabled
            ))

            // Optionally fold in any registered MCP servers. We don't fail the
            // conversation when MCP is unavailable — the builtin tools alone
            // are enough for code exploration.
            let client = MCPClient.shared
            if !client.isInitialized {
                _ = await client.setup()
            }
            if client.isInitialized, !client.tools.isEmpty {
                let builtinNames = Set(BuiltinToolProvider.tools.map(\.name))
                let mcpDefs = client.openAIToolDefinitions().filter { def in
                    guard let function = def["function"] as? [String: Any],
                          let name = function["name"] as? String
                    else { return true }
                    return !builtinNames.contains(name)
                }
                definitions.append(contentsOf: mcpDefs)
            }
        }
        let toolDefinitions: [[String: Any]]? = definitions.isEmpty ? nil : definitions

        var rounds = 0
        while rounds < maxToolRounds {
            rounds += 1

            if Task.isCancelled { return }

            let assistantID = appendAssistantPlaceholder(sessionID: sessionID)
            // 最初のラウンドの assistant にだけ preassembly チップ用の参照を付ける。
            // ツール継続ラウンドにも付けると会話ビューが冗長になるため。
            if rounds == 1, !preassemblyContexts.isEmpty {
                attachPreassemblyContexts(
                    sessionID: sessionID,
                    messageID: assistantID,
                    contexts: preassemblyContexts
                )
            }

            let result = await streamOnce(
                sessionID: sessionID,
                assistantID: assistantID,
                baseURL: baseURL,
                modelName: modelName,
                toolDefinitions: toolDefinitions,
                preassembly: preassembly
            )

            markCompleted(sessionID: sessionID, messageID: assistantID)

            if Task.isCancelled { return }
            if let err = result.error {
                lastError = err
                return
            }

            var calls = result.toolCalls
            if calls.isEmpty {
                // Fallback: some local models emit tool calls as text instead of using
                // the proper tool_calls field. Try to recover them from the assistant content.
                let content = assistantContent(sessionID: sessionID, messageID: assistantID)
                calls = Self.extractToolCallsFromText(content)
            }

            if calls.isEmpty {
                return
            }

            attachToolCalls(sessionID: sessionID, messageID: assistantID, calls: calls)
            await executeToolCalls(sessionID: sessionID, assistantID: assistantID, calls: calls)
        }

        // Loop exited due to maxToolRounds — tool calls remain pending.
        setPendingContinuation(sessionID: sessionID, value: true)
    }

    private struct StreamResult {
        var toolCalls: [ToolInvocation] = []
        var error: String?
    }

    /// 最新ユーザー発話に対して GlobalContextIndexService を semantic_search し、
    /// 関連スコア閾値を超えたチャンクだけを system prompt 風に整形して返す。
    /// 何も該当しなければ `text` は nil、`contexts` は空配列を返す。
    private struct PreassemblyResult {
        let text: String?
        let contexts: [PreassemblyContextRef]
    }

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

        // 空の Set を渡すことで「project chunk は一切採らない (global のみ)」を表す。
        // nil を渡すと service 側で「フィルタ無し = 全 project の指示書も混ざる」の
        // 意味になってしまい、my-app 等の関係ないプロジェクトの CLAUDE.md
        // が他セッションに漏れ出す不具合になる。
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

    private func attachPreassemblyContexts(
        sessionID: UUID,
        messageID: UUID,
        contexts: [PreassemblyContextRef]
    ) {
        guard let sessionIdx = sessions.firstIndex(where: { $0.id == sessionID }),
              let msgIdx = sessions[sessionIdx].messages.firstIndex(where: { $0.id == messageID })
        else { return }
        sessions[sessionIdx].messages[msgIdx].preassemblyContexts = contexts
    }

    private func streamOnce(
        sessionID: UUID,
        assistantID: UUID,
        baseURL: URL,
        modelName: String,
        toolDefinitions: [[String: Any]]?,
        preassembly: String?
    ) async -> StreamResult {
        var output = StreamResult()

        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return output }
        var payloadMessages = buildPayloadMessages(messages: sessions[idx].messages.dropLast())
        if let preassembly, !preassembly.isEmpty {
            let entry: [String: Any] = ["role": "system", "content": preassembly]
            if let firstSystemIdx = payloadMessages.firstIndex(where: { ($0["role"] as? String) == "system" }) {
                payloadMessages.insert(entry, at: firstSystemIdx + 1)
            } else {
                payloadMessages.insert(entry, at: 0)
            }
        }

        var body: [String: Any] = [
            "model": modelName,
            "messages": payloadMessages,
            "stream": true,
            "stream_options": ["include_usage": true]
        ]
        if let tools = toolDefinitions, !tools.isEmpty {
            body["tools"] = tools
        }

        // Make sure maxContext is known before the first response arrives so
        // the stats bar has a denominator to render.
        let stats = BackendStatsService.shared
        if stats.maxContext == nil {
            await stats.refreshMaxContext(serverURL: baseURL, model: ConfigService.shared.selectedModel())
        }

        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            output.error = "リクエスト構築に失敗しました"
            return output
        }

        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = bodyData

        // SSE 受信・JSON decode・tool_call delta の組み立ては全て detached task
        // (= 非 MainActor) で動く。MainActor 側はイベントを受け取って
        // 30ms 単位でテキストとトークン数を flush するだけにする。
        var accumulating: [Int: ToolInvocation] = [:]
        var pendingText = ""
        var pendingTokens = 0
        var lastFlushAt = Date()
        let flushInterval: TimeInterval = 0.030

        func flush() {
            if !pendingText.isEmpty {
                appendToAssistantMessage(sessionID: sessionID, messageID: assistantID, text: pendingText)
                pendingText = ""
            }
            if pendingTokens > 0 {
                BackendStatsService.shared.recordOutputTokens(count: pendingTokens)
                pendingTokens = 0
            }
            lastFlushAt = Date()
        }

        let events = Self.streamSSE(request: request)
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
                // バッファされたトークン数も先に flush しておかないと、turnOutputTokens
                // の最終確定値とユーザーが見るカウンタがズレる。
                flush()
                BackendStatsService.shared.setUsage(
                    promptTokens: prompt,
                    completionTokens: completion,
                    totalTokens: total
                )
            case let .error(message):
                output.error = message
                return output
            }

            if Date().timeIntervalSince(lastFlushAt) >= flushInterval {
                flush()
            }
        }
        flush()

        // Finalize tool calls in original index order
        let finalized = accumulating.keys.sorted().compactMap { accumulating[$0] }.filter { !$0.id.isEmpty && !$0.name.isEmpty }
        output.toolCalls = finalized
        return output
    }

    // MARK: - SSE consumption (off MainActor)

    fileprivate enum StreamEvent: Sendable {
        case contentDelta(String)
        case toolCallDelta([StreamChunk.ToolCallDelta])
        case usage(prompt: Int, completion: Int, total: Int)
        case error(String)
    }

    /// SSE バイト読み取りと JSON デコードを MainActor 外で走らせる。返した
    /// AsyncStream を MainActor 側で `for await` すれば、デコード結果だけが
    /// MainActor に戻ってくる。
    nonisolated private static func streamSSE(request: URLRequest) -> AsyncStream<StreamEvent> {
        AsyncStream { continuation in
            let task = Task.detached {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        continuation.yield(.error("HTTPエラー: \(http.statusCode)"))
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
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.yield(.error("通信エラー: \(error.localizedDescription)"))
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func executeToolCalls(sessionID: UUID, assistantID: UUID, calls: [ToolInvocation]) async {
        let client = MCPClient.shared
        let mcpReady = client.isInitialized

        // Snapshot the chat session's selected exploration targets so
        // semantic_search is scoped to what the user picked in this chat
        // (otherwise the in-memory index returns chunks across all indexed
        // repos including ones the user didn't select).
        let scopedTargetIDs: Set<UUID> = sessions
            .first(where: { $0.id == sessionID })
            .map { Set($0.targetIDs) } ?? []

        // Append placeholders sequentially so the visual order matches the call order.
        var placeholders: [String: UUID] = [:]
        for call in calls {
            placeholders[call.id] = appendToolPlaceholder(sessionID: sessionID, callID: call.id)
        }

        // Run the calls in parallel. Builtin tools execute synchronously off the
        // MainActor (closure body is non-isolated); MCP calls await URLSession,
        // releasing the MainActor for parallel HTTP roundtrips.
        await withTaskGroup(of: ToolOutcome.self) { group in
            for call in calls {
                group.addTask {
                    let argsData = call.arguments.data(using: .utf8) ?? Data()
                    var args = (try? JSONSerialization.jsonObject(with: argsData) as? [String: Any]) ?? [:]

                    // Scope semantic_search and write tools to the chat session's
                    // selected targets so the LLM can only operate on what the
                    // user explicitly opted into for this conversation.
                    let scopedNames: Set = ["semantic_search", "Write", "Edit", "git_commit"]
                    if scopedNames.contains(call.name), !scopedTargetIDs.isEmpty {
                        args["_target_ids"] = scopedTargetIDs.map(\.uuidString)
                    }

                    if BuiltinToolProvider.handles(call.name) {
                        let result = await BuiltinToolProvider.callTool(name: call.name, arguments: args)
                        let isError = result.hasPrefix("Error:")
                        return ToolOutcome(callID: call.id, text: result, isError: isError)
                    }

                    guard mcpReady else {
                        let err = "ツール '\(call.name)' を提供する MCP サーバーが起動していません"
                        return ToolOutcome(callID: call.id, text: err, isError: true)
                    }
                    do {
                        let result = try await client.callTool(name: call.name, arguments: args)
                        return ToolOutcome(callID: call.id, text: result, isError: false)
                    } catch {
                        return ToolOutcome(callID: call.id, text: error.localizedDescription, isError: true)
                    }
                }
            }
            for await outcome in group {
                guard let mid = placeholders[outcome.callID] else { continue }
                updateToolMessage(sessionID: sessionID, messageID: mid, content: outcome.text)
                attachToolResult(
                    sessionID: sessionID,
                    assistantID: assistantID,
                    callID: outcome.callID,
                    result: outcome.text,
                    isError: outcome.isError
                )
            }
        }
    }

    private struct ToolOutcome {
        let callID: String
        let text: String
        let isError: Bool
    }

    // MARK: - Payload conversion

    private func buildPayloadMessages(messages: ArraySlice<ChatMessage>) -> [[String: Any]] {
        var result: [[String: Any]] = []
        for msg in messages {
            switch msg.role {
            case .system, .user:
                result.append([
                    "role": msg.role.rawValue,
                    "content": msg.content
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

    fileprivate struct StreamChunk: Decodable, Sendable {
        let choices: [Choice]
        let usage: Usage?

        struct Usage: Decodable, Sendable {
            let prompt_tokens: Int
            let completion_tokens: Int
            let total_tokens: Int
        }

        struct Choice: Decodable, Sendable {
            let delta: Delta?
            let finish_reason: String?
        }

        struct Delta: Decodable, Sendable {
            let content: String?
            let tool_calls: [ToolCallDelta]?
        }

        struct ToolCallDelta: Decodable, Sendable {
            let index: Int
            let id: String?
            let function: FunctionDelta?
        }

        struct FunctionDelta: Decodable, Sendable {
            let name: String?
            let arguments: String?
        }
    }
}
