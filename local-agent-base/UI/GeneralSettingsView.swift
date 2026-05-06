import SwiftUI

struct GeneralSettingsView: View {
    @ObservedObject var appSettingsService: AppSettingsService

    @State private var editBaseDirectory: String = ""
    @State private var editUvPath: String = ""
    @State private var editMlxVenvPath: String = ""
    @State private var editStatusBarDisplayMode: StatusBarDisplayMode = .iconOnly
    @State private var editMaxToolRounds: Int = AppSettings.defaultMaxToolRounds
    @State private var editEnableCodeAutoRAG: Bool = AppSettings.defaultEnableCodeAutoRAG
    @State private var editDefaultSessionMode: SessionMode = AppSettings.defaultDefaultSessionMode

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

            Section("メニューバー表示") {
                Picker("表示モード", selection: $editStatusBarDisplayMode) {
                    ForEach(StatusBarDisplayMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                Text("画面が狭くてアイコンが隠れる場合は「アイコンのみ」を推奨")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("チャット") {
                Picker("新規セッションの既定モード", selection: $editDefaultSessionMode) {
                    ForEach(SessionMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                Text("「+ 新規」で作成するセッションに最初に適用されるモード。最初の発言前なら個別セッションでいつでも切り替えられる。発言開始後はプロンプトキャッシュ保護のためロックされる。")
                    .font(.caption)
                    .foregroundColor(.secondary)

                LabeledContent("ツール呼び出し上限 / ターン") {
                    HStack {
                        TextField("", value: $editMaxToolRounds, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                        Stepper("", value: $editMaxToolRounds, in: 1 ... 200, step: 1)
                            .labelsHidden()
                    }
                }
                Text("1 ターン中に LLM がツールを呼び出せる最大回数。上限に達するとチャットが自動停止し、「続けて」ボタンで再開できる。長い作業を任せたいなら 50〜100 程度に上げる。")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Toggle("コード Auto-RAG 注入", isOn: $editEnableCodeAutoRAG)
                Text("ユーザー発話に対して semantic_search を自動実行し、関連コードチャンクを system message として LLM に渡す。LLM がツールで探索する手数を減らせる。意味検索インデックスが必要 (サーバー管理タブからインデックス作成)。")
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
        editStatusBarDisplayMode = appSettingsService.settings.statusBarDisplayMode
        editMaxToolRounds = appSettingsService.settings.maxToolRounds
        editEnableCodeAutoRAG = appSettingsService.settings.enableCodeAutoRAG
        editDefaultSessionMode = appSettingsService.settings.defaultSessionMode
    }

    private func saveSettings() {
        appSettingsService.settings.baseDirectory = editBaseDirectory
        appSettingsService.settings.uvPath = editUvPath
        appSettingsService.settings.mlxVenvPath = editMlxVenvPath
        appSettingsService.settings.statusBarDisplayMode = editStatusBarDisplayMode
        // 異常値で詰まないよう 1 以上にクランプ。上限は UI の Stepper 側で 200。
        appSettingsService.settings.maxToolRounds = max(1, editMaxToolRounds)
        appSettingsService.settings.enableCodeAutoRAG = editEnableCodeAutoRAG
        appSettingsService.settings.defaultSessionMode = editDefaultSessionMode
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
