import Foundation

struct AppSettings: Codable, Sendable {
    var baseDirectory: String
    var uvPath: String
    var mlxVenvPath: String

    static let defaultBaseDirectory = "~/.local-agent-base"
    static let defaultUvPath = "~/.local/bin/uv"
    static let defaultMlxVenvPath = "~/venvs/mlx/bin/mlx_lm.server"

    static var `default`: AppSettings {
        AppSettings(
            baseDirectory: defaultBaseDirectory,
            uvPath: defaultUvPath,
            mlxVenvPath: defaultMlxVenvPath
        )
    }

    enum CodingKeys: String, CodingKey {
        case baseDirectory = "base_directory"
        case uvPath = "uv_path"
        case mlxVenvPath = "mlx_venv_path"
    }
}
