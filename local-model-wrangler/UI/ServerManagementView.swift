import SwiftUI

struct ServerManagementView: View {
    @ObservedObject var repoService: RepoService
    @ObservedObject var mcpServerManager: MCPServerManager
    @ObservedObject var processManager: ProcessManager
    @ObservedObject var configService: ConfigService
    @ObservedObject var benchRunner: BenchRunnerService = .shared
    @ObservedObject var chatService: ChatService = .shared
    @ObservedObject var targetService: ExplorationTargetService = .shared
    @ObservedObject var semanticIndex: SemanticIndexService = .shared
    @ObservedObject var externalMCPService: ExternalMCPService = .shared
    @ObservedObject var mcpRegistry: MCPRegistry = .shared
    /// Observe app settings so the model picker re-sorts when `modelListSortOrder` changes.
    @ObservedObject var appSettingsService: AppSettingsService = .shared

    @State private var editTarget: ServerEditTarget?
    @State private var externalEditTarget: ExternalMCPServer?
    @State private var showAddExternalSheet: Bool = false
    @State private var showAddSheet: Bool = false
    @State private var showSettingsSheet: Bool = false
    @State private var isCloningAll: Bool = false
    @State private var showBenchDialog: Bool = false
    @State private var showBenchResultAlert: Bool = false

    private let columns = [GridItem(.adaptive(minimum: 260, maximum: 360), spacing: 12, alignment: .topLeading)]

    private var llmServers: [(String, RepoConfig)] {
        repoService.sortedRepos.filter { $0.1.repoType == .llamaCpp || $0.1.repoType == .proxy }
    }

    private var mcpServers: [(String, RepoConfig)] {
        repoService.sortedRepos.filter { $0.1.repoType == .mcpServer }
    }

    private var hasAnyServer: Bool {
        !llmServers.isEmpty || !mcpServers.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerBar

                if !hasAnyServer, externalMCPService.config.servers.isEmpty {
                    ContentUnavailableView(
                        "サーバーがありません",
                        systemImage: "server.rack",
                        description: Text("「一括操作 ▸ 初期化」でデフォルトリポジトリを登録できます")
                    )
                    .frame(maxWidth: .infinity, minHeight: 240)
                } else {
                    if hasAnyServer {
                        llmSection
                        if !mcpServers.isEmpty {
                            serverSection(title: "MCP サーバー", subtitle: nil, repos: mcpServers)
                        }
                    }
                    externalMCPSection
                }
            }
            .padding(16)
        }
        .sheet(item: $editTarget) { target in
            ServerEditSheet(
                repoID: target.id,
                repoService: repoService,
                mcpServerManager: mcpServerManager,
                processManager: processManager,
                buildLogStorage: repoService.buildLogStorage,
                mcpLogStorage: mcpServerManager.logStorage,
                isPresented: Binding(
                    get: { editTarget != nil },
                    set: { if !$0 { editTarget = nil } }
                )
            )
        }
        .sheet(isPresented: $showAddSheet) {
            AddServerSheet(repoService: repoService, isPresented: $showAddSheet)
        }
        .sheet(isPresented: $showAddExternalSheet) {
            ExternalMCPEditSheet(
                service: externalMCPService,
                registry: mcpRegistry,
                existing: nil,
                isPresented: $showAddExternalSheet
            )
        }
        .sheet(item: $externalEditTarget) { server in
            ExternalMCPEditSheet(
                service: externalMCPService,
                registry: mcpRegistry,
                existing: server,
                isPresented: Binding(
                    get: { externalEditTarget != nil },
                    set: { if !$0 { externalEditTarget = nil } }
                )
            )
        }
        .sheet(isPresented: $showSettingsSheet) {
            VStack(spacing: 0) {
                HStack {
                    Text("環境設定")
                        .font(.title3.bold())
                    Spacer()
                    Button("閉じる") { showSettingsSheet = false }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                Divider()

                GeneralSettingsView(appSettingsService: AppSettingsService.shared)
            }
            .frame(width: 600, height: 450)
        }
        .sheet(isPresented: $showBenchDialog) {
            // Pass the current session's selected targets as the default checked
            // state. If there's no session / no target selected, the dialog initially
            // checks all targets to prevent the "bench ends as a no-op" accident.
            let initialIDs: Set<UUID> = {
                guard let id = chatService.currentSessionID,
                      let session = chatService.session(id: id) else { return [] }
                return Set(session.targetIDs)
            }()
            BenchDialogView(
                isPresented: $showBenchDialog,
                initialTargetIDs: initialIDs
            ) { config in
                startBench(config: config)
            }
        }
        .alert(benchRunner.lastWarning != nil ? "ベンチ完了 (警告あり)" : "ベンチ完了",
               isPresented: $showBenchResultAlert) {
            if let url = benchRunner.lastResultPath {
                Button("Finder で表示") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            Button("OK", role: .cancel) {
                // Consume the warning along with closing the completion alert. Since
                // it's contained within the alert, no need to re-show it elsewhere.
                benchRunner.clearWarning()
            }
        } message: {
            // Combine the result file + warning (if any) into one message. Don't
            // conflict with the lastError channel.
            let pathLine: String = benchRunner.lastResultPath
                .map { "結果ファイル: \($0.lastPathComponent)" } ?? "ベンチが完了しました"
            if let warn = benchRunner.lastWarning {
                Text("\(pathLine)\n\n⚠ \(warn)")
            } else {
                Text(pathLine)
            }
        }
        .alert("ベンチ失敗", isPresented: Binding(
            get: { benchRunner.lastError != nil },
            set: { if !$0 { benchRunner.clearError() } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(benchRunner.lastError ?? "")
        }
        .onChange(of: benchRunner.phase) { oldPhase, newPhase in
            // Show the result alert if it succeeded right at finish (the moment it
            // returns to idle). The lastError path is caught by a dedicated alert, so
            // this only fires when there's a result.
            if oldPhase != .idle, newPhase == .idle, benchRunner.lastResultPath != nil {
                showBenchResultAlert = true
            }
        }
    }

    private var benchButton: some View {
        Group {
            if benchRunner.isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(benchStatusLabel)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button {
                        benchRunner.cancel()
                    } label: {
                        Label("中止", systemImage: "stop.circle")
                    }
                }
            } else {
                Button {
                    showBenchDialog = true
                } label: {
                    Label("ベンチ", systemImage: "speedometer")
                }
                .disabled(!canStartBench)
                .help(benchButtonHelp)
            }
        }
    }

    private var benchStatusLabel: String {
        switch benchRunner.phase {
        case .idle: return ""
        case .warmup: return "ウォームアップ中"
        case let .running(current, total): return "ベンチ \(current)/\(total)"
        case .analyzing: return "集計中"
        }
    }

    private var canStartBench: Bool {
        guard processManager.status == .running else { return false }
        if chatService.isStreaming { return false }
        if semanticIndex.isIndexing { return false }
        // BenchRunnerService.start() also rejects during incremental reindex (via the
        // FSEvents janitor). Keep the UI contract consistent with the service layer
        // to avoid "clickable but instantly fails".
        if semanticIndex.isReindexingIncremental { return false }
        return true
    }

    private var benchButtonHelp: String {
        if processManager.status != .running {
            return "llama-server を起動してから実行してください"
        }
        if chatService.isStreaming {
            return "チャット実行中はベンチを開始できません"
        }
        if semanticIndex.isIndexing {
            return "インデックス処理中はベンチを開始できません"
        }
        if semanticIndex.isReindexingIncremental {
            return "差分インデックス処理中です (数秒待って再実行してください)"
        }
        return "warmup → bench → 集計までを自動実行"
    }

    private func startBench(config: BenchConfig) {
        guard processManager.status == .running else { return }
        guard let baseURL = URL(string: "http://127.0.0.1:8080/v1/chat/completions") else { return }
        let model = configService.selectedModel()
        let modelName: String = {
            guard let model else { return "default" }
            if let hf = model.hfRepo, !hf.isEmpty { return hf }
            if let path = model.modelPath, !path.isEmpty { return PathResolver.expandTilde(path) }
            return model.id
        }()
        // Use the targets explicitly chosen in the dialog for the bench. Even if the
        // current session has nothing selected, the bench is fixed by config.targetIDs.
        let selectedIDs = Set(config.targetIDs)
        let selectedTargets = targetService.targets.filter { selectedIDs.contains($0.id) }
        benchRunner.start(
            config: config,
            baseURL: baseURL,
            modelName: modelName,
            targets: selectedTargets
        )
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack {
            benchButton

            Spacer()

            Menu {
                Button {
                    repoService.initializeDefaults()
                } label: {
                    Label("初期化", systemImage: "arrow.counterclockwise")
                }

                Button {
                    isCloningAll = true
                    Task {
                        await repoService.cloneAll()
                        isCloningAll = false
                    }
                } label: {
                    Label("一括クローン", systemImage: "arrow.down.circle")
                }

                Divider()

                Button {
                    startAllServers()
                } label: {
                    Label("全起動", systemImage: "play.fill")
                }

                Button {
                    mcpServerManager.stopAll()
                } label: {
                    Label("全停止", systemImage: "stop.fill")
                }
            } label: {
                if isCloningAll {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("一括操作")
                    }
                } else {
                    Label("一括操作", systemImage: "ellipsis.circle")
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Button {
                showAddSheet = true
            } label: {
                Label("追加", systemImage: "plus")
            }

            Button {
                showSettingsSheet = true
            } label: {
                Image(systemName: "gearshape")
            }
            .help("環境設定")
        }
    }

    private func startAllServers() {
        for (id, _) in mcpServers {
            mcpServerManager.startServer(repoID: id)
        }
    }

    // MARK: - ServerCard state / action factories

    /// Build `ServerCardState` by reading each service once in the parent. The card
    /// holds no `@ObservedObject` and, via `.equatable()` comparison, re-evaluates
    /// its body only when a value actually changes. This prevents one service's
    /// publish from cascading into re-evaluation of all the other cards.
    private func makeServerCardState(repoID: String, repo: RepoConfig) -> ServerCardState {
        let model = configService.selectedModel()
        let isActiveEngine: Bool = {
            guard let model else { return false }
            switch repo.repoType {
            case .llamaCpp: return !model.isMLX
            case .proxy: return model.isMLX && processManager.useMLXProxy
            case .mcpServer, .other: return false
            }
        }()
        let displayPort: Int? = repo.repoType == .llamaCpp ? 8080 : repo.serverConfig?.port
        let engineStatus: ServerStatus? = {
            switch repo.repoType {
            case .llamaCpp:
                if let model, !model.isMLX { return processManager.status }
                return nil
            case .proxy:
                if let model, model.isMLX, processManager.useMLXProxy { return processManager.status }
                return nil
            case .mcpServer:
                return mcpServerManager.status(for: repoID)
            case .other:
                return nil
            }
        }()
        let mcpStatus = mcpServerManager.status(for: repoID)
        let mcpIsActive = mcpStatus == .running || mcpStatus == .starting || mcpServerManager.isRunning(repoID)
        let llamaModelSelected = (model.map { !$0.isMLX } ?? false)
        let llamaIsActive: Bool = {
            let s = processManager.status
            return s == .running || s == .starting || (s == .error && processManager.hasProcess)
        }()
        return ServerCardState(
            repoID: repoID,
            repo: repo,
            isActiveEngine: isActiveEngine,
            displayPort: displayPort,
            engineStatus: engineStatus,
            mcpIsActive: mcpIsActive,
            llamaModelSelected: llamaModelSelected,
            llamaIsActive: llamaIsActive,
            proxyEnabled: processManager.useMLXProxy,
            sandboxEnabled: processManager.sandboxEnabled,
            canChangeProcessSettings: processManager.status == .stopped
        )
    }

    private func makeServerCardActions(repoID: String) -> ServerCardActions {
        ServerCardActions(
            onEdit: { editTarget = ServerEditTarget(id: repoID) },
            onClone: { await repoService.cloneRepo(id: repoID) },
            onMcpToggle: {
                let status = mcpServerManager.status(for: repoID)
                let isActive = status == .running || status == .starting || mcpServerManager.isRunning(repoID)
                if isActive {
                    mcpServerManager.stopServer(repoID: repoID)
                } else {
                    mcpServerManager.startServer(repoID: repoID)
                }
            },
            onLlamaToggle: {
                guard let model = configService.selectedModel(), !model.isMLX else { return }
                let s = processManager.status
                let isActive = s == .running || s == .starting || (s == .error && processManager.hasProcess)
                if isActive {
                    processManager.stop()
                } else {
                    processManager.start(model: model)
                }
            },
            onProxyToggle: { processManager.setUseMLXProxy($0) },
            onSandboxToggle: { processManager.setSandboxEnabled($0) }
        )
    }

    @ViewBuilder
    private var modelPicker: some View {
        let modelEntries: [(key: String, value: ModelConfig)] = configService.displayOrderedModelIDs()
            .compactMap { id in
                configService.config.models[id].map { (key: id, value: $0) }
            }
        Menu {
            ForEach(modelEntries, id: \.key) { id, model in
                Button {
                    configService.selectModel(id)
                } label: {
                    HStack {
                        if id == configService.selectedModelID {
                            Image(systemName: "checkmark")
                        }
                        Text(model.name)
                        Spacer()
                        Text(model.isMLX ? "MLX" : "llama.cpp")
                            .foregroundColor(.secondary)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "cpu")
                    .foregroundColor(.accentColor)
                if let model = configService.selectedModel() {
                    Text(model.name)
                        .fontWeight(.medium)
                    Text(model.isMLX ? "MLX" : "llama.cpp")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("起動モデルを選択")
                        .foregroundColor(.secondary)
                }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var llmSection: some View {
        let llamaCppRepos = llmServers.filter { $0.1.repoType == .llamaCpp }
        let proxyRepos = llmServers.filter { $0.1.repoType == .proxy }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("LLM サーバー")
                    .font(.headline)
                Text("llama.cpp / mlx_lm.server / MLX Proxy")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                modelPicker
            }

            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                ForEach(llamaCppRepos, id: \.0) { id, repo in
                    ServerCard(
                        state: makeServerCardState(repoID: id, repo: repo),
                        actions: makeServerCardActions(repoID: id)
                    )
                    .equatable()
                }
                MLXBackendCard(
                    processManager: processManager,
                    configService: configService,
                    appSettingsService: AppSettingsService.shared
                )
                EmbeddingServerCard(
                    service: EmbeddingServerService.shared,
                    appSettingsService: AppSettingsService.shared
                )
                AuxiliaryServerCard(
                    service: AuxiliaryLLMService.shared,
                    appSettingsService: AppSettingsService.shared
                )
                ForEach(proxyRepos, id: \.0) { id, repo in
                    ServerCard(
                        state: makeServerCardState(repoID: id, repo: repo),
                        actions: makeServerCardActions(repoID: id)
                    )
                    .equatable()
                }
            }
        }
    }

    private func serverSection(title: String, subtitle: String?, repos: [(String, RepoConfig)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.headline)
                if let subtitle = subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                ForEach(repos, id: \.0) { id, repo in
                    ServerCard(
                        state: makeServerCardState(repoID: id, repo: repo),
                        actions: makeServerCardActions(repoID: id)
                    )
                    .equatable()
                }
            }
        }
    }

    private var externalMCPSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("外部 MCP サーバー")
                    .font(.headline)
                Text("リモート HTTP / SSE・ローカル stdio (npx / uvx)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    showAddExternalSheet = true
                } label: {
                    Label("外部MCPを追加", systemImage: "plus")
                }
            }

            if externalMCPService.servers.isEmpty {
                Text("登録された外部 MCP サーバーはありません")
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 4)
            } else {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach(externalMCPService.servers) { server in
                        ExternalMCPCard(
                            server: server,
                            isConnected: mcpRegistry.isConnected(server.id),
                            toolCount: mcpRegistry.toolCount(server.id),
                            connectionError: mcpRegistry.error(server.id),
                            onToggle: { enabled in
                                externalMCPService.setEnabled(id: server.id, enabled: enabled)
                                mcpRegistry.markDirty()
                            },
                            onEdit: { externalEditTarget = server },
                            onDelete: {
                                externalMCPService.delete(id: server.id)
                                mcpRegistry.markDirty()
                            },
                            onAuthChanged: { mcpRegistry.markDirty() }
                        )
                    }
                }
            }
        }
    }
}

