// swift-tools-version: 6.3
import PackageDescription

// An independent client of the library. It depends on the package by relative
// path only, so it builds from a copy of this package directory alone.
let package = Package(
    name: "StandaloneSwiftClient",
    platforms: [.macOS(.v14)],
    dependencies: [.package(name: "MoonlightAppleControllers", path: "../..")],
    targets: [
        .executableTarget(name: "StandaloneSwiftClient", dependencies: [
            .product(name: "MoonlightControllerCore", package: "MoonlightAppleControllers"),
            .product(name: "MoonlightAppleControllers", package: "MoonlightAppleControllers")
        ])
    ],
    swiftLanguageModes: [.v6]
)
