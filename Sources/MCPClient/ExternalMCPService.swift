import Foundation
import Model
import Storage
import Utility
import Yams

public enum ExternalMCPError: LocalizedError, Equatable, Sendable {
    case loadFailed(String)
    case saveFailed(String)
    case idExists(String)
    case idReserved(String)

    /// Localization hook. The app target installs an `L10n`-backed renderer at
    /// launch; this module can't reach the app's string catalog, so it ships the
    /// English text below as the fallback.
    public nonisolated(unsafe) static var messageProvider: (@Sendable (ExternalMCPError) -> String?)?

    public var errorDescription: String? {
        if let localized = Self.messageProvider?(self) { return localized }
        switch self {
        case let .loadFailed(msg): return "Failed to load external MCP configuration: \(msg)"
        case let .saveFailed(msg): return "Failed to save external MCP configuration: \(msg)"
        case let .idExists(id): return "Server ID '\(id)' already exists"
        case let .idReserved(id): return "Server ID '\(id)' is reserved"
        }
    }
}

/// Persists user-registered external MCP servers (`external_mcp.yaml`). Mirrors the
/// Yams load/save pattern used by `RepoService`.
@MainActor
public final class ExternalMCPService: ObservableObject {
    public static var shared: ExternalMCPService {
        get {
            if let instance = _shared { return instance }
            let instance = if let provider = defaultSettingsProvider?() {
                ExternalMCPService(settingsProvider: provider)
            } else {
                ExternalMCPService()
            }
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: ExternalMCPService?

    /// Settings source used when `shared` has to create the instance itself.
    /// See `ConfigService.defaultSettingsProvider` for why this exists.
    public nonisolated(unsafe) static var defaultSettingsProvider: (@MainActor @Sendable () -> any AppSettingsProviding)?

    @Published public var config: ExternalMCPConfig = .init()
    @Published public var lastError: String?

    public var onSignOut: ((_ id: String) -> Void)?
    public var onRemoveConnection: ((_ id: String) -> Void)?

    private let configURL: URL
    private let ensureDirectory: () -> Void

    public init(configURL: URL? = nil, ensureDirectory: (() -> Void)? = nil) {
        self.configURL = configURL ?? PathResolver.externalMCPConfigURL(for: AppSettings.default)
        self.ensureDirectory = ensureDirectory ?? {
            PathResolver.ensureDirectoryStructure(for: AppSettings.default)
        }
        _ = load()
    }

    public convenience init(settingsProvider: any AppSettingsProviding) {
        self.init(
            configURL: settingsProvider.externalMCPConfigURL,
            ensureDirectory: { settingsProvider.ensureDirectoryStructure() }
        )
    }

    public var servers: [ExternalMCPServer] {
        config.servers.sorted { $0.name < $1.name }
    }

    public var enabledServers: [ExternalMCPServer] {
        config.servers.filter(\.enabled)
    }

    // MARK: - Load / Save

    @discardableResult
    public func load() -> Bool {
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            config = ExternalMCPConfig()
            return true
        }
        do {
            let content = try String(contentsOf: configURL, encoding: .utf8)
            config = try YAMLDecoder().decode(ExternalMCPConfig.self, from: content)
            lastError = nil
            return true
        } catch {
            lastError = ExternalMCPError.loadFailed(error.localizedDescription).localizedDescription
            return false
        }
    }

    @discardableResult
    public func save() -> Bool {
        ensureDirectory()
        do {
            let yamlString = try YAMLEncoder().encode(config)
            try yamlString.write(to: configURL, atomically: true, encoding: .utf8)
            lastError = nil
            return true
        } catch {
            lastError = ExternalMCPError.saveFailed(error.localizedDescription).localizedDescription
            return false
        }
    }

    // MARK: - CRUD

    public func add(_ server: ExternalMCPServer) {
        // IDs key the registry connection, tool routes, and the OAuth Keychain
        // account; a duplicate would silently shadow the existing entry.
        guard !config.servers.contains(where: { $0.id == server.id }) else {
            lastError = ExternalMCPError.idExists(server.id).localizedDescription
            return
        }
        guard server.id != MCPRegistry.localHTTPID else {
            lastError = ExternalMCPError.idReserved(server.id).localizedDescription
            return
        }
        config.servers.append(server)
        _ = save()
    }

    public func update(_ server: ExternalMCPServer) {
        guard let idx = config.servers.firstIndex(where: { $0.id == server.id }) else {
            add(server)
            return
        }
        config.servers[idx] = server
        _ = save()
    }

    public func delete(id: String) {
        config.servers.removeAll { $0.id == id }
        _ = save()
        // Purge any OAuth tokens keyed to this id — a later re-add under the
        // same id (possibly pointing elsewhere) must not inherit them.
        if let onSignOut {
            onSignOut(id)
        } else {
            MCPOAuthService.shared.signOut(id)
        }
        // Stop the live connection (and any stdio child) now rather than at the
        // next command chat's setup().
        if let onRemoveConnection {
            onRemoveConnection(id)
        } else {
            MCPRegistry.shared.removeConnection(id)
        }
    }

    public func setEnabled(id: String, enabled: Bool) {
        guard let idx = config.servers.firstIndex(where: { $0.id == id }) else { return }
        config.servers[idx].enabled = enabled
        _ = save()
        if !enabled {
            if let onRemoveConnection {
                onRemoveConnection(id)
            } else {
                MCPRegistry.shared.removeConnection(id)
            }
        }
    }
}
