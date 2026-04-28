import SwiftUI

enum SettingsDestination: Hashable, CaseIterable {
    case generalSettings
    case serverSettings
    case modelSettings
    case repoManagement
    case mcpServers

    var label: (title: String, icon: String) {
        switch self {
        case .generalSettings: return ("一般設定", "gearshape")
        case .serverSettings: return ("サーバー設定", "server.rack")
        case .modelSettings: return ("モデル設定", "cpu")
        case .repoManagement: return ("リポジトリ管理", "folder.badge.gearshape")
        case .mcpServers: return ("MCPサーバー", "point.3.connected.trianglepath.dotted")
        }
    }
}

struct SettingsFormView: View {
    @ObservedObject var configService: ConfigService
    @ObservedObject var processManager: ProcessManager

    @State private var selectedDestination: SettingsDestination? = .generalSettings
    @State private var selectedModelID: String?
    @State private var sidebarVisible: Bool = true
    @State private var showAddModelSheet: Bool = false
    @State private var showDeleteModelConfirm: Bool = false

    var body: some View {
        // NavigationSplitView だとサイドバートグルの位置が SwiftUI の列状態に応じて
        // 動いてしまうため、HSplitView + 自前の表示状態で構築している。
        // .toolbar をウィンドウのツールバーに初回から登録させるため NavigationStack でラップする
        NavigationStack {
            HSplitView {
                if sidebarVisible {
                    // 1カラム目: カテゴリ選択 (サイドバー)
                    List(SettingsDestination.allCases, id: \.self, selection: $selectedDestination) { dest in
                        Label(dest.label.title, systemImage: dest.label.icon)
                            .tag(dest)
                    }
                    .listStyle(.sidebar)
                    .frame(minWidth: 160, idealWidth: 180, maxWidth: 240)
                }

                // 2カラム目: コンテンツエリア
                detailContent
                    .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)
            }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            sidebarVisible.toggle()
                        }
                    } label: {
                        Image(systemName: "sidebar.left")
                    }
                    .help("サイドバーを表示/非表示")
                }
            }
        }
        .onAppear {
            if selectedModelID == nil {
                selectedModelID = configService.selectedModelID
            }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        if let dest = selectedDestination {
            switch dest {
            case .modelSettings:
                HSplitView {
                    VStack(spacing: 0) {
                        List(configService.config.models.keys.sorted(), id: \.self, selection: $selectedModelID) { key in
                            let model = configService.config.models[key]!
                            let isSelected = key == configService.selectedModelID
                            HStack {
                                Label(model.name, systemImage: "cpu")
                                if isSelected {
                                    Spacer()
                                    Text("使用中")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Image(systemName: "checkmark")
                                        .font(.caption.bold())
                                        .foregroundColor(.accentColor)
                                }
                            }
                            .tag(key)
                            .contextMenu {
                                Button("複製") {
                                    if let newID = configService.duplicateModel(id: key) {
                                        selectedModelID = newID
                                    }
                                }
                                Divider()
                                Button("削除", role: .destructive) {
                                    selectedModelID = key
                                    showDeleteModelConfirm = true
                                }
                            }
                        }
                        .listStyle(.sidebar)

                        Divider()

                        HStack {
                            Button {
                                showAddModelSheet = true
                            } label: {
                                Image(systemName: "plus")
                            }
                            .help("モデルを追加")

                            Button {
                                guard let id = selectedModelID else { return }
                                if let newID = configService.duplicateModel(id: id) {
                                    selectedModelID = newID
                                }
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .disabled(selectedModelID == nil)
                            .help("モデルを複製")

                            Button {
                                showDeleteModelConfirm = true
                            } label: {
                                Image(systemName: "minus")
                            }
                            .disabled(selectedModelID == nil)
                            .help("モデルを削除")

                            Spacer()

                            Button {
                                let url = AppSettingsService.shared.modelsDirectoryURL
                                NSWorkspace.shared.open(url)
                            } label: {
                                Image(systemName: "folder")
                            }
                            .help("モデル保存フォルダを開く")
                        }
                        .padding(8)
                    }
                    .frame(minWidth: 300, idealWidth: 300)
                    .layoutPriority(0)
                    .sheet(isPresented: $showAddModelSheet) {
                        AddModelSheet(configService: configService, selectedModelID: $selectedModelID, isPresented: $showAddModelSheet)
                    }
                    .alert("モデルを削除しますか？", isPresented: $showDeleteModelConfirm) {
                        Button("キャンセル", role: .cancel) {}
                        Button("削除", role: .destructive) {
                            if let id = selectedModelID {
                                configService.deleteModel(id: id)
                                selectedModelID = configService.config.models.keys.sorted().first
                            }
                        }
                    } message: {
                        if let id = selectedModelID, let model = configService.config.models[id] {
                            Text("「\(model.name)」を削除します。この操作は元に戻せません。")
                        }
                    }

                    if let modelID = selectedModelID {
                        ModelEditForm(
                            modelID: modelID,
                            configService: configService,
                            processManager: processManager
                        )
                        .id(modelID)
                        .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                        .layoutPriority(1)
                    } else {
                        ContentUnavailableView("モデルを選択", systemImage: "cpu", description: Text("一覧からモデルを選択してください"))
                            .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                            .layoutPriority(1)
                    }
                }
            case .generalSettings:
                GeneralSettingsView(appSettingsService: AppSettingsService.shared)
            case .serverSettings:
                ServerSettingsView(processManager: processManager, configService: configService)
            case .repoManagement:
                RepoListView(repoService: RepoService.shared)
            case .mcpServers:
                MCPServerListView(repoService: RepoService.shared, mcpServerManager: MCPServerManager.shared)
            }
        } else {
            ContentUnavailableView("設定を選択", systemImage: "gearshape")
        }
    }
}

