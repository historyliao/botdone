// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Bots",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Bots", targets: ["Bots"])],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "RemoteCodexCore", dependencies: ["CSQLite"]),
        .executableTarget(name: "Bots", dependencies: ["RemoteCodexCore"], path: "Sources/RemoteCodex"),
        .executableTarget(name: "CoreChecks", dependencies: ["RemoteCodexCore"], path: "Tests/RemoteCodexCoreTests")
    ],
    swiftLanguageModes: [.v6]
)
