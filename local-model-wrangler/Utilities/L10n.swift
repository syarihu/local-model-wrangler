import Foundation

/// Single entry point for user-facing localized strings in the macOS app.
///
/// Why a helper instead of `Text("literal")` everywhere:
/// - The app's strings are migrated to **semantic keys** (e.g. `"settings.tab.server"`),
///   so we never rely on a literal doubling as a key.
/// - Many display strings do **not** auto-localize: `NSMenu` / `NSMenuItem` titles
///   (AppKit `title:` is a plain `String`), `Text(someVariable)`, enum `label` /
///   `displayName`, and service-layer `lastError` text. Routing all of them through
///   `L10n` gives one consistent, testable path.
///
/// Resolution goes through `Bundle.main`, because `build.sh` copies the `.lproj`
/// folders directly into `<App>.app/Contents/Resources/` (not a SwiftPM resource
/// bundle).
///
/// Convention: add a typed accessor per key, grouped by feature, with an English
/// doc comment so the call site stays readable even though the literal text lives
/// in `Localizable.strings` (or `Localizable.stringsdict` for plural-aware keys).
enum L10n {
    /// Locale used to expand format strings, derived from the localization the
    /// bundle actually resolved rather than from `Locale.current`.
    ///
    /// Why not `Locale.current`: it follows the system *region*, so on a Japanese
    /// Mac it stays `ja_JP` even when the user picks English in settings (which
    /// only rewrites `AppleLanguages`). Japanese has a single plural category, so
    /// the English `.stringsdict` entries would resolve to `other` for every count
    /// and render "1 lines". The region is kept for number formatting.
    private static let formattingLocale: Locale = {
        guard let language = Bundle.main.preferredLocalizations.first else { return .current }
        guard let region = Locale.current.region?.identifier else {
            return Locale(identifier: language)
        }
        return Locale(identifier: "\(language)_\(region)")
    }()

