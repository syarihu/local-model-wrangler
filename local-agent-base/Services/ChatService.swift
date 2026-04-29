import Foundation

@MainActor
class ChatService: ObservableObject {
    static let shared = ChatService()

    @Published var sessions: [ChatSession] = []
    @Published var currentSessionID: UUID?
    @Published var isStreaming: Bool = false
    @Published var lastError: String?

    private var streamTask: Task<Void, Never>?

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

    func send(message: String, baseURL: URL, modelName: String) {
        guard let sessionID = currentSessionID, !isStreaming else { return }

        appendUserMessage(sessionID: sessionID, content: message)

        streamTask = Task { @MainActor [weak self] in
            await self?.streamReply(sessionID: sessionID, baseURL: baseURL, modelName: modelName)
        }
    }

    private func appendUserMessage(sessionID: UUID, content: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let msg = ChatMessage(id: UUID(), role: .user, content: content, createdAt: Date())
        sessions[idx].messages.append(msg)

        if sessions[idx].messages.count == 1 {
            sessions[idx].title = String(content.prefix(40))
        }
    }

    private func streamReply(sessionID: UUID, baseURL: URL, modelName: String) async {
        isStreaming = true
        lastError = nil

        let assistantID = UUID()
        let assistantMsg = ChatMessage(id: assistantID, role: .assistant, content: "", createdAt: Date())
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else {
            isStreaming = false
            return
        }
        sessions[idx].messages.append(assistantMsg)

        defer {
            isStreaming = false
            markCompleted(sessionID: sessionID, messageID: assistantID)
        }

        let payloadMessages: [[String: String]] = sessions[idx].messages.dropLast().map { msg in
            ["role": msg.role.rawValue, "content": msg.content]
        }

        let body: [String: Any] = [
            "model": modelName,
            "messages": payloadMessages,
            "stream": true
        ]

        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            lastError = "リクエスト構築に失敗しました"
            return
        }

        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = bodyData

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)

            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
                lastError = "HTTPエラー: \(httpResponse.statusCode)"
                return
            }

            for try await line in bytes.lines {
                try Task.checkCancellation()

                guard line.hasPrefix("data: ") else { continue }
                let payload = String(line.dropFirst(6))

                if payload == "[DONE]" { break }

                guard let data = payload.data(using: .utf8) else { continue }

                if let chunk = try? JSONDecoder().decode(StreamChunk.self, from: data),
                   let delta = chunk.choices.first?.delta?.content,
                   !delta.isEmpty {
                    appendToAssistantMessage(sessionID: sessionID, messageID: assistantID, text: delta)
                }
            }
        } catch is CancellationError {
            // user cancelled
        } catch {
            lastError = "通信エラー: \(error.localizedDescription)"
        }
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

    private struct StreamChunk: Decodable {
        let choices: [Choice]

        struct Choice: Decodable {
            let delta: Delta?
        }

        struct Delta: Decodable {
            let content: String?
        }
    }
}
