import Foundation
import Security

/// Thin wrapper around the macOS login Keychain for storing per-app secrets
/// (currently: 3rd-party API keys). Items are kept under a single service
/// identifier so they show up grouped together in Keychain Access.app and
/// can be cleared via that UI if the user wants out-of-band control.
///
/// Why Keychain over env vars / settings.yaml:
/// - GUI apps launched from Finder / Dock do NOT inherit `~/.zshrc` env, so
///   asking users to "export GEMINI_API_KEY=..." is unreliable for the
///   normal install flow.
/// - `settings.yaml` is sometimes synced via dotfiles repos, so plaintext
///   secrets there leak to git. Keychain stays local to the machine and is
public enum KeychainService: Sendable {
    /// All items written by this app share this service identifier. Matches
    /// the bundle ID so Keychain Access groups them under a single row.
    private static let service = "net.syarihu.local-model-wrangler"

    /// Account identifier for individual entries. Add new cases when more
    /// secrets get stored — keeping this enum prevents typos in raw strings
    /// across call sites.
    public enum Account: String, Sendable {
        case geminiAPIKey = "gemini_api_key"
    }

    /// Store or overwrite a secret. Uses `kSecClassGenericPassword` in the
    /// default (login) keychain. `kSecAttrAccessibleWhenUnlocked` keeps the
    /// secret unreadable while the machine is locked, which is the strictest
    /// option compatible with this app's foreground-only access pattern: the
    /// secret is only consumed inside `web_search` tool calls triggered from
    /// an active chat session (= screen unlocked). If a future feature needs
    /// to call the API while the screen is locked (e.g. background polling),
    /// switch to `kSecAttrAccessibleAfterFirstUnlock` and document why.
    @discardableResult
    public static func set(_ value: String, for account: Account) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }

        // Try update first; fall back to add. Doing it in this order avoids
        // needing to delete-then-add which would briefly leave the slot
        // empty if the second call fails.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue
        ]
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        if updateStatus != errSecItemNotFound { return false }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        return addStatus == errSecSuccess
    }

    /// Read a secret. Returns nil for both "not set" and any access error
    /// (caller can't really distinguish, and the consequence is the same
    /// — fall back to other config sources).
    public static func get(_ account: Account) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Delete a secret. No-op (returns true) when nothing was stored, so
    /// callers can use this for "clear" without checking existence first.
    @discardableResult
    public static func delete(_ account: Account) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// True when a secret currently exists for the given account. Used by
    /// settings UI to render "保存済み" / "未設定" badges without exposing
    /// the actual value.
    public static func has(_ account: Account) -> Bool {
        has(account: account.rawValue)
    }

    // MARK: - Dynamic accounts

    /// Variants keyed by an arbitrary account string, for secrets whose set isn't
    /// fixed at compile time (e.g. per-external-MCP-server OAuth tokens stored
    /// under `mcp_oauth_<serverID>`). Same storage/accessibility semantics as the
    /// typed `Account` API above.
    @discardableResult
    public static func set(_ value: String, account: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        if updateStatus != errSecItemNotFound { return false }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    public static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public static func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    public static func has(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }
}
