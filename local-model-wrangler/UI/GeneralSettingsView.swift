import SwiftUI

struct GeneralSettingsView: View {
    @ObservedObject var appSettingsService: AppSettingsService

    @State private var editBaseDirectory: String = ""
    @State private var editUvPath: String = ""
    @State private var editMlxVenvPath: String = ""
    @State private var editStatusBarDisplayMode: StatusBarDisplayMode = .iconOnly
    @State private var editAppLanguage: AppLanguage = AppSettings.defaultAppLanguage
    @State private var editModelListSortOrder: ModelListSortOrder = AppSettings.defaultModelListSortOrder
    @State private var editMaxToolRounds: Int = AppSettings.defaultMaxToolRounds
    @State private var editEnableCodeAutoRAG: Bool = AppSettings.defaultEnableCodeAutoRAG
    @State private var editDefaultSessionMode: SessionMode = AppSettings.defaultDefaultSessionMode
    @State private var editWebSearchMaxCalls: Int = AppSettings.defaultWebSearchMaxCallsPerSession
    @State private var editWebSearchModel: String = AppSettings.defaultWebSearchModel
    /// The API key being typed. An empty string is treated as "the user hasn't
    /// touched it", so the Save button won't overwrite the Keychain. Explicit
    /// clearing is done via a dedicated button, avoiding the accident of saving
    /// a blank and wiping an existing key.
    @State private var editGeminiAPIKey: String = ""
    @State private var hasStoredGeminiAPIKey: Bool = false
    @State private var hasGeminiAPIKeyEnvVar: Bool = false

