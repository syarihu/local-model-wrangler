// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "local-model-wrangler",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "local-model-wrangler", targets: ["local-model-wrangler"]),
        .executable(name: "lmw", targets: ["lmw"])
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.0.0")
    ],
    targets: [
        .target(
            name: "Utility",
            dependencies: [
                "Yams"
            ],
            path: "Sources/Utility"
        ),
        .testTarget(
            name: "UtilityTests",
            dependencies: [
                "Utility"
            ],
            path: "Tests/UtilityTests"
        ),
        .target(
            name: "CommandSecurity",
            dependencies: [
                "Utility"
            ],
            path: "Sources/CommandSecurity"
        ),
        .testTarget(
            name: "CommandSecurityTests",
            dependencies: [
                "CommandSecurity"
            ],
            path: "Tests/CommandSecurityTests"
        ),
        .target(
            name: "Model",
            dependencies: [
                "Utility"
            ],
            path: "Sources/Model"
        ),
        .testTarget(
            name: "ModelTests",
            dependencies: [
                "Model"
            ],
            path: "Tests/ModelTests"
        ),
        .target(
            name: "ToolDomain",
            dependencies: [
                "Utility",
                "CommandSecurity",
                "Model"
            ],
            path: "Sources/ToolDomain"
        ),
        .testTarget(
            name: "ToolDomainTests",
            dependencies: [
                "ToolDomain"
            ],
            path: "Tests/ToolDomainTests"
        ),
        .target(
            name: "ChatCore",
            dependencies: [
                "Model",
                "Utility",
                "ToolDomain"
            ],
            path: "Sources/ChatCore"
        ),
        .testTarget(
            name: "ChatCoreTests",
            dependencies: [
                "ChatCore",
                "Model"
            ],
            path: "Tests/ChatCoreTests"
        ),
        .target(
            name: "Storage",
            dependencies: [
                "Utility",
                "Model",
                .product(name: "Yams", package: "Yams")
            ],
            path: "Sources/Storage"
        ),
        .testTarget(
            name: "StorageTests",
            dependencies: [
                "Storage",
                "Model",
                "Utility"
            ],
            path: "Tests/StorageTests"
        ),
        .target(
            name: "ServerManagement",
            dependencies: [
                "Utility",
                "Model",
                "Storage"
            ],
            path: "Sources/ServerManagement"
        ),
        .testTarget(
            name: "ServerManagementTests",
            dependencies: [
                "ServerManagement",
                "Model",
                "Storage",
                "Utility"
            ],
            path: "Tests/ServerManagementTests"
        ),
        .target(
            name: "MCPClient",
            dependencies: [
                "Utility",
                "Model",
                "ToolDomain",
                "Storage",
                .product(name: "Yams", package: "Yams")
            ],
            path: "Sources/MCPClient"
        ),
        .testTarget(
            name: "MCPClientTests",
            dependencies: [
                "MCPClient",
                "Model",
                "ToolDomain",
                "Storage",
                "Utility"
            ],
            path: "Tests/MCPClientTests"
        ),
        .target(
            name: "IndexDomain",
            dependencies: [
                "Utility",
                "Model",
                "Storage",
                "ServerManagement"
            ],
            path: "Sources/IndexDomain"
        ),
        .testTarget(
            name: "IndexDomainTests",
            dependencies: [
                "IndexDomain",
                "Model",
                "Storage",
                "ServerManagement",
                "Utility"
            ],
            path: "Tests/IndexDomainTests"
        ),
        .target(
            name: "DesignSystem",
            dependencies: [
                "Utility"
            ],
            path: "Sources/DesignSystem"
        ),
        .testTarget(
            name: "DesignSystemTests",
            dependencies: [
                "DesignSystem",
                "Utility"
            ],
            path: "Tests/DesignSystemTests"
        ),
        .target(
            name: "AppState",
            dependencies: [
                "Utility",
                "Model",
                "Storage",
                "DesignSystem",
                .product(name: "Yams", package: "Yams")
            ],
            path: "Sources/AppState"
        ),
        .testTarget(
            name: "AppStateTests",
            dependencies: [
                "AppState",
                "Model",
                "Utility",
                "Storage",
                "DesignSystem"
            ],
            path: "Tests/AppStateTests"
        ),
        .executableTarget(
            name: "local-model-wrangler",
            dependencies: [
                "Yams",
                "LMWProtocol",
                "Utility",
                "CommandSecurity",
                "ToolDomain",
                "Model",
                "ChatCore",
                "Storage",
                "ServerManagement",
                "MCPClient",
                "IndexDomain",
                "DesignSystem",
                "AppState"
            ],
            path: "local-model-wrangler"
        ),
        // Wire protocol shared between the app-side CLI bridge and the lmw
        // executable. Pure Codable message types + NDJSON framing helpers.
        .target(
            name: "LMWProtocol",
            path: "lmw-protocol"
        ),
        .testTarget(
            name: "LMWProtocolTests",
            dependencies: [
                "LMWProtocol"
            ],
            path: "Tests/LMWProtocolTests"
        ),
        // Terminal front-end. Thin client: connects to the app's Unix domain
        // socket and renders the chat; the agent loop itself runs in the app.
        .executableTarget(
            name: "lmw",
            dependencies: [
                "LMWProtocol"
            ],
            path: "lmw-cli"
        ),
        .testTarget(
            name: "lmwTests",
            dependencies: [
                "lmw",
                "LMWProtocol"
            ],
            path: "Tests/lmwTests"
        )
    ]
)
