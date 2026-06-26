import SwiftUI

/// Collapsible log panel resident at the bottom of the main window. Xcode
/// Debug-area style — peek at server logs from any tab with one click.
///
/// Watched:
/// - chat llama-server / MLX proxy (`ProcessManager`)
/// - embedding server (`EmbeddingServerService`)
/// - each MCP server (`MCPServerManager.serverLogs[repoID]`)
///
/// The panel itself holds no observation and delegates to subviews
/// (`LogPickerBar` / `LogContentPane` etc.) that localize subscriptions to only
/// the selected source. This prevents, e.g., the MCP server list from being
/// re-evaluated when the chat log updates.
///
/// The open/closed state is persisted via `@AppStorage("logPanelOpen")`.
struct LogPanelView: View {
    let processManager: ProcessManager
    let embeddingServer: EmbeddingServerService
    let mcpServerManager: MCPServerManager
    let repoService: RepoService

    init(
        processManager: ProcessManager,
        embeddingServer: EmbeddingServerService = .shared,
        mcpServerManager: MCPServerManager = .shared,
        repoService: RepoService = .shared
    ) {
        self.processManager = processManager
        self.embeddingServer = embeddingServer
        self.mcpServerManager = mcpServerManager
        self.repoService = repoService
    }

    @AppStorage("logPanelOpen") private var isOpen: Bool = false
    @AppStorage("logPanelHeight") private var panelHeight: Double = 220
    @State private var selectedSource: LogSource = .chatServer
    /// panelHeight at drag start. `panelHeight` is updated every time `onChanged`
    /// fires, so adding translation against the "already-updated panelHeight" on
    /// the next event would snowball. The start value must be fixed and translation
    /// treated as a delta from it.
    @State private var dragStartHeight: Double?

    private static let minHeight: Double = 100
    private static let maxHeight: Double = 600

    enum LogSource: Hashable {
        case agent
        case chatServer
        case embeddingServer
        case mcp(String) // repoID
    }

    var body: some View {
        VStack(spacing: 0) {
            if isOpen {
                Rectangle()
                    .fill(Color.clear)
                    .frame(height: 4)
                    .contentShape(Rectangle())
                    .gesture(resizeGesture)
                    .onHover { hovering in
                        if hovering {
                            NSCursor.resizeUpDown.push()
                        } else {
                            NSCursor.pop()
                        }
                    }
            }

            header

            if isOpen {
                Divider()
                LogContentPane(
                    source: selectedSource,
                    processManager: processManager,
                    embeddingServer: embeddingServer,
                    mcpServerManager: mcpServerManager
                )
                .frame(height: max(Self.minHeight, panelHeight))
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Button {
                isOpen.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.up")
                        .font(.caption2)
                    Text(L10n.logTitle)
                        .font(.caption.weight(.semibold))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                LogSourcePicker(
                    selectedSource: $selectedSource,
                    repoService: repoService
                )

                LogSummaryAndCopy(
                    source: selectedSource,
                    processManager: processManager,
                    embeddingServer: embeddingServer,
                    mcpServerManager: mcpServerManager
                )
            }

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.08))
        .contentShape(Rectangle())
        .onTapGesture {
            isOpen.toggle()
        }
    }

    // MARK: - Resize gesture

    private var resizeGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                // Apply translation relative to the height at drag start. Even if
                // panelHeight updates mid-drag, we don't use it as the base, so it
                // doesn't snowball.
                let base = dragStartHeight ?? panelHeight
                if dragStartHeight == nil { dragStartHeight = base }
                // Drag up to make the panel taller, down to make it shorter.
                // translation.height is positive downward, so subtract it with the
                // opposite sign of our "height."
                let proposed = base - Double(value.translation.height)
                panelHeight = min(Self.maxHeight, max(Self.minHeight, proposed))
            }
            .onEnded { _ in
                dragStartHeight = nil
            }
    }
}

// MARK: - Source picker (RepoService scope)

/// The picker depends only on the MCP server list (repoService). It isn't
/// re-evaluated when server log lines are appended.
private struct LogSourcePicker: View {
    @Binding var selectedSource: LogPanelView.LogSource
    @ObservedObject var repoService: RepoService

