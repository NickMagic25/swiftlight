// swift-tools-version: 6.3
import PackageDescription

// Standalone controller library for Swift clients. It depends on no Swiftlight
// module, protocol transport, decoder or bootstrapped native library.
let package = Package(
    name: "MoonlightAppleControllers",
    // The floor matches the client's shared modules. These are package minima,
    // not a statement of tested support: only macOS, iPhone and iPad are in scope.
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        // Pure values and state; imports no Apple device or UI framework.
        .library(name: "MoonlightControllerCore", targets: ["MoonlightControllerCore"]),
        // Apple device adapters over the pure core.
        .library(name: "MoonlightAppleControllers", targets: ["MoonlightAppleControllers"])
    ],
    targets: [
        .target(name: "MoonlightControllerCore"),
        .target(name: "MoonlightAppleControllers", dependencies: ["MoonlightControllerCore"]),
        .testTarget(name: "MoonlightControllerCoreTests", dependencies: ["MoonlightControllerCore"]),
        .testTarget(name: "MoonlightAppleControllersTests", dependencies: ["MoonlightAppleControllers", "MoonlightControllerCore"])
    ],
    swiftLanguageModes: [.v6]
)