// MARK: - Model Edit Form

private struct ModelEditForm: View {
    let modelID: String
    @ObservedObject var configService: ConfigService
    @ObservedObject var processManager: ProcessManager

    @State private var editName: String = ""
    @State private var editModelPath: String?
    @State private var editHfRepo: String?
    @State private var editAlias: String?
    @State private var editChatTemplateFile: String?
    @State private var editCtxSize: Int = 2048
    @State private var editBatchSize: Int?
    @State private var editNgl: Int = 99
    @State private var editFlashAttn: Bool = false
    @State private var editTemp: Double = 1.0
    @State private var editTopP: Double = 0.95

    private var model: ModelConfig? {
        configService.config.models[modelID]
    }

    private func resolvedModelURL() -> URL? {
        if let modelPath = editModelPath, !modelPath.isEmpty {
            let expanded = PathResolver.expandTilde(modelPath)
            if FileManager.default.fileExists(atPath: expanded) {
                return URL(fileURLWithPath: expanded)
            }
            return nil
        }

        if let hfRepo = editHfRepo, !hfRepo.isEmpty {
            let home = FileManager.default.homeDirectoryForCurrentUser

            let sanitized = hfRepo.replacingOccurrences(of: "/", with: "--")
            let hfCache = home.appendingPathComponent(".cache/huggingface/hub/models--\(sanitized)")
            if FileManager.default.fileExists(atPath: hfCache.path) {
                return hfCache
            }

            let llamaCache = home.appendingPathComponent(".cache/llama.cpp")
            if FileManager.default.fileExists(atPath: llamaCache.path) {
                return llamaCache
            }

            return nil
        }
        return nil
    }

    private func openModelInFinder() {
        if let modelPath = editModelPath, !modelPath.isEmpty {
            let expanded = PathResolver.expandTilde(modelPath)
            let url = URL(fileURLWithPath: expanded)
            guard FileManager.default.fileExists(atPath: expanded) else { return }

            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir)
            if isDir.boolValue {
                NSWorkspace.shared.open(url)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            return
        }

        if let url = resolvedModelURL() {
            NSWorkspace.shared.open(url)
        }
    }

