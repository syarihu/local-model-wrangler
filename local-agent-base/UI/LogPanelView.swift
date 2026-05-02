import SwiftUI

/// メインウィンドウ下部に常駐する開閉式ログパネル。Xcode の Debug area 風 —
/// どのタブからでも 1 クリックでサーバーログを覗ける。
///
/// 監視対象:
/// - chat 用 llama-server / MLX proxy (`ProcessManager`)
/// - 埋め込みサーバー (`EmbeddingServerService`)
/// - 各 MCP サーバー (`MCPServerManager.serverLogs[repoID]`)
///
/// 開閉状態は `@AppStorage("logPanelOpen")` で永続化。
struct LogPanelView: View {
    @ObservedObject var processManager: ProcessManager
    @ObservedObject var embeddingServer: EmbeddingServerService = .shared
    @ObservedObject var mcpServerManager: MCPServerManager = .shared
    @ObservedObject var repoService: RepoService = .shared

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

            // ヘッダーバー (常時表示)
            header

            if isOpen {
                Divider()
                logScrollView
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
                Picker("", selection: $selectedSource) {
                    Text("サーバー (chat)").tag(LogSource.chatServer)
                    Text("埋め込みサーバー").tag(LogSource.embeddingServer)
                    ForEach(mcpRepos, id: \.id) { repo in
                        Text("MCP: \(repo.name)").tag(LogSource.mcp(repo.id))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: 240)

                Text("\(currentLines.count) 行")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Spacer()

            if isOpen, !currentLines.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        currentLines.joined(separator: "\n"),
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
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.08))
        .contentShape(Rectangle())
        .onTapGesture {
            // ヘッダーバー全体をクリック可能に
            isOpen.toggle()
        }
    }

    // MARK: - Log content

    private var logScrollView: some View {
        // ログは「高頻度追記 × 大量テキスト」で SwiftUI の `Text` だと描画が
        // 線形コストになって応答なしを誘発する。AppKit/TextKit の NSTextView を
        // SwiftUI ScrollView 内に embed することで、テキスト全体を 1 つの
        // 最適化された描画パスで処理できる。`logSignature` が変わるたびに
        // テキストを更新 + 末尾へスクロールする。
        ScrollViewReader { proxy in
            ScrollView {
                MonospacedTextView(attributedText: logAttributed)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .id("logTail")
            }
            .background(Color(nsColor: .textBackgroundColor))
            .task {
                try? await Task.sleep(nanoseconds: 16_000_000)
                proxy.scrollTo("logTail", anchor: .bottom)
            }
            .onChange(of: currentLines.count) { _, _ in
                // ログ更新ごとに `withAnimation` を重ねるとアニメーション manager
                // が積み上がってメインスレッドに余分な負荷がかかる。throttle 後の
                // ~6Hz でも目視ではスムーズに見えるので即時 scroll で十分。
                proxy.scrollTo("logTail", anchor: .bottom)
            }
            .onChange(of: selectedSource) { _, _ in
                proxy.scrollTo("logTail", anchor: .bottom)
            }
        }
    }

    private var logAttributed: NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.labelColor
        ]
        return NSAttributedString(string: currentLines.joined(separator: "\n"), attributes: attrs)
    }

    // MARK: - Source plumbing

    private var currentLines: [String] {
        switch selectedSource {
        case .chatServer: return processManager.logLines
        case .embeddingServer: return embeddingServer.logLines
        case let .mcp(repoID): return mcpServerManager.logs(for: repoID)
        }
    }

    private var mcpRepos: [RepoConfig] {
        repoService.reposConfig.repos.values
            .filter { $0.repoType == RepoType.mcpServer }
            .sorted(by: { $0.name < $1.name })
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
