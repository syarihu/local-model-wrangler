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
        .executableTarget(
            name: "local-model-wrangler",
            dependencies: [
                "Yams",
                "LMWProtocol",
                "Utility",
                "CommandSecurity",
                "ToolDomain",
                "Model",
                "ChatCore"
            ],
            path: "local-model-wrangler"
        ),
        // Wire protocol shared between the app-side CLI bridge and the lmw
        // executable. Pure Codable message types + NDJSON framing helpers.
        .target(
            name: "LMWProtocol",
            path: "lmw-protocol"
        ),
        // Terminal front-end. Thin client: connects to the app's Unix domain
        // socket and renders the chat; the agent loop itself runs in the app.
        .executableTarget(
            name: "lmw",
            dependencies: [
                "LMWProtocol"
            ],
            path: "lmw-cli"
        )
    ]
)
