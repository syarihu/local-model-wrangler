import Foundation

public enum RepoType: String, Codable, CaseIterable, Sendable {
    case llamaCpp = "llama_cpp"
    case mcpServer = "mcp_server"
    case proxy
    case other
}

public enum CloneStatus: String, Codable, Sendable {
    case notCloned = "not_cloned"
    case cloning
    case cloned
    case error
}

public struct MCPServerConfig: Codable, Equatable, Sendable {
    public var startCommand: String
    public var workingDirectory: String?
    public var environmentVariables: [String: String]
    public var port: Int?
    public var transportType: TransportType
    public var healthCheckURL: String?
    public var autoStart: Bool

    public init(
        startCommand: String,
        workingDirectory: String? = nil,
        environmentVariables: [String: String] = [:],
        port: Int? = nil,
        transportType: TransportType = .stdio,
        healthCheckURL: String? = nil,
        autoStart: Bool = false
    ) {
        self.startCommand = startCommand
        self.workingDirectory = workingDirectory
        self.environmentVariables = environmentVariables
        self.port = port
        self.transportType = transportType
        self.healthCheckURL = healthCheckURL
        self.autoStart = autoStart
    }

    public static var empty: MCPServerConfig {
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

public enum TransportType: String, Codable, CaseIterable, Sendable {
    case stdio
    case http
    case streamableHttp = "streamable_http"

    public var displayName: String {
        switch self {
        case .stdio: return "stdio"
        case .http: return "HTTP"
        case .streamableHttp: return "Streamable HTTP"
        }
    }
}

public struct RepoConfig: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var gitURL: String
    public var branch: String?
    public var localPath: String?
    public var repoType: RepoType
    public var buildCommand: String?
    public var isDefault: Bool
    public var cloneStatus: CloneStatus
    public var serverConfig: MCPServerConfig?

    public init(
        id: String,
        name: String,
        gitURL: String,
        branch: String? = nil,
        localPath: String? = nil,
        repoType: RepoType,
        buildCommand: String? = nil,
        isDefault: Bool = false,
        cloneStatus: CloneStatus = .notCloned,
        serverConfig: MCPServerConfig? = nil
    ) {
        self.id = id
        self.name = name
        self.gitURL = gitURL
        self.branch = branch
        self.localPath = localPath
        self.repoType = repoType
        self.buildCommand = buildCommand
        self.isDefault = isDefault
        self.cloneStatus = cloneStatus
        self.serverConfig = serverConfig
    }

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

public struct ReposConfig: Codable, Sendable {
    public var repos: [String: RepoConfig]

    public init(repos: [String: RepoConfig] = [:]) {
        self.repos = repos
    }
}
