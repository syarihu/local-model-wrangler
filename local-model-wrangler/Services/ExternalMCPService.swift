import Foundation
import Yams

/// Persists user-registered external MCP servers (`external_mcp.yaml`). Mirrors the
/// Yams load/save pattern used by `RepoService`.
@MainActor
class ExternalMCPService: ObservableObject {
    static let shared = ExternalMCPService()

    @Published var config: ExternalMCPConfig = .init()
    @Published var lastError: String?

    var onSignOut: ((_ id: String) -> Void)?
    var onRemoveConnection: ((_ id: String) -> Void)?

    private let appSettings: AppSettingsProviding

    init(settingsProvider: AppSettingsProviding = AppSettingsService.shared) {
        appSettings = settingsProvider
        _ = load()
    }

    var servers: [ExternalMCPServer] {
        config.servers.sorted { $0.name < $1.name }
    }

    var enabledServers: [ExternalMCPServer] {
        config.servers.filter(\.enabled)
    }

    // MARK: - Load / Save

    @discardableResult
    func load() -> Bool {
        let url = appSettings.externalMCPConfigURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            config = ExternalMCPConfig()
            return true
        }
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            config = try YAMLDecoder().decode(ExternalMCPConfig.self, from: content)
            lastError = nil
            return true
        } catch {
            lastError = L10n.externalMcpErrorLoadFailed(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    func save() -> Bool {
        appSettings.ensureDirectoryStructure()
        do {
            let yamlString = try YAMLEncoder().encode(config)
            try yamlString.write(to: appSettings.externalMCPConfigURL, atomically: true, encoding: .utf8)
            lastError = nil
            return true
        } catch {
            lastError = L10n.externalMcpErrorSaveFailed(error.localizedDescription)
            return false
        }
    }

    // MARK: - CRUD

    func add(_ server: ExternalMCPServer) {
        // IDs key the registry connection, tool routes, and the OAuth Keychain
        // account; a duplicate would silently shadow the existing entry.
        guard !config.servers.contains(where: { $0.id == server.id }) else {
            lastError = L10n.externalMcpErrorIDExists(server.id)
            return
        }
        guard server.id != MCPRegistry.localHTTPID else {
            lastError = L10n.externalMcpErrorIDReserved(server.id)
            return
        }
        config.servers.append(server)
        _ = save()
    }

    func update(_ server: ExternalMCPServer) {
        guard let idx = config.servers.firstIndex(where: { $0.id == server.id }) else {
            add(server)
            return
        }
        config.servers[idx] = server
        _ = save()
    }

    func delete(id: String) {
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

    func setEnabled(id: String, enabled: Bool) {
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
