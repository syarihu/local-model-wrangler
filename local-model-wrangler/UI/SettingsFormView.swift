import SwiftUI

struct SettingsFormView: View {
    @ObservedObject var configService: ConfigService
    @ObservedObject var processManager: ProcessManager
    @ObservedObject var windowState: SettingsWindowState = .shared
    /// Observe app settings so the model list re-sorts immediately when the user
    /// changes `modelListSortOrder`.
    @ObservedObject var appSettingsService: AppSettingsService = .shared

    @State private var selectedModelID: String?
    @State private var showAddModelSheet: Bool = false
    @State private var showDeleteModelConfirm: Bool = false
    @State private var crudErrorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $windowState.selectedTab) {
                ServerManagementView(
                    repoService: RepoService.shared,
                    mcpServerManager: MCPServerManager.shared,
                    processManager: processManager,
                    configService: configService
                )
                .tabItem {
                    Label(L10n.settingsTabServer, systemImage: "server.rack")
                }
                .tag(SettingsTab.server)

                ChatView(
                    chatService: ChatService.shared,
                    processManager: processManager,
                    configService: configService
                )
                .tabItem {
                    Label(L10n.settingsTabChat, systemImage: "bubble.left.and.bubble.right")
                }
                .tag(SettingsTab.chat)

                modelSettingsContent
                    .tabItem {
                        Label(L10n.settingsTabModel, systemImage: "cpu")
                    }
                    .tag(SettingsTab.model)
            }
            .frame(maxHeight: .infinity)

            // Xcode-style bottom panel for peeking at server logs in one click
            // from any tab. Open/closed state and height persist via @AppStorage.
            Divider()
            LogPanelView(processManager: processManager)
        }
        .onAppear {
            if selectedModelID == nil {
                selectedModelID = configService.selectedModelID
            }
        }
    }

    private var modelSettingsContent: some View {
        HSplitView {
            VStack(spacing: 0) {
                List(configService.displayOrderedModelIDs(), id: \.self, selection: $selectedModelID) { key in
                    let model = configService.config.models[key]!
                    let isSelected = key == configService.selectedModelID
                    HStack {
                        Label(model.name, systemImage: "cpu")
                        if isSelected {
                            Spacer()
                            Text(L10n.modelListInUse)
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Image(systemName: "checkmark")
                                .font(.caption.bold())
                                .foregroundColor(.accentColor)
                        }
                    }
                    .tag(key)
                    .contextMenu {
                        Button(L10n.commonDuplicate) {
                            if let newID = configService.duplicateModel(id: key, nameFormatter: { L10n.modelDuplicateNameFormat($0) }) {
                                selectedModelID = newID
                            } else {
                                crudErrorMessage = configService.lastError ?? L10n.modelErrorDuplicateFailed
                            }
                        }
                        Divider()
                        Button(L10n.commonDelete, role: .destructive) {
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
                    .help(L10n.modelActionAddHelp)

                    Button {
                        guard let id = selectedModelID else { return }
                        if let newID = configService.duplicateModel(id: id, nameFormatter: { L10n.modelDuplicateNameFormat($0) }) {
                            selectedModelID = newID
                        } else {
                            crudErrorMessage = configService.lastError ?? L10n.modelErrorDuplicateFailed
                        }
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .disabled(selectedModelID == nil)
                    .help(L10n.modelActionDuplicateHelp)

                    Button {
                        showDeleteModelConfirm = true
                    } label: {
                        Image(systemName: "minus")
                    }
                    .disabled(selectedModelID == nil)
                    .help(L10n.modelActionDeleteHelp)

                    Spacer()

                    Button {
                        let url = AppSettingsService.shared.modelsDirectoryURL
                        NSWorkspace.shared.open(url)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .help(L10n.modelActionOpenFolderHelp)
                }
                .padding(8)
            }
            .frame(minWidth: 300, idealWidth: 300)
            .layoutPriority(0)
            .sheet(isPresented: $showAddModelSheet) {
                AddModelSheet(configService: configService, selectedModelID: $selectedModelID, isPresented: $showAddModelSheet)
            }
            .alert(L10n.modelDeleteConfirmTitle, isPresented: $showDeleteModelConfirm) {
                Button(L10n.commonCancel, role: .cancel) {}
                Button(L10n.commonDelete, role: .destructive) {
                    if let id = selectedModelID {
                        if configService.deleteModel(id: id) {
                            selectedModelID = configService.displayOrderedModelIDs().first
                        } else {
                            crudErrorMessage = configService.lastError ?? L10n.modelErrorDeleteFailed
                        }
                    }
                }
            } message: {
                if let id = selectedModelID, let model = configService.config.models[id] {
                    Text(L10n.modelDeleteConfirmMessage(model.name))
                }
            }
            .alert(L10n.commonError, isPresented: Binding(
                get: { crudErrorMessage != nil },
                set: { if !$0 { crudErrorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                if let message = crudErrorMessage {
                    Text(message)
                }
            }

            if let modelID = selectedModelID {
                ModelEditForm(
                    modelID: modelID,
                    configService: configService,
                    processManager: processManager,
                    selectedModelID: $selectedModelID
                )
                .id(modelID)
                .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
            } else {
                ContentUnavailableView(L10n.modelEmptyTitle, systemImage: "cpu", description: Text(L10n.modelEmptyDescription))
                    .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)
            }
        }
    }
}

// MARK: - Model Edit Form

private struct ModelEditForm: View {
    let modelID: String
    @ObservedObject var configService: ConfigService
    @ObservedObject var processManager: ProcessManager
    @Binding var selectedModelID: String?

    @State private var editID: String = ""
    @State private var editName: String = ""
    @State private var editBackend: String?
    @State private var saveErrorMessage: String?
    @State private var editModelPath: String?
    @State private var editHfRepo: String?
    @State private var editAlias: String?

    // llama.cpp specific
    @State private var editChatTemplateFile: String?
    @State private var editCtxSize: Int = 2048
    @State private var editBatchSize: Int?
    @State private var editUbatchSize: Int?
    @State private var editCtxCheckpoints: Int?
    @State private var editNumParallel: Int?
    @State private var editCacheRam: Int?
    @State private var editNgl: Int = 99
    @State private var editFlashAttn: Bool = false
    @State private var editCtk: String?
    @State private var editCtv: String?
    @State private var editSlots: Bool?
    @State private var editContBatching: Bool?
    @State private var editPresencePenalty: Double?
    @State private var editRepeatPenalty: Double?
    @State private var editLogitBias: String = ""
    @State private var editReasoning: String?

    // Speculative decoding (MTP)
    @State private var editNoMmproj: Bool?
    @State private var editSpecDefault: Bool?
    @State private var editSpecDraftNMax: Int?
    @State private var editSpecDraftPMin: Double?
    @State private var editSpecNgramModNMatch: Int?
    @State private var editSpecNgramModNMin: Int?
    @State private var editSpecNgramModNMax: Int?

    // MLX specific
    @State private var editChatTemplateArgs: String?
    @State private var editTrustRemoteCode: Bool?
    @State private var editMaxTokens: Int?

    // Sampler (common)
    @State private var editTemp: Double?
    @State private var editTopP: Double?
    @State private var editTopK: Int?
    @State private var editMinP: Double?

    private var isMLX: Bool {
        editBackend == "mlx"
    }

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
            Section(L10n.modelSectionLocation) {
                HStack {
                    TextField(L10n.modelFieldPath, text: optionalStringBinding($editModelPath))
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
                TextField(L10n.modelFieldHFRepo, text: optionalStringBinding($editHfRepo))
                    .font(.system(.body, design: .monospaced))

                if !isMLX {
                    TextField(L10n.modelFieldChatTemplateFile, text: optionalStringBinding($editChatTemplateFile))
                        .font(.system(.body, design: .monospaced))
                }

                if resolvedModelURL() != nil {
                    HStack {
                        Spacer()
                        Button {
                            openModelInFinder()
                        } label: {
                            Label(L10n.modelActionOpenInFinder, systemImage: "folder")
                        }
                    }
                }
            }

            Section(L10n.modelSectionBasic) {
                TextField(L10n.modelFieldID, text: $editID)
                    .font(.system(.body, design: .monospaced))
                TextField(L10n.modelFieldName, text: $editName)
                TextField(L10n.modelFieldAlias, text: optionalStringBinding($editAlias))
                Picker(L10n.modelFieldBackend, selection: Binding(
                    get: { isMLX ? "mlx" : "llama" },
                    set: { editBackend = $0 == "mlx" ? "mlx" : nil }
                )) {
                    Text(verbatim: "llama.cpp").tag("llama")
                    Text(verbatim: "mlx").tag("mlx")
                }
                Text(L10n.modelBackendSwitchNote)
                    .font(.caption)
                    .foregroundColor(.secondary)
                if isMLX {
                    TextField("chat_template_args", text: optionalStringBinding($editChatTemplateArgs))
                        .font(.system(.body, design: .monospaced))
                    LabeledContent("trust_remote_code") {
                        TriStateBoolPicker(value: $editTrustRemoteCode)
                            .frame(maxWidth: 220)
                    }
                } else {
                    TextField("reasoning", text: optionalStringBinding($editReasoning))
                }
            }

            if !isMLX {
                Section(L10n.modelSectionContextBatch) {
                    LabeledContent(L10n.modelFieldCtxSize) {
                        HStack {
                            IntTextField(value: $editCtxSize)
                                .frame(width: 90)
                            Stepper("", value: $editCtxSize, in: 128 ... 524_288, step: 1024)
                        }
                    }
                    LabeledContent(L10n.modelFieldBatchSize) {
                        OptionalIntField(value: $editBatchSize, placeholder: L10n.commonPlaceholderDefault)
                            .frame(width: 110)
                    }
                    LabeledContent(L10n.modelFieldUbatchSize) {
                        OptionalIntField(value: $editUbatchSize, placeholder: L10n.modelPlaceholderSameAsBatch)
                            .frame(width: 110)
                    }
                    LabeledContent("ctx_checkpoints") {
                        OptionalIntField(value: $editCtxCheckpoints, placeholder: L10n.commonPlaceholderUnset)
                            .frame(width: 110)
                    }
                    LabeledContent("num_parallel") {
                        OptionalIntField(value: $editNumParallel, placeholder: "1")
                            .frame(width: 110)
                    }
                    LabeledContent("cache_ram (MiB)") {
                        OptionalIntField(value: $editCacheRam, placeholder: "8192")
                            .frame(width: 110)
                    }
                    Text(L10n.modelCacheRamNote)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section(L10n.modelSectionKVCache) {
                    LabeledContent("ctk") {
                        KVQuantPicker(value: $editCtk).frame(maxWidth: 200)
                    }
                    LabeledContent("ctv") {
                        KVQuantPicker(value: $editCtv).frame(maxWidth: 200)
                    }
                    Toggle("Flash Attention (flash_attn)", isOn: $editFlashAttn)
                }

                Section(L10n.modelSectionServerBehavior) {
                    LabeledContent(L10n.modelFieldNgl) {
                        HStack {
                            IntTextField(value: $editNgl)
                                .frame(width: 50)
                            Stepper("", value: $editNgl, in: 0 ... 99)
                        }
                    }
                    LabeledContent("slots") {
                        TriStateBoolPicker(value: $editSlots).frame(maxWidth: 220)
                    }
                    LabeledContent("cont_batching") {
                        TriStateBoolPicker(value: $editContBatching).frame(maxWidth: 220)
                    }
                }
            }

            if !isMLX {
                Section(L10n.modelSectionSpeculative) {
                    LabeledContent("no_mmproj") {
                        TriStateBoolPicker(value: $editNoMmproj).frame(maxWidth: 220)
                    }
                    LabeledContent("spec_default") {
                        TriStateBoolPicker(value: $editSpecDefault).frame(maxWidth: 220)
                    }
                    LabeledContent("spec_draft_n_max") {
                        OptionalIntField(value: $editSpecDraftNMax, placeholder: L10n.commonPlaceholderUnset)
                            .frame(width: 110)
                    }
                    LabeledContent("spec_draft_p_min") {
                        OptionalDoubleField(value: $editSpecDraftPMin, placeholder: "0.75")
                            .frame(width: 110)
                    }
                    Text(L10n.modelSpecDraftNote)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    LabeledContent("spec_ngram_mod_n_match") {
                        OptionalIntField(value: $editSpecNgramModNMatch, placeholder: L10n.commonPlaceholderUnset)
                            .frame(width: 110)
                    }
                    LabeledContent("spec_ngram_mod_n_min") {
                        OptionalIntField(value: $editSpecNgramModNMin, placeholder: L10n.commonPlaceholderUnset)
                            .frame(width: 110)
                    }
                    LabeledContent("spec_ngram_mod_n_max") {
                        OptionalIntField(value: $editSpecNgramModNMax, placeholder: L10n.commonPlaceholderUnset)
                            .frame(width: 110)
                    }
                    Text(L10n.modelSpecNgramNote)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Section(L10n.modelSectionSampler) {
                LabeledContent("temperature") {
                    OptionalDoubleField(value: $editTemp, placeholder: L10n.commonPlaceholderUnset)
                        .frame(width: 90)
                }
                LabeledContent("top_p") {
                    OptionalDoubleField(value: $editTopP, placeholder: L10n.commonPlaceholderUnset)
                        .frame(width: 90)
                }
                LabeledContent("top_k") {
                    OptionalIntField(value: $editTopK, placeholder: L10n.commonPlaceholderUnset)
                        .frame(width: 90)
                }
                LabeledContent("min_p") {
                    OptionalDoubleField(value: $editMinP, placeholder: L10n.commonPlaceholderUnset)
                        .frame(width: 90)
                }
                if !isMLX {
                    LabeledContent("presence_penalty") {
                        OptionalDoubleField(value: $editPresencePenalty, placeholder: L10n.commonPlaceholderUnset)
                            .frame(width: 90)
                    }
                    LabeledContent("repeat_penalty") {
                        OptionalDoubleField(value: $editRepeatPenalty, placeholder: L10n.commonPlaceholderUnset)
                            .frame(width: 90)
                    }
                }
                if isMLX {
                    LabeledContent("max_tokens") {
                        OptionalIntField(value: $editMaxTokens, placeholder: L10n.commonPlaceholderUnset)
                            .frame(width: 110)
                    }
                }
            }

            if !isMLX {
                Section("logit_bias") {
                    Text(L10n.modelLogitBiasNote)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextEditor(text: $editLogitBias)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 80)
                }
            }

            Section(L10n.modelSectionPreview) {
                Text(buildPreviewCommand())
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.05))
                    .cornerRadius(4)
            }

            if let saveErrorMessage {
                Section {
                    Label(saveErrorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                        .font(.callout)
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button(L10n.commonReset) { loadModel() }
                    Button(L10n.commonSave) { saveEdit() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { loadModel() }
        .onChange(of: editID) { _, _ in
            // Clear the prior validation error display once the ID input is edited.
            if saveErrorMessage != nil { saveErrorMessage = nil }
        }
    }

    private func loadModel() {
        guard let model = configService.config.models[modelID] else { return }
        editID = modelID
        editName = model.name
        editBackend = model.backend
        editModelPath = model.modelPath
        editHfRepo = model.hfRepo
        editAlias = model.alias

        editChatTemplateFile = model.chatTemplateFile
        editCtxSize = model.ctxSize
        editBatchSize = model.batchSize
        editUbatchSize = model.ubatchSize
        editCtxCheckpoints = model.ctxCheckpoints
        editNumParallel = model.numParallel
        editCacheRam = model.cacheRam
        editNgl = model.ngl
        editFlashAttn = model.flashAttn
        editCtk = model.ctk
        editCtv = model.ctv
        editSlots = model.slots
        editContBatching = model.contBatching
        editPresencePenalty = model.presencePenalty
        editRepeatPenalty = model.repeatPenalty
        editLogitBias = model.logitBias?.joined(separator: "\n") ?? ""
        editReasoning = model.reasoning

        editNoMmproj = model.noMmproj
        editSpecDefault = model.specDefault
        editSpecDraftNMax = model.specDraftNMax
        editSpecDraftPMin = model.specDraftPMin
        editSpecNgramModNMatch = model.specNgramModNMatch
        editSpecNgramModNMin = model.specNgramModNMin
        editSpecNgramModNMax = model.specNgramModNMax

        editChatTemplateArgs = model.chatTemplateArgs
        editTrustRemoteCode = model.trustRemoteCode
        editMaxTokens = model.maxTokens

        editTemp = model.temp
        editTopP = model.topP
        editTopK = model.topK
        editMinP = model.minP

        saveErrorMessage = nil
    }

    private func saveEdit() {
        guard var updated = configService.config.models[modelID] else { return }
        let trimmedNewID = editID.trimmingCharacters(in: .whitespaces)

        if trimmedNewID.isEmpty {
            saveErrorMessage = L10n.modelErrorIDEmpty
            return
        }
        if trimmedNewID != modelID, configService.config.models[trimmedNewID] != nil {
            saveErrorMessage = L10n.modelErrorIDExists(trimmedNewID)
            return
        }

        applyEdit(&updated)

        // Delegate to ConfigService so `config.order` (config-file ordering),
        // selection, save, and rollback are maintained atomically — a rename keeps
        // the model's position in the order instead of dropping it to the end.
        if !configService.updateModel(oldID: modelID, newID: trimmedNewID, model: updated) {
            saveErrorMessage = configService.lastError ?? L10n.modelErrorSaveFailed
            return
        }

        // Updating the parent's selected ID after a successful save regenerates
        // the View via `.id(modelID)`, re-running loadModel with the new ID. On
        // failure we never reach here, so the parent is left untouched.
        if trimmedNewID != modelID {
            selectedModelID = trimmedNewID
        }
        saveErrorMessage = nil
    }

    private func applyEdit(_ model: inout ModelConfig) {
        model.name = editName
        model.backend = editBackend
        model.modelPath = editModelPath
        model.hfRepo = editHfRepo
        model.alias = editAlias

        // Keep llama.cpp-family fields regardless of backend
        // (hidden in the UI for MLX, but the values survive switching back).
        model.chatTemplateFile = editChatTemplateFile
        model.ctxSize = editCtxSize
        model.batchSize = editBatchSize
        model.ubatchSize = editUbatchSize
        model.ctxCheckpoints = editCtxCheckpoints
        model.numParallel = editNumParallel
        model.cacheRam = editCacheRam
        model.ngl = editNgl
        model.flashAttn = editFlashAttn
        model.ctk = editCtk
        model.ctv = editCtv
        model.slots = editSlots
        model.contBatching = editContBatching
        model.presencePenalty = editPresencePenalty
        model.repeatPenalty = editRepeatPenalty
        let biasLines = editLogitBias
            .split(whereSeparator: { $0.isNewline })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        model.logitBias = biasLines.isEmpty ? nil : biasLines
        model.reasoning = editReasoning
        model.noMmproj = editNoMmproj
        model.specDefault = editSpecDefault
        model.specDraftNMax = editSpecDraftNMax
        model.specDraftPMin = editSpecDraftPMin
        model.specNgramModNMatch = editSpecNgramModNMatch
        model.specNgramModNMin = editSpecNgramModNMin
        model.specNgramModNMax = editSpecNgramModNMax

        // Keep MLX-family fields likewise.
        model.chatTemplateArgs = editChatTemplateArgs
        model.trustRemoteCode = editTrustRemoteCode
        model.maxTokens = editMaxTokens

        // Sampler (common to both backends). Keep Optional as-is to preserve round-trip.
        model.temp = editTemp
        model.topP = editTopP
        model.topK = editTopK
        model.minP = editMinP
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

struct OptionalIntField: View {
    @Binding var value: Int?
    var placeholder: String = L10n.commonPlaceholderUnset

    var body: some View {
        // In a macOS Form, the title of `TextField(title:text:)` lingers as a
        // label even after a value is entered, so leave the title empty and
        // pass the placeholder via `prompt:`.
        TextField("", text: Binding(
            get: { value.map(String.init) ?? "" },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    value = nil
                } else if let v = Int(trimmed) {
                    value = v
                }
            }
        ), prompt: Text(placeholder))
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
    }
}

struct OptionalDoubleField: View {
    @Binding var value: Double?
    var placeholder: String = L10n.commonPlaceholderUnset

    var body: some View {
        TextField("", text: Binding(
            get: { value.map { Self.format($0) } ?? "" },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    value = nil
                } else if let v = Double(trimmed) {
                    value = v
                }
            }
        ), prompt: Text(placeholder))
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
    }

    private static func format(_ v: Double) -> String {
        // Suppress trailing extraneous zeros (1.0 -> "1", 0.95 -> "0.95").
        if v.truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%g", v)
        }
        return String(v)
    }
}

struct TriStateBoolPicker: View {
    @Binding var value: Bool?

    private static let unsetTag = "unset"
    private static let onTag = "on"
    private static let offTag = "off"

    var body: some View {
        Picker("", selection: Binding(
            get: {
                switch value {
                case .none: return Self.unsetTag
                case .some(true): return Self.onTag
                case .some(false): return Self.offTag
                }
            },
            set: { newValue in
                switch newValue {
                case Self.onTag: value = true
                case Self.offTag: value = false
                default: value = nil
                }
            }
        )) {
            Text(L10n.commonPlaceholderUnset).tag(Self.unsetTag)
            Text(verbatim: "ON").tag(Self.onTag)
            Text(verbatim: "OFF").tag(Self.offTag)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

struct KVQuantPicker: View {
    @Binding var value: String?

    private static let options = ["f16", "q8_0", "q5_1", "q5_0", "q4_1", "q4_0"]
    private static let unsetTag = ""

    var body: some View {
        Picker("", selection: Binding(
            get: { value ?? Self.unsetTag },
            set: { newValue in
                value = newValue == Self.unsetTag ? nil : newValue
            }
        )) {
            Text(L10n.commonPlaceholderUnset).tag(Self.unsetTag)
            ForEach(Self.options, id: \.self) { opt in
                Text(opt).tag(opt)
            }
        }
        .labelsHidden()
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
    @State private var errorMessage: String?

    private let backendOptions = ["llama.cpp", "mlx"]

    var body: some View {
        VStack(spacing: 16) {
            Text(L10n.modelAddTitle)
                .font(.headline)

            Form {
                TextField(L10n.modelFieldID, text: $modelID)
                TextField(L10n.modelFieldName, text: $modelName)
                TextField(L10n.modelFieldPath, text: $modelPath)
                Picker(L10n.modelFieldBackend, selection: $backend) {
                    ForEach(backendOptions, id: \.self) { opt in
                        Text(opt).tag(opt)
                    }
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.red)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Button(L10n.commonCancel) { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(L10n.commonAdd) {
                    let trimmedID = modelID.trimmingCharacters(in: .whitespaces)
                    if configService.config.models[trimmedID] != nil {
                        errorMessage = L10n.modelErrorIDExists(trimmedID)
                        return
                    }
                    let config = ModelConfig(
                        id: trimmedID,
                        name: modelName,
                        backend: backend == "mlx" ? "mlx" : nil,
                        modelPath: modelPath.isEmpty ? nil : modelPath
                    )
                    if configService.addModel(id: trimmedID, model: config) {
                        selectedModelID = trimmedID
                        isPresented = false
                    } else {
                        // ConfigService.addModel already rolled back config.models on failure.
                        // Keep the sheet open and only update the error display.
                        errorMessage = configService.lastError ?? L10n.modelErrorAddFailed
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(
                    modelID.trimmingCharacters(in: .whitespaces).isEmpty
                        || modelName.trimmingCharacters(in: .whitespaces).isEmpty
                )
            }
        }
        .padding()
        .frame(width: 450)
        .onChange(of: modelID) { _, _ in
            // Clear the validation error once the ID input is edited.
            if errorMessage != nil { errorMessage = nil }
        }
    }
}
