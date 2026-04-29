import SwiftUI

struct ChatView: View {
    @ObservedObject var chatService: ChatService
    @ObservedObject var processManager: ProcessManager
    @ObservedObject var configService: ConfigService

    @State private var inputText: String = ""

    var body: some View {
        HSplitView {
            sessionListPane
                .frame(minWidth: 200, idealWidth: 240, maxWidth: 320)
                .layoutPriority(0)

            conversationPane
                .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
        }
        .onAppear {
            if chatService.currentSessionID == nil, chatService.sessions.isEmpty {
                _ = chatService.newSession()
            }
        }
    }

    // MARK: - Session List

    private var sessionListPane: some View {
        VStack(spacing: 0) {
            List(selection: Binding(
                get: { chatService.currentSessionID },
                set: { chatService.currentSessionID = $0 }
            )) {
                ForEach(chatService.sessions) { session in
                    Text(session.title)
                        .lineLimit(1)
                        .tag(session.id as UUID?)
                        .contextMenu {
                            Button("削除", role: .destructive) {
                                chatService.deleteSession(id: session.id)
                            }
                        }
                }
            }
            .listStyle(.sidebar)

            Divider()

            HStack {
                Button {
                    _ = chatService.newSession()
                } label: {
                    Label("新規", systemImage: "plus")
                }
                Spacer()
            }
            .padding(8)
        }
    }

    // MARK: - Conversation

    @ViewBuilder
    private var conversationPane: some View {
        if let sessionID = chatService.currentSessionID,
           let session = chatService.session(id: sessionID) {
            VStack(spacing: 0) {
                serverStatusBar
                Divider()
                messagesArea(session: session)
                Divider()
                inputArea
            }
        } else {
            ContentUnavailableView(
                "チャットを開始",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("「+ 新規」でチャットを開始できます")
            )
        }
    }

    private var serverStatusBar: some View {
        HStack(spacing: 8) {
            if let model = configService.selectedModel(), processManager.status == .running {
                Image(systemName: "circle.fill")
                    .foregroundColor(.green)
                    .font(.caption)
                Text("\(model.name) · \(serverEndpoint())")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                Image(systemName: "circle")
                    .foregroundColor(.secondary)
                    .font(.caption)
                Text("サーバー停止中（サーバー管理タブから起動してください）")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()

            if let error = chatService.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.red)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func messagesArea(session: ChatSession) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(session.messages) { message in
                        let isLast = message.id == session.messages.last?.id
                        let isThinking = isLast
                            && message.role == .assistant
                            && message.content.isEmpty
                            && chatService.isStreaming
                        messageBubble(message, isThinking: isThinking)
                            .id(message.id)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding()
            }
            .onChange(of: session.messages.count) {
                withAnimation {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: session.messages.last?.content ?? "") {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private func messageBubble(_ message: ChatMessage, isThinking: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if message.role == .user {
                Spacer(minLength: 40)
                Text(message.content)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.15))
                    .cornerRadius(10)
                    .frame(maxWidth: 600, alignment: .trailing)
                    .textSelection(.enabled)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(roleLabel(message.role))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if isThinking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("考え中…")
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.secondary.opacity(0.1))
                        .cornerRadius(10)
                    } else {
                        Text(message.content.isEmpty ? " " : message.content)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.secondary.opacity(0.1))
                            .cornerRadius(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 40)
            }
        }
    }

    private var inputArea: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("メッセージを入力（Enter で送信、Shift+Enter で改行）", text: $inputText, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1 ... 8)
                .padding(8)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(8)
                .onKeyPress(.return) {
                    if NSEvent.modifierFlags.contains(.shift) {
                        return .ignored
                    }
                    sendMessage()
                    return .handled
                }

            Button {
                if chatService.isStreaming {
                    chatService.cancelStreaming()
                } else {
                    sendMessage()
                }
            } label: {
                Image(systemName: chatService.isStreaming ? "stop.fill" : "arrow.up.circle.fill")
                    .font(.title2)
                    .foregroundColor(chatService.isStreaming ? .red : .accentColor)
            }
            .buttonStyle(.borderless)
            .disabled(!chatService.isStreaming && (inputText.isEmpty || activeServerURL() == nil))
        }
        .padding(12)
    }

    // MARK: - Actions

    private func sendMessage() {
        guard !inputText.isEmpty,
              !chatService.isStreaming,
              let url = activeServerURL() else { return }
        let message = inputText
        inputText = ""
        let modelName = configService.selectedModel()?.id ?? "default"
        chatService.send(message: message, baseURL: url, modelName: modelName)
    }

    private func activeServerURL() -> URL? {
        guard processManager.status == .running else { return nil }
        return URL(string: "http://127.0.0.1:\(serverPort())/v1/chat/completions")
    }

    private func serverPort() -> Int {
        if configService.selectedModel()?.isMLX == true, processManager.useMLXProxy {
            return 8888
        }
        return 8080
    }

    private func serverEndpoint() -> String {
        "127.0.0.1:\(serverPort())"
    }

    private func roleLabel(_ role: ChatRole) -> String {
        switch role {
        case .system: return "システム"
        case .user: return "ユーザー"
        case .assistant: return "アシスタント"
        }
    }
}
