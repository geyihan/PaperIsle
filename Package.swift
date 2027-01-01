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
        .target(name: "IsleMarkdown", dependencies: ["IsleCore"]),
        .target(name: "IslePlanning", dependencies: ["IsleCore"]),
        .systemLibrary(name: "CRemoveFile"),
        .target(name: "IsleStorage", dependencies: ["IsleCore", "CRemoveFile"]),
        .executableTarget(name: "PaperIsle", dependencies: ["IsleCore", "IsleStorage", "IslePlanning", "IsleMarkdown"]),
        .executableTarget(name: "IsleMCP", dependencies: ["IsleCore", "IsleStorage"]),
        .executableTarget(name: "ExampleBuilder", dependencies: ["IsleCore", "IsleStorage"]),
        .testTarget(name: "IsleCoreTests", dependencies: ["IsleCore"]),
        .testTarget(name: "IsleMarkdownTests", dependencies: ["IsleMarkdown", "IsleCore"]),
        .testTarget(name: "IslePlanningTests", dependencies: ["IslePlanning", "IsleCore"]),
        .testTarget(name: "IsleStorageTests", dependencies: ["IsleStorage", "IsleCore"]),
        .testTarget(name: "IsleMCPTests", dependencies: ["IsleMCP", "IsleCore", "IsleStorage"]),
        .testTarget(name: "PaperIsleTests", dependencies: ["PaperIsle", "IsleCore", "IsleStorage", "IslePlanning", "IsleMarkdown"])
    ],
    swiftLanguageModes: [.v6]
)
