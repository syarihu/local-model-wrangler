import Combine
import Foundation
import Model

/// Store managing active chat sessions and turn progress for SwiftUI observation.
///
/// Decouples UI layers (`ChatView`, `ServerManagementView`, `StatusBarManager`)
/// from the LLM execution service, allowing multiple views to observe session lists
/// and streaming states without direct dependence on the underlying transport loop.
@MainActor
public final class ChatSessionStore: ObservableObject {
    public static var shared: ChatSessionStore {
        get {
            if let instance = _shared { return instance }
            let instance = ChatSessionStore()
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: ChatSessionStore?

    @Published public var sessions: [ChatSession] = []
    @Published public var currentSessionID: UUID?
    @Published public var isStreaming: Bool = false
    @Published public var lastError: String?

    public init(sessions: [ChatSession] = [], currentSessionID: UUID? = nil) {
        self.sessions = sessions
        self.currentSessionID = currentSessionID
    }

    public func session(id: UUID) -> ChatSession? {
        sessions.first { $0.id == id }
    }

    public func selectSession(id: UUID) {
        currentSessionID = id
    }

    public func addSession(_ session: ChatSession) {
        sessions.insert(session, at: 0)
        currentSessionID = session.id
    }

    public func removeSession(id: UUID) {
        sessions.removeAll { $0.id == id }
        if currentSessionID == id {
            currentSessionID = sessions.first?.id
        }
    }
}
