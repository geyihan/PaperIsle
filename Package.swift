// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PaperIsle", platforms: [.macOS(.v14)],
    products: [
        .executable(name: "PaperIsle", targets: ["PaperIsle"]),
        .executable(name: "paperisle-mcp", targets: ["IsleMCP"])
    ],
    targets: [
        .target(name: "IsleCore"),
        .executableTarget(name: "PaperIsle", dependencies: ["IsleCore"]),
        .executableTarget(name: "IsleMCP", dependencies: ["IsleCore"]),
        .executableTarget(name: "ExampleBuilder", dependencies: ["IsleCore"]),
        .testTarget(name: "IsleCoreTests", dependencies: ["IsleCore"]),
        .testTarget(name: "IsleMCPTests", dependencies: ["IsleMCP", "IsleCore"]),
        .testTarget(name: "PaperIsleTests", dependencies: ["PaperIsle", "IsleCore"])
    ],
    swiftLanguageModes: [.v5]
)