    var body: some View {
        Form {
            Section(L10n.settingsSectionBaseDir) {
                LabeledContent(L10n.commonPath) {
                    HStack {
                        TextField("", text: $editBaseDirectory)
                            .textFieldStyle(.roundedBorder)
                        Button(L10n.commonBrowse) {
                            selectDirectory()
                        }
                    }
                }
                Text(L10n.settingsBaseDirNote)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section(L10n.settingsSectionLanguage) {
                Picker(L10n.settingsLanguage, selection: $editAppLanguage) {
                    ForEach(AppLanguage.allCases, id: \.self) { lang in
                        Text(lang.label).tag(lang)
                    }
                }
                .pickerStyle(.menu)
                if editAppLanguage != appSettingsService.launchAppLanguage {
                    Text(L10n.settingsLanguageRestartNote)
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }

            Section(L10n.settingsSectionToolPaths) {
                LabeledContent("uv") {
                    TextField("", text: $editUvPath)
                        .textFieldStyle(.roundedBorder)
                }
                LabeledContent("mlx_lm.server") {
                    TextField("", text: $editMlxVenvPath)
                        .textFieldStyle(.roundedBorder)
                }
            }

            Section(L10n.settingsSectionMenuBar) {
                Picker(L10n.settingsMenuBarDisplayMode, selection: $editStatusBarDisplayMode) {
                    ForEach(StatusBarDisplayMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                Text(L10n.settingsMenuBarNote)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section(L10n.settingsSectionModelList) {
                Picker(L10n.settingsModelListSortOrder, selection: $editModelListSortOrder) {
                    ForEach(ModelListSortOrder.allCases, id: \.self) { order in
                        Text(order.label).tag(order)
                    }
                }
                .pickerStyle(.menu)
                Text(L10n.settingsModelListSortOrderNote)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section(L10n.settingsSectionChat) {
                Picker(L10n.settingsChatDefaultMode, selection: $editDefaultSessionMode) {
                    ForEach(SessionMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                Text(L10n.settingsChatDefaultModeNote)
                    .font(.caption)
                    .foregroundColor(.secondary)

                LabeledContent(L10n.settingsChatMaxToolRounds) {
                    HStack {
                        TextField("", value: $editMaxToolRounds, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                        Stepper("", value: $editMaxToolRounds, in: 1 ... 200, step: 1)
                            .labelsHidden()
                    }
                }
                Text(L10n.settingsChatMaxToolRoundsNote)
                    .font(.caption)
                    .foregroundColor(.secondary)

                Toggle(L10n.settingsChatAutoRAG, isOn: $editEnableCodeAutoRAG)
                Text(L10n.settingsChatAutoRAGNote)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section(L10n.settingsSectionWebSearch) {
                LabeledContent(L10n.settingsWebSearchAPIKey) {
                    HStack {
                        SecureField(hasStoredGeminiAPIKey ? L10n.settingsWebSearchAPIKeyStoredPlaceholder : L10n.commonPlaceholderUnset, text: $editGeminiAPIKey)
                            .textFieldStyle(.roundedBorder)
                        Button(L10n.commonSave) { saveAPIKey() }
                            .disabled(editGeminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button(L10n.commonDelete) { clearAPIKey() }
                            .disabled(!hasStoredGeminiAPIKey)
                    }
                }
                Text(apiKeyStatusText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(L10n.settingsWebSearchKeychainNote)
                    .font(.caption)
                    .foregroundColor(.secondary)

                LabeledContent(L10n.settingsWebSearchMaxCalls) {
                    HStack {
                        TextField("", value: $editWebSearchMaxCalls, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                        Stepper("", value: $editWebSearchMaxCalls, in: 0 ... 500, step: 1)
                            .labelsHidden()
                    }
                }
                Text(L10n.settingsWebSearchMaxCallsNote)
                    .font(.caption)
                    .foregroundColor(.secondary)

                LabeledContent(L10n.settingsWebSearchModel) {
                    TextField(AppSettings.defaultWebSearchModel, text: $editWebSearchModel)
                        .textFieldStyle(.roundedBorder)
                }
                Text(L10n.settingsWebSearchModelNote)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if let error = appSettingsService.lastError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundColor(.red)
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button(L10n.commonReset) { loadSettings() }
                    Button(L10n.commonSave) { saveSettings() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { loadSettings() }
    }

    private var apiKeyStatusText: String {
        if hasStoredGeminiAPIKey {
            return L10n.settingsWebSearchStatusStored
        }
        if hasGeminiAPIKeyEnvVar {
            return L10n.settingsWebSearchStatusEnv
        }
        return L10n.settingsWebSearchStatusUnset
    }

    private func loadSettings() {
        editBaseDirectory = appSettingsService.settings.baseDirectory
        editUvPath = appSettingsService.settings.uvPath
        editMlxVenvPath = appSettingsService.settings.mlxVenvPath
        editStatusBarDisplayMode = appSettingsService.settings.statusBarDisplayMode
        editAppLanguage = appSettingsService.settings.appLanguage
        editModelListSortOrder = appSettingsService.settings.modelListSortOrder
        editMaxToolRounds = appSettingsService.settings.maxToolRounds
        editEnableCodeAutoRAG = appSettingsService.settings.enableCodeAutoRAG
        editDefaultSessionMode = appSettingsService.settings.defaultSessionMode
        editWebSearchMaxCalls = appSettingsService.settings.webSearchMaxCallsPerSession
        editWebSearchModel = appSettingsService.settings.webSearchModel
        editGeminiAPIKey = ""
        refreshAPIKeyStatus()
    }

    private func saveSettings() {
        // Validate the model name before the other fields. If invalid, set
        // lastError and abort the save itself, leaving no bad values on disk or
        // in memory.
        let trimmedModel = editWebSearchModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel: String
        if trimmedModel.isEmpty {
            // Saving a blank is treated as intent to "revert to default".
            resolvedModel = AppSettings.defaultWebSearchModel
        } else if BuiltinWebSearchTool.isValidModelName(trimmedModel) {
            resolvedModel = trimmedModel
        } else {
            appSettingsService.lastError = L10n.settingsWebSearchErrorInvalidModel(trimmedModel)
            return
        }

        appSettingsService.settings.baseDirectory = editBaseDirectory
        appSettingsService.settings.uvPath = editUvPath
        appSettingsService.settings.mlxVenvPath = editMlxVenvPath
        appSettingsService.settings.statusBarDisplayMode = editStatusBarDisplayMode
        appSettingsService.settings.appLanguage = editAppLanguage
        appSettingsService.settings.modelListSortOrder = editModelListSortOrder
        // Clamp to at least 1 to avoid getting stuck on a bad value. The upper bound is 200 on the UI Stepper.
        let clampedMaxToolRounds = max(1, editMaxToolRounds)
        appSettingsService.settings.maxToolRounds = clampedMaxToolRounds
        appSettingsService.settings.enableCodeAutoRAG = editEnableCodeAutoRAG
        appSettingsService.settings.defaultSessionMode = editDefaultSessionMode
        // Allow 0 to keep the option of "temporarily disabling web_search".
        // The upper bound is 500 on the Stepper.
        let clampedWebSearchMaxCalls = max(0, editWebSearchMaxCalls)
        appSettingsService.settings.webSearchMaxCallsPerSession = clampedWebSearchMaxCalls
        appSettingsService.settings.webSearchModel = resolvedModel
        appSettingsService.save()
        // Mirror the language choice into UserDefaults AppleLanguages. Takes effect
        // on the next app restart (the restart note is shown in the Language section
        // whenever the selection differs from the launch-time language).
        appSettingsService.applyAppLanguageToUserDefaults()
        // Write the normalized / clamped values back to UI state. Prevents the
        // mismatch where, on entering a negative or empty value, "it was saved
        // but the TextField still shows the old input".
        editMaxToolRounds = clampedMaxToolRounds
        editWebSearchMaxCalls = clampedWebSearchMaxCalls
        editWebSearchModel = resolvedModel
    }

    private func saveAPIKey() {
        let trimmed = editGeminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let success = KeychainService.set(trimmed, for: .geminiAPIKey)
        if success {
            editGeminiAPIKey = ""
            appSettingsService.lastError = nil
        } else {
            appSettingsService.lastError = L10n.settingsWebSearchErrorKeychainSave
        }
        refreshAPIKeyStatus()
    }

    private func clearAPIKey() {
        let success = KeychainService.delete(.geminiAPIKey)
        if success {
            editGeminiAPIKey = ""
            appSettingsService.lastError = nil
        } else {
            appSettingsService.lastError = L10n.settingsWebSearchErrorKeychainDelete
        }
        refreshAPIKeyStatus()
    }

    private func refreshAPIKeyStatus() {
        hasStoredGeminiAPIKey = KeychainService.has(.geminiAPIKey)
        let envValue = ProcessInfo.processInfo.environment["GEMINI_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        hasGeminiAPIKeyEnvVar = !envValue.isEmpty
    }

    private func selectDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            editBaseDirectory = url.path
        }
    }
}
