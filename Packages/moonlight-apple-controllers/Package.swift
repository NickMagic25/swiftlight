// swift-tools-version: 6.3
import PackageDescription

// Standalone controller library for Swift clients. It depends on no Swiftlight
// module, protocol transport, decoder or bootstrapped native library.
let package = Package(
    name: "MoonlightAppleControllers",
    // The floor matches the client's shared modules. These are package minima,
    // not a statement of tested support. tvOS compiles with its GameController route only;
    // the native Steam Controller sources report unsupported there.
    platforms: [.macOS(.v14), .iOS(.v17), .tvOS(.v17)],
    products: [
        // Pure values and state; imports no Apple device or UI framework.
        .library(name: "MoonlightControllerCore", targets: ["MoonlightControllerCore"]),
        // Apple device adapters over the pure core.
        .library(name: "MoonlightAppleControllers", targets: ["MoonlightAppleControllers"]),
        // Optional thin C interface over the same engine, for C clients: a static library and
        // the shipped header Sources/CMoonlightControllers/include/moonlight_controllers.h.
        .library(name: "MoonlightControllersC", type: .static, targets: ["MoonlightControllersC"])
    ],
    targets: [
        .target(name: "MoonlightControllerCore"),
        .target(name: "MoonlightAppleControllers", dependencies: ["MoonlightControllerCore"]),
        // Hand-written C header (versioned structs and prototypes); the Swift target implements it.
        .target(name: "CMoonlightControllers"),
        .target(name: "MoonlightControllersC", dependencies: ["CMoonlightControllers", "MoonlightAppleControllers", "MoonlightControllerCore"]),
        .testTarget(name: "MoonlightControllerCoreTests", dependencies: ["MoonlightControllerCore"]),
        .testTarget(name: "MoonlightAppleControllersTests", dependencies: ["MoonlightAppleControllers", "MoonlightControllerCore"],
                    resources: [.copy("Fixtures")]),
        // The Swift runner of the shared Swift/C parity corpus (Tests/ParityCorpus) plus C-facade tests.
        .testTarget(name: "MoonlightControllersCTests",
                    dependencies: ["MoonlightControllersC", "CMoonlightControllers", "MoonlightAppleControllers", "MoonlightControllerCore"])
    ],
    swiftLanguageModes: [.v6]
)
