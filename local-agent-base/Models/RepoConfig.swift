import Foundation

enum RepoType: String, Codable, Sendable, CaseIterable {
    case llamaCpp = "llama_cpp"
    case mcpServer = "mcp_server"
    case proxy
    case other
}

enum CloneStatus: String, Codable, Sendable {
    case notCloned = "not_cloned"
    case cloning
    case cloned
    case error
}

struct MCPServerConfig: Codable, Sendable {
    var startCommand: String
    var workingDirectory: String?
    var environmentVariables: [String: String]
    var port: Int?
    var transportType: TransportType
    var healthCheckURL: String?
    var autoStart: Bool

    static var empty: MCPServerConfig {
        MCPServerConfig(
            startCommand: "",
            environmentVariables: [:],
            transportType: .stdio,
            autoStart: false
        )
    }

    enum CodingKeys: String, CodingKey {
        case startCommand = "start_command"
        case workingDirectory = "working_directory"
        case environmentVariables = "environment_variables"
        case port
        case transportType = "transport_type"
        case healthCheckURL = "health_check_url"
        case autoStart = "auto_start"
    }
}

enum TransportType: String, Codable, Sendable, CaseIterable {
    case stdio
    case http
    case streamableHttp = "streamable_http"

    var displayName: String {
        switch self {
        case .stdio: return "stdio"
        case .http: return "HTTP"
        case .streamableHttp: return "Streamable HTTP"
        }
    }
}

struct RepoConfig: Codable, Sendable, Identifiable {
    var id: String
    var name: String
    var gitURL: String
    var branch: String?
    var localPath: String?
    var repoType: RepoType
    var buildCommand: String?
    var isDefault: Bool
    var cloneStatus: CloneStatus
    var serverConfig: MCPServerConfig?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case gitURL = "git_url"
        case branch
        case localPath = "local_path"
        case repoType = "repo_type"
        case buildCommand = "build_command"
        case isDefault = "is_default"
        case cloneStatus = "clone_status"
        case serverConfig = "server_config"
    }
}

struct ReposConfig: Codable, Sendable {
    var repos: [String: RepoConfig]

    init(repos: [String: RepoConfig] = [:]) {
        self.repos = repos
    }
}
