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
}
