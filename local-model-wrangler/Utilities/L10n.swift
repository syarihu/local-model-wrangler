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
}
