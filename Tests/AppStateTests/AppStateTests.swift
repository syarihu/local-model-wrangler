@testable import AppState
import Foundation
import Model
import Testing

@Suite("AppState Tests")
struct AppStateTests {
    @Test("ChatSessionStore CRUD and streaming state")
    @MainActor
    func chatSessionStore() {
        let store = ChatSessionStore()
        #expect(store.sessions.isEmpty)
        #expect(store.currentSessionID == nil)
        #expect(!store.isStreaming)

        let session1 = AppState.ChatSession(id: UUID(), title: "Session 1")
        let session2 = AppState.ChatSession(id: UUID(), title: "Session 2")

        store.addSession(session1)
        #expect(store.sessions.count == 1)
        #expect(store.currentSessionID == session1.id)
        #expect(store.session(id: session1.id)?.title == "Session 1")

        store.addSession(session2)
        #expect(store.sessions.count == 2)
        #expect(store.currentSessionID == session2.id)

        store.selectSession(id: session1.id)
        #expect(store.currentSessionID == session1.id)

        store.isStreaming = true
        #expect(store.isStreaming)

        store.removeSession(id: session1.id)
        #expect(store.sessions.count == 1)
        #expect(store.currentSessionID == session2.id)
    }

    @Test("ChatMessage and ChatSession model roundtrip")
    @MainActor
    func chatSessionModelBridging() {
        let turnState = ChatTurnState(pendingContinuation: true, currentTurnStartedAt: Date())
        #expect(turnState.pendingContinuation)

        let msg = AppState.ChatMessage(
            role: .user,
            content: "Hello",
            toolCalls: nil,
            displayContent: "Custom display"
        )
        #expect(msg.content == "Hello")
        #expect(msg.displayContent == "Custom display")

        let modelMsg = msg.toModel()
        #expect(modelMsg.id == msg.id)
        #expect(modelMsg.role == .user)
        #expect(modelMsg.content == "Hello")
        #expect(modelMsg.displayContent == "Custom display")

        let session = AppState.ChatSession(
            title: "Test",
            messages: [msg],
            targetIDs: [UUID()],
            mode: .explore,
            turnState: turnState
        )
        #expect(session.isLockedForSettingsChange)

        let modelSession = session.toModel()
        #expect(modelSession.id == session.id)
        #expect(modelSession.title == "Test")
        #expect(modelSession.messages.count == 1)
        #expect(modelSession.targetIDs == session.targetIDs)

        let bridgedBack = AppState.ChatSession(model: modelSession)
        #expect(bridgedBack.id == session.id)
        #expect(bridgedBack.title == "Test")
        #expect(bridgedBack.messages.first?.content == "Hello")
    }

    @Test("SettingsWindowState tab switching and visibility")
    @MainActor
    func settingsWindowState() {
        let state = SettingsWindowState()
        #expect(state.selectedTab == .server)
        #expect(!state.isVisible)

        state.selectedTab = .chat
        #expect(state.selectedTab == .chat)

        state.setWindow(nil, visible: true)
        #expect(state.isVisible)
        state.setWindow(nil, visible: false)
        #expect(!state.isVisible)
    }

    @Test("ChatFontScaleService zoom math and snapping")
    @MainActor
    func chatFontScaleService() {
        #expect(ChatFontScaleService.snap(1.04) == 1.0)
        #expect(ChatFontScaleService.snap(1.06) == 1.1)
        #expect(ChatFontScaleService.minScale == 0.7)
        #expect(ChatFontScaleService.maxScale == 2.0)
    }

    @Test("ExplorationTargetError descriptions")
    func explorationTargetErrors() {
        let loadErr = ExplorationTargetError.loadFailed("disk error")
        #expect(loadErr.errorDescription == "Failed to load exploration targets: disk error")

        let saveErr = ExplorationTargetError.saveFailed("readonly")
        #expect(saveErr.errorDescription == "Failed to save exploration targets: readonly")
    }

    @Test("AppSettingsError descriptions")
    func appSettingsErrors() {
        let loadErr = AppSettingsError.loadFailed("file missing")
        #expect(loadErr.errorDescription == "Failed to load settings: file missing")

        let saveErr = AppSettingsError.saveFailed("permission denied")
        #expect(saveErr.errorDescription == "Failed to save settings: permission denied")

        let slugReadErr = AppSettingsError.benchSlugReadFailed
        #expect(slugReadErr.errorDescription == "Failed to read bench slug from settings")

        let slugParseErr = AppSettingsError.benchSlugParseFailed
        #expect(slugParseErr.errorDescription == "Failed to parse bench slug from settings")

        let slugWriteErr = AppSettingsError.benchSlugWriteFailed("io error")
        #expect(slugWriteErr.errorDescription == "Failed to write bench slug to settings: io error")
    }
}