    /// Look up a localized string for a semantic key from the main bundle.
    /// Returns the key itself if missing (Foundation's default), which surfaces
    /// untranslated keys loudly during development.
    static func string(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: nil, table: nil)
    }

    /// Look up a localized format string and apply arguments.
    /// Use for interpolated text (e.g. counts); the format string lives in the
    /// catalog so positional specifiers can be reordered per language, and plural
    /// keys in `Localizable.stringsdict` expand their `%#@…@` variables here.
    static func string(_ key: String, _ arguments: CVarArg...) -> String {
        let format = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
        return String(format: format, locale: formattingLocale, arguments: arguments)
    }

    // MARK: - Keys

    // Typed accessors are added per feature as strings are migrated.
    // Example shape:
    //   /// New (start a new chat session)
    //   static var chatNewSession: String { string("chat.new_session") }

    /// Application display name.
    static var appName: String {
        string("app.name")
    }

    // MARK: Common (reusable labels)

    /// Button: cancel the current action.
    static var commonCancel: String {
        string("common.cancel")
    }

    /// Button: delete.
    static var commonDelete: String {
        string("common.delete")
    }

    /// Button: duplicate.
    static var commonDuplicate: String {
        string("common.duplicate")
    }

    /// Button: save.
    static var commonSave: String {
        string("common.save")
    }

    /// Button: reset to the last loaded values.
    static var commonReset: String {
        string("common.reset")
    }

    /// Button: add.
    static var commonAdd: String {
        string("common.add")
    }

    /// Alert title: generic error.
    static var commonError: String {
        string("common.error")
    }

    /// Placeholder for an optional field with no value set.
    static var commonPlaceholderUnset: String {
        string("common.placeholder.unset")
    }

    /// Placeholder indicating the server default will be used.
    static var commonPlaceholderDefault: String {
        string("common.placeholder.default")
    }

    // MARK: Settings tabs (SettingsFormView)

    /// Tab label: server management.
    static var settingsTabServer: String {
        string("settings.tab.server")
    }

    /// Tab label: chat.
    static var settingsTabChat: String {
        string("settings.tab.chat")
    }

    /// Tab label: model settings.
    static var settingsTabModel: String {
        string("settings.tab.model")
    }

    // MARK: Model settings (SettingsFormView)

    /// Section header for the basic model settings.
    static var modelSectionBasic: String {
        string("model.section.basic")
    }

    /// Field label: the model's unique identifier.
    static var modelFieldID: String {
        string("model.field.id")
    }

    /// Field label: the model's display name.
    static var modelFieldName: String {
        string("model.field.name")
    }

    /// Field label: the model's alias.
    static var modelFieldAlias: String {
        string("model.field.alias")
    }

    /// Field label: the inference backend selector (llama.cpp / mlx).
    static var modelFieldBackend: String {
        string("model.field.backend")
    }

    /// Caption: switching backend hides the other backend's fields but keeps their YAML values.
    static var modelBackendSwitchNote: String {
        string("model.backend.switch_note")
    }

    // MARK: Model list & CRUD (SettingsFormView)

    /// Badge: this model is the one currently in use.
    static var modelListInUse: String {
        string("model.list.in_use")
    }

    /// Tooltip: add a model.
    static var modelActionAddHelp: String {
        string("model.action.add.help")
    }

    /// Tooltip: duplicate the model.
    static var modelActionDuplicateHelp: String {
        string("model.action.duplicate.help")
    }

    /// Tooltip: delete the model.
    static var modelActionDeleteHelp: String {
        string("model.action.delete.help")
    }

    /// Tooltip: open the models folder in Finder.
    static var modelActionOpenFolderHelp: String {
        string("model.action.open_folder.help")
    }

    /// Button: reveal the model file in Finder.
    static var modelActionOpenInFinder: String {
        string("model.action.open_in_finder")
    }

    /// Alert title: confirm deleting a model.
    static var modelDeleteConfirmTitle: String {
        string("model.delete.confirm_title")
    }

    /// Alert message: confirm deleting the named model. `%@` is the model name.
    static func modelDeleteConfirmMessage(_ name: String) -> String {
        string("model.delete.confirm_message", name)
    }

    /// Empty state title: prompt to pick a model.
    static var modelEmptyTitle: String {
        string("model.empty.title")
    }

    /// Empty state description: pick a model from the list.
    static var modelEmptyDescription: String {
        string("model.empty.description")
    }

    /// Error: duplicating the model failed.
    static var modelErrorDuplicateFailed: String {
        string("model.error.duplicate_failed")
    }

    /// Error: deleting the model failed.
    static var modelErrorDeleteFailed: String {
        string("model.error.delete_failed")
    }

    /// Error: adding the model failed.
    static var modelErrorAddFailed: String {
        string("model.error.add_failed")
    }

    /// Error: the ID field is empty.
    static var modelErrorIDEmpty: String {
        string("model.error.id_empty")
    }

    /// Error: the ID already exists. `%@` is the offending ID.
    static func modelErrorIDExists(_ id: String) -> String {
        string("model.error.id_exists", id)
    }

    /// Error: saving the model failed.
    static var modelErrorSaveFailed: String {
        string("model.error.save_failed")
    }

    // MARK: Model edit form — sections & fields (SettingsFormView)

    /// Section header: model file location.
    static var modelSectionLocation: String {
        string("model.section.location")
    }

    /// Section header: context & batch settings.
    static var modelSectionContextBatch: String {
        string("model.section.context_batch")
    }

    /// Section header: KV cache settings.
    static var modelSectionKVCache: String {
        string("model.section.kv_cache")
    }

    /// Section header: server behavior settings.
    static var modelSectionServerBehavior: String {
        string("model.section.server_behavior")
    }

    /// Section header: speculative decoding (MTP) settings.
    static var modelSectionSpeculative: String {
        string("model.section.speculative")
    }

    /// Section header: sampler settings.
    static var modelSectionSampler: String {
        string("model.section.sampler")
    }

    /// Section header: launch command preview.
    static var modelSectionPreview: String {
        string("model.section.preview")
    }

    /// Field label: filesystem path to the model.
    static var modelFieldPath: String {
        string("model.field.path")
    }

    /// Field label: HuggingFace repository.
    static var modelFieldHFRepo: String {
        string("model.field.hf_repo")
    }

    /// Field label: chat template file.
    static var modelFieldChatTemplateFile: String {
        string("model.field.chat_template_file")
    }

    /// Field label: context size (ctx_size).
    static var modelFieldCtxSize: String {
        string("model.field.ctx_size")
    }

    /// Field label: batch size (batch_size).
    static var modelFieldBatchSize: String {
        string("model.field.batch_size")
    }

    /// Field label: micro-batch size (ubatch_size).
    static var modelFieldUbatchSize: String {
        string("model.field.ubatch_size")
    }

    /// Field label: GPU layers (ngl).
    static var modelFieldNgl: String {
        string("model.field.ngl")
    }

    /// Placeholder: micro-batch defaults to the batch size.
    static var modelPlaceholderSameAsBatch: String {
        string("model.placeholder.same_as_batch")
    }

    /// Caption: explains the cache_ram (checkpoint RAM cap) field.
    static var modelCacheRamNote: String {
        string("model.cache_ram.note")
    }

    /// Caption: explains the spec_draft_n_max behavior.
    static var modelSpecDraftNote: String {
        string("model.spec_draft.note")
    }

    /// Caption: explains the ngram_mod behavior.
    static var modelSpecNgramNote: String {
        string("model.spec_ngram.note")
    }

    /// Caption: explains the logit_bias text format.
    static var modelLogitBiasNote: String {
        string("model.logit_bias.note")
    }

    // MARK: Add model sheet (SettingsFormView)

    /// Sheet title: add a new model.
    static var modelAddTitle: String {
        string("model.add.title")
    }

    // MARK: Session mode labels (SessionMode.label — UI display only)

    /// Session mode: explore (read-only).
    static var sessionModeExplore: String {
        string("session.mode.explore")
    }

    /// Session mode: edit (read + write).
    static var sessionModeEdit: String {
        string("session.mode.edit")
    }

    /// Session mode: command.
    static var sessionModeCommand: String {
        string("session.mode.command")
    }

    /// Session mode: auto-command.
    static var sessionModeAuto: String {
        string("session.mode.auto")
    }

    // MARK: Menu bar display mode labels (StatusBarDisplayMode.label)

    /// Menu bar mode: icon only.
    static var menubarModeIconOnly: String {
        string("menubar.mode.icon_only")
    }

    /// Menu bar mode: icon + status dot.
    static var menubarModeIconAndDot: String {
        string("menubar.mode.icon_and_dot")
    }

    /// Menu bar mode: icon + model name.
    static var menubarModeIconAndModelName: String {
        string("menubar.mode.icon_and_model_name")
    }

    // MARK: Menu bar menu items (StatusBarManager)

    /// Menu item: start the server.
    static var menubarStart: String {
        string("menubar.start")
    }

    /// Menu item: stop the server.
    static var menubarStop: String {
        string("menubar.stop")
    }

    /// Submenu title: MCP servers.
    static var menubarMCPServers: String {
        string("menubar.mcp_servers")
    }

    /// Menu item: open the chat.
    static var menubarChat: String {
        string("menubar.chat")
    }

    /// Menu item: open settings.
    static var menubarSettings: String {
        string("menubar.settings")
    }

    /// Menu item: quit the app.
    static var menubarQuit: String {
        string("menubar.quit")
    }

    // MARK: Server status labels (ServerStatus.label)

    /// Server status: stopped.
    static var statusStopped: String {
        string("status.stopped")
    }

    /// Server status: starting.
    static var statusStarting: String {
        string("status.starting")
    }

    /// Server status: running.
    static var statusRunning: String {
        string("status.running")
    }

    /// Server status: error.
    static var statusError: String {
        string("status.error")
    }

    // MARK: General settings — sections (GeneralSettingsView)

    /// Window title for the settings window (NSWindow.title; not auto-localized).
    static var settingsWindowTitle: String {
        string("settings.window.title")
    }

    /// Section header: base directory.
    static var settingsSectionBaseDir: String {
        string("settings.section.base_dir")
    }

    /// Section header: language.
    static var settingsSectionLanguage: String {
        string("settings.section.language")
    }

    /// Picker label: UI language.
    static var settingsLanguage: String {
        string("settings.language")
    }

    /// Language option: follow the system language.
    static var settingsLanguageSystem: String {
        string("settings.language.system")
    }

    /// Language option: English.
    static var settingsLanguageEnglish: String {
        string("settings.language.english")
    }

    /// Language option: Japanese.
    static var settingsLanguageJapanese: String {
        string("settings.language.japanese")
    }

    /// Caption: a language change takes effect after restarting the app.
    static var settingsLanguageRestartNote: String {
        string("settings.language.restart_note")
    }

    /// Section header: tool paths.
    static var settingsSectionToolPaths: String {
        string("settings.section.tool_paths")
    }

    /// Section header: menu bar display.
    static var settingsSectionMenuBar: String {
        string("settings.section.menu_bar")
    }

    /// Section header: chat.
    static var settingsSectionChat: String {
        string("settings.section.chat")
    }

    /// Section header: web search (Gemini grounding).
    static var settingsSectionWebSearch: String {
        string("settings.section.web_search")
    }

    // MARK: General settings — fields & captions (GeneralSettingsView)

    /// Caption: explains what the base directory stores.
    static var settingsBaseDirNote: String {
        string("settings.base_dir.note")
    }

    /// Field label: menu bar display mode picker.
    static var settingsMenuBarDisplayMode: String {
        string("settings.menu_bar.display_mode")
    }

    /// Caption: recommends "Icon only" on narrow menu bars.
    static var settingsMenuBarNote: String {
        string("settings.menu_bar.note")
    }

    /// Section header: model list display.
    static var settingsSectionModelList: String {
        string("settings.section.model_list")
    }

    /// Field label: model list sort order picker.
    static var settingsModelListSortOrder: String {
        string("settings.model_list.sort_order")
    }

    /// Caption: explains the model list sort order.
    static var settingsModelListSortOrderNote: String {
        string("settings.model_list.sort_order_note")
    }

    // MARK: Model list sort order labels (ModelListSortOrder.label)

    /// Sort order: follow the order written in the config file.
    static var modelListSortConfigOrder: String {
        string("model_list.sort.config_order")
    }

    /// Sort order: alphabetical by display name.
    static var modelListSortAlphabetical: String {
        string("model_list.sort.alphabetical")
    }

    /// Field label: default session mode for new chats.
    static var settingsChatDefaultMode: String {
        string("settings.chat.default_mode")
    }

    /// Caption: explains the default-session-mode behavior.
    static var settingsChatDefaultModeNote: String {
        string("settings.chat.default_mode_note")
    }

    /// Field label: tool-call limit per turn.
    static var settingsChatMaxToolRounds: String {
        string("settings.chat.max_tool_rounds")
    }

    /// Caption: explains the tool-call limit per turn.
    static var settingsChatMaxToolRoundsNote: String {
        string("settings.chat.max_tool_rounds_note")
    }

    /// Toggle label: code Auto-RAG injection.
    static var settingsChatAutoRAG: String {
        string("settings.chat.auto_rag")
    }

    /// Caption: explains code Auto-RAG injection.
    static var settingsChatAutoRAGNote: String {
        string("settings.chat.auto_rag_note")
    }

    /// Field label: Gemini API key.
    static var settingsWebSearchAPIKey: String {
        string("settings.web_search.api_key")
    }

    /// SecureField placeholder shown when an API key is already stored.
    static var settingsWebSearchAPIKeyStoredPlaceholder: String {
        string("settings.web_search.api_key_stored_placeholder")
    }

    /// Status caption: API key stored in Keychain.
    static var settingsWebSearchStatusStored: String {
        string("settings.web_search.status_stored")
    }

    /// Status caption: using the environment variable.
    static var settingsWebSearchStatusEnv: String {
        string("settings.web_search.status_env")
    }

    /// Status caption: API key not set.
    static var settingsWebSearchStatusUnset: String {
        string("settings.web_search.status_unset")
    }

    /// Caption: explains Keychain storage and fallback for the API key.
    static var settingsWebSearchKeychainNote: String {
        string("settings.web_search.keychain_note")
    }

    /// Field label: web search call limit per session.
    static var settingsWebSearchMaxCalls: String {
        string("settings.web_search.max_calls")
    }

    /// Caption: explains the web search call limit per session.
    static var settingsWebSearchMaxCallsNote: String {
        string("settings.web_search.max_calls_note")
    }

    /// Field label: Gemini model name.
    static var settingsWebSearchModel: String {
        string("settings.web_search.model")
    }

    /// Caption: explains the Gemini model field and grounding tiers.
    static var settingsWebSearchModelNote: String {
        string("settings.web_search.model_note")
    }

    /// Error: the entered Gemini model name has disallowed characters. `%@` is the name.
    static func settingsWebSearchErrorInvalidModel(_ name: String) -> String {
        string("settings.web_search.error_invalid_model", name)
    }

    /// Error: saving the API key to the Keychain failed.
    static var settingsWebSearchErrorKeychainSave: String {
        string("settings.web_search.error_keychain_save")
    }

    /// Error: deleting the API key from the Keychain failed.
    static var settingsWebSearchErrorKeychainDelete: String {
        string("settings.web_search.error_keychain_delete")
    }

    // MARK: Common (added with GeneralSettingsView)

    /// Button: browse for a file/directory.
    static var commonBrowse: String {
        string("common.browse")
    }

    /// Generic field label: a filesystem path.
    static var commonPath: String {
        string("common.path")
    }

    // MARK: Service-layer errors surfaced in the UI (ConfigService.lastError)

    /// Error: loading the config file failed. `%@` is the system error detail.
    static func configErrorLoadFailed(_ detail: String) -> String {
        string("config.error.load_failed", detail)
    }

    /// Error: saving the config file failed. `%@` is the system error detail.
    static func configErrorSaveFailed(_ detail: String) -> String {
        string("config.error.save_failed", detail)
    }

    // MARK: Service-layer errors surfaced in the UI (AppSettingsService.lastError)

    /// Error: reading settings.yaml failed while writing bench_slug.
    static var settingsErrorBenchSlugReadFailed: String {
        string("settings.error.bench_slug_read_failed")
    }

    /// Error: parsing settings.yaml failed while writing bench_slug.
    static var settingsErrorBenchSlugParseFailed: String {
        string("settings.error.bench_slug_parse_failed")
    }

    /// Error: writing bench_slug to settings.yaml failed. `%@` is the system error detail.
    static func settingsErrorBenchSlugWriteFailed(_ detail: String) -> String {
        string("settings.error.bench_slug_write_failed", detail)
    }

    /// Error: loading settings failed. `%@` is the system error detail.
    static func settingsErrorLoadFailed(_ detail: String) -> String {
        string("settings.error.load_failed", detail)
    }

    /// Error: saving settings failed. `%@` is the system error detail.
    static func settingsErrorSaveFailed(_ detail: String) -> String {
        string("settings.error.save_failed", detail)
    }

    // MARK: Common (added with ChatView)

    /// Button: close a sheet / dialog.
    static var commonClose: String {
        string("common.close")
    }

    /// Button: open a chooser (file/folder picker).
    static var commonChoose: String {
        string("common.choose")
    }

    /// Generic field label: a name.
    static var commonName: String {
        string("common.name")
    }

    /// Button: edit.
    static var commonEdit: String {
        string("common.edit")
    }

    /// Button: start a server.
    static var commonStart: String {
        string("common.start")
    }

    /// Button: stop a server.
    static var commonStop: String {
        string("common.stop")
    }

    /// Button: retry the last action.
    static var commonRetry: String {
        string("common.retry")
    }

    /// Button: download.
    static var commonDownload: String {
        string("common.download")
    }

    /// Button: clone a repository.
    static var commonClone: String {
        string("common.clone")
    }

    /// Button: pull (git) a repository.
    static var commonPull: String {
        string("common.pull")
    }

    /// Button: copy to the pasteboard.
    static var commonCopy: String {
        string("common.copy")
    }

    /// Button label after copying succeeded.
    static var commonCopied: String {
        string("common.copied")
    }

    // MARK: Chat — session list & empty state (ChatView)

    /// Button: start a new chat session.
    static var chatSessionNew: String {
        string("chat.session.new")
    }

    /// Context menu item: regenerate the session title.
    static var chatSessionRegenerateTitle: String {
        string("chat.session.regenerate_title")
    }

    /// Empty state title shown when no session is selected.
    static var chatEmptyTitle: String {
        string("chat.empty.title")
    }

    /// Empty state description: prompt to start a chat.
    static var chatEmptyDescription: String {
        string("chat.empty.description")
    }

    // MARK: Chat — server status bar (ChatView)

    /// Status caption shown when the server is stopped.
    static var chatServerStoppedHint: String {
        string("chat.server.stopped_hint")
    }

    /// Tooltip for the font-scale indicator (zoom shortcuts).
    static var chatFontScaleHelp: String {
        string("chat.font_scale.help")
    }

    // MARK: Chat — mode bar (ChatView)

    /// Accessibility label for the session mode picker.
    static var chatModePicker: String {
        string("chat.mode.picker")
    }

    /// Tooltip: mode is locked after the first message.
    static var chatModeLockedHelp: String {
        string("chat.mode.locked_help")
    }

    /// Tooltip: choose the LLM's allowed operation range.
    static var chatModeHelp: String {
        string("chat.mode.help")
    }

    /// Button: open a new session with the current mode.
    static var chatModeNewWithMode: String {
        string("chat.mode.new_with_mode")
    }

    /// Tooltip: blocked because a tool call is awaiting approval.
    static var chatModeNewBlockedPendingHelp: String {
        string("chat.mode.new_blocked_pending_help")
    }

    /// Tooltip: open and switch to a new session.
    static var chatModeNewSessionHelp: String {
        string("chat.mode.new_session_help")
    }

    /// Caption: mode/targets locked after the first message.
    static var chatModeLockedNote: String {
        string("chat.mode.locked_note")
    }

    // MARK: Chat — auto-command mode warning & confirmation (ChatView)

    /// Persistent banner shown in auto-command mode.
    static var chatAutoWarningBanner: String {
        string("chat.auto.warning_banner")
    }

    /// Alert title: confirm switching to auto mode.
    static var chatAutoConfirmTitle: String {
        string("chat.auto.confirm_title")
    }

    /// Alert button: confirm the switch to auto mode.
    static var chatAutoConfirmSwitch: String {
        string("chat.auto.confirm_switch")
    }

    /// Alert message: explains auto mode's risks.
    static var chatAutoConfirmMessage: String {
        string("chat.auto.confirm_message")
    }

    // MARK: Chat — target bar (ChatView)

    /// Tooltip: targets locked while a benchmark runs.
    static var chatTargetLockedBench: String {
        string("chat.target.locked_bench")
    }

    /// Tooltip: targets locked after the first message.
    static var chatTargetLockedSession: String {
        string("chat.target.locked_session")
    }

    /// Menu item: clear the target selection.
    static var chatTargetClear: String {
        string("chat.target.clear")
    }

    /// Menu placeholder: no targets registered.
    static var chatTargetNoneRegistered: String {
        string("chat.target.none_registered")
    }

    /// Menu item: open the target management sheet.
    static var chatTargetManage: String {
        string("chat.target.manage")
    }

    /// Tooltip: manage targets.
    static var chatTargetManageHelp: String {
        string("chat.target.manage_help")
    }

    /// Target label when nothing is selected.
    static var chatTargetNone: String {
        string("chat.target.none")
    }

    /// Target label with extras. `%1$@` is the first name, `%2$lld` the remaining count.
    static func chatTargetMore(_ name: String, _ count: Int) -> String {
        string("chat.target.more", name, Int64(count))
    }

    // MARK: Chat — scroll to latest (ChatView)

    /// Button: jump to the latest message.
    static var chatScrollLatest: String {
        string("chat.scroll.latest")
    }

    // MARK: Chat — input area (ChatView)

    /// Placeholder shown when input is disabled during a benchmark.
    static var chatInputBenchDisabled: String {
        string("chat.input.bench_disabled")
    }

    /// Placeholder for the message input field.
    static var chatInputPlaceholder: String {
        string("chat.input.placeholder")
    }

    // MARK: Chat — turn chrome (ChatView)

    /// Banner: the tool-call limit was reached. `%lld` is the limit.
    static func chatTurnToolLimitReached(_ limit: Int) -> String {
        string("chat.turn.tool_limit_reached", Int64(limit))
    }

    /// Button: continue the conversation past the tool-call limit.
    static var chatTurnContinue: String {
        string("chat.turn.continue")
    }

    /// Live timer label. `%@` is the formatted elapsed time.
    static func chatTurnRunning(_ elapsed: String) -> String {
        string("chat.turn.running", elapsed)
    }

    /// Footer label for the finished turn. `%@` is the formatted total time.
    static func chatTurnTotal(_ elapsed: String) -> String {
        string("chat.turn.total", elapsed)
    }

    // MARK: Chat — exploration targets sheet (ChatView)

    /// Sheet title: manage exploration targets.
    static var chatTargetsManageTitle: String {
        string("chat.targets.manage_title")
    }

    /// Section header: registered targets.
    static var chatTargetsRegistered: String {
        string("chat.targets.registered")
    }

    /// Empty state: no targets registered yet.
    static var chatTargetsEmpty: String {
        string("chat.targets.empty")
    }

    /// Section header: add a new target.
    static var chatTargetsAddSection: String {
        string("chat.targets.add_section")
    }

    // MARK: Chat — tool call display (ChatView)

    /// Collapsed summary for multiple tool calls. `%1$@` is the names, `%2$lld` the count.
    static func chatToolCallsCount(_ body: String, _ count: Int) -> String {
        string("chat.tool.calls_count", body, Int64(count))
    }

    /// Label shown while a tool call is in progress.
    static var chatToolRunning: String {
        string("chat.tool.running")
    }

    /// Disclosure label: collapse the tool result.
    static var chatToolCollapse: String {
        string("chat.tool.collapse")
    }

    /// Disclosure label: the tool returned no result.
    static var chatToolNoResult: String {
        string("chat.tool.no_result")
    }

    /// Disclosure label: show the tool result. `%1$lld` lines, `%2$lld` chars.
    static func chatToolShowResult(_ lines: Int, _ chars: Int) -> String {
        string("chat.tool.show_result", Int64(lines), Int64(chars))
    }

    // MARK: Chat — thinking indicator (ChatView)

    /// Indicator label: the model is thinking.
    static var chatThinking: String {
        string("chat.thinking")
    }

    /// Indicator label after the wait threshold. `%.1f` is the elapsed seconds.
    static func chatThinkingPromptProcessing(_ seconds: Double) -> String {
        string("chat.thinking.prompt_processing", seconds)
    }

    // MARK: Chat — auto-retry recovery chip (ChatView)

    /// Chip label: the conversation auto-resumed.
    static var chatRecoveryLabel: String {
        string("chat.recovery.label")
    }

    /// Tooltip prefix: empty response detected. `%lld` is the round.
    static func chatRecoveryPrefix(_ round: Int) -> String {
        string("chat.recovery.prefix", Int64(round))
    }

    /// Recovery outcome: recovered to a final answer.
    static var chatRecoveryOutcomeFinalAnswer: String {
        string("chat.recovery.outcome.final_answer")
    }

    /// Recovery outcome: empty response again (recovery failed).
    static var chatRecoveryOutcomeEmptyAgain: String {
        string("chat.recovery.outcome.empty_again")
    }

    /// Recovery outcome: the turn was cancelled.
    static var chatRecoveryOutcomeCancelled: String {
        string("chat.recovery.outcome.cancelled")
    }

    /// Recovery outcome: ended with a communication error.
    static var chatRecoveryOutcomeError: String {
        string("chat.recovery.outcome.error")
    }

    /// Recovery outcome: reached the round limit.
    static var chatRecoveryOutcomeMaxRounds: String {
        string("chat.recovery.outcome.max_rounds")
    }

    /// Full tooltip with outcome. `%1$@` prefix, `%2$@` outcome, `%3$@` diagnostic id hint.
    static func chatRecoveryOutcomeLine(_ prefix: String, _ outcome: String, _ idHint: String) -> String {
        string("chat.recovery.outcome_line", prefix, outcome, idHint)
    }

    // MARK: Chat — title regeneration affordance (ChatView)

    /// Tooltip: regenerate the session title.
    static var chatTitleRegenerate: String {
        string("chat.title.regenerate")
    }

    /// Tooltip: regenerate queued until the auxiliary LLM starts.
    static var chatTitleRegenerateQueued: String {
        string("chat.title.regenerate_queued")
    }

    /// Tooltip: title generation failed; click to retry.
    static var chatTitleFailedHelp: String {
        string("chat.title.failed_help")
    }

    // MARK: Chat — auxiliary LLM status help (ChatView)

    /// Aux LLM status: waiting for a response.
    static var chatAuxWaiting: String {
        string("chat.aux.waiting")
    }

    /// Aux LLM status: starting.
    static var chatAuxStarting: String {
        string("chat.aux.starting")
    }

    /// Aux LLM status: downloading the model.
    static var chatAuxDownloading: String {
        string("chat.aux.downloading")
    }

    /// Aux LLM status: not enabled.
    static var chatAuxDisabled: String {
        string("chat.aux.disabled")
    }

    /// Aux LLM status: model not downloaded.
    static var chatAuxModelMissing: String {
        string("chat.aux.model_missing")
    }

    /// Aux LLM status: waiting to retry after repeated failures.
    static var chatAuxBackoff: String {
        string("chat.aux.backoff")
    }

    /// Aux LLM status: not running.
    static var chatAuxStopped: String {
        string("chat.aux.stopped")
    }

    // MARK: Chat — indexing banner (ChatView)

    /// Indexing headline for a named target. `%@` is the target name.
    static func chatIndexingNamed(_ name: String) -> String {
        string("chat.indexing.named", name)
    }

    /// Indexing headline without a named target.
    static var chatIndexingGeneric: String {
        string("chat.indexing.generic")
    }

    /// Indexing progress detail. `%1$lld` done, `%2$lld` total, `%3$lld` chunks, `%4$lld` percent.
    static func chatIndexingProgress(_ done: Int, _ total: Int, _ chunks: Int, _ percent: Int) -> String {
        string("chat.indexing.progress", Int64(done), Int64(total), Int64(chunks), Int64(percent))
    }

    // MARK: Chat — inline approval panel (ChatView)

    /// Button: deny the pending tool call.
    static var chatApprovalDeny: String {
        string("chat.approval.deny")
    }

    /// Button: deny with a reason.
    static var chatApprovalDenyWithReason: String {
        string("chat.approval.deny_with_reason")
    }

    /// Button: approve the pending tool call.
    static var chatApprovalApprove: String {
        string("chat.approval.approve")
    }

    /// Prompt above the denial-reason field.
    static var chatApprovalReasonPrompt: String {
        string("chat.approval.reason_prompt")
    }

    /// Placeholder for the denial-reason field.
    static var chatApprovalReasonPlaceholder: String {
        string("chat.approval.reason_placeholder")
    }

    /// Button: submit the denial with the entered reason.
    static var chatApprovalDenySubmit: String {
        string("chat.approval.deny_submit")
    }

    // MARK: Server management — empty state (ServerManagementView)

    /// Empty state title: no servers registered.
    static var serverEmptyTitle: String {
        string("server.empty.title")
    }

    /// Empty state description: how to register defaults.
    static var serverEmptyDescription: String {
        string("server.empty.description")
    }

    // MARK: Server management — header

    /// Sheet title / tooltip: preferences.
    static var serverPreferences: String {
        string("server.preferences")
    }

    // MARK: Server management — benchmark

    /// Alert title: benchmark complete.
    static var serverBenchDoneTitle: String {
        string("server.bench.done_title")
    }

    /// Alert title: benchmark complete with warnings.
    static var serverBenchDoneTitleWarning: String {
        string("server.bench.done_title_warning")
    }

    /// Button: reveal the result in Finder.
    static var serverBenchShowInFinder: String {
        string("server.bench.show_in_finder")
    }

    /// Message: the result file path. `%@` is the file name.
    static func serverBenchResultFile(_ fileName: String) -> String {
        string("server.bench.result_file", fileName)
    }

    /// Message: the benchmark completed (no result path).
    static var serverBenchCompleted: String {
        string("server.bench.completed")
    }

    /// Alert title: benchmark failed.
    static var serverBenchFailedTitle: String {
        string("server.bench.failed_title")
    }

    /// Button: abort the running benchmark.
    static var serverBenchCancel: String {
        string("server.bench.cancel")
    }

    /// Button: open the benchmark dialog.
    static var serverBenchLabel: String {
        string("server.bench.label")
    }

    /// Status: warming up.
    static var serverBenchWarmup: String {
        string("server.bench.warmup")
    }

    /// Status: benchmark progress. `%1$lld` current, `%2$lld` total.
    static func serverBenchProgress(_ current: Int, _ total: Int) -> String {
        string("server.bench.progress", Int64(current), Int64(total))
    }

    /// Status: analyzing results.
    static var serverBenchAnalyzing: String {
        string("server.bench.analyzing")
    }

    /// Tooltip: start the server first.
    static var serverBenchHelpStartServer: String {
        string("server.bench.help_start_server")
    }

    /// Tooltip: a chat is running.
    static var serverBenchHelpChatRunning: String {
        string("server.bench.help_chat_running")
    }

    /// Tooltip: indexing in progress.
    static var serverBenchHelpIndexing: String {
        string("server.bench.help_indexing")
    }

    /// Tooltip: incremental reindexing in progress.
    static var serverBenchHelpReindexing: String {
        string("server.bench.help_reindexing")
    }

    /// Tooltip: default benchmark help.
    static var serverBenchHelpDefault: String {
        string("server.bench.help_default")
    }

    // MARK: Server management — bulk actions

    /// Menu item: initialize default repositories.
    static var serverBulkInitialize: String {
        string("server.bulk.initialize")
    }

    /// Menu item: clone all repositories.
    static var serverBulkCloneAll: String {
        string("server.bulk.clone_all")
    }

    /// Menu item: start all servers.
    static var serverBulkStartAll: String {
        string("server.bulk.start_all")
    }

    /// Menu item: stop all servers.
    static var serverBulkStopAll: String {
        string("server.bulk.stop_all")
    }

    /// Menu label: bulk actions.
    static var serverBulkMenu: String {
        string("server.bulk.menu")
    }

    // MARK: Server management — sections

    /// Section header: LLM servers.
    static var serverSectionLLM: String {
        string("server.section.llm")
    }

    /// Section header: MCP servers.
    static var serverSectionMCP: String {
        string("server.section.mcp")
    }

    /// Section header: external MCP servers.
    static var serverSectionExternalMCP: String {
        string("server.section.external_mcp")
    }

    /// Section subtitle: external MCP transports.
    static var serverSectionExternalMCPSubtitle: String {
        string("server.section.external_mcp_subtitle")
    }

    /// Button: add an external MCP server.
    static var serverExternalAdd: String {
        string("server.external.add")
    }

    /// Empty state: no external MCP servers.
    static var serverExternalEmpty: String {
        string("server.external.empty")
    }

    // MARK: Server management — model picker

    /// Placeholder: select a model to launch.
    static var serverModelSelect: String {
        string("server.model.select")
    }

    // MARK: Server management — server cards

    /// Clone status: not cloned.
    static var serverCardNotCloned: String {
        string("server.card.not_cloned")
    }

    /// Clone status: cloning.
    static var serverCardCloning: String {
        string("server.card.cloning")
    }

    /// Clone status: cloned.
    static var serverCardCloned: String {
        string("server.card.cloned")
    }

    /// Hint: start from the menu bar.
    static var serverCardStartFromMenubar: String {
        string("server.card.start_from_menubar")
    }

    /// Hint: select a llama.cpp model.
    static var serverCardSelectLlamaCppModel: String {
        string("server.card.select_llamacpp_model")
    }

    /// Hint: select an MLX model.
    static var serverCardSelectMLXModel: String {
        string("server.card.select_mlx_model")
    }

    /// Status: mlx_lm not installed.
    static var serverCardNotInstalled: String {
        string("server.card.not_installed")
    }

    /// Status: mlx_lm installed.
    static var serverCardInstalled: String {
        string("server.card.installed")
    }

    /// Hint: set the venv path in general settings.
    static var serverCardSetVenvPath: String {
        string("server.card.set_venv_path")
    }

    // MARK: Server management — process toggles

    /// Toggle label: sandbox on.
    static var serverToggleSandboxOn: String {
        string("server.toggle.sandbox_on")
    }

    /// Toggle label: sandbox off.
    static var serverToggleSandboxOff: String {
        string("server.toggle.sandbox_off")
    }

    /// Tooltip: sandbox network restriction.
    static var serverToggleSandboxHelp: String {
        string("server.toggle.sandbox_help")
    }

    /// Tooltip: changeable only while stopped.
    static var serverToggleStoppedOnly: String {
        string("server.toggle.stopped_only")
    }

    /// Toggle label: proxy on.
    static var serverToggleProxyOn: String {
        string("server.toggle.proxy_on")
    }

    /// Toggle label: proxy off.
    static var serverToggleProxyOff: String {
        string("server.toggle.proxy_off")
    }

    /// Tooltip: proxy auto-start.
    static var serverToggleProxyHelp: String {
        string("server.toggle.proxy_help")
    }

    // MARK: Server management — repository edit sheet

    /// Alert title: confirm repository delete.
    static var serverRepoDeleteConfirmTitle: String {
        string("server.repo.delete_confirm_title")
    }

    /// Button: delete config only.
    static var serverRepoDeleteConfigOnly: String {
        string("server.repo.delete_config_only")
    }

    /// Button: delete files too.
    static var serverRepoDeleteWithFiles: String {
        string("server.repo.delete_with_files")
    }

    /// Alert message: confirm repository delete. `%@` is the name.
    static func serverRepoDeleteConfirmMessage(_ name: String) -> String {
        string("server.repo.delete_confirm_message", name)
    }

    /// Section: repository info.
    static var serverRepoSectionInfo: String {
        string("server.repo.section_info")
    }

    /// Field label: display name (server/repo).
    static var serverFieldDisplayName: String {
        string("server.field.display_name")
    }

    /// Field label: branch.
    static var serverRepoFieldBranch: String {
        string("server.repo.field_branch")
    }

    /// Field label: local path (optional).
    static var serverRepoFieldLocalPathOptional: String {
        string("server.repo.field_local_path_optional")
    }

    /// Field label: type.
    static var serverRepoFieldType: String {
        string("server.repo.field_type")
    }

    /// Toggle: has server config.
    static var serverRepoHasServerConfig: String {
        string("server.repo.has_server_config")
    }

    /// Section: clone.
    static var serverRepoSectionClone: String {
        string("server.repo.section_clone")
    }

    /// Field label: clone status.
    static var serverRepoFieldStatus: String {
        string("server.repo.field_status")
    }

    /// Field label: local path (value).
    static var serverRepoLocalPath: String {
        string("server.repo.local_path")
    }

    /// Section: build.
    static var serverRepoSectionBuild: String {
        string("server.repo.section_build")
    }

    /// Field label: build command.
    static var serverRepoFieldBuildCommand: String {
        string("server.repo.field_build_command")
    }

    /// Status: building.
    static var serverRepoBuilding: String {
        string("server.repo.building")
    }

    /// Button: build.
    static var serverRepoBuild: String {
        string("server.repo.build")
    }

    /// Section: server status.
    static var serverRepoSectionServerStatus: String {
        string("server.repo.section_server_status")
    }

    /// Section header: MLX proxy settings.
    static var serverRepoMLXProxySettings: String {
        string("server.repo.mlx_proxy_settings")
    }

    /// Section footer: MLX proxy explanation.
    static var serverRepoMLXProxyFooter: String {
        string("server.repo.mlx_proxy_footer")
    }

    /// Picker label: MLX proxy tool mode.
    static var serverRepoProxyToolMode: String {
        string("server.repo.proxy_tool_mode")
    }

    /// Toggle label: MLX proxy verbose logging.
    static var serverRepoProxyVerboseLog: String {
        string("server.repo.proxy_verbose_log")
    }

    /// Section: server settings.
    static var serverRepoSectionServerConfig: String {
        string("server.repo.section_server_config")
    }

    /// Field label: start command.
    static var serverRepoFieldStartCommand: String {
        string("server.repo.field_start_command")
    }

    /// Field label: working directory (optional).
    static var serverRepoFieldWorkingDirectory: String {
        string("server.repo.field_working_directory")
    }

    /// Field label: port.
    static var serverRepoFieldPort: String {
        string("server.repo.field_port")
    }

    /// Field label: transport.
    static var serverRepoFieldTransport: String {
        string("server.repo.field_transport")
    }

    /// Field label: health check URL (optional).
    static var serverRepoFieldHealthCheck: String {
        string("server.repo.field_healthcheck")
    }

    /// Field label: auto-start.
    static var serverRepoFieldAutoStart: String {
        string("server.repo.field_auto_start")
    }

    /// Section: environment variables.
    static var serverRepoSectionEnv: String {
        string("server.repo.section_env")
    }

    /// Field placeholder: env key.
    static var serverRepoFieldKey: String {
        string("server.repo.field_key")
    }

    /// Field placeholder: env value.
    static var serverRepoFieldValue: String {
        string("server.repo.field_value")
    }

    /// Section: build log.
    static var serverRepoSectionBuildLog: String {
        string("server.repo.section_build_log")
    }

    /// Section: server log.
    static var serverRepoSectionServerLog: String {
        string("server.repo.section_server_log")
    }

    // MARK: Server management — build diagnosis

    /// Diagnosis: Xcode path has a space.
    static var serverXcodeSpaceError: String {
        string("server.xcode.space_error")
    }

    /// Diagnosis detail: rebuild with a space-free Xcode. `%@` is the Xcode name.
    static func serverXcodeSpaceErrorDetail(_ name: String) -> String {
        string("server.xcode.space_error_detail", name)
    }

    /// Button: rebuild with DEVELOPER_DIR.
    static var serverXcodeRebuildWithDevDir: String {
        string("server.xcode.rebuild_with_devdir")
    }

    /// Alert title: confirm rebuild.
    static var serverXcodeRebuildConfirmTitle: String {
        string("server.xcode.rebuild_confirm_title")
    }

    /// Button: rebuild.
    static var serverXcodeRebuild: String {
        string("server.xcode.rebuild")
    }

    /// Alert message: rebuild with DEVELOPER_DIR. `%@` is the dev dir path.
    static func serverXcodeRebuildConfirmMessage(_ devDir: String) -> String {
        string("server.xcode.rebuild_confirm_message", devDir)
    }

    /// Diagnosis: a required build tool was not found.
    static var serverBuildMissingTool: String {
        string("server.build.missing_tool")
    }

    /// Hint: run the following command in Terminal.
    static var serverBuildRunInTerminal: String {
        string("server.build.run_in_terminal")
    }

    /// Button: copy the command.
    static var serverBuildCopyCommand: String {
        string("server.build.copy_command")
    }

    /// Diagnosis: uv is not installed.
    static var serverBuildUvNotInstalled: String {
        string("server.build.uv_not_installed")
    }

    /// Hint: install with the following command.
    static var serverBuildInstallWithCommand: String {
        string("server.build.install_with_command")
    }

    // MARK: Server management — add server sheet

    /// Sheet title: add a server.
    static var serverAddTitle: String {
        string("server.add.title")
    }

    /// Field label: branch (optional).
    static var serverAddFieldBranchOptional: String {
        string("server.add.field_branch_optional")
    }

    // MARK: Server management — external MCP card

    /// Status: disabled.
    static var serverMCPDisabled: String {
        string("server.mcp.disabled")
    }

    /// Status: connected with tool count. `%lld` is the tool count.
    static func serverMCPConnected(_ tools: Int) -> String {
        string("server.mcp.connected", Int64(tools))
    }

    /// Status: connection error.
    static var serverMCPConnectionError: String {
        string("server.mcp.connection_error")
    }

    /// Status: not connected.
    static var serverMCPNotConnected: String {
        string("server.mcp.not_connected")
    }

    /// Alert title: confirm external MCP delete.
    static var serverMCPDeleteConfirmTitle: String {
        string("server.mcp.delete_confirm_title")
    }

    /// Alert message: confirm external MCP delete. `%@` is the name.
    static func serverMCPDeleteConfirmMessage(_ name: String) -> String {
        string("server.mcp.delete_confirm_message", name)
    }

    /// Button: sign out (OAuth).
    static var serverMCPSignOut: String {
        string("server.mcp.sign_out")
    }

    /// Button: authenticate (OAuth).
    static var serverMCPAuthenticate: String {
        string("server.mcp.authenticate")
    }

    /// OAuth state: not authenticated.
    static var serverMCPAuthUnauthenticated: String {
        string("server.mcp.auth.unauthenticated")
    }

    /// OAuth state: authenticating.
    static var serverMCPAuthAuthenticating: String {
        string("server.mcp.auth.authenticating")
    }

    /// OAuth state: authenticated.
    static var serverMCPAuthAuthenticated: String {
        string("server.mcp.auth.authenticated")
    }

    /// OAuth state: needs re-authentication.
    static var serverMCPAuthNeedsReauth: String {
        string("server.mcp.auth.needs_reauth")
    }

    /// OAuth state: failed. `%@` is the error message.
    static func serverMCPAuthFailed(_ message: String) -> String {
        string("server.mcp.auth.failed", message)
    }

    // MARK: Server management — external MCP edit sheet

    /// Sheet title: add external MCP.
    static var serverMCPAddTitle: String {
        string("server.mcp.add_title")
    }

    /// Sheet title: edit external MCP.
    static var serverMCPEditTitle: String {
        string("server.mcp.edit_title")
    }

    /// Section: basic.
    static var serverMCPSectionBasic: String {
        string("server.mcp.section_basic")
    }

    /// Toggle: enabled.
    static var serverMCPEnabled: String {
        string("server.mcp.enabled")
    }

    /// Field label: URL with example.
    static var serverMCPFieldURL: String {
        string("server.mcp.field_url")
    }

    /// Field label: authentication.
    static var serverMCPFieldAuth: String {
        string("server.mcp.field_auth")
    }

    /// Field label: OAuth client_id.
    static var serverMCPFieldClientID: String {
        string("server.mcp.field_client_id")
    }

    /// Field label: OAuth scopes.
    static var serverMCPFieldScopes: String {
        string("server.mcp.field_scopes")
    }

    /// Caption: OAuth login note.
    static var serverMCPOAuthNote: String {
        string("server.mcp.oauth_note")
    }

    /// Section: headers.
    static var serverMCPSectionHeaders: String {
        string("server.mcp.section_headers")
    }

    /// Field label: stdio command with example.
    static var serverMCPFieldCommand: String {
        string("server.mcp.field_command")
    }

    /// Field label: stdio args.
    static var serverMCPFieldArgs: String {
        string("server.mcp.field_args")
    }

    // MARK: Server management — embedding / auxiliary status badges

    /// Status badge: not enabled.
    static var serverAuxStatusDisabled: String {
        string("server.aux.status.disabled")
    }

    /// Status badge: model not downloaded.
    static var serverAuxStatusModelMissing: String {
        string("server.aux.status.model_missing")
    }

    /// Status badge: downloading.
    static var serverAuxStatusDownloading: String {
        string("server.aux.status.downloading")
    }

    /// Status badge: download failed.
    static var serverAuxStatusDownloadFailed: String {
        string("server.aux.status.download_failed")
    }

    /// Status badge: waiting to retry (backoff).
    static var serverAuxStatusBackoff: String {
        string("server.aux.status.backoff")
    }

    /// Progress: download percentage. `%lld` is the percent.
    static func serverDownloadProgress(_ percent: Int) -> String {
        string("server.download_progress", Int64(percent))
    }

    // MARK: Server management — embedding (semantic search) card

    /// Card title: semantic search.
    static var serverEmbeddingTitle: String {
        string("server.embedding.title")
    }

    /// Picker label: GPU / CPU for the embedding server.
    static var serverEmbeddingDevice: String {
        string("server.embedding.device")
    }

    /// Tooltip: trade-off between GPU and CPU.
    static var serverEmbeddingDeviceHelp: String {
        string("server.embedding.device_help")
    }

    /// Button: open the index management sheet.
    static var serverEmbeddingIndex: String {
        string("server.embedding.index")
    }

    // MARK: Server management — shared card actions

    /// Button: enable (opens opt-in sheet).
    static var serverActionEnable: String {
        string("server.action.enable")
    }

    /// Button: disable.
    static var serverActionDisable: String {
        string("server.action.disable")
    }

    /// Button: delete the downloaded model file.
    static var serverActionDeleteModelFile: String {
        string("server.action.delete_model_file")
    }

    /// Button: restart the server.
    static var serverActionRestart: String {
        string("server.action.restart")
    }

    /// Button: retry now (reset backoff).
    static var serverActionRetryNow: String {
        string("server.action.retry_now")
    }

    // MARK: Server management — auxiliary (title generation) card

    /// Card title: title generation.
    static var serverAuxTitle: String {
        string("server.aux.title")
    }

    /// Subtitle when not started. `%@` is the model alias.
    static func serverAuxSubtitleNotStarted(_ alias: String) -> String {
        string("server.aux.subtitle_not_started", alias)
    }

    /// Backoff banner. `%@` is the countdown.
    static func serverAuxBackoffMessage(_ countdown: String) -> String {
        string("server.aux.backoff_message", countdown)
    }

    /// Backoff countdown: within a minute.
    static var serverAuxBackoffWithinMinute: String {
        string("server.aux.backoff_within_minute")
    }

    /// Backoff countdown: minutes. `%lld` is minutes.
    static func serverAuxBackoffMinutes(_ minutes: Int) -> String {
        string("server.aux.backoff_minutes", Int64(minutes))
    }

    /// Backoff countdown: hours. `%lld` is hours.
    static func serverAuxBackoffHours(_ hours: Int) -> String {
        string("server.aux.backoff_hours", Int64(hours))
    }

    /// Backoff countdown: hours + minutes. `%1$lld` hours, `%2$lld` minutes.
    static func serverAuxBackoffHoursMinutes(_ hours: Int, _ minutes: Int) -> String {
        string("server.aux.backoff_hours_minutes", Int64(hours), Int64(minutes))
    }

    // MARK: Server management — auxiliary opt-in sheet

    /// Sheet title: enable title generation.
    static var serverAuxOptinTitle: String {
        string("server.aux.optin_title")
    }

    /// Sheet description: title generation.
    static var serverAuxOptinDescription: String {
        string("server.aux.optin_description")
    }

    /// Field label: auxiliary LLM model.
    static var serverAuxModelLabel: String {
        string("server.aux.model_label")
    }

    /// Caption: auxiliary model download note.
    static var serverAuxModelNote: String {
        string("server.aux.model_note")
    }

    // MARK: Server management — opt-in shared buttons

    /// Button: don't use this feature.
    static var serverOptinDontUse: String {
        string("server.optin.dont_use")
    }

    /// Button: decide later.
    static var serverOptinLater: String {
        string("server.optin.later")
    }

    /// Button: enable and download.
    static var serverOptinEnableAndDownload: String {
        string("server.optin.enable_and_download")
    }

    // MARK: Server management — embedding opt-in sheet

    /// Sheet title: enable semantic search.
    static var serverEmbeddingOptinTitle: String {
        string("server.embedding.optin_title")
    }

    /// Sheet description: semantic search.
    static var serverEmbeddingOptinDescription: String {
        string("server.embedding.optin_description")
    }

    /// Field label: embedding model.
    static var serverEmbeddingModelLabel: String {
        string("server.embedding.model_label")
    }

    /// Caption: embedding model download note.
    static var serverEmbeddingModelNote: String {
        string("server.embedding.model_note")
    }

    // MARK: Server management — index management sheet

    /// Sheet title: semantic search index.
    static var serverIndexTitle: String {
        string("server.index.title")
    }

    /// Subtitle: chunk + target counts. `%1$lld` chunks, `%2$lld` targets.
    static func serverIndexSummary(_ chunks: Int, _ targets: Int) -> String {
        string("server.index.summary", Int64(chunks), Int64(targets))
    }

    /// Caption: total chunk count. `%lld` is the chunk count.
    static func serverIndexChunksCount(_ chunks: Int) -> String {
        string("server.index.chunks_count", Int64(chunks))
    }

    /// Status: incremental reindexing. `%@` is the target name.
    static func serverIndexReindexing(_ target: String) -> String {
        string("server.index.reindexing", target)
    }

    /// Status: file count. `%1$lld` done, `%2$lld` total.
    static func serverIndexFilesCount(_ done: Int, _ total: Int) -> String {
        string("server.index.files_count", Int64(done), Int64(total))
    }

    /// Status: last diff summary. `%1$@` relative time, `%2$lld` file count.
    static func serverIndexLastDiff(_ relativeTime: String, _ fileCount: Int) -> String {
        string("server.index.last_diff", relativeTime, Int64(fileCount))
    }

    /// Empty state: no exploration targets.
    static var serverIndexNoTargets: String {
        string("server.index.no_targets")
    }

    /// Hint: add targets from the chat tab.
    static var serverIndexAddFromChat: String {
        string("server.index.add_from_chat")
    }

    /// Button: reindex an already-indexed target.
    static var serverActionReindex: String {
        string("server.action.reindex")
    }

    /// Button: create an index for a target.
    static var serverActionCreateIndex: String {
        string("server.action.create_index")
    }

    /// Tooltip: remove from index.
    static var serverIndexRemoveHelp: String {
        string("server.index.remove_help")
    }

    /// Status: indexing a target. `%@` is the target name.
    static func serverIndexIndexingTarget(_ target: String) -> String {
        string("server.index.indexing_target", target)
    }

    /// Status: files + chunks. `%1$lld` done, `%2$lld` total, `%3$lld` chunks.
    static func serverIndexFilesChunks(_ done: Int, _ total: Int, _ chunks: Int) -> String {
        string("server.index.files_chunks", Int64(done), Int64(total), Int64(chunks))
    }

    /// Caption: how long indexing takes on the selected device.
    static func serverIndexEmbeddingNote(_ device: EmbeddingDevice) -> String {
        switch device {
        case .gpu: string("server.index.embedding_note_gpu")
        case .cpu: string("server.index.embedding_note_cpu")
        }
    }

    // MARK: Server management — global context (CLAUDE.md / AGENTS.md) sheet

    /// Sheet title: project instructions.
    static var serverGlobalTitle: String {
        string("server.global.title")
    }

    /// Sheet subtitle: preassembly injection.
    static var serverGlobalSubtitle: String {
        string("server.global.subtitle")
    }

    /// Status: indexing.
    static var serverGlobalIndexing: String {
        string("server.global.indexing")
    }

    /// Empty state: no project targets.
    static var serverGlobalNoTargets: String {
        string("server.global.no_targets")
    }

    /// Row label: global (~/.claude/).
    static var serverGlobalGlobalLabel: String {
        string("server.global.global_label")
    }

    // MARK: Log panel (LogPanelView)

    /// Panel title: logs.
    static var logTitle: String {
        string("log.title")
    }

    /// Log source: agent.
    static var logSourceAgent: String {
        string("log.source.agent")
    }

    /// Log source: chat server.
    static var logSourceChatServer: String {
        string("log.source.chat_server")
    }

    /// Log source: embedding server.
    static var logSourceEmbeddingServer: String {
        string("log.source.embedding_server")
    }

    /// Log source: an MCP server. `%@` is the server name.
    static func logSourceMCP(_ name: String) -> String {
        string("log.source.mcp", name)
    }

    /// Tooltip: reveal agent.jsonl in Finder.
    static var logShowAgentJSONLHelp: String {
        string("log.show_agent_jsonl_help")
    }

    /// Summary: line count. `%lld` is the number of lines.
    static func logLineCount(_ lines: Int) -> String {
        string("log.line_count", Int64(lines))
    }

    /// Tooltip: copy the full log.
    static var logCopyAllHelp: String {
        string("log.copy_all_help")
    }

    // MARK: Common (added with BenchDialogView)

    /// Button: select all items.
    static var commonSelectAll: String {
        string("common.select_all")
    }

    /// Button: deselect all items.
    static var commonDeselectAll: String {
        string("common.deselect_all")
    }

    // MARK: Benchmark dialog (BenchDialogView)

    /// Dialog title: start a benchmark.
    static var benchDialogTitle: String {
        string("bench.dialog.title")
    }

    /// Button: start the benchmark.
    static var benchDialogStart: String {
        string("bench.dialog.start")
    }

    /// Picker label: bench slug preset.
    static var benchPreset: String {
        string("bench.preset")
    }

    /// Toggle: use a custom slug.
    static var benchUseCustomSlug: String {
        string("bench.use_custom_slug")
    }

    /// Section header: iteration count.
    static var benchIterations: String {
        string("bench.iterations")
    }

    /// Stepper label: iteration count. `%lld` is the count.
    static func benchIterationsCount(_ count: Int) -> String {
        string("bench.iterations_count", Int64(count))
    }

    /// Caption: README iteration recommendations.
    static var benchIterationsNote: String {
        string("bench.iterations_note")
    }

    /// Section header: bench targets.
    static var benchTargets: String {
        string("bench.targets")
    }

    /// Caption: no targets registered.
    static var benchTargetsEmpty: String {
        string("bench.targets_empty")
    }

    /// Warning: at least one target must be selected.
    static var benchTargetsWarning: String {
        string("bench.targets_warning")
    }

    /// Section header: benchmark prompt.
    static var benchPrompt: String {
        string("bench.prompt")
    }

    /// Button: reset the prompt to the preset default.
    static var benchResetToPreset: String {
        string("bench.reset_to_preset")
    }

    /// Section header: warmup prompt.
    static var benchWarmup: String {
        string("bench.warmup")
    }

    /// Caption: empty warmup skips the warmup phase.
    static var benchWarmupNote: String {
        string("bench.warmup_note")
    }

    /// Caption header: behavior notes.
    static var benchNotesTitle: String {
        string("bench.notes_title")
    }

    /// Multi-line behavior notes for the benchmark.
    static var benchNotesBody: String {
        string("bench.notes_body")
    }

    // MARK: Tool benchmark mode labels (ToolBenchmarkMode.label)

    /// Tool mode: all tools.
    static var benchToolModeFull: String {
        string("bench.tool_mode.full")
    }

    /// Tool mode: core + write/edit only.
    static var benchToolModeCoreOnly: String {
        string("bench.tool_mode.core_only")
    }

    /// Tool mode: minimal (read_file only).
    static var benchToolModeMinimal: String {
        string("bench.tool_mode.minimal")
    }

    // MARK: Embedding model variant labels (EmbeddingModelVariant.label)

    /// Embedding variant: Q4_K_M.
    static var embeddingVariantQ4KM: String {
        string("embedding.variant.q4_k_m")
    }

    /// Embedding variant: Q8_0.
    static var embeddingVariantQ8: String {
        string("embedding.variant.q8")
    }

    /// Embedding variant: Q2_K.
    static var embeddingVariantQ2K: String {
        string("embedding.variant.q2_k")
    }

    // MARK: Auxiliary model variant labels (AuxiliaryModelVariant.label)

    /// Auxiliary variant: Gemma 3 4B UD-Q4_K_XL.
    static var auxVariantUDQ4KXL: String {
        string("aux.variant.ud_q4_k_xl")
    }

    /// Auxiliary variant: Gemma 3 4B Q5_K_M.
    static var auxVariantQ5KM: String {
        string("aux.variant.q5_k_m")
    }

    /// Auxiliary variant: Gemma 3 1B Q4_K_M (experimental).
    static var auxVariant1BQ4KMExperimental: String {
        string("aux.variant.1b_q4_k_m_experimental")
    }

    // MARK: Service-layer errors surfaced in the UI (RepoService.lastError)

    /// Error: loading repos.yaml failed. `%@` is the system error detail.
    static func repoErrorLoadFailed(_ detail: String) -> String {
        string("repo.error.load_failed", detail)
    }

    /// Error: saving repos.yaml failed. `%@` is the system error detail.
    static func repoErrorSaveFailed(_ detail: String) -> String {
        string("repo.error.save_failed", detail)
    }

    /// Error: git clone failed. `%@` is the error output or system detail.
    static func repoErrorCloneFailed(_ detail: String) -> String {
        string("repo.error.clone_failed", detail)
    }

    /// Error: git pull failed. `%@` is the error output or system detail.
    static func repoErrorPullFailed(_ detail: String) -> String {
        string("repo.error.pull_failed", detail)
    }

    /// Error: repo build failed with non-zero exit code. `%lld` is the exit code.
    static func repoErrorBuildFailedExit(_ exitCode: Int32) -> String {
        string("repo.error.build_failed_exit", Int64(exitCode))
    }

    /// Error: repo build failed. `%@` is the system error detail.
    static func repoErrorBuildFailed(_ detail: String) -> String {
        string("repo.error.build_failed", detail)
    }

    // MARK: Service-layer errors surfaced in the UI (ExternalMCPService.lastError)

    /// Error: loading external_mcp.yaml failed. `%@` is the system error detail.
    static func externalMcpErrorLoadFailed(_ detail: String) -> String {
        string("external_mcp.error.load_failed", detail)
    }

    /// Error: saving external_mcp.yaml failed. `%@` is the system error detail.
    static func externalMcpErrorSaveFailed(_ detail: String) -> String {
        string("external_mcp.error.save_failed", detail)
    }

    /// Error: external MCP ID already exists. `%@` is the duplicate ID.
    static func externalMcpErrorIDExists(_ id: String) -> String {
        string("external_mcp.error.id_exists", id)
    }

    /// Error: external MCP ID is reserved. `%@` is the reserved ID.
    static func externalMcpErrorIDReserved(_ id: String) -> String {
        string("external_mcp.error.id_reserved", id)
    }

    // MARK: Service-layer errors surfaced in the UI (BenchRunnerService.lastError)

    /// Error: cannot start benchmark while chat is running.
    static var benchErrorChatRunning: String {
        string("bench.error.chat_running")
    }

    /// Error: cannot start benchmark while indexing.
    static var benchErrorIndexing: String {
        string("bench.error.indexing")
    }

    /// Error: incremental indexing in progress, retry shortly.
    static var benchErrorReindexing: String {
        string("bench.error.reindexing")
    }

    /// Error: benchmark run failed. `%@` is the system error detail.
    static func benchErrorFailed(_ detail: String) -> String {
        string("bench.error.failed", detail)
    }

    /// Warning: fewer runs landed in the JSONL than requested.
    /// `%1$lld` is the expected run count, `%2$lld` the observed one.
    static func benchWarningRunMismatch(_ expected: Int, _ observed: Int) -> String {
        string("bench.warning.run_mismatch", Int64(expected), Int64(observed))
    }

    /// Error: writing bench_slug to settings.yaml failed. Used as an `NSError`
    /// description that ends up inside `bench.error.failed`.
    static var benchErrorSettingsWriteFailed: String {
        string("bench.error.settings_write_failed")
    }

    // MARK: Analyzer errors surfaced through BenchRunnerService.lastError (BenchAnalyzer)

    /// Error: no runs matched the bench slug. `%@` is the slug.
    static func benchErrorNoRunsFound(_ slug: String) -> String {
        string("bench.error.no_runs_found", slug)
    }

    /// Error: the metrics log file is missing. `%@` is the log path.
    static func benchErrorLogNotFound(_ path: String) -> String {
        string("bench.error.log_not_found", path)
    }

    /// Error: the metrics log could not be decoded as UTF-8.
    static var benchErrorLogReadFailed: String {
        string("bench.error.log_read_failed")
    }

    // MARK: Service-layer errors surfaced in the UI (GlobalContextIndexService.lastError)

    /// Error: loading global context index failed. `%@` is the system error detail.
    static func globalContextErrorLoadFailed(_ detail: String) -> String {
        string("global_context.error.load_failed", detail)
    }

    /// Error: saving global context index failed. `%@` is the system error detail.
    static func globalContextErrorSaveFailed(_ detail: String) -> String {
        string("global_context.error.save_failed", detail)
    }

    // MARK: Service-layer errors surfaced in the UI (SemanticIndexService.lastError)

    /// Error: loading semantic index failed. `%@` is the system error detail.
    static func indexErrorLoadFailed(_ detail: String) -> String {
        string("index.error.load_failed", detail)
    }

    /// Error: saving semantic index failed. `%@` is the system error detail.
    static func indexErrorSaveFailed(_ detail: String) -> String {
        string("index.error.save_failed", detail)
    }

    /// Error: the embedding server's response could not be parsed. Used as an
    /// `NSError` description that surfaces through the per-file indexing catch.
    /// Shared by `SemanticIndexService` and `GlobalContextIndexService`.
    static var indexErrorEmbeddingsParseFailed: String {
        string("index.error.embeddings_parse_failed")
    }

    /// Error: cannot start indexing while benchmark is running.
    static var indexErrorBenchRunning: String {
        string("index.error.bench_running")
    }

    /// Error: semantic search (embedding) server is not running.
    static var indexErrorServerNotRunning: String {
        string("index.error.server_not_running")
    }

    // MARK: Service-layer errors surfaced in the UI (ExplorationTargetService.lastError)

    /// Error: loading exploration_targets.yaml failed. `%@` is the system error detail.
    static func targetErrorLoadFailed(_ detail: String) -> String {
        string("target.error.load_failed", detail)
    }

    /// Error: saving exploration_targets.yaml failed. `%@` is the system error detail.
    static func targetErrorSaveFailed(_ detail: String) -> String {
        string("target.error.save_failed", detail)
    }

    // MARK: Service-layer errors surfaced in the UI (MCPServerManager.lastError)

    /// Error: server cannot be started because repository is uncloned or missing config.
    static var mcpErrorCannotStart: String {
        string("mcp.error.cannot_start")
    }

    /// Error: uv executable was not found. `%@` is the resolved uv path.
    static func mcpErrorUvNotFound(_ path: String) -> String {
        string("mcp.error.uv_not_found", path)
    }

    /// Error: MCP server process failed to start. `%1$@` is the repo/server name, `%2$@` is the error detail.
    static func mcpErrorStartFailed(_ name: String, _ detail: String) -> String {
        string("mcp.error.start_failed", name, detail)
    }

    // MARK: External MCP server model display names & summaries (ExternalMCPServer)

    /// Transport display name: stdio (command).
    static var externalMcpTransportStdio: String {
        string("external_mcp.transport.stdio")
    }

    /// Auth mode display name: None.
    static var externalMcpAuthNone: String {
        string("external_mcp.auth.none")
    }

    /// Auth mode display name: Static Headers.
    static var externalMcpAuthStaticHeaders: String {
        string("external_mcp.auth.static_headers")
    }

    /// Summary placeholder: URL not set.
    static var externalMcpEndpointUrlUnset: String {
        string("external_mcp.endpoint.url_unset")
    }

    /// Summary placeholder: command not set.
    static var externalMcpEndpointCommandUnset: String {
        string("external_mcp.endpoint.command_unset")
    }

    // MARK: Managed llama-server start failures (EmbeddingServerService.status)

    //
    // Shared rather than namespaced per service: every managed llama-server
    // subprocess fails to start the same handful of ways.

    /// Error: the llama-server binary is missing.
    static var serverStartErrorBinaryMissing: String {
        string("server.start_error.binary_missing")
    }

    /// Error: the process exited right after launch.
    static var serverStartErrorExitedImmediately: String {
        string("server.start_error.exited_immediately")
    }

    /// Error: no successful health check within the timeout. `%lld` is the seconds waited.
    static func serverStartErrorHealthcheckTimeout(_ seconds: Int) -> String {
        string("server.start_error.healthcheck_timeout", Int64(seconds))
    }

    /// Error: launching failed. `%@` is the system error detail.
    static func serverStartErrorStartFailed(_ detail: String) -> String {
        string("server.start_error.start_failed", detail)
    }

    /// Error: another program holds the port. `%1$@` port, `%2$@` process name, `%3$@` process ID.
    static func serverStartErrorPortInUse(_ port: Int, name: String, pid: Int32) -> String {
        string("server.start_error.port_in_use", String(port), name, String(pid))
    }

    /// Error: the port is taken by a process that could not be identified. `%@` is the port.
    static func serverStartErrorPortInUseUnknown(_ port: Int) -> String {
        string("server.start_error.port_in_use_unknown", String(port))
    }

    // MARK: OAuth errors surfaced in the UI (MCPOAuthService.OAuthError)

    /// Error: the authorization server metadata could not be fetched.
    static var oauthErrorDiscoveryFailed: String {
        string("oauth.error.discovery_failed")
    }

    /// Error: dynamic client registration failed. `%@` is the detail.
    static func oauthErrorRegistrationFailed(_ detail: String) -> String {
        string("oauth.error.registration_failed", detail)
    }

    /// Error: the returned state did not match the one we sent (CSRF guard).
    static var oauthErrorStateMismatch: String {
        string("oauth.error.state_mismatch")
    }

    /// Error: the user or server denied authorization. `%@` is the detail.
    static func oauthErrorAuthorizationDenied(_ detail: String) -> String {
        string("oauth.error.authorization_denied", detail)
    }

    /// Error: the token exchange failed. `%@` is the detail.
    static func oauthErrorTokenExchangeFailed(_ detail: String) -> String {
        string("oauth.error.token_exchange_failed", detail)
    }

    /// Error: no token is stored for this server.
    static var oauthErrorNoToken: String {
        string("oauth.error.no_token")
    }

    // MARK: OAuth error details (the `%@` payloads of the errors above)

    /// Detail: neither a configured client_id nor a registration endpoint.
    static var oauthDetailNoRegistrationEndpoint: String {
        string("oauth.detail.no_registration_endpoint")
    }

    /// Detail: the callback query had no `code`.
    static var oauthDetailMissingCode: String {
        string("oauth.detail.missing_code")
    }

    /// Detail: the advertised registration_endpoint is not a usable URL.
    static var oauthDetailInvalidRegistrationEndpoint: String {
        string("oauth.detail.invalid_registration_endpoint")
    }

    /// Detail: the advertised token_endpoint is not a usable URL.
    static var oauthDetailInvalidTokenEndpoint: String {
        string("oauth.detail.invalid_token_endpoint")
    }

    // MARK: OAuth loopback callback (LoopbackCallbackServer.CallbackError)

    /// Error: no callback arrived before the deadline.
    static var oauthCallbackErrorTimedOut: String {
        string("oauth.callback.error.timed_out")
    }

    /// Error: the loopback listener could not start. `%@` is the detail.
    static func oauthCallbackErrorListenerFailed(_ detail: String) -> String {
        string("oauth.callback.error.listener_failed", detail)
    }

    // MARK: Chat streaming errors surfaced in the UI (ChatService.lastError)

    /// Error: the request body could not be encoded.
    static var chatErrorRequestBuildFailed: String {
        string("chat.error.request_build_failed")
    }

    /// Error: the server answered with a non-200 status. `%lld` is the status code.
    static func chatErrorHTTP(_ statusCode: Int) -> String {
        string("chat.error.http", Int64(statusCode))
    }

    /// Error: the connection failed. `%@` is the system error detail.
    static func chatErrorNetwork(_ detail: String) -> String {
        string("chat.error.network", detail)
    }

    // MARK: Managed llama-server start failures, auxiliary-only variants (AuxiliaryLLMService)

    /// Error: no free port in the probe range. `%1$@`/`%2$@` are the bounds.
    ///
    /// The bounds go through as strings, not `%lld`: `String(format:locale:)` would
    /// group an integer by the locale's thousands separator and print port 8090 as
    /// "8,090".
    static func serverStartErrorNoFreePort(_ lowerBound: Int, _ upperBound: Int) -> String {
        string("server.start_error.no_free_port", String(lowerBound), String(upperBound))
    }

    /// Error: another process kept winning the bind race. `%lld` is the retry limit.
    static func serverStartErrorPortRaceLost(_ attempts: Int) -> String {
        string("server.start_error.port_race_lost", Int64(attempts))
    }

    /// Error: exited right after launch, with stderr. `%1$.2f` seconds, `%2$@` detail.
    static func serverStartErrorExitedImmediatelyDetail(_ elapsed: Double, _ detail: String) -> String {
        string("server.start_error.exited_immediately_detail", elapsed, detail)
    }

    /// Error: exited right after launch. `%.2f` is the elapsed seconds.
    static func serverStartErrorExitedImmediatelyElapsed(_ elapsed: Double) -> String {
        string("server.start_error.exited_immediately_elapsed", elapsed)
    }

    // MARK: Auxiliary model download failures (AuxiliaryDownloadFailure)

    /// Error: moving the downloaded file into place failed. `%@` is the detail.
    static func auxDownloadErrorMoveFailed(_ detail: String) -> String {
        string("aux.download_error.move_failed", detail)
    }

    /// Error: the download itself failed. `%@` is the detail.
    static func auxDownloadErrorNetwork(_ detail: String) -> String {
        string("aux.download_error.network", detail)
    }

    // MARK: Model duplication (ConfigService)

    /// Name given to a duplicated model. `%@` is the original name.
    static func modelDuplicateNameFormat(_ originalName: String) -> String {
        string("model.duplicate.name_format", originalName)
    }

    // MARK: Chat session defaults (ChatService)

    /// Title a new session carries until the auxiliary LLM generates one.
    static var chatSessionDefaultTitle: String {
        string("chat.session.default_title")
    }

    // MARK: MCP transport errors surfaced in the UI (MCPError.errorDescription)

    //
    // The numeric ones take a pre-rendered `String`: `String(format:locale:)` groups
    // integers by the locale's thousands separator, which would turn the JSON-RPC
    // code -32700 into "-32,700".

    /// Error: the response was not a well-formed JSON-RPC envelope.
    static var mcpErrorInvalidResponse: String {
        string("mcp.error.invalid_response")
    }

    /// Error: the server sent nothing before the deadline.
    static var mcpErrorNoResponse: String {
        string("mcp.error.no_response")
    }

    /// Error: an `error` envelope. `%1$@` is the code, `%2$@` the server's message.
    static func mcpErrorRPC(_ code: String, _ message: String) -> String {
        string("mcp.error.rpc", code, message)
    }

    /// Error: a non-2xx HTTP status. `%@` is the status.
    static func mcpErrorHTTP(_ status: String) -> String {
        string("mcp.error.http", status)
    }

    /// Error: the server wants an OAuth login first.
    static var mcpErrorAuthRequired: String {
        string("mcp.error.auth_required")
    }

    /// Error: the response exceeded the body cap.
    static var mcpErrorResponseTooLarge: String {
        string("mcp.error.response_too_large")
    }

    /// Error: the SSE body could not be parsed. `%@` is a snippet of it.
    static func mcpErrorParseSSE(_ snippet: String) -> String {
        string("mcp.error.parse.sse", snippet)
    }

    /// Error: the JSON body could not be parsed. `%@` is a snippet of it.
    static func mcpErrorParseJSON(_ snippet: String) -> String {
        string("mcp.error.parse.json", snippet)
    }

    /// Error: the SSE body carried no `data:` line. `%@` is a snippet of it.
    static func mcpErrorParseSSEMissingDataLine(_ snippet: String) -> String {
        string("mcp.error.parse.sse_missing_data_line", snippet)
    }

    /// Error: the SSE body's `data:` payload was not valid JSON. `%@` is a snippet.
    static func mcpErrorParseSSEJSON(_ snippet: String) -> String {
        string("mcp.error.parse.sse_json", snippet)
    }

    /// Error: no connected server advertises the tool. `%@` is the tool name.
    static func mcpErrorNoConnection(_ toolName: String) -> String {
        string("mcp.error.no_connection", toolName)
    }

    /// Error: the configured server URL is unusable. `%@` is the URL.
    static func mcpErrorInvalidServerURL(_ url: String) -> String {
        string("mcp.error.invalid_server_url", url)
    }

    // MARK: OAuth callback page shown in the browser (LoopbackCallbackServer)

    /// `<title>` of the page the browser lands on after authorizing.
    static var oauthCallbackPageTitle: String {
        string("oauth.callback.page.title")
    }

    /// Headline on that page.
    static var oauthCallbackPageHeading: String {
        string("oauth.callback.page.heading")
    }

    /// Body text telling the user they can go back to the app.
    static var oauthCallbackPageBody: String {
        string("oauth.callback.page.body")
    }
}