    var body: some View {
        Picker("", selection: $selectedSource) {
            Text(L10n.logSourceAgent).tag(LogPanelView.LogSource.agent)
            Text(L10n.logSourceChatServer).tag(LogPanelView.LogSource.chatServer)
            Text(L10n.logSourceEmbeddingServer).tag(LogPanelView.LogSource.embeddingServer)
            ForEach(mcpRepos, id: \.id) { repo in
                Text(L10n.logSourceMCP(repo.name)).tag(LogPanelView.LogSource.mcp(repo.id))
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(maxWidth: 240)
    }

    private var mcpRepos: [RepoConfig] {
        repoService.reposConfig.repos.values
            .filter { $0.repoType == RepoType.mcpServer }
            .sorted(by: { $0.name < $1.name })
    }
}

// MARK: - Header summary (selected source scope)

/// Confines the "N lines" label and copy Button to a subview that subscribes only
/// to the selected source. E.g. even if an MCP server emits something while chat
/// is selected, this isn't re-evaluated.
private struct LogSummaryAndCopy: View {
    let source: LogPanelView.LogSource
    let processManager: ProcessManager
    let embeddingServer: EmbeddingServerService
    let mcpServerManager: MCPServerManager

    var body: some View {
        switch source {
        case .agent:
            AgentLogSummary()
        case .chatServer:
            ChatServerLogSummary(processManager: processManager)
        case .embeddingServer:
            EmbeddingServerLogSummary(embeddingServer: embeddingServer)
        case let .mcp(repoID):
            MCPLogSummary(mcpServerManager: mcpServerManager, repoID: repoID)
        }
    }
}

/// Header dedicated to the agent's tool calls / turn summary. Provides an option
/// to show `~/.local-model-wrangler/logs/agent.jsonl` directly via a "reveal in
/// Finder" button.
private struct AgentLogSummary: View {
    @ObservedObject var buffer: LogBuffer = AgentMetricsLogger.shared.logBuffer

    var body: some View {
        HStack(spacing: 8) {
            LogSummaryRow(lines: buffer.logLines)
            Button {
                AgentMetricsLogger.shared.revealLogFileInFinder()
            } label: {
                Image(systemName: "folder")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help(L10n.logShowAgentJSONLHelp)
        }
    }
}

private struct ChatServerLogSummary: View {
    let processManager: ProcessManager
    var body: some View {
        ProcessLogSummaryRow(buffer: processManager.logBuffer)
    }
}

private struct ProcessLogSummaryRow: View {
    @ObservedObject var buffer: LogBuffer
    var body: some View {
        LogSummaryRow(lines: buffer.logLines)
    }
}

private struct EmbeddingServerLogSummary: View {
    let embeddingServer: EmbeddingServerService
    var body: some View {
        EmbeddingLogSummaryRow(buffer: embeddingServer.logBuffer)
    }
}

private struct EmbeddingLogSummaryRow: View {
    @ObservedObject var buffer: LogBuffer
    var body: some View {
        LogSummaryRow(lines: buffer.logLines)
    }
}

private struct MCPLogSummary: View {
    let mcpServerManager: MCPServerManager
    let repoID: String
    var body: some View {
        MCPLogSummaryRow(storage: mcpServerManager.logStorage, repoID: repoID)
    }
}

private struct MCPLogSummaryRow: View {
    @ObservedObject var storage: KeyedLogBuffer
    let repoID: String
    var body: some View {
        LogSummaryRow(lines: storage.logs(for: repoID))
    }
}

private struct LogSummaryRow: View {
    let lines: [String]

    var body: some View {
        HStack(spacing: 8) {
            Text(L10n.logLineCount(lines.count))
                .font(.caption2)
                .foregroundColor(.secondary)
            if !lines.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        lines.joined(separator: "\n"),
                        forType: .string
                    )
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(L10n.logCopyAllHelp)
            }
        }
    }
}

// MARK: - Content pane (selected source scope)

/// Only the subview corresponding to the selected source subscribes to the
/// service. This prevents the MCP / Embedding panes from being re-evaluated on a
/// chat log update.
private struct LogContentPane: View {
    let source: LogPanelView.LogSource
    let processManager: ProcessManager
    let embeddingServer: EmbeddingServerService
    let mcpServerManager: MCPServerManager