    var body: some View {
        Form {
            Section("モデルの場所") {
                HStack {
                    TextField("モデルパス", text: optionalStringBinding($editModelPath))
                        .font(.system(.body, design: .monospaced))
                    Button {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        panel.canChooseDirectories = true
                        panel.allowsMultipleSelection = false
                        panel.allowedContentTypes = [.item, .folder]
                        if let current = editModelPath, !current.isEmpty {
                            let expanded = PathResolver.expandTilde(current)
                            let url = URL(fileURLWithPath: expanded)
                            var isDir: ObjCBool = false
                            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) {
                                panel.directoryURL = isDir.boolValue ? url : url.deletingLastPathComponent()
                            }
                        }
                        if panel.runModal() == .OK, let url = panel.url {
                            editModelPath = url.path
                        }
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                    .buttonStyle(.borderless)
                }
                TextField("HuggingFace リポジトリ", text: optionalStringBinding($editHfRepo))
                    .font(.system(.body, design: .monospaced))

                if resolvedModelURL() != nil {
                    HStack {
                        Spacer()
                        Button {
                            openModelInFinder()
                        } label: {
                            Label("Finder で開く", systemImage: "folder")
                        }
                    }
                }
            }

            Section("基本設定") {
                TextField("表示名", text: $editName)
                TextField("エイリアス", text: optionalStringBinding($editAlias))
                TextField("チャットテンプレート", text: optionalStringBinding($editChatTemplateFile))
            }

            Section("リソース・パフォーマンス") {
                LabeledContent("コンテキストサイズ") {
                    HStack {
                        IntTextField(value: $editCtxSize)
                            .frame(width: 80)
                        Stepper("", value: $editCtxSize, in: 128 ... 524_288, step: 1024)
                    }
                }
                LabeledContent("バッチサイズ") {
                    HStack {
                        IntTextField(value: Binding(
                            get: { editBatchSize ?? 512 },
                            set: { editBatchSize = $0 }
                        ))
                        .frame(width: 80)
                        Stepper("", value: Binding(
                            get: { editBatchSize ?? 512 },
                            set: { editBatchSize = $0 }
                        ), in: 1 ... 32768)
                    }
                }
                LabeledContent("GPUレイヤー (ngl)") {
                    HStack {
                        IntTextField(value: $editNgl)
                            .frame(width: 40)
                        Stepper("", value: $editNgl, in: 0 ... 99)
                    }
                }
                Toggle("Flash Attention", isOn: $editFlashAttn)
            }

            Section("サンプラー") {
                LabeledContent("Temperature") {
                    HStack {
                        DoubleTextField(value: $editTemp)
                            .frame(width: 60)
                        Stepper("", value: $editTemp, in: 0.0 ... 2.0, step: 0.05)
                    }
                }
                LabeledContent("Top P") {
                    HStack {
                        DoubleTextField(value: $editTopP)
                            .frame(width: 60)
                        Stepper("", value: $editTopP, in: 0.0 ... 1.0, step: 0.01)
                    }
                }
            }

            Section("プレビュー") {
                Text(buildPreviewCommand())
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.05))
                    .cornerRadius(4)
            }

