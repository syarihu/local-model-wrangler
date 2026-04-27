// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "local-agent-base",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "local-agent-base", targets: ["local-agent-base"])
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.0.0")
    ],
    targets: [
        .executableTarget(
            name: "local-agent-base",
            dependencies: [
                "Yams"
            ],
            path: "local-agent-base"
        )
    ]
)