    var body: some View {
        switch source {
        case .agent:
            AgentLogContent()
        case .chatServer:
            ChatServerLogContent(processManager: processManager)
        case .embeddingServer:
            EmbeddingServerLogContent(embeddingServer: embeddingServer)
        case let .mcp(repoID):
            MCPLogContent(mcpServerManager: mcpServerManager, repoID: repoID)
        }
    }
}

private struct AgentLogContent: View {
    @ObservedObject var buffer: LogBuffer = AgentMetricsLogger.shared.logBuffer
    var body: some View {
        LogScrollPane(lines: buffer.logLines, anchor: "agentLogTail")
    }
}

private struct ChatServerLogContent: View {
    let processManager: ProcessManager
    var body: some View {
        ProcessLogContent(buffer: processManager.logBuffer)
    }
}

private struct ProcessLogContent: View {
    @ObservedObject var buffer: LogBuffer
    var body: some View {
        LogScrollPane(lines: buffer.logLines, anchor: "chatLogTail")
    }
}

private struct EmbeddingServerLogContent: View {
    let embeddingServer: EmbeddingServerService
    var body: some View {
        EmbeddingLogContentBody(buffer: embeddingServer.logBuffer)
    }
}

private struct EmbeddingLogContentBody: View {
    @ObservedObject var buffer: LogBuffer
    var body: some View {
        LogScrollPane(lines: buffer.logLines, anchor: "embedLogTail")
    }
}

private struct MCPLogContent: View {
    let mcpServerManager: MCPServerManager
    let repoID: String
    var body: some View {
        MCPLogContentBody(storage: mcpServerManager.logStorage, repoID: repoID)
    }
}

private struct MCPLogContentBody: View {
    @ObservedObject var storage: KeyedLogBuffer
    let repoID: String
    var body: some View {
        LogScrollPane(lines: storage.logs(for: repoID), anchor: "mcpLogTail-\(repoID)")
    }
}

private struct LogScrollPane: View {
    let lines: [String]
    let anchor: String

    /// When the user has scrolled up to read history, force-scrolling to the bottom
    /// on every new log line would make it unreadable, so use chat-like behavior
    /// that auto-follows only when near the very bottom. This also keeps the main
    /// thread from taking a double-scroll load when logs flow at the same time as
    /// chat streaming (narrowed to a single geometry path).
    @State private var isAtBottom: Bool = true

    var body: some View {
        // Logs are "high-frequency append × large text," for which SwiftUI's `Text`
        // makes rendering a linear cost. `IncrementalLogTextView` is designed to
        // incrementally append to an internal NSTextStorage, so even a flush every
        // 150ms costs only one append's worth.
        ScrollViewReader { proxy in
            ScrollView {
                IncrementalLogTextView(lines: lines)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .id(anchor)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .onScrollGeometryChange(for: LogScrollSnapshot.self) { geometry in
                LogScrollSnapshot(
                    offsetY: geometry.contentOffset.y,
                    contentHeight: geometry.contentSize.height,
                    containerHeight: geometry.containerSize.height
                )
            } action: { _, new in
                let distance = new.contentHeight - (new.offsetY + new.containerHeight)
                let nowAtBottom = distance < 60
                if nowAtBottom != isAtBottom {
                    isAtBottom = nowAtBottom
                }
            }
            .task {
                try? await Task.sleep(nanoseconds: 16_000_000)
                proxy.scrollTo(anchor, anchor: .bottom)
            }
            .onChange(of: lines.count) { _, _ in
                // Stacking `withAnimation` on every log update piles up animation
                // managers and adds extra load to the main thread. The post-throttle
                // ~6Hz looks smooth to the eye, so immediate scroll is enough.
                // But don't follow when "the user is scrolled up."
                if isAtBottom {
                    proxy.scrollTo(anchor, anchor: .bottom)
                }
            }
        }
    }

    private struct LogScrollSnapshot: Equatable {
        let offsetY: CGFloat
        let contentHeight: CGFloat
        let containerHeight: CGFloat
    }
}
