import Foundation

enum StatusBarDisplayMode: String, Codable, CaseIterable {
    case iconOnly = "icon_only"
    case iconAndDot = "icon_and_dot"
    case iconAndModelName = "icon_and_model_name"

    var label: String {
        switch self {
        case .iconOnly: "アイコンのみ"
        case .iconAndDot: "アイコン + 状態ドット"
        case .iconAndModelName: "アイコン + モデル名"
        }
    }
}

struct AppSettings: Codable {
    var baseDirectory: String
    var uvPath: String
    var mlxVenvPath: String
    var statusBarDisplayMode: StatusBarDisplayMode

    static let defaultBaseDirectory = "~/.local-agent-base"
    static let defaultUvPath = "~/.local/bin/uv"
    static let defaultMlxVenvPath = "~/venvs/mlx/bin/mlx_lm.server"

    static var `default`: AppSettings {
        AppSettings(
            baseDirectory: defaultBaseDirectory,
            uvPath: defaultUvPath,
            mlxVenvPath: defaultMlxVenvPath,
            statusBarDisplayMode: .iconOnly
        )
    }

    init(
        baseDirectory: String,
        uvPath: String,
        mlxVenvPath: String,
        statusBarDisplayMode: StatusBarDisplayMode
    ) {
        self.baseDirectory = baseDirectory
        self.uvPath = uvPath
        self.mlxVenvPath = mlxVenvPath
        self.statusBarDisplayMode = statusBarDisplayMode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseDirectory = try c.decode(String.self, forKey: .baseDirectory)
        uvPath = try c.decode(String.self, forKey: .uvPath)
        mlxVenvPath = try c.decode(String.self, forKey: .mlxVenvPath)
        statusBarDisplayMode = try c.decodeIfPresent(StatusBarDisplayMode.self, forKey: .statusBarDisplayMode) ?? .iconOnly
    }

    enum CodingKeys: String, CodingKey {
        case baseDirectory = "base_directory"
        case uvPath = "uv_path"
        case mlxVenvPath = "mlx_venv_path"
        case statusBarDisplayMode = "status_bar_display_mode"
    }
}
