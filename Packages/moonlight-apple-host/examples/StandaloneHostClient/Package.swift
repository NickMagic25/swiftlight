// swift-tools-version: 6.3
import PackageDescription

// A minimal outside consumer of the host package. It contacts no host and touches no
// Keychain: it uses memory-only credential storage and synthetic addresses.
let package = Package(
    name: "StandaloneHostClient",
    platforms: [.macOS(.v14)],
    dependencies: [.package(name: "MoonlightAppleHost", path: "../..")],
    targets: [
        .executableTarget(name: "StandaloneHostClient", dependencies: [
            .product(name: "MoonlightGameStreamHost", package: "MoonlightAppleHost"),
            .product(name: "MoonlightGameStreamDiscovery", package: "MoonlightAppleHost")
        ])
    ],
    swiftLanguageModes: [.v6]
)
