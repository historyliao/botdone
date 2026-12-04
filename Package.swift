// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "botdone",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "botdone", targets: ["botdone"])],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "RemoteCodexCore", dependencies: ["CSQLite"]),
        .executableTarget(name: "botdone", dependencies: ["RemoteCodexCore"], path: "Sources/RemoteCodex"),
        .executableTarget(name: "CoreChecks", dependencies: ["RemoteCodexCore"], path: "Tests/RemoteCodexCoreTests")
    ],
    swiftLanguageModes: [.v6]
)
