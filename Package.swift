// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "local-model-wrangler",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "local-model-wrangler", targets: ["local-model-wrangler"])
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.0.0")
    ],
    targets: [
        .executableTarget(
            name: "local-model-wrangler",
            dependencies: [
                "Yams"
            ],
            path: "local-model-wrangler"
        )
    ]
)