            Section {
                HStack {
                    Spacer()
                    Button("リセット") { loadModel() }
                    Button("保存") { saveEdit() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { loadModel() }
    }

    private func loadModel() {
        guard let model = configService.config.models[modelID] else { return }
        editName = model.name
        editModelPath = model.modelPath
        editHfRepo = model.hfRepo
        editAlias = model.alias
        editChatTemplateFile = model.chatTemplateFile
        editCtxSize = model.ctxSize
        editBatchSize = model.batchSize
        editNgl = model.ngl
        editFlashAttn = model.flashAttn
        editTemp = model.temp ?? 1.0
        editTopP = model.topP ?? 0.95
    }

    private func saveEdit() {
        guard var updated = configService.config.models[modelID] else { return }
        applyEdit(&updated)
        configService.config.models[modelID] = updated
        _ = configService.save()
    }

    private func applyEdit(_ model: inout ModelConfig) {
        model.name = editName
        model.modelPath = editModelPath
        model.hfRepo = editHfRepo
        model.alias = editAlias
        model.chatTemplateFile = editChatTemplateFile
        model.ctxSize = editCtxSize
        model.batchSize = editBatchSize
        model.ngl = editNgl
        model.flashAttn = editFlashAttn
        model.temp = editTemp
        model.topP = editTopP
    }

    private func buildPreviewCommand() -> String {
        guard var previewConfig = configService.config.models[modelID] else { return "" }
        applyEdit(&previewConfig)
        return CommandLineBuilder.buildCommand(
            for: previewConfig,
            sandboxEnabled: processManager.sandboxEnabled,
            useMLXProxy: processManager.useMLXProxy
        )
    }

    private func optionalStringBinding(_ binding: Binding<String?>) -> Binding<String> {
        Binding<String>(
            get: { binding.wrappedValue ?? "" },
            set: { binding.wrappedValue = $0.isEmpty ? nil : $0 }
        )
    }
}

// MARK: - Helpers

struct IntTextField: View {
    @Binding var value: Int

    var body: some View {
        TextField("", text: Binding(
            get: { String(value) },
            set: { if let newValue = Int($0) { value = newValue } }
        ))
        .textFieldStyle(.roundedBorder)
        .multilineTextAlignment(.trailing)
    }
}

struct DoubleTextField: View {
    @Binding var value: Double

    var body: some View {
        TextField("", text: Binding(
            get: { String(format: "%.2f", value) },
            set: { if let newValue = Double($0) { value = newValue } }
        ))
        .textFieldStyle(.roundedBorder)
        .multilineTextAlignment(.trailing)
    }
}

// MARK: - Add Model Sheet

private struct AddModelSheet: View {
    @ObservedObject var configService: ConfigService
    @Binding var selectedModelID: String?
    @Binding var isPresented: Bool

    @State private var modelID = ""
    @State private var modelName = ""
    @State private var modelPath = ""
    @State private var backend = "llama.cpp"

    private let backendOptions = ["llama.cpp", "mlx"]

    var body: some View {
        VStack(spacing: 16) {
            Text("モデルを追加")
                .font(.headline)

            Form {
                TextField("ID (一意な識別子)", text: $modelID)
                TextField("表示名", text: $modelName)
                TextField("モデルパス", text: $modelPath)
                Picker("バックエンド", selection: $backend) {
                    ForEach(backendOptions, id: \.self) { opt in
                        Text(opt).tag(opt)
                    }
                }
            }

            HStack {
                Button("キャンセル") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("追加") {
                    let config = ModelConfig(
                        id: modelID,
                        name: modelName,
                        backend: backend == "mlx" ? "mlx" : nil,
                        modelPath: modelPath.isEmpty ? nil : modelPath
                    )
                    configService.addModel(id: modelID, model: config)
                    selectedModelID = modelID
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(modelID.isEmpty || modelName.isEmpty)
            }
        }
        .padding()
        .frame(width: 450)
    }
}

// MARK: - Server Settings View

private struct ServerSettingsView: View {
    @ObservedObject var processManager: ProcessManager
    @ObservedObject var configService: ConfigService

    var body: some View {
        Form {
            Section("ネットワーク") {
                Toggle("ネットワーク制限 (Sandbox)", isOn: Binding(
                    get: { processManager.sandboxEnabled },
                    set: { processManager.setSandboxEnabled($0) }
                ))
            }

            Section(
                header: Text("MLX Proxy Settings"),
                footer: Text("※これらの設定は MLX モデル使用時のみ有効です。")
            ) {
                Toggle("MLX Proxy を有効化", isOn: Binding(
                    get: { processManager.useMLXProxy },
                    set: { processManager.setUseMLXProxy($0) }
                ))

                if processManager.useMLXProxy {
                    Picker("Tool Mode", selection: Binding(
                        get: { processManager.toolMode },
                        set: { processManager.setToolMode($0) }
                    )) {
                        Text("full").tag("full")
                        Text("slim").tag("slim")
                        Text("none").tag("none")
                    }

                    Toggle("Verbose Log", isOn: Binding(
                        get: { processManager.verboseProxy },
                        set: { processManager.setVerboseProxy($0) }
                    ))
                }
            }
        }
        .formStyle(.grouped)
    }
}
