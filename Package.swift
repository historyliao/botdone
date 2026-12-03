// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RemoteAgent",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "RemoteAgent", targets: ["RemoteAgent"])],
    targets: [
        .target(name: "RemoteCodexCore"),
        .executableTarget(name: "RemoteAgent", dependencies: ["RemoteCodexCore"], path: "Sources/RemoteCodex"),
        .executableTarget(name: "CoreChecks", dependencies: ["RemoteCodexCore"], path: "Tests/RemoteCodexCoreTests")
    ],
    swiftLanguageModes: [.v6]
)
