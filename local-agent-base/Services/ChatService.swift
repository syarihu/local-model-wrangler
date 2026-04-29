import Foundation

@MainActor
class ChatService: ObservableObject {
    static let shared = ChatService()

    @Published var sessions: [ChatSession] = []
    @Published var currentSessionID: UUID?
    @Published var isStreaming: Bool = false
    @Published var lastError: String?

    private var streamTask: Task<Void, Never>?
    let maxToolRounds = 30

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

    func send(message: String, baseURL: URL, modelName: String, targets: [ExplorationTarget]) {
        guard let sessionID = currentSessionID, !isStreaming else { return }

        appendUserMessage(sessionID: sessionID, content: message)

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

    // MARK: - Message helpers

    private func appendUserMessage(sessionID: UUID, content: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let msg = ChatMessage(id: UUID(), role: .user, content: content, createdAt: Date())
        sessions[idx].messages.append(msg)

        if sessions[idx].messages.filter({ $0.role == .user }).count == 1 {
            sessions[idx].title = String(content.prefix(40))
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
        lines.append("You are a code exploration assistant. The user selected the following repositories to explore:")
        for target in targets {
            lines.append("- \(target.name): \(target.path)")
        }
        lines.append("")
        lines.append("Use the provided tools (list_directory, read_file, search_files, search_files_regex, grep) to inspect the repositories.")
        lines.append("Always pass an absolute path that is one of the listed paths or a subpath under them.")
        lines.append("Answer concisely in Japanese.")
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
        defer { isStreaming = false }

        // Set up system prompt + tool definitions when targets are selected.
        var toolDefinitions: [[String: Any]]?
        if !targets.isEmpty {
            ensureSystemPrompt(sessionID: sessionID, targets: targets)

            let client = MCPClient.shared
            if !client.isInitialized {
                _ = await client.setup()
            }
            if client.isInitialized, !client.tools.isEmpty {
                toolDefinitions = client.openAIToolDefinitions()
            }
        }

        var rounds = 0
        while rounds < maxToolRounds {
            rounds += 1

            if Task.isCancelled { return }

            let assistantID = appendAssistantPlaceholder(sessionID: sessionID)

            let result = await streamOnce(
                sessionID: sessionID,
                assistantID: assistantID,
                baseURL: baseURL,
                modelName: modelName,
                toolDefinitions: toolDefinitions
            )

            markCompleted(sessionID: sessionID, messageID: assistantID)

            if Task.isCancelled { return }
            if let err = result.error {
                lastError = err
                return
            }

            if result.toolCalls.isEmpty {
                return
            }

            attachToolCalls(sessionID: sessionID, messageID: assistantID, calls: result.toolCalls)
            await executeToolCalls(sessionID: sessionID, assistantID: assistantID, calls: result.toolCalls)
        }

        // Loop exited due to maxToolRounds — tool calls remain pending.
        setPendingContinuation(sessionID: sessionID, value: true)
    }

    private struct StreamResult {
        var toolCalls: [ToolInvocation] = []
        var error: String?
    }

    private func streamOnce(
        sessionID: UUID,
        assistantID: UUID,
        baseURL: URL,
        modelName: String,
        toolDefinitions: [[String: Any]]?
    ) async -> StreamResult {
        var output = StreamResult()

        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return output }
        let payloadMessages = buildPayloadMessages(messages: sessions[idx].messages.dropLast())

        var body: [String: Any] = [
            "model": modelName,
            "messages": payloadMessages,
            "stream": true
        ]
        if let tools = toolDefinitions, !tools.isEmpty {
            body["tools"] = tools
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

        var accumulating: [Int: ToolInvocation] = [:]

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
                output.error = "HTTPエラー: \(httpResponse.statusCode)"
                return output
            }

            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data: ") else { continue }
                let payload = String(line.dropFirst(6))
                if payload == "[DONE]" { break }
                guard let data = payload.data(using: .utf8) else { continue }
                guard let chunk = try? JSONDecoder().decode(StreamChunk.self, from: data),
                      let choice = chunk.choices.first
                else { continue }

                if let delta = choice.delta?.content, !delta.isEmpty {
                    appendToAssistantMessage(sessionID: sessionID, messageID: assistantID, text: delta)
                }
                if let calls = choice.delta?.tool_calls {
                    for call in calls {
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
                }
            }
        } catch is CancellationError {
            // user cancelled
        } catch {
            output.error = "通信エラー: \(error.localizedDescription)"
            return output
        }

        // Finalize tool calls in original index order
        let finalized = accumulating.keys.sorted().compactMap { accumulating[$0] }.filter { !$0.id.isEmpty && !$0.name.isEmpty }
        output.toolCalls = finalized
        return output
    }

    private func executeToolCalls(sessionID: UUID, assistantID: UUID, calls: [ToolInvocation]) async {
        let client = MCPClient.shared
        for call in calls {
            let toolMsgID = appendToolPlaceholder(sessionID: sessionID, callID: call.id)

            guard client.isInitialized else {
                let err = "MCPサーバーに接続できません"
                updateToolMessage(sessionID: sessionID, messageID: toolMsgID, content: err)
                attachToolResult(sessionID: sessionID, assistantID: assistantID, callID: call.id, result: err, isError: true)
                continue
            }

            let argsData = call.arguments.data(using: .utf8) ?? Data()
            let args = (try? JSONSerialization.jsonObject(with: argsData) as? [String: Any]) ?? [:]
            do {
                let result = try await client.callTool(name: call.name, arguments: args)
                updateToolMessage(sessionID: sessionID, messageID: toolMsgID, content: result)
                attachToolResult(sessionID: sessionID, assistantID: assistantID, callID: call.id, result: result, isError: false)
            } catch {
                let err = error.localizedDescription
                updateToolMessage(sessionID: sessionID, messageID: toolMsgID, content: err)
                attachToolResult(sessionID: sessionID, assistantID: assistantID, callID: call.id, result: err, isError: true)
            }
        }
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

    private struct StreamChunk: Decodable {
        let choices: [Choice]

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
