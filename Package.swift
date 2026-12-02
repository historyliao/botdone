// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RemoteCodex",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "RemoteCodex", targets: ["RemoteCodex"])],
    targets: [
        .target(name: "RemoteCodexCore"),
        .executableTarget(name: "RemoteCodex", dependencies: ["RemoteCodexCore"]),
        .executableTarget(name: "CoreChecks", dependencies: ["RemoteCodexCore"], path: "Tests/RemoteCodexCoreTests")
    ],
    swiftLanguageModes: [.v6]
)
