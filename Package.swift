// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PaperIsle", platforms: [.macOS(.v14)],
    products: [
        .executable(name: "PaperIsle", targets: ["PaperIsle"]),
        .executable(name: "paperisle-mcp", targets: ["IsleMCP"])
    ],
    targets: [
        .target(name: "IsleCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        .systemLibrary(name: "CRemoveFile"),
        .target(name: "IsleStorage", dependencies: ["IsleCore", "CRemoveFile"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "PaperIsle", dependencies: ["IsleCore", "IsleStorage"]),
        .executableTarget(name: "IsleMCP", dependencies: ["IsleCore", "IsleStorage"]),
        .executableTarget(name: "ExampleBuilder", dependencies: ["IsleCore", "IsleStorage"]),
        .testTarget(name: "IsleCoreTests", dependencies: ["IsleCore"]),
        .testTarget(name: "IsleStorageTests", dependencies: ["IsleStorage", "IsleCore"]),
        .testTarget(name: "IsleMCPTests", dependencies: ["IsleMCP", "IsleCore", "IsleStorage"]),
        .testTarget(name: "PaperIsleTests", dependencies: ["PaperIsle", "IsleCore", "IsleStorage"])
    ],
    swiftLanguageModes: [.v5]
)
