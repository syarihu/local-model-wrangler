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
/// in `Localizable.strings`.
enum L10n {
    /// Look up a localized string for a semantic key from the main bundle.
    /// Returns the key itself if missing (Foundation's default), which surfaces
    /// untranslated keys loudly during development.
    static func string(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: nil, table: nil)
    }

    /// Look up a localized format string and apply arguments.
    /// Use for interpolated text (e.g. counts); the format string lives in the
    /// catalog so positional specifiers can be reordered per language.
    static func string(_ key: String, _ arguments: CVarArg...) -> String {
        let format = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
        return String(format: format, locale: .current, arguments: arguments)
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
}
