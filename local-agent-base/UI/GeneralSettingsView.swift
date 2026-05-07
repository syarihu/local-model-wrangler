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
    @State private var editWebSearchMaxCalls: Int = AppSettings.defaultWebSearchMaxCallsPerSession
    @State private var editWebSearchModel: String = AppSettings.defaultWebSearchModel
    /// 入力中の API キー。空文字 = 「ユーザーが触っていない」状態として扱い、
    /// 保存ボタンでは Keychain を上書きしない。明示的なクリア操作は専用ボタンで
    /// 行うことで、誤って空白を保存して既存キーを潰す事故を避ける。
    @State private var editGeminiAPIKey: String = ""
    @State private var hasStoredGeminiAPIKey: Bool = false
    @State private var hasGeminiAPIKeyEnvVar: Bool = false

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

            Section("Web 検索 (Gemini grounding)") {
                LabeledContent("Gemini API キー") {
                    HStack {
                        SecureField(hasStoredGeminiAPIKey ? "••••••• (保存済み)" : "未設定", text: $editGeminiAPIKey)
                            .textFieldStyle(.roundedBorder)
                        Button("保存") { saveAPIKey() }
                            .disabled(editGeminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("削除") { clearAPIKey() }
                            .disabled(!hasStoredGeminiAPIKey)
                    }
                }
                Text(apiKeyStatusText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(
                    "キーは macOS Keychain (login) に保存される。"
                        + "settings.yaml には書き出さないので dotfiles 同期にも漏れない。"
                        + "Keychain が空なら環境変数 `GEMINI_API_KEY` にフォールバックする。"
                        + "Keychain Access.app から手動で消すことも可能。"
                )
                .font(.caption)
                .foregroundColor(.secondary)

                LabeledContent("セッション内の検索回数上限") {
                    HStack {
                        TextField("", value: $editWebSearchMaxCalls, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                        Stepper("", value: $editWebSearchMaxCalls, in: 0 ... 500, step: 1)
                            .labelsHidden()
                    }
                }
                Text(
                    "1 セッションで web_search ツールを呼び出せる回数。"
                        + "LLM のループ暴走で API 課金が嵩むのを防ぐ。"
                        + "0 にすると web_search を実質無効化できる。"
                        + "カウンタはアプリ再起動でリセットされる。"
                )
                .font(.caption)
                .foregroundColor(.secondary)

                LabeledContent("Gemini モデル") {
                    TextField(AppSettings.defaultWebSearchModel, text: $editWebSearchModel)
                        .textFieldStyle(.roundedBorder)
                }
                Text(
                    "default は `gemini-2.5-flash` (公式の grounding 対応モデル)。"
                        + "Free tier だとモデル全体の RPD が厳しく、grounding 専用の "
                        + "free 枠も実質使えないため、実用的に回すなら AI Studio で "
                        + "billing を有効化して Tier 1+ にするのが無難。"
                        + "preview モデル (`*-preview`) は grounding の free 枠対象外で "
                        + "早期に 429 が返るケースが観測されているので注意。"
                        + "grounding 未対応モデルでも UNGROUNDED 警告付きで返るので壊れはしない。"
                        + "許可文字は英数字・ハイフン・ピリオド・アンダースコアのみ。"
                )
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

    private var apiKeyStatusText: String {
        if hasStoredGeminiAPIKey {
            return "状態: Keychain に保存済み (環境変数より優先される)"
        }
        if hasGeminiAPIKeyEnvVar {
            return "状態: Keychain は未保存。環境変数 GEMINI_API_KEY を使用中。"
        }
        return "状態: 未設定。web_search を呼び出すとエラーになる。"
    }

    private func loadSettings() {
        editBaseDirectory = appSettingsService.settings.baseDirectory
        editUvPath = appSettingsService.settings.uvPath
        editMlxVenvPath = appSettingsService.settings.mlxVenvPath
        editStatusBarDisplayMode = appSettingsService.settings.statusBarDisplayMode
        editMaxToolRounds = appSettingsService.settings.maxToolRounds
        editEnableCodeAutoRAG = appSettingsService.settings.enableCodeAutoRAG
        editDefaultSessionMode = appSettingsService.settings.defaultSessionMode
        editWebSearchMaxCalls = appSettingsService.settings.webSearchMaxCallsPerSession
        editWebSearchModel = appSettingsService.settings.webSearchModel
        editGeminiAPIKey = ""
        refreshAPIKeyStatus()
    }

    private func saveSettings() {
        // モデル名は他フィールドより先に検証する。不正なら lastError を出して
        // save 自体を中断 — disk と memory に変な値を残さない。
        let trimmedModel = editWebSearchModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel: String
        if trimmedModel.isEmpty {
            // 空欄保存は「default に戻したい」意思表示として扱う。
            resolvedModel = AppSettings.defaultWebSearchModel
        } else if BuiltinWebSearchTool.isValidModelName(trimmedModel) {
            resolvedModel = trimmedModel
        } else {
            appSettingsService.lastError = "Gemini モデル名 '\(trimmedModel)' に許可されない文字が含まれています "
                + "(英数字・ハイフン・ピリオド・アンダースコアのみ、64 字以内)。"
            return
        }

        appSettingsService.settings.baseDirectory = editBaseDirectory
        appSettingsService.settings.uvPath = editUvPath
        appSettingsService.settings.mlxVenvPath = editMlxVenvPath
        appSettingsService.settings.statusBarDisplayMode = editStatusBarDisplayMode
        // 異常値で詰まないよう 1 以上にクランプ。上限は UI の Stepper 側で 200。
        let clampedMaxToolRounds = max(1, editMaxToolRounds)
        appSettingsService.settings.maxToolRounds = clampedMaxToolRounds
        appSettingsService.settings.enableCodeAutoRAG = editEnableCodeAutoRAG
        appSettingsService.settings.defaultSessionMode = editDefaultSessionMode
        // 0 を許容することで「web_search を一時的に無効化」できる運用を残す。
        // 上限は Stepper 側で 500。
        let clampedWebSearchMaxCalls = max(0, editWebSearchMaxCalls)
        appSettingsService.settings.webSearchMaxCallsPerSession = clampedWebSearchMaxCalls
        appSettingsService.settings.webSearchModel = resolvedModel
        appSettingsService.save()
        // 正規化 / クランプ後の値を UI state に書き戻す。負数や空文字を入力した
        // 際に「保存はされたが TextField の表示はそのまま」というズレを防ぐ。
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
            appSettingsService.lastError = "Gemini API キーの Keychain 保存に失敗しました"
        }
        refreshAPIKeyStatus()
    }

    private func clearAPIKey() {
        let success = KeychainService.delete(.geminiAPIKey)
        if success {
            editGeminiAPIKey = ""
            appSettingsService.lastError = nil
        } else {
            appSettingsService.lastError = "Gemini API キーの Keychain 削除に失敗しました"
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
