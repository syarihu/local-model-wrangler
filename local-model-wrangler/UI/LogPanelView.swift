import SwiftUI

/// メインウィンドウ下部に常駐する開閉式ログパネル。Xcode の Debug area 風 —
/// どのタブからでも 1 クリックでサーバーログを覗ける。
///
/// 監視対象:
/// - chat 用 llama-server / MLX proxy (`ProcessManager`)
/// - 埋め込みサーバー (`EmbeddingServerService`)
/// - 各 MCP サーバー (`MCPServerManager.serverLogs[repoID]`)
///
/// パネル本体は observation を持たず、選択中のソースだけに購読を局所化した
/// サブビュー (`LogPickerBar` / `LogContentPane` 等) に処理を委譲する。これで
/// 例えば chat ログ更新時に MCP サーバー一覧側が再評価されたりしないようにする。
///
/// 開閉状態は `@AppStorage("logPanelOpen")` で永続化。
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
    /// ドラッグ開始時の panelHeight。`onChanged` が発火するたびに `panelHeight` を
    /// 更新するので、次のイベントで「更新済み panelHeight」を基準に translation を
    /// 加算してしまうと雪だるま式に広がる。開始時の値を固定して、translation は
    /// その値からの差分として扱う必要がある。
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
            // 上端のドラッグハンドル (展開時のみ。リサイズ用)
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
                    Text("ログ")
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
            // ヘッダーバー全体をクリック可能に
            isOpen.toggle()
        }
    }

    // MARK: - Resize gesture

    private var resizeGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                // ドラッグ開始時の高さを基準に translation を反映。途中で panelHeight
                // が更新されても、それを基準にしないので雪だるまにならない。
                let base = dragStartHeight ?? panelHeight
                if dragStartHeight == nil { dragStartHeight = base }
                // 上方向ドラッグでパネルを高く、下方向で低く。translation.height は
                // 下方向が正なので、こちらの「高さ」とは逆符号にして引く。
                let proposed = base - Double(value.translation.height)
                panelHeight = min(Self.maxHeight, max(Self.minHeight, proposed))
            }
            .onEnded { _ in
                dragStartHeight = nil
            }
    }
}

// MARK: - Source picker (RepoService scope)

/// ピッカーは MCP サーバー一覧 (repoService) にだけ依存する。サーバーログの行
/// 追加では再評価されない。
private struct LogSourcePicker: View {
    @Binding var selectedSource: LogPanelView.LogSource
    @ObservedObject var repoService: RepoService

    var body: some View {
        Picker("", selection: $selectedSource) {
            Text("エージェント").tag(LogPanelView.LogSource.agent)
            Text("サーバー (chat)").tag(LogPanelView.LogSource.chatServer)
            Text("埋め込みサーバー").tag(LogPanelView.LogSource.embeddingServer)
            ForEach(mcpRepos, id: \.id) { repo in
                Text("MCP: \(repo.name)").tag(LogPanelView.LogSource.mcp(repo.id))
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

/// 「N 行」ラベルとコピー Button を、選択中のソースだけ購読するサブビューに
/// 寄せる。例えば chat 選択中に MCP サーバーが何か吐いても、こちらは再評価
/// されない。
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

/// エージェントの tool 呼び出し / turn 要約専用ヘッダー。"Finder で開く" ボタンで
/// `~/.local-model-wrangler/logs/agent.jsonl` を直接見せるオプションを提供する。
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
            .help("agent.jsonl を Finder で表示")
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
            Text("\(lines.count) 行")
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
                .help("ログを全文コピー")
            }
        }
    }
}

// MARK: - Content pane (selected source scope)

/// 選択中のソースに対応するサブビューだけが service を購読する。これで chat ログ
/// 更新で MCP / Embedding pane 側が再評価されたりしないようにする。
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

    /// ユーザーが上にスクロールして履歴を読んでいるときに、新しいログ行が来る
    /// たびに末尾へ強制スクロールしてしまうと読めなくなるので、最下部近傍に
    /// 居る時だけ自動追従するチャット風の挙動にする。これでチャットの
    /// ストリーミングと同時にログが流れる時にメインスレッドが二重スクロール
    /// 負荷を受けないようにもなる (geometry 経路 1 本に絞られる)。
    @State private var isAtBottom: Bool = true

    var body: some View {
        // ログは「高頻度追記 × 大量テキスト」で SwiftUI の `Text` だと描画が
        // 線形コストになる。`IncrementalLogTextView` は内部 NSTextStorage に
        // 増分 append する設計なので、150ms 毎の flush でも 1 回の append 分の
        // コストしかかからない。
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
                // ログ更新ごとに `withAnimation` を重ねるとアニメーション manager
                // が積み上がってメインスレッドに余分な負荷がかかる。throttle 後の
                // ~6Hz でも目視ではスムーズに見えるので即時 scroll で十分。
                // ただし「ユーザーが上にスクロールしてる」時は追従しない。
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
