// swift-tools-version: 6.3
import PackageDescription
import Foundation
// This package also hosts ignored CMake/Qt acceptance builds. SwiftPM scans
// resources even with an explicit source list, so keep every generated build
// directory outside the root-path target instead of packaging their resources.
let repositoryPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let generatedDirectories = ((try? FileManager.default.contentsOfDirectory(atPath: repositoryPath)) ?? [])
    .filter { $0 == "build" || $0.hasPrefix("build-") || $0.hasPrefix(".build-") }
// Keep the fork's Vulkan/encoder/build inputs outside the production target.
// The monorepo initializes the package's pinned submodule during bootstrap.
let pyrowaveRoot = URL(fileURLWithPath: repositoryPath).appendingPathComponent("Dependencies/pyrowave")
let pyrowaveExcluded = ((try? FileManager.default.contentsOfDirectory(atPath: pyrowaveRoot.path)) ?? [])
    .filter { $0 != "metal" }
    .map { "Dependencies/pyrowave/" + $0 }
let package = Package(
    name: "MoonlightAppleVideo",
    platforms: [.macOS(.v11), .iOS(.v17), .tvOS(.v17)],
    products: [.library(name: "MoonlightAppleVideo", type: .static, targets: ["MoonlightAppleVideo"]),
               // Additive idiomatic Swift facade over the same C ABI 2 engine. It
               // also owns the neutral read-only VideoFrame/GPUFrameLease contract.
               .library(name: "MoonlightAppleDecoder", targets: ["MoonlightAppleDecoder"]),
               .executable(name: "mav-swift-smoke", targets: ["OwnershipSmoke"]),
               .executable(name: "mav-facade-smoke", targets: ["FacadeSmoke"])],
    targets: [
        .target(name: "MoonlightAppleVideo", path: ".",
                exclude: ["swift", "tests", "tools", "docs", "scripts", "examples", "benchmarks", "cmake", "integration", "CMakeLists.txt", "LICENSE", "README.md", "IMPORT.md", "Dependencies/pyrowave/metal/CMakeLists.txt", "Dependencies/pyrowave/metal/README.md", "Dependencies/pyrowave/metal/pyrowave.exports", "Dependencies/pyrowave/metal/shaders"] + generatedDirectories + pyrowaveExcluded,
                sources: ["src/decoder.cpp", "src/clock.cpp", "src/bitstream.cpp", "src/backend_vt.mm", "src/format.mm", "src/sample.mm", "src/pyrowave.cpp", "src/backend_pyrowave.mm", "Dependencies/pyrowave/metal/pyrowave_common.mm", "Dependencies/pyrowave/metal/pyrowave_decoder.mm", "Dependencies/pyrowave/metal/pyrowave_bitstream.cpp"],
                publicHeadersPath: "include",
                // PyroWave's coefficient validation is part of the realtime
                // decode path. At -O0 it exceeds a 165 Hz frame budget even on
                // an M3; keep debug symbols/assertions but optimize this native
                // library in Debug, while the consuming Swift app stays Debug.
                cxxSettings: [.headerSearchPath("src"), .headerSearchPath("Dependencies/pyrowave/metal"), .unsafeFlags(["-fobjc-arc"]),
                              .unsafeFlags(["-O2"], .when(configuration: .debug)) ],
                linkerSettings: [.linkedFramework("VideoToolbox"), .linkedFramework("CoreMedia"), .linkedFramework("CoreVideo"), .linkedFramework("CoreFoundation"), .linkedFramework("IOSurface"), .linkedFramework("Metal"), .linkedFramework("Foundation"), .linkedFramework("QuartzCore")]),
        .executableTarget(name: "OwnershipSmoke", dependencies: ["MoonlightAppleVideo"], path: "examples/swift"),
        .executableTarget(name: "FacadeSmoke", dependencies: ["MoonlightAppleDecoder"], path: "examples/facade"),
        // Imports only the C module. No Swift C++ interoperability, no second engine.
        .target(name: "MoonlightAppleDecoder", dependencies: ["MoonlightAppleVideo"], path: "swift/MoonlightAppleDecoder"),
        // TEST ONLY, never vended by a product: the production engine source
        // (decoder.cpp and its parser/PyroWave framing) compiled against a
        // CoreVideo fake backend, as CTest's `lifecycle` does with backend_fake.
        // Every engine symbol is renamed (mavfake_*) so it links beside the real
        // engine that the facade target pulls into the same test binary.
        .target(name: "MAVFakeEngine", dependencies: ["MoonlightAppleVideo"], path: "swift/MAVFakeEngine",
                publicHeadersPath: "include",
                cxxSettings: [.headerSearchPath("../../src"), .headerSearchPath("../../Dependencies/pyrowave/metal"),
                              .define("mav", to: "mavfake"), .define("PyroWave", to: "MavFakePyroWave"),
                              .define("Submission", to: "MavFakeSubmission"), .define("mav_decoder", to: "mavfake_decoder"),
                              .define("mav_config_default", to: "mavfake_config_default"),
                              .define("mav_access_unit_default", to: "mavfake_access_unit_default"),
                              .define("mav_monotonic_time_ns", to: "mavfake_monotonic_time_ns"),
                              .define("mav_result_string", to: "mavfake_result_string"),
                              .define("mav_query_capability", to: "mavfake_query_capability"),
                              .define("mav_query_profile_capability", to: "mavfake_query_profile_capability"),
                              .define("mav_decoder_create", to: "mavfake_decoder_create"),
                              .define("mav_decoder_submit_copy", to: "mavfake_decoder_submit_copy"),
                              .define("mav_decoder_wait_for_capacity", to: "mavfake_decoder_wait_for_capacity"),
                              .define("mav_decoder_drain", to: "mavfake_decoder_drain"),
                              .define("mav_decoder_reset", to: "mavfake_decoder_reset"),
                              .define("mav_decoder_destroy", to: "mavfake_decoder_destroy"),
                              .define("mav_decoder_get_metrics", to: "mavfake_decoder_get_metrics"),
                              .define("mav_completion_get_decode_trace", to: "mavfake_completion_get_decode_trace"),
                              .define("mav_completion_copy", to: "mavfake_completion_copy"),
                              .define("mav_gpu_frame_retain", to: "mavfake_gpu_frame_retain"),
                              .define("mav_gpu_frame_release", to: "mavfake_gpu_frame_release"),
                              .define("mav_gpu_frame_plane", to: "mavfake_gpu_frame_plane"),
                              .define("mav_gpu_frame_chroma", to: "mavfake_gpu_frame_chroma")],
                linkerSettings: [.linkedFramework("CoreVideo"), .linkedFramework("CoreFoundation")]),
        .testTarget(name: "MoonlightAppleDecoderTests", dependencies: ["MoonlightAppleDecoder", "MAVFakeEngine"],
                    path: "swift/MoonlightAppleDecoderTests")
    ],
    swiftLanguageModes: [.v6],
    // SwiftPM names the C++23 standard using its draft spelling.
    cxxLanguageStandard: .cxx2b)
