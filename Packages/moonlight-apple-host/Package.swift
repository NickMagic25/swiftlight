// swift-tools-version: 6.3
import PackageDescription
import Foundation

// Standalone GameStream host services for Swift clients: address parsing, host/app
// models, pinned mutual-TLS HTTP control, PIN and Apollo OTP pairing, Keychain
// identity and nonsecret host persistence. It depends on no Swiftlight module.
//
// The private CHostCrypto bridge uses OpenSSL libcrypto for the established
// GameStream certificate/RSA/AES operations. `scripts/prepare-native.sh` stages
// headers and the macOS static library under `.build/native` (built from the pinned
// source, or copied from an existing prefix such as Swiftlight's bootstrap output).
// iOS and tvOS consumers supply the SDK-specific library search path, as the Swiftlight
// Xcode project does, because SwiftPM cannot distinguish device from simulator.
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let native = packageRoot + "/.build/native"

let package = Package(
    name: "MoonlightAppleHost",
    // Package minima, matching the client's shared modules; not tested support claims.
    platforms: [.macOS(.v14), .iOS(.v17), .tvOS(.v17)],
    products: [
        // Protocol client, models, identity/pin storage and saved hosts. No Combine.
        .library(name: "MoonlightGameStreamHost", targets: ["MoonlightGameStreamHost"]),
        // Optional Bonjour discovery for SwiftUI/ObservableObject clients.
        .library(name: "MoonlightGameStreamDiscovery", targets: ["MoonlightGameStreamDiscovery"])
    ],
    targets: [
        // Implementation detail of MoonlightGameStreamHost; deliberately not a product.
        .target(name: "CHostCrypto", publicHeadersPath: "include",
                cSettings: [
                    .unsafeFlags(["-I", native + "/macos/include"], .when(platforms: [.macOS])),
                    // tvOS reuses the staged mobile headers; their configuration header dispatches per SDK.
                    .unsafeFlags(["-I", native + "/ios/include"], .when(platforms: [.iOS, .tvOS]))
                ],
                linkerSettings: [
                    .unsafeFlags(["-L", native + "/macos/lib"], .when(platforms: [.macOS])),
                    .linkedLibrary("crypto")
                ]),
        .target(name: "MoonlightGameStreamHost", dependencies: ["CHostCrypto"]),
        .target(name: "MoonlightGameStreamDiscovery", dependencies: ["MoonlightGameStreamHost"]),
        // Loopback-only: an in-process cryptographic peer, memory credential storage and a
        // localhost TLS listener. No external host, stored owner credential or real Keychain.
        .testTarget(name: "MoonlightGameStreamHostTests", dependencies: ["MoonlightGameStreamHost"],
                    resources: [.copy("Fixtures")])
        // Tests/NativeHostCrypto is the iOS-simulator probe run by Swiftlight's
        // scripts/validate-mobile-crypto.sh; it is not a SwiftPM target.
    ],
    swiftLanguageModes: [.v6]
)
