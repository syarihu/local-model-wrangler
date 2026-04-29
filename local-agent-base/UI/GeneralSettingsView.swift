import SwiftUI

struct GeneralSettingsView: View {
    @ObservedObject var appSettingsService: AppSettingsService
    @ObservedObject var processManager: ProcessManager

    @State private var editBaseDirectory: String = ""
    @State private var editUvPath: String = ""
    @State private var editMlxVenvPath: String = ""

    var body: some View {
        Form {
            Section("ベースディレクトリ") {
                LabeledContent("パス") {
                    HStack {
                        TextField("", text: $editBaseDirectory)
                            .textFieldStyle(.roundedBorder)
                        Button("参照...") {
                            selectDirectory()
                        }
                    }
                }
                Text("設定ファイル、リポジトリ、ログ等を格納するディレクトリ")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("ツールパス") {
                LabeledContent("uv") {
                    TextField("", text: $editUvPath)
                        .textFieldStyle(.roundedBorder)
                }
                LabeledContent("mlx_lm.server") {
                    TextField("", text: $editMlxVenvPath)
                        .textFieldStyle(.roundedBorder)
                }
            }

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

            if let error = appSettingsService.lastError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundColor(.red)
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("リセット") { loadSettings() }
                    Button("保存") { saveSettings() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { loadSettings() }
    }

    private func loadSettings() {
        editBaseDirectory = appSettingsService.settings.baseDirectory
        editUvPath = appSettingsService.settings.uvPath
        editMlxVenvPath = appSettingsService.settings.mlxVenvPath
    }

    private func saveSettings() {
        appSettingsService.settings.baseDirectory = editBaseDirectory
        appSettingsService.settings.uvPath = editUvPath
        appSettingsService.settings.mlxVenvPath = editMlxVenvPath
        appSettingsService.save()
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