// MARK: - Edit Target

private struct ServerEditTarget: Identifiable, Equatable {
    let id: String
}

// MARK: - Server Card

/// Collects the values needed to render `ServerCard` into one Equatable struct.
/// By not giving the card an `@ObservedObject` and passing pre-computed state from
/// the parent, the structure can "skip body if nothing changed" via `EquatableView`.
private struct ServerCardState: Equatable {
    let repoID: String
    let repo: RepoConfig
    let isActiveEngine: Bool
    let displayPort: Int?
    let engineStatus: ServerStatus?
    let mcpIsActive: Bool
    let llamaModelSelected: Bool
    let llamaIsActive: Bool
    let proxyEnabled: Bool
    let sandboxEnabled: Bool
    let canChangeProcessSettings: Bool
}

private struct ServerCardActions {
    let onEdit: () -> Void
    let onClone: () async -> Void
    let onMcpToggle: () -> Void
    let onLlamaToggle: () -> Void
    let onProxyToggle: (Bool) -> Void
    let onSandboxToggle: (Bool) -> Void
}

private struct ServerCard: View, Equatable {
    let state: ServerCardState
    let actions: ServerCardActions

    @State private var isCloning: Bool = false

    /// The `actions` closures are newly built by the parent on every body
    /// evaluation, so they're excluded from comparison. Re-evaluate body only on
    /// state changes.
    nonisolated static func == (lhs: ServerCard, rhs: ServerCard) -> Bool {
        lhs.state == rhs.state
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(state.repo.name)
                    .font(.headline)
                    .lineLimit(1)
                if state.isActiveEngine {
                    Text("使用中")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15))
                        .foregroundColor(.accentColor)
                        .cornerRadius(4)
                }
                Spacer()
                Button(action: actions.onEdit) {
                    Image(systemName: "pencil")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
                .help("編集")
            }

            if let port = state.displayPort {
                Text("127.0.0.1:\(String(port))")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            } else {
                Text(" ")
                    .font(.caption)
            }

            HStack(spacing: 6) {
                Text(state.repo.repoType.rawValue)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(typeColor.opacity(0.15))
                    .foregroundColor(typeColor)
                    .cornerRadius(4)

                statusBadge
            }

            Spacer(minLength: 4)

            actionRow
        }
        .padding(12)
        .frame(minHeight: 130, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    state.isActiveEngine ? Color.accentColor : Color.secondary.opacity(0.25),
                    lineWidth: state.isActiveEngine ? 1.5 : 1
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch state.repo.cloneStatus {
        case .notCloned:
            HStack(spacing: 4) {
                Image(systemName: "circle")
                Text("未クローン")
            }
            .font(.caption2)
            .foregroundColor(.secondary)
        case .cloning:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("クローン中…")
            }
            .font(.caption2)
            .foregroundColor(.secondary)
        case .cloned:
            if let status = state.engineStatus {
                HStack(spacing: 4) {
                    Circle()
                        .fill(Self.serverStatusColor(status))
                        .frame(width: 8, height: 8)
                    Text(Self.serverStatusLabel(status))
                }
                .font(.caption2)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("クローン済み")
                }
                .font(.caption2)
                .foregroundColor(.secondary)
            }
        case .error:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.red)
                Text("エラー")
            }
            .font(.caption2)
            .foregroundColor(.secondary)
        }
    }

    private var actionRow: some View {
        HStack {
            switch state.repo.cloneStatus {
            case .notCloned, .error:
                Button {
                    isCloning = true
                    Task {
                        await actions.onClone()
                        isCloning = false
                    }
                } label: {
                    if isCloning {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Clone", systemImage: "arrow.down.circle")
                    }
                }
                .disabled(isCloning)
            case .cloning:
                ProgressView().controlSize(.small)
            case .cloned:
                if state.repo.repoType == .llamaCpp {
                    llamaCppActionView
                } else if state.repo.repoType == .proxy {
                    proxyHintView
                } else if state.repo.serverConfig != nil {
                    mcpToggleButton
                } else {
                    Text("メニューバーから起動")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
        }
    }

    private var mcpToggleButton: some View {
        Button {
            actions.onMcpToggle()
        } label: {
            Label(
                state.mcpIsActive ? "停止" : "起動",
                systemImage: state.mcpIsActive ? "stop.fill" : "play.fill"
            )
        }
        .tint(state.mcpIsActive ? .red : .green)
    }

    @ViewBuilder
    private var llamaCppActionView: some View {
        if state.llamaModelSelected {
            Button {
                actions.onLlamaToggle()
            } label: {
                Label(
                    state.llamaIsActive ? "停止" : "起動",
                    systemImage: state.llamaIsActive ? "stop.fill" : "play.fill"
                )
            }
            .tint(state.llamaIsActive ? .red : .green)
        } else {
            Text("llama.cpp モデルを選択")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        sandboxToggle
    }

    private var sandboxToggle: some View {
        Toggle(isOn: Binding(
            get: { state.sandboxEnabled },
            set: { actions.onSandboxToggle($0) }
        )) {
            Label(
                state.sandboxEnabled ? "Sandbox 有効" : "Sandbox 無効",
                systemImage: state.sandboxEnabled ? "lock.shield.fill" : "lock.open"
            )
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .tint(.blue)
        .disabled(!state.canChangeProcessSettings)
        .help(state.canChangeProcessSettings ? "ネットワーク制限 (localhost のみ許可)" : "サーバー停止中のみ変更可能")
    }

    private var proxyHintView: some View {
        Toggle(isOn: Binding(
            get: { state.proxyEnabled },
            set: { actions.onProxyToggle($0) }
        )) {
            Label(
                state.proxyEnabled ? "Proxy 有効" : "Proxy 無効",
                systemImage: state.proxyEnabled ? "checkmark.circle.fill" : "power"
            )
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .tint(.green)
        .disabled(!state.canChangeProcessSettings)
        .help(state.canChangeProcessSettings ? "MLXモデル起動時に自動起動" : "サーバー停止中のみ変更可能")
    }

    private var typeColor: Color {
        switch state.repo.repoType {
        case .llamaCpp: return .purple
        case .mcpServer: return .blue
        case .proxy: return .orange
        case .other: return .gray
        }
    }

    private static func serverStatusColor(_ status: ServerStatus) -> Color {
        switch status {
        case .running: return .green
        case .starting: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

    private static func serverStatusLabel(_ status: ServerStatus) -> String {
        switch status {
        case .running: return "実行中"
        case .starting: return "起動中"
        case .error: return "エラー"
        case .stopped: return "停止中"
        }
    }
}

// MARK: - MLX Backend Card

private struct MLXBackendCard: View {
    @ObservedObject var processManager: ProcessManager
    @ObservedObject var configService: ConfigService
    @ObservedObject var appSettingsService: AppSettingsService

    private var venvBinaryPath: String {
        PathResolver.expandTilde(appSettingsService.settings.mlxVenvPath)
    }

    private var isInstalled: Bool {
        FileManager.default.fileExists(atPath: venvBinaryPath)
    }

    private var typeColor: Color {
        .teal
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("mlx_lm.server")
                    .font(.headline)
                    .lineLimit(1)
                if isActiveEngine {
                    Text("使用中")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15))
                        .foregroundColor(.accentColor)
                        .cornerRadius(4)
                }
                Spacer()
            }

            Text("127.0.0.1:8080")
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)

            HStack(spacing: 6) {
                Text("mlx_lm")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(typeColor.opacity(0.15))
                    .foregroundColor(typeColor)
                    .cornerRadius(4)

                statusBadge
            }

            Spacer(minLength: 4)

            actionRow
        }
        .padding(12)
        .frame(minHeight: 130, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    isActiveEngine ? Color.accentColor : Color.secondary.opacity(0.25),
                    lineWidth: isActiveEngine ? 1.5 : 1
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var isActiveEngine: Bool {
        configService.selectedModel()?.isMLX == true
    }

    @ViewBuilder
    private var statusBadge: some View {
        if !isInstalled {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text("未インストール")
            }
            .font(.caption2)
            .foregroundColor(.secondary)
        } else if let model = configService.selectedModel(), model.isMLX {
            let status = processManager.status
            HStack(spacing: 4) {
                Circle()
                    .fill(serverStatusColor(status))
                    .frame(width: 8, height: 8)
                Text(serverStatusLabel(status))
            }
            .font(.caption2)
        } else {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                Text("インストール済み")
            }
            .font(.caption2)
            .foregroundColor(.secondary)
        }
    }

    private var actionRow: some View {
        HStack {
            if !isInstalled {
                Text("一般設定で venv パスを設定")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else if let model = configService.selectedModel(), model.isMLX {
                let status = processManager.status
                let isActive = status == .running || status == .starting || (status == .error && processManager.hasProcess)

                Button {
                    if isActive {
                        processManager.stop()
                    } else {
                        processManager.start(model: model)
                    }
                } label: {
                    Label(isActive ? "停止" : "起動", systemImage: isActive ? "stop.fill" : "play.fill")
                }
                .tint(isActive ? .red : .green)
            } else {
                Text("MLXモデルを選択")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
    }

    private func serverStatusColor(_ status: ServerStatus) -> Color {
        switch status {
        case .running: return .green
        case .starting: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

    private func serverStatusLabel(_ status: ServerStatus) -> String {
        switch status {
        case .running: return "実行中"
        case .starting: return "起動中"
        case .error: return "エラー"
        case .stopped: return "停止中"
        }
    }
}

// MARK: - Server Edit Sheet

private struct ServerEditSheet: View {
    let repoID: String
    @ObservedObject var repoService: RepoService
    @ObservedObject var mcpServerManager: MCPServerManager
    @ObservedObject var processManager: ProcessManager
    /// Since noisy log-related publishes are separated from the service itself, the
    /// sheet must subscribe explicitly (without it, the sheet won't redraw even as
    /// build/server logs grow).
    @ObservedObject var buildLogStorage: KeyedLogBuffer
    @ObservedObject var mcpLogStorage: KeyedLogBuffer
    @Binding var isPresented: Bool

    // Repo fields
    @State private var editName: String = ""
    @State private var editGitURL: String = ""
    @State private var editBranch: String = ""
    @State private var editLocalPath: String = ""
    @State private var editRepoType: RepoType = .other
    @State private var editBuildCommand: String = ""

    // Server fields
    @State private var hasServerConfig: Bool = false
    @State private var editStartCommand: String = ""
    @State private var editWorkingDirectory: String = ""
    @State private var editPort: String = ""
    @State private var editTransportType: TransportType = .stdio
    @State private var editHealthCheckURL: String = ""
    @State private var editAutoStart: Bool = false
    @State private var editEnvVars: [(key: String, value: String)] = []
    @State private var newEnvKey: String = ""
    @State private var newEnvValue: String = ""

    @State private var isCloning: Bool = false
    @State private var isPulling: Bool = false
    @State private var isBuilding: Bool = false
    @State private var showDeleteConfirm: Bool = false
    @State private var showXcodeSpaceFix: Bool = false
    /// `findSpaceFreeXcode()` scans `/Applications`, so calling it from body every
    /// time would run an FS scan on every build-log flush. Fetch it asynchronously
    /// once when the sheet appears and cache it.
    @State private var spaceFreeXcodeURL: URL?

    private var repo: RepoConfig? {
        repoService.reposConfig.repos[repoID]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(repo?.name ?? repoID)
                    .font(.title3.bold())
                Spacer()
                Button("閉じる") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            Form {
                repoInfoSection
                cloneSection

                if editRepoType == .llamaCpp {
                    buildSection
                }

                if hasServerConfig {
                    if editRepoType == .proxy {
                        mlxProxySettingsSection
                    } else {
                        serverStatusSection
                        serverConfigSection
                        envVarsSection
                    }
                }

                logSection
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Label("削除", systemImage: "trash")
                }

                Spacer()

                Button("リセット") { loadFields() }
                Button("保存") { saveAll() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 720, height: 720)
        .onAppear { loadFields() }
        .task {
            // Scanning `/Applications` takes tens to hundreds of ms, so fetch and
            // cache it asynchronously once when the sheet shows. `findSpaceFreeXcode()`
            // is nonisolated, so running it detached doesn't occupy the main thread.
            let service = repoService
            let url = await Task.detached(priority: .utility) {
                service.findSpaceFreeXcode()
            }.value
            spaceFreeXcodeURL = url
        }
        .alert("リポジトリを削除しますか？", isPresented: $showDeleteConfirm) {
            Button("キャンセル", role: .cancel) {}
            Button("設定のみ削除") {
                repoService.deleteRepo(id: repoID)
                isPresented = false
            }
            Button("ファイルも削除", role: .destructive) {
                repoService.deleteRepo(id: repoID, deleteFiles: true)
                isPresented = false
            }
        } message: {
            Text("「\(repo?.name ?? repoID)」を削除します。ファイルも一緒に削除しますか？")
        }
    }

    // MARK: - Sections

    private var repoInfoSection: some View {
        Section("リポジトリ情報") {
            LabeledContent("ID") {
                Text(repoID)
                    .textSelection(.enabled)
                    .foregroundColor(.secondary)
            }
            TextField("表示名", text: $editName)
            TextField("Git URL", text: $editGitURL)
            TextField("ブランチ", text: $editBranch)
            TextField("ローカルパス (省略可)", text: $editLocalPath)
            Picker("タイプ", selection: $editRepoType) {
                ForEach(RepoType.allCases, id: \.self) { type in
                    Text(type.rawValue).tag(type)
                }
            }
            Toggle("サーバー設定を持つ", isOn: $hasServerConfig)
        }
    }

    private var cloneSection: some View {
        Section("クローン") {
            if let repo = repo {
                LabeledContent("状態") {
                    cloneStatusBadge(repo.cloneStatus)
                }
                LabeledContent("ローカルパス") {
                    Text(repoService.repoLocalURL(for: repo).path)
                        .textSelection(.enabled)
                        .font(.system(.body, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                HStack(spacing: 12) {
                    if repo.cloneStatus == .cloned {
                        Button {
                            isPulling = true
                            Task {
                                await repoService.pullRepo(id: repoID)
                                isPulling = false
                            }
                        } label: {
                            if isPulling {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Pull", systemImage: "arrow.down")
                            }
                        }
                        .disabled(isPulling)
                    } else {
                        Button {
                            isCloning = true
                            Task {
                                await repoService.cloneRepo(id: repoID)
                                isCloning = false
                            }
                        } label: {
                            if isCloning {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Clone", systemImage: "arrow.down.circle")
                            }
                        }
                        .disabled(isCloning || repo.cloneStatus == .cloning)
                    }
                }
            }
        }
    }

    private var buildSection: some View {
        Section("ビルド") {
            TextField("ビルドコマンド", text: $editBuildCommand)
                .font(.system(.body, design: .monospaced))

            Button {
                guard let repo = repo else { return }
                isBuilding = true
                var updated = repo
                updated.buildCommand = editBuildCommand.isEmpty ? nil : editBuildCommand
                repoService.updateRepo(updated)
                Task {
                    await repoService.buildRepo(id: repoID)
                    isBuilding = false
                }
            } label: {
                if isBuilding {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("ビルド中…")
                    }
                } else {
                    Label("ビルド", systemImage: "hammer")
                }
            }
            .disabled(isBuilding || repo?.cloneStatus != .cloned)
        }
    }

    private var serverStatusSection: some View {
        Section("サーバー状態") {
            HStack {
                serverStatusBadge
                Spacer()
                serverStartStopButton
            }
        }
    }

    private var mlxProxySettingsSection: some View {
        Section(
            header: Text("MLX Proxy 設定"),
            footer: Text("Proxy 有効化はダッシュボードのカードから切り替えできます。MLXモデル起動時に自動で立ち上がります。")
        ) {
            Picker("Tool Mode", selection: Binding(
                get: { processManager.toolMode },
                set: { processManager.setToolMode($0) }
            )) {
                Text("full").tag("full")
                Text("slim").tag("slim")
                Text("none").tag("none")
            }
            .disabled(processManager.status != .stopped)

            Toggle("Verbose Log", isOn: Binding(
                get: { processManager.verboseProxy },
                set: { processManager.setVerboseProxy($0) }
            ))
            .disabled(processManager.status != .stopped)
        }
    }

    private var serverConfigSection: some View {
        Section("サーバー設定") {
            TextField("起動コマンド", text: $editStartCommand)
                .font(.system(.body, design: .monospaced))
            TextField("作業ディレクトリ (省略可)", text: $editWorkingDirectory)
            LabeledContent("ポート") {
                TextField("", text: $editPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
            }
            Picker("トランスポート", selection: $editTransportType) {
                ForEach(TransportType.allCases, id: \.self) { type in
                    Text(type.displayName).tag(type)
                }
            }
            TextField("ヘルスチェックURL (省略可)", text: $editHealthCheckURL)
            Toggle("自動起動", isOn: $editAutoStart)
        }
    }

    private var envVarsSection: some View {
        Section("環境変数") {
            ForEach(Array(editEnvVars.enumerated()), id: \.offset) { index, envVar in
                HStack {
                    Text(envVar.key)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 160, alignment: .leading)
                    TextField("", text: Binding(
                        get: { editEnvVars[index].value },
                        set: { editEnvVars[index].value = $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    Button {
                        editEnvVars.remove(at: index)
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .foregroundColor(.red)
                    }
                    .buttonStyle(.borderless)
                }
            }

            HStack {
                TextField("キー", text: $newEnvKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 160)
                TextField("値", text: $newEnvValue)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                Button {
                    guard !newEnvKey.isEmpty else { return }
                    editEnvVars.append((key: newEnvKey, value: newEnvValue))
                    newEnvKey = ""
                    newEnvValue = ""
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .foregroundColor(.green)
                }
                .buttonStyle(.borderless)
                .disabled(newEnvKey.isEmpty)
            }
        }
    }

    @ViewBuilder
    private var logSection: some View {
        let buildLog = buildLogStorage.logs(for: repoID)
        let serverLogs = mcpLogStorage.logs(for: repoID)
        let serverStatus = mcpServerManager.status(for: repoID)
        // The old code called `buildLogContainsXcodeSpaceError` /
        // `buildLogContainsMissingTool` / `missingToolInstallCommand` separately in
        // body, so `joined` ran up to 3 times per body. Compute once and hold the
        // result in an enum.
        let diagnosis = buildLogDiagnosis(log: buildLog, xcodeURL: spaceFreeXcodeURL)

        if !buildLog.isEmpty {
            Section("ビルドログ") {
                logScrollView(lines: buildLog, anchor: "buildLogBottom")
            }

            switch diagnosis {
            case let .xcodeSpaceError(xcodeURL):
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Xcode のパスにスペースが含まれているため、ビルドに失敗しました", systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text("スペースを含まない Xcode（\(xcodeURL.lastPathComponent)）を使ってリビルドできます。xcode-select の設定は変更しません。")
                            .font(.callout)
                        Button {
                            showXcodeSpaceFix = true
                        } label: {
                            Label("DEVELOPER_DIR を指定してリビルド", systemImage: "hammer")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .alert("リビルドしますか？", isPresented: $showXcodeSpaceFix) {
                    Button("キャンセル", role: .cancel) {}
                    Button("リビルド") {
                        isBuilding = true
                        let devDir = xcodeURL.appendingPathComponent("Contents/Developer").path
                        Task {
                            await repoService.buildRepo(id: repoID, environment: ["DEVELOPER_DIR": devDir])
                            isBuilding = false
                        }
                    }
                } message: {
                    let devDir = xcodeURL.appendingPathComponent("Contents/Developer").path
                    Text("DEVELOPER_DIR=\(devDir) を設定してビルドコマンドを再実行します。")
                }
            case let .missingTool(installCommand):
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("ビルドに必要なツールが見つかりません", systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text("ターミナルで以下のコマンドを実行してください：")
                            .font(.callout)
                        Text(installCommand)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.black.opacity(0.05))
                            .cornerRadius(4)
                        Button("コマンドをコピー") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(installCommand, forType: .string)
                        }
                    }
                }
            case .none:
                EmptyView()
            }
        }

        if !serverLogs.isEmpty {
            Section("サーバーログ") {
                logScrollView(lines: serverLogs, anchor: "serverLogBottom")
            }
        }

        if serverStatus == .error, let error = mcpServerManager.lastError {
            Section {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.red)
            }

            if error.contains("uv が見つかりません") {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("uv がインストールされていません", systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text("以下のコマンドでインストールしてください：")
                            .font(.callout)
                        Text("curl -LsSf https://astral.sh/uv/install.sh | sh")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.black.opacity(0.05))
                            .cornerRadius(4)
                        Button("コマンドをコピー") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("curl -LsSf https://astral.sh/uv/install.sh | sh", forType: .string)
                        }
                    }
                }
            }
        }
    }

    private func logScrollView(lines: [String], anchor: String) -> some View {
        // `IncrementalLogTextView` is designed to incrementally append to
        // NSTextStorage, so even at hundreds of lines the cost per added line stays
        // O(delta).
        ScrollViewReader { proxy in
            ScrollView {
                IncrementalLogTextView(lines: lines)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                Color.clear.frame(height: 0).id(anchor)
            }
            .onChange(of: lines.count) {
                // Animating the post-throttle ~6Hz scrollTo with `withAnimation`
                // piles up animation managers, so unify on immediate scroll.
                proxy.scrollTo(anchor, anchor: .bottom)
            }
        }
        .frame(maxHeight: 180)
        .background(Color.black.opacity(0.05))
        .cornerRadius(4)
    }

    // MARK: - Server status helpers

    private var serverStatusBadge: some View {
        let status = mcpServerManager.status(for: repoID)
        return HStack(spacing: 6) {
            Circle()
                .fill(serverStatusColor(status))
                .frame(width: 10, height: 10)
            Text(serverStatusLabel(status))
        }
    }

    private var serverStartStopButton: some View {
        let status = mcpServerManager.status(for: repoID)
        let isActive = status == .running || status == .starting || mcpServerManager.isRunning(repoID)

        return Button {
            if isActive {
                mcpServerManager.stopServer(repoID: repoID)
            } else {
                mcpServerManager.startServer(repoID: repoID)
            }
        } label: {
            Label(isActive ? "停止" : "起動", systemImage: isActive ? "stop.fill" : "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .tint(isActive ? .red : .green)
    }

    private func cloneStatusBadge(_ status: CloneStatus) -> some View {
        HStack(spacing: 4) {
            switch status {
            case .cloned:
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                Text("クローン済み")
            case .cloning:
                ProgressView().controlSize(.small)
                Text("クローン中…")
            case .notCloned:
                Image(systemName: "circle").foregroundColor(.secondary)
                Text("未クローン")
            case .error:
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
                Text("エラー")
            }
        }
    }

    private func serverStatusColor(_ status: ServerStatus) -> Color {
        switch status {
        case .running: return .green
        case .starting: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

    private func serverStatusLabel(_ status: ServerStatus) -> String {
        switch status {
        case .running: return "実行中"
        case .starting: return "起動中"
        case .error: return "エラー"
        case .stopped: return "停止中"
        }
    }

    // MARK: - Build log analysis

    private enum BuildLogDiagnosis {
        case none
        case xcodeSpaceError(xcodeURL: URL)
        case missingTool(installCommand: String)
    }

    private static let toolPatterns: [(pattern: String, install: String)] = [
        ("cmake: command not found", "brew install cmake"),
        ("cmake: No such file or directory", "brew install cmake"),
        ("command not found: cmake", "brew install cmake"),
        ("make: command not found", "xcode-select --install"),
        ("command not found: make", "xcode-select --install"),
        ("xcrun: error: invalid active developer path", "xcode-select --install"),
        ("not agreed to the Xcode license", "sudo xcodebuild -license accept")
    ]

    /// `joined` the build log once, then diagnose. The result collapses into a
    /// single enum, keeping the body-side switch concise. Pass the pre-async-cached
    /// `xcodeURL` (`spaceFreeXcodeURL`).
    private func buildLogDiagnosis(log: [String], xcodeURL: URL?) -> BuildLogDiagnosis {
        guard !log.isEmpty else { return .none }
        let joined = log.joined(separator: "\n")

        let isXcodeSpaceError = joined.contains("make: /Applications/Xcode")
            && joined.contains("No such file or directory")
        if isXcodeSpaceError, let url = xcodeURL {
            return .xcodeSpaceError(xcodeURL: url)
        }

        var commands: [String] = []
        for (pattern, install) in Self.toolPatterns {
            if joined.localizedCaseInsensitiveContains(pattern), !commands.contains(install) {
                commands.append(install)
            }
        }
        guard !commands.isEmpty else { return .none }

        if let url = xcodeURL {
            let devDir = url.appendingPathComponent("Contents/Developer").path
            commands = commands.map { cmd in
                if cmd.contains("xcodebuild -license") {
                    return "sudo DEVELOPER_DIR=\(devDir) xcodebuild -license accept"
                }
                return cmd
            }
        }

        return .missingTool(installCommand: commands.joined(separator: "\n"))
    }

    // MARK: - Load / Save

    private func loadFields() {
        guard let repo = repo else { return }
        editName = repo.name
        editGitURL = repo.gitURL
        editBranch = repo.branch ?? ""
        editLocalPath = repo.localPath ?? ""
        editRepoType = repo.repoType
        editBuildCommand = repo.buildCommand ?? ""

        if let server = repo.serverConfig {
            hasServerConfig = true
            editStartCommand = server.startCommand
            editWorkingDirectory = server.workingDirectory ?? ""
            editPort = server.port.map { String($0) } ?? ""
            editTransportType = server.transportType
            editHealthCheckURL = server.healthCheckURL ?? ""
            editAutoStart = server.autoStart
            editEnvVars = server.environmentVariables
                .sorted(by: { $0.key < $1.key })
                .map { (key: $0.key, value: $0.value) }
        } else {
            hasServerConfig = false
            editStartCommand = ""
            editWorkingDirectory = ""
            editPort = ""
            editTransportType = .stdio
            editHealthCheckURL = ""
            editAutoStart = false
            editEnvVars = []
        }
    }

    private func saveAll() {
        guard var updated = repo else { return }
        updated.name = editName
        updated.gitURL = editGitURL
        updated.branch = editBranch.isEmpty ? nil : editBranch
        updated.localPath = editLocalPath.isEmpty ? nil : editLocalPath
        updated.repoType = editRepoType
        updated.buildCommand = editBuildCommand.isEmpty ? nil : editBuildCommand

        if hasServerConfig {
            var envDict: [String: String] = [:]
            for env in editEnvVars {
                envDict[env.key] = env.value
            }
            updated.serverConfig = MCPServerConfig(
                startCommand: editStartCommand,
                workingDirectory: editWorkingDirectory.isEmpty ? nil : editWorkingDirectory,
                environmentVariables: envDict,
                port: Int(editPort),
                transportType: editTransportType,
                healthCheckURL: editHealthCheckURL.isEmpty ? nil : editHealthCheckURL,
                autoStart: editAutoStart
            )
        } else {
            updated.serverConfig = nil
        }

        repoService.updateRepo(updated)
    }
}

// MARK: - Add Server Sheet

private struct AddServerSheet: View {
    @ObservedObject var repoService: RepoService
    @Binding var isPresented: Bool

    @State private var id: String = ""
    @State private var name: String = ""
    @State private var gitURL: String = ""
    @State private var branch: String = ""
    @State private var repoType: RepoType = .mcpServer
    @State private var withServerConfig: Bool = true

    var body: some View {
        VStack(spacing: 16) {
            Text("サーバーを追加")
                .font(.headline)

            Form {
                TextField("ID (一意な識別子)", text: $id)
                TextField("表示名", text: $name)
                TextField("Git URL", text: $gitURL)
                TextField("ブランチ (省略可)", text: $branch)
                Picker("タイプ", selection: $repoType) {
                    ForEach([RepoType.mcpServer, .proxy, .llamaCpp], id: \.self) { type in
                        Text(type.rawValue).tag(type)
                    }
                }
                Toggle("サーバー設定を持つ", isOn: $withServerConfig)
            }

            HStack {
                Button("キャンセル") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("追加") {
                    let serverConfig: MCPServerConfig? = withServerConfig ? .empty : nil
                    let repo = RepoConfig(
                        id: id,
                        name: name,
                        gitURL: gitURL,
                        branch: branch.isEmpty ? nil : branch,
                        repoType: repoType,
                        isDefault: false,
                        cloneStatus: .notCloned,
                        serverConfig: serverConfig
                    )
                    repoService.addRepo(repo)
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(id.isEmpty || name.isEmpty || gitURL.isEmpty)
            }
        }
        .padding()
        .frame(width: 480)
    }
}

// MARK: - External MCP Card

private struct ExternalMCPCard: View {
    let server: ExternalMCPServer
    let isConnected: Bool
    let toolCount: Int
    let connectionError: String?
    let onToggle: (Bool) -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    /// Called after an auth change so the registry can re-resolve on the next turn.
    let onAuthChanged: () -> Void

    @ObservedObject var oauthService: MCPOAuthService = .shared
    @State private var showDeleteConfirm: Bool = false

    private var isOAuth: Bool {
        server.transportKind == .http && server.authMode == .oauth
    }

    private var statusColor: Color {
        if !server.enabled { return .secondary }
        if isConnected { return .green }
        return connectionError != nil ? .red : .secondary
    }

    private var statusLabel: String {
        if !server.enabled { return "無効" }
        if isConnected { return "接続中 · \(toolCount) tools" }
        return connectionError != nil ? "接続エラー" : "未接続"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(server.name)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { server.enabled },
                    set: { onToggle($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            }

            Text(server.transportKind.displayName)
                .font(.caption)
                .foregroundColor(.secondary)

            Text(server.endpointSummary)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)

            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(statusLabel)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if let connectionError, server.enabled, !isConnected {
                Text(connectionError)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(2)
            }

            if isOAuth {
                oauthRow
            }

            HStack {
                Button {
                    onEdit()
                } label: {
                    Label("編集", systemImage: "pencil")
                }
                .buttonStyle(.borderless)
                Spacer()
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Image(systemName: "trash")
                        .foregroundColor(.red)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(12)
        .background(Color(NSColor.controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
        )
        .alert("外部 MCP を削除しますか？", isPresented: $showDeleteConfirm) {
            Button("キャンセル", role: .cancel) {}
            Button("削除", role: .destructive) { onDelete() }
        } message: {
            Text("「\(server.name)」を削除します。")
        }
    }

    @ViewBuilder
    private var oauthRow: some View {
        let state = oauthService.authState(server.id)
        HStack(spacing: 6) {
            Image(systemName: oauthIcon(state))
                .foregroundColor(oauthColor(state))
                .font(.caption)
            Text(oauthLabel(state))
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            switch state {
            case .authenticating:
                ProgressView().controlSize(.small)
            case .authenticated:
                Button("サインアウト") {
                    oauthService.signOut(server.id)
                    onAuthChanged()
                }
                .buttonStyle(.borderless)
                .font(.caption)
            default:
                Button("認証") {
                    Task {
                        await oauthService.authorize(server)
                        onAuthChanged()
                    }
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
        }
    }

    private func oauthLabel(_ state: MCPAuthState) -> String {
        switch state {
        case .unauthenticated: return "未認証"
        case .authenticating: return "認証中…"
        case .authenticated: return "認証済み"
        case .needsReauth: return "要再認証"
        case let .failed(msg): return "認証失敗: \(msg)"
        }
    }

    private func oauthIcon(_ state: MCPAuthState) -> String {
        switch state {
        case .authenticated: return "lock.open.fill"
        case .needsReauth, .failed: return "lock.trianglebadge.exclamationmark.fill"
        default: return "lock.fill"
        }
    }

    private func oauthColor(_ state: MCPAuthState) -> Color {
        switch state {
        case .authenticated: return .green
        case .needsReauth, .failed: return .orange
        default: return .secondary
        }
    }
}

// MARK: - External MCP Edit Sheet

private struct ExternalMCPEditSheet: View {
    @ObservedObject var service: ExternalMCPService
    @ObservedObject var registry: MCPRegistry
    /// nil = add mode.
    let existing: ExternalMCPServer?
    @Binding var isPresented: Bool

    @State private var id: String = ""
    @State private var name: String = ""
    @State private var enabled: Bool = true
    @State private var transportKind: ExternalMCPTransportKind = .stdio

    // HTTP
    @State private var url: String = ""
    @State private var headers: [(key: String, value: String)] = []
    @State private var newHeaderKey: String = ""
    @State private var newHeaderValue: String = ""
    @State private var authMode: ExternalMCPAuthMode = .none
    @State private var oauthClientID: String = ""
    @State private var oauthScopesText: String = ""

    // stdio
    @State private var command: String = ""
    @State private var argsText: String = ""
    @State private var cwd: String = ""
    @State private var envVars: [(key: String, value: String)] = []
    @State private var newEnvKey: String = ""
    @State private var newEnvValue: String = ""

    private var isAddMode: Bool {
        existing == nil
    }

    private var canSave: Bool {
        guard !id.isEmpty, !name.isEmpty, id != MCPRegistry.localHTTPID else { return false }
        if isAddMode, service.config.servers.contains(where: { $0.id == id }) { return false }
        switch transportKind {
        case .http: return !url.isEmpty
        case .stdio: return !command.isEmpty
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(isAddMode ? "外部 MCP を追加" : (existing?.name ?? "外部 MCP を編集"))
                    .font(.title3.bold())
                Spacer()
                Button("閉じる") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            Form {
                Section("基本") {
                    TextField("ID (一意な識別子)", text: $id)
                        .disabled(!isAddMode)
                    TextField("表示名", text: $name)
                    Toggle("有効", isOn: $enabled)
                    Picker("トランスポート", selection: $transportKind) {
                        ForEach(ExternalMCPTransportKind.allCases, id: \.self) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                }

                if transportKind == .http {
                    Section("HTTP") {
                        TextField("URL (例: https://example.com/mcp)", text: $url)
                            .font(.system(.body, design: .monospaced))
                        Picker("認証", selection: $authMode) {
                            ForEach(ExternalMCPAuthMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                    }

                    if authMode == .oauth {
                        Section("OAuth") {
                            TextField("client_id (空なら自動登録 DCR)", text: $oauthClientID)
                                .font(.system(.body, design: .monospaced))
                            TextField("scopes (スペース区切り・任意)", text: $oauthScopesText)
                                .font(.system(.body, design: .monospaced))
                            Text("保存後、カードの「認証」ボタンからブラウザでログインしてください。トークンは Keychain に保存されます。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    } else if authMode == .staticHeaders {
                        keyValueSection(
                            title: "ヘッダー",
                            items: $headers,
                            newKey: $newHeaderKey,
                            newValue: $newHeaderValue,
                            keyPlaceholder: "Authorization"
                        )
                    }
                } else {
                    Section("stdio") {
                        TextField("コマンド (例: npx)", text: $command)
                            .font(.system(.body, design: .monospaced))
                        TextField("引数 (スペース区切り)", text: $argsText)
                            .font(.system(.body, design: .monospaced))
                        TextField("作業ディレクトリ (省略可)", text: $cwd)
                            .font(.system(.body, design: .monospaced))
                    }
                    keyValueSection(
                        title: "環境変数",
                        items: $envVars,
                        newKey: $newEnvKey,
                        newValue: $newEnvValue,
                        keyPlaceholder: "KEY"
                    )
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 600, height: 560)
        .onAppear { loadFields() }
    }

    private func keyValueSection(
        title: String,
        items: Binding<[(key: String, value: String)]>,
        newKey: Binding<String>,
        newValue: Binding<String>,
        keyPlaceholder: String
    ) -> some View {
        Section(title) {
            ForEach(Array(items.wrappedValue.enumerated()), id: \.offset) { index, item in
                HStack {
                    Text(item.key)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 160, alignment: .leading)
                    TextField("", text: Binding(
                        get: { items.wrappedValue[index].value },
                        set: { items.wrappedValue[index].value = $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    Button {
                        items.wrappedValue.remove(at: index)
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .foregroundColor(.red)
                    }
                    .buttonStyle(.borderless)
                }
            }
            HStack {
                TextField(keyPlaceholder, text: newKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 160)
                TextField("値", text: newValue)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                Button {
                    guard !newKey.wrappedValue.isEmpty else { return }
                    items.wrappedValue.append((key: newKey.wrappedValue, value: newValue.wrappedValue))
                    newKey.wrappedValue = ""
                    newValue.wrappedValue = ""
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .foregroundColor(.green)
                }
                .buttonStyle(.borderless)
                .disabled(newKey.wrappedValue.isEmpty)
            }
        }
    }

    private func loadFields() {
        guard let server = existing else { return }
        id = server.id
        name = server.name
        enabled = server.enabled
        transportKind = server.transportKind
        url = server.url
        headers = server.headers.map { (key: $0.key, value: $0.value) }.sorted { $0.key < $1.key }
        command = server.command
        argsText = ExternalMCPServer.formatArgsLine(server.args)
        cwd = server.cwd ?? ""
        envVars = server.env.map { (key: $0.key, value: $0.value) }.sorted { $0.key < $1.key }
        authMode = server.authMode
        oauthClientID = server.oauthClientID ?? ""
        oauthScopesText = server.oauthScopes.joined(separator: " ")
    }

    private func save() {
        let parsedArgs = ExternalMCPServer.parseArgsLine(argsText)
        var headerDict: [String: String] = [:]
        for h in headers where !h.key.isEmpty {
            headerDict[h.key] = h.value
        }
        var envDict: [String: String] = [:]
        for e in envVars where !e.key.isEmpty {
            envDict[e.key] = e.value
        }

        let parsedScopes = oauthScopesText
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)

        let server = ExternalMCPServer(
            id: id,
            name: name,
            enabled: enabled,
            transportKind: transportKind,
            url: url,
            headers: headerDict,
            authMode: authMode,
            oauthClientID: oauthClientID.isEmpty ? nil : oauthClientID,
            oauthScopes: parsedScopes,
            command: command,
            args: parsedArgs,
            env: envDict,
            cwd: cwd.isEmpty ? nil : cwd
        )

        if isAddMode {
            service.add(server)
        } else {
            service.update(server)
        }
        registry.markDirty()
        isPresented = false
    }
}

// MARK: - Embedding Server Card

private struct EmbeddingServerCard: View {
    @ObservedObject var service: EmbeddingServerService
    @ObservedObject var appSettingsService: AppSettingsService
    @ObservedObject var indexService: SemanticIndexService = .shared
    @ObservedObject var globalContextService: GlobalContextIndexService = .shared

    @State private var showOptInSheet: Bool = false
    @State private var showIndexSheet: Bool = false
    @State private var showGlobalContextSheet: Bool = false

    private var typeColor: Color {
        .indigo
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("意味検索")
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
            }

            Text("EmbeddingGemma · 127.0.0.1:\(String(EmbeddingServerService.port))")
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)

            HStack(spacing: 6) {
                Text("embed")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(typeColor.opacity(0.15))
                    .foregroundColor(typeColor)
                    .cornerRadius(4)

                statusBadge
            }

            if case let .downloading(progress) = service.status {
                ProgressView(value: progress)
                    .controlSize(.small)
                Text("\(Int(progress * 100))% ダウンロード中")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Spacer(minLength: 4)

            actionRow
        }
        .padding(12)
        .frame(minHeight: 130, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .sheet(isPresented: $showOptInSheet) {
            EmbeddingOptInSheet(
                service: service,
                appSettingsService: appSettingsService,
                isPresented: $showOptInSheet
            )
        }
        .sheet(isPresented: $showIndexSheet) {
            EmbeddingIndexSheet(
                indexService: indexService,
                isPresented: $showIndexSheet
            )
        }
        .sheet(isPresented: $showGlobalContextSheet) {
            GlobalContextIndexSheet(
                service: globalContextService,
                isPresented: $showGlobalContextSheet
            )
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 4) {
            Circle().fill(statusColor).frame(width: 8, height: 8)
            Text(statusLabel)
        }
        .font(.caption2)
    }

    private var statusLabel: String {
        switch service.status {
        case .disabled: "未有効化"
        case .modelMissing: "モデル未取得"
        case .downloading: "DL 中"
        case .downloadFailed: "DL 失敗"
        case .stopped: "停止中"
        case .starting: "起動中"
        case .running: "実行中"
        case .error: "エラー"
        }
    }

    private var statusColor: Color {
        switch service.status {
        case .disabled, .stopped: .secondary
        case .modelMissing: .orange
        case .downloading: .blue
        case .downloadFailed, .error: .red
        case .starting: .yellow
        case .running: .green
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        switch service.status {
        case .disabled:
            HStack {
                Button("有効化…") {
                    showOptInSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }
        case .modelMissing:
            HStack {
                Button("ダウンロード") {
                    Task { await service.downloadModel() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Spacer()
            }
        case .downloading:
            HStack {
                Button("キャンセル") {
                    service.cancelDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }
        case let .downloadFailed(message):
            VStack(alignment: .leading, spacing: 4) {
                Text(message)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(2)
                Button("リトライ") {
                    Task { await service.downloadModel() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        case .stopped:
            HStack {
                Button("起動") {
                    service.startServer()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Menu {
                    Button("無効化") { service.decline() }
                    Divider()
                    Button("モデルファイルを削除") { service.deleteModel() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Spacer()
            }
        case .starting:
            HStack {
                ProgressView().controlSize(.mini)
                Spacer()
            }
        case .running:
            HStack(spacing: 6) {
                Button("停止") {
                    service.stopServer()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("インデックス") {
                    showIndexSheet = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button("CLAUDE.md") {
                    showGlobalContextSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                if indexService.totalChunks > 0 {
                    Text("\(indexService.totalChunks) chunks")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
        case let .error(message):
            VStack(alignment: .leading, spacing: 4) {
                Text(message)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(2)
                Button("再起動") {
                    service.startServer()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }
}

// MARK: - Auxiliary LLM Server Card

private struct AuxiliaryServerCard: View {
    @ObservedObject var service: AuxiliaryLLMService
    @ObservedObject var appSettingsService: AppSettingsService

    @State private var showOptInSheet: Bool = false

    private var typeColor: Color {
        .teal
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("タイトル生成")
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
            }

            Text(subtitle)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)

            HStack(spacing: 6) {
                Text("aux")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(typeColor.opacity(0.15))
                    .foregroundColor(typeColor)
                    .cornerRadius(4)

                statusBadge
            }

            if case let .downloading(progress) = service.status {
                ProgressView(value: progress)
                    .controlSize(.small)
                Text("\(Int(progress * 100))% ダウンロード中")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Spacer(minLength: 4)

            actionRow
        }
        .padding(12)
        .frame(minHeight: 130, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .sheet(isPresented: $showOptInSheet) {
            AuxiliaryOptInSheet(
                service: service,
                appSettingsService: appSettingsService,
                isPresented: $showOptInSheet
            )
        }
    }

    private var subtitle: String {
        let alias = appSettingsService.settings.auxiliaryModelVariant.serverAlias
        if case let .running(port) = service.status {
            return "\(alias) · 127.0.0.1:\(port)"
        }
        // When not running, explicitly state "not started" so it isn't mistaken for
        // "the host:port currently listening". The actual port is chosen dynamically
        // from 8082-8090 at startup.
        return "\(alias) · 未起動 (起動時に 8082-8090 から自動選択)"
    }

    private var statusBadge: some View {
        HStack(spacing: 4) {
            Circle().fill(statusColor).frame(width: 8, height: 8)
            Text(statusLabel)
        }
        .font(.caption2)
    }

    private var statusLabel: String {
        switch service.status {
        case .disabled: "未有効化"
        case .modelMissing: "モデル未取得"
        case .downloading: "DL 中"
        case .downloadFailed: "DL 失敗"
        case .stopped: "停止中"
        case .starting: "起動中"
        case .running: "実行中"
        case .error: "エラー"
        case .backoffCoolingDown: "再試行待ち"
        }
    }

    private var statusColor: Color {
        switch service.status {
        case .disabled, .stopped: .secondary
        case .modelMissing: .orange
        case .downloading: .blue
        case .downloadFailed, .error: .red
        case .starting: .yellow
        case .running: .green
        case .backoffCoolingDown: .orange
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        switch service.status {
        case .disabled:
            HStack {
                Button("有効化…") {
                    showOptInSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }
        case .modelMissing:
            HStack {
                Button("ダウンロード") {
                    Task { await service.downloadModel() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Spacer()
            }
        case .downloading:
            HStack {
                Button("キャンセル") {
                    service.cancelDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }
        case let .downloadFailed(message):
            VStack(alignment: .leading, spacing: 4) {
                Text(message)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(2)
                Button("リトライ") {
                    Task { await service.downloadModel() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        case .stopped:
            HStack {
                Button("起動") {
                    service.startServer()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Menu {
                    Button("無効化") { service.decline() }
                    Divider()
                    Button("モデルファイルを削除") { service.deleteModel() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Spacer()
            }
        case .starting:
            HStack {
                ProgressView().controlSize(.mini)
                Spacer()
            }
        case .running:
            HStack(spacing: 6) {
                Button("停止") {
                    service.stopServer()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Menu {
                    Button("無効化") { service.decline() }
                    Divider()
                    Button("モデルファイルを削除") { service.deleteModel() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Spacer()
            }
        case let .error(message):
            VStack(alignment: .leading, spacing: 4) {
                Text(message)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(2)
                Button("再起動") {
                    service.startServer()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        case let .backoffCoolingDown(until):
            VStack(alignment: .leading, spacing: 4) {
                // Track the remaining-time display to real time at 1-minute
                // granularity. `TimelineView` evaluates only its body as the clock
                // advances; the parent view tree and other cells aren't re-evaluated,
                // so it doesn't drag the sidebar into a redraw (codex review 3rd pass:
                // fix for remaining time going stale while left open).
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(
                        "連続起動失敗のため自動起動を停止中 (\(Self.backoffCountdown(until: until, now: context.date)))"
                    )
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .lineLimit(2)
                }
                if let reason = appSettingsService.settings.auxiliaryLastStartFailureReason,
                   !reason.isEmpty {
                    Text(reason)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
                Button("今すぐ再試行") {
                    service.resetBackoff()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    /// Return the backoff's remaining time in relative form (e.g. "あと約47分").
    /// Because an absolute time doesn't intuitively convey "how many minutes left".
    /// Also handles day-crossing and over-one-hour cases.
    ///
    /// `now` is injected to compute the delta from `TimelineView`'s `context.date`,
    /// and made static to decouple it from the view life-time.
    private static func backoffCountdown(until: Date, now: Date) -> String {
        let remaining = max(0, until.timeIntervalSince(now))
        if remaining < 60 { return "あと約 1 分以内に再試行可" }
        let totalMinutes = Int(remaining / 60)
        if totalMinutes < 60 { return "あと約 \(totalMinutes) 分" }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if minutes == 0 { return "あと約 \(hours) 時間" }
        return "あと約 \(hours) 時間 \(minutes) 分"
    }
}

// MARK: - Auxiliary LLM Opt-in Sheet

private struct AuxiliaryOptInSheet: View {
    @ObservedObject var service: AuxiliaryLLMService
    @ObservedObject var appSettingsService: AppSettingsService
    @Binding var isPresented: Bool

    @State private var selectedVariant: AuxiliaryModelVariant = .udQ4KXL

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("タイトル生成を有効化")
                .font(.title3.bold())

            Text("チャットセッションのサイドバー用タイトルをローカル LLM で自動生成します。メインチャットの KV cache に影響しないよう、専用プロセスで動作します。")
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("補助 LLM モデル")
                    .font(.subheadline.bold())
                Picker("variant", selection: $selectedVariant) {
                    ForEach(AuxiliaryModelVariant.allCases, id: \.self) { variant in
                        Text(variant.label).tag(variant)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                Text("初回はモデルファイル(数百 MB～)をダウンロードします。CPU 専用起動でメインチャットの GPU を奪いません。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            HStack {
                Button("使わない") {
                    service.decline()
                    isPresented = false
                }
                Spacer()
                Button("あとで") { isPresented = false }
                Button("有効化してダウンロード") {
                    appSettingsService.settings.auxiliaryModelVariant = selectedVariant
                    appSettingsService.save()
                    Task {
                        await service.enable()
                    }
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460, height: 340)
        .onAppear {
            selectedVariant = appSettingsService.settings.auxiliaryModelVariant
        }
    }
}

// MARK: - Embedding Opt-in Sheet

private struct EmbeddingOptInSheet: View {
    @ObservedObject var service: EmbeddingServerService
    @ObservedObject var appSettingsService: AppSettingsService
    @Binding var isPresented: Bool

    @State private var selectedVariant: EmbeddingModelVariant = .q4kM

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("意味検索を有効化")
                .font(.title3.bold())

            Text("「認証フロー」「キャッシュの実装」のような概念ベースでコードを探せるようになり、ローカル LLM の応答が速く・正確になります。")
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("埋め込みモデル")
                    .font(.subheadline.bold())
                Picker("variant", selection: $selectedVariant) {
                    ForEach(EmbeddingModelVariant.allCases, id: \.self) { variant in
                        Text(variant.label).tag(variant)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                Text("初回はモデルファイル(数百 MB)をダウンロードします。RAM 使用量は +200MB 程度です。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            HStack {
                Button("使わない") {
                    service.decline()
                    isPresented = false
                }
                Spacer()
                Button("あとで") { isPresented = false }
                Button("有効化してダウンロード") {
                    appSettingsService.settings.embeddingModelVariant = selectedVariant
                    appSettingsService.save()
                    Task {
                        await service.enable()
                    }
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460, height: 320)
        .onAppear {
            selectedVariant = appSettingsService.settings.embeddingModelVariant
        }
    }
}

// MARK: - Embedding Index Management Sheet

private struct EmbeddingIndexSheet: View {
    @ObservedObject var indexService: SemanticIndexService
    @ObservedObject var targetService: ExplorationTargetService = .shared
    @ObservedObject var janitor: IndexJanitorService = .shared
    @ObservedObject var gitBranches: GitBranchService = .shared
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("意味検索インデックス")
                        .font(.title3.bold())
                    Text("\(indexService.totalChunks) chunks · \(indexService.indexedTargetIDs.count) 対象")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("閉じる") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if indexService.isIndexing {
                IndexingDetailRow(
                    targetName: indexService.indexingTargetName,
                    progress: indexService.progress
                )
            }

            // Progress display for incremental reindex. It never coexists with full
            // indexing, so exclusive handling is fine.
            if let target = janitor.currentReindexingTarget {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("差分再インデックス中: \(target)")
                            .font(.caption.bold())
                        Spacer()
                        if janitor.currentReindexingTotal > 0 {
                            Text("\(janitor.currentReindexingDone)/\(janitor.currentReindexingTotal) ファイル")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    if let file = janitor.currentReindexingFile {
                        Text(file)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if janitor.currentReindexingTotal > 0 {
                        ProgressView(
                            value: Double(janitor.currentReindexingDone),
                            total: Double(janitor.currentReindexingTotal)
                        )
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            } else if let last = janitor.lastReindexAt {
                // History of the last incremental reindex. For "proof it's working" +
                // "checking it isn't broken".
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.caption2)
                        Text("最終差分: \(relativeTimeString(from: last)) · \(janitor.lastReindexFileCount) ファイル")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    if !janitor.lastReindexedFiles.isEmpty {
                        Text(janitor.lastReindexedFiles.joined(separator: ", "))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            Divider()

            if targetService.targets.isEmpty {
                VStack {
                    Spacer()
                    Text("探索対象が登録されていません")
                        .foregroundColor(.secondary)
                    Text("チャットタブの対象セレクタから追加してください")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        // Do top-level extraction and "parent→child" grouping in one
                        // pass, eliminating the O(M^2) of running `targets.filter` per
                        // parent.
                        let tree = targetTree()
                        ForEach(tree.topLevel) { parent in
                            targetRow(parent, isChild: false)
                            Divider()
                            // Expand worktrees directly under the parent as children.
                            let children = tree.childrenByParent[parent.id] ?? []
                            ForEach(children) { child in
                                targetRow(child, isChild: true)
                                Divider()
                            }
                        }
                    }
                }
            }

            if let error = indexService.lastError {
                Divider()
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(8)
            }
        }
        .frame(width: 640, height: 480)
    }

    /// Relative display like "3 seconds ago" / "5 minutes ago". Foundation's standard
    /// RelativeDateTimeFormatter renders these in Japanese. Instances are fairly
    /// expensive to create, so build one once and reuse it rather than newing it on
    /// every body pass.
    private static let relativeTimeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.unitsStyle = .full
        return formatter
    }()

    private func relativeTimeString(from date: Date) -> String {
        Self.relativeTimeFormatter.localizedString(for: date, relativeTo: Date())
    }

    private struct TargetTree {
        let topLevel: [ExplorationTarget]
        let childrenByParent: [UUID: [ExplorationTarget]]
    }

    private func targetTree() -> TargetTree {
        var topLevel: [ExplorationTarget] = []
        var childrenByParent: [UUID: [ExplorationTarget]] = [:]
        for target in targetService.targets {
            if let parentID = target.parentID {
                childrenByParent[parentID, default: []].append(target)
            } else {
                topLevel.append(target)
            }
        }
        return TargetTree(topLevel: topLevel, childrenByParent: childrenByParent)
    }

    private func targetRow(_ target: ExplorationTarget, isChild: Bool = false) -> some View {
        let isIndexed = indexService.indexedTargetIDs.contains(target.id)
        return HStack {
            // Visually tie children (worktrees) to the parent with indentation + a tree character.
            if isChild {
                Text("└")
                    .foregroundColor(.secondary)
                    .font(.system(.body, design: .monospaced))
                    .padding(.leading, 16)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(target.name).fontWeight(.medium)
                    if let branch = gitBranches.branches[target.id] {
                        Text(branch)
                            .font(.caption2)
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    if isIndexed {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.caption)
                    }
                }
                Text(target.path)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button(isIndexed ? "再インデックス" : "インデックス作成") {
                Task { await indexService.indexTarget(target) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(indexService.isIndexing)
            if isIndexed {
                Button(role: .destructive) {
                    indexService.removeTarget(target)
                } label: {
                    Image(systemName: "trash")
                        .foregroundColor(.red)
                }
                .buttonStyle(.borderless)
                .help("インデックスから削除")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

// MARK: - Global Context Index Sheet (CLAUDE.md / AGENTS.md)

private struct GlobalContextIndexSheet: View {
    @ObservedObject var service: GlobalContextIndexService
    @ObservedObject var targetService: ExplorationTargetService = .shared
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("プロジェクト指示書 (CLAUDE.md / AGENTS.md)")
                        .font(.title3.bold())
                    Text("ユーザー発話に関連する箇所だけを system prompt に preassembly 注入します")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("閉じる") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if service.isIndexing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("インデックス中…")
                        .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            Divider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    globalRow
                    Divider()
                    if targetService.targets.isEmpty {
                        Text("プロジェクト対象が登録されていません (チャットタブから追加してください)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(16)
                    } else {
                        ForEach(targetService.targets) { target in
                            targetRow(target)
                            Divider()
                        }
                    }
                }
            }

            if let error = service.lastError {
                Divider()
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(8)
            }
        }
        .frame(width: 640, height: 480)
    }

    private var globalRow: some View {
        let isIndexed = service.globalIndexed
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("グローバル (~/.claude/)").fontWeight(.medium)
                    if isIndexed {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.caption)
                    }
                }
                Text("CLAUDE.md, AGENTS.md")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button(isIndexed ? "再インデックス" : "インデックス作成") {
                Task { await service.indexGlobal() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(service.isIndexing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func targetRow(_ target: ExplorationTarget) -> some View {
        let isIndexed = service.indexedTargetIDs.contains(target.id)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(target.name).fontWeight(.medium)
                    if isIndexed {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.caption)
                    }
                }
                Text(target.path + "/CLAUDE.md, AGENTS.md")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button(isIndexed ? "再インデックス" : "インデックス作成") {
                Task { await service.indexTarget(target) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(service.isIndexing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

/// Separate the side that subscribes to high-frequency progress values into its own
/// View. With this, the parent sheet (subscribing to all of `indexService`) is
/// re-evaluated only on the indexing start/end boolean toggle, while per-file /
/// per-chunk updates redraw only this subview.
private struct IndexingDetailRow: View {
    let targetName: String?
    @ObservedObject var progress: SemanticIndexProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("インデックス中: \(targetName ?? "")")
                    .font(.caption.bold())
                Spacer()
                if progress.filesTotal > 0 {
                    Text("\(progress.filesDone)/\(progress.filesTotal) ファイル · \(progress.chunkCount) チャンク")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            if let current = progress.currentFile {
                Text(current)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            ProgressView(value: progress.progress)
                .controlSize(.small)
            Text("EmbeddingGemma は CPU で動くため、大規模リポは数十分〜数時間かかります")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}
