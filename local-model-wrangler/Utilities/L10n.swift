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
}
