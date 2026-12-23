# Swiftlight development documentation

This directory contains engineering notes, implementation references, validation records, benchmark procedures, dependency maintenance, and release/signing instructions. These documents may describe incomplete experiments or environment-specific validation and are not a substitute for the user guide.

## Build and run the app with Xcode

`Swiftlight.xcodeproj` has one **Swiftlight** app target and one shared **Swiftlight** scheme for Mac, iPhone and iPad destinations. They are the primary app build, run, debug and archive entrypoints. `Package.swift` defines the shared engine modules consumed by that project and the existing test/replay tools. Open the project for app development.

Use Xcode 26.6 / Swift 6.3.3 and the native tools listed in the [root requirements](../../README.md#requirements). The app project targets Apple silicon Macs running macOS 14 or later.

For iPhone and iPad, keep the **Swiftlight** scheme and prepare
the matching native SDK libraries. Follow the [mobile build guide](../mobile.md#build-and-run)
and [shared-app validation record](shared-client-validation-2026-09-14.md). These
destinations have a deployment target of iOS/iPadOS 17.0; simulator runs have used only iOS 27.3. The `SwiftlightUITests` target
provides their UI tests; it is not another app target.

The app target automatically compiles the synchronized folders
`Sources/shared/SwiftlightApp/`, `Sources/desktop/` and `Sources/mobile/`.
The first contains the single app entry point and common feature views/logic;
the latter two contain native adapters guarded by `#if os(macOS)` and
`#if os(iOS)`. `Sources/tv/` is also synchronized; its files are guarded by
`#if os(tvOS)`, and its README is excluded from membership. Files added inside these
folders need no per-file Xcode membership edits. Other modules under `Sources/shared/`
remain package-owned. See [architecture](architecture.md) for the source boundaries.

From the repository root:

```sh
mise run xcodegen
open Swiftlight.xcodeproj
```

Select **Swiftlight** and **My Mac**. Use **Product → Build** or **Product → Run**. The shared scheme uses Release for Run and Debug for Test. You can build locally without a team. For signed development, copy `Local.xcconfig.example` to `Local.xcconfig` and set `DEVELOPMENT_TEAM` there. Keep automatic signing enabled. Run setup again when dependency inputs change. Xcode does not run setup on your Mac.

For a terminal build of the same project:

```sh
mise run xcodegen
xcodebuild -project Swiftlight.xcodeproj -scheme Swiftlight \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/xcode build
open .build/xcode/Build/Products/Debug/Swiftlight.app
```

This command fixes the build output location. Xcode's GUI uses its configured Derived Data location. Quit an existing Swiftlight instance before launching the new build so the running process matches the artifact being tested. See [signing](signing.md) for Keychain identity and distribution boundaries.

For iPhone or iPad from the terminal, use the same scheme and an installed simulator's actual identifier:

```sh
mise run xcodegen --platform ios-simulator
xcrun simctl list devices available
xcodebuild -project Swiftlight.xcodeproj -scheme Swiftlight \
  -configuration Debug -destination 'platform=iOS Simulator,id=SIMULATOR_UDID' \
  -derivedDataPath .build/xcode-ios build
```

Replace `SIMULATOR_UDID` with an iPhone identifier, then repeat with an iPad identifier. For a physical device, bootstrap `--platform ios`, select `platform=iOS,id=DEVICE_UDID` with the actual connected device identifier, and configure the development team. The iOS product is `.build/xcode-ios/Build/Products/Debug-iphoneos/Swiftlight.app` for device builds, or `Debug-iphonesimulator/Swiftlight.app` for simulator builds. Use Xcode's Run action to install and launch on the selected destination.

### Generating the project

[project.yml](../../project.yml) defines the shared scheme, targets, resources, local packages and build settings. Commit changes to the spec. Git ignores the entire `Swiftlight.xcodeproj/` bundle, including the shared scheme. The default task stops if existing files differ. Move shared edits into the spec and personal signing values into `Local.xcconfig` first. Then run `mise run xcodegen --generate-only` to replace both generated files. Run `mise run xcodegen --check` to compare the local project and scheme against a fresh generation without replacing either file. Adding files in the four synchronized folders requires no regeneration.

GitHub Actions generates the project from scratch on pull requests and releases. The app packager and `scripts/validate-ci.sh` run `mise run xcodegen` to generate missing files and stop on stale files without overwriting local edits. Standalone decoder benchmarks have no app project dependency. [Manual Xcode Cloud builds](xcode-cloud.md#workflows) depend on Apple discovering the scheme before the post-clone hook.

The [executable file task](../../mise-tasks/xcodegen) uses XcodeGen, CMake and Python from [mise.toml](../../mise.toml). [mise.lock](../../mise.lock) pins the macOS downloads and checksums. Run `mise run xcodegen --help` for SDK choices. When changing versions, refresh the lock with `mise lock --platform macos-arm64 --platform macos-x64` and review the checksums. The task stages generation under a fixed folder name for the root Swift package, excludes local signing overrides and preserves the scheme's launch diagnostics.

### Apple TV compile foundation

The same target and scheme also build for the tvOS Simulator and generic tvOS
devices (deployment target tvOS 17.0, the same floor as the native libraries). This covers compiling and linking only: the TV
scene is a placeholder, and no streaming, focus or remote/controller UX exists yet.
See [the tvOS adapter notes](../../Sources/tv/README.md) for what is unavailable.
Bootstrap each tvOS SDK's static libraries, which go to `.build/dependencies/tvos` and
`.build/dependencies/tvos-simulator`, and build unsigned:

```sh
mise run xcodegen --platform tvos-simulator
xcodebuild -project Swiftlight.xcodeproj -scheme Swiftlight \
  -configuration Debug -destination 'generic/platform=tvOS Simulator' \
  -derivedDataPath .build/xcode-tvos build
mise run xcodegen --platform tvos
xcodebuild -project Swiftlight.xcodeproj -scheme Swiftlight \
  -configuration Debug -destination 'generic/platform=tvOS' \
  -derivedDataPath .build/xcode-tvos CODE_SIGNING_ALLOWED=NO build
```

The local packages' Swift tests also run on an installed tvOS Simulator through their
`-Package` schemes, for example from `Packages/moonlight-apple-controllers`:
`xcodebuild test -scheme MoonlightAppleControllers-Package -destination 'platform=tvOS Simulator,id=SIMULATOR_UDID'`.
Simulator runs are not Apple TV hardware acceptance.

For an archive, use **Product → Archive** with the shared scheme and intended platform destination; its Archive action selects Release. Mac distribution still requires export/signing, notarization and clean-Mac acceptance. iOS distribution requires the correct TestFlight or registered-device export and installation checks. Both require the bundled license notices. Follow [Xcode Cloud and distribution migration](xcode-cloud.md) and the [existing Mac release pipeline](releases.md); a successful local archive alone does not complete those steps.

## Verify shared modules and native integration

The **Swiftlight** scheme includes `SwiftlightUITests` for iPhone/iPad UI checks. Run it with an iPhone or iPad destination. Continue using the repository's SwiftPM and native validation commands for shared modules and Mac app harnesses; **Product → Test** or `xcodebuild test` does not replace them:

```sh
mise exec -- scripts/validate-ci.sh
mise exec -- scripts/validate-offline.sh
```

`mise exec` makes the pinned CMake and Python available to every child script without shell activation. `validate-ci.sh` bootstraps and runs the host-independent automated checks with hardware tests disabled. `validate-offline.sh` adds hardware VideoToolbox/Metal tests and fixture replay on a capable Mac, but omits some of CI's packaging and app harness checks. Run the gates appropriate to the change; neither proves live host/display acceptance. See [manual validation](manual-validation.md) and [video validation](video-validation.md).

Direct `swift test`, replay builds and app-source harnesses remain supported tooling. Harnesses that read `.build/debug` require SwiftPM build artifacts; an Xcode build under `.build/xcode` does not provide that layout. `scripts/validate-ci.sh` prepares the artifacts its harnesses need.

The reusable decoder source is in [`Packages/moonlight-apple-decoder/`](../../Packages/moonlight-apple-decoder/README.md). Swiftlight consumes it as a local package; changes to its implementation, ABI or build definitions also need the standalone CMake/CTest and SwiftPM checks in [decoder maintenance](dependencies.md#first-party-decoder-package), then the applicable client validation. Historical reports retain the external decoder revisions and checkout paths used for those runs.

`scripts/build-app.sh` is the secondary SwiftPM app-packaging path still used by the current GitHub release workflow. It builds the internal `swiftlight-desktop` executable product from the unchanged `SwiftlightApp` module, then packages it as `.build/Swiftlight.app/Contents/MacOS/Swiftlight`. The distinct package-product name prevents Xcode UI-test host lookup from selecting a same-named bare executable instead of the app bundle. The Xcode app target and scheme remain **Swiftlight**. For a supporting direct SwiftPM build, use `swift build --product swiftlight-desktop`; use the packager for its signing and atomic-replacement behavior, and the Xcode project for ordinary app builds and debugging.

## Engineering references

- [Release CI, signing secrets, and DMG distribution](releases.md)
- [Xcode Cloud and App Store Connect migration](xcode-cloud.md)
- [Architecture](architecture.md)
- [First-party decoder and pinned dependency maintenance](dependencies.md)
- [Transport and ownership](transport.md)
- [Video lifetime](video-lifetime.md)
- [Stream statistics implementation](stream-statistics-implementation.md)
- [Audio implementation](audio-implementation.md)
- [Diagnostic export schema](diagnostic-exports-schema.md)
- [Host artwork protocol](host-artwork-protocol.md)
- [Host protocol details](host-protocol-details.md)
- [Verified assumptions](verified-assumptions.md)

## Validation and investigations

- [PyroWave transport receive span, bitrate comparison and sender pacing lead](pyrowave-transport-latency-2026-10-03.md)
- [PyroWave post-render timing audit and client comparison endpoints](pyrowave-post-render-audit-2026-10-03.md)
- [PyroWave native validation handoff and current checks](pyrowave-native-validation-2026-10-03.md)

- [iPhone/iPad MVP validation](mobile-mvp-validation-2026-09-13.md)
- [Mobile stream controls and physical iPad checks](mobile-stream-controls-2026-09-14.md)
- [Shared Apple app refactor and validation](shared-client-validation-2026-09-14.md)
- [Acceptance matrix](acceptance-matrix.md)
- [Benchmarking](benchmarking.md)
- [Implementation report](implementation-report.md)
- [Manual validation](manual-validation.md)
- [Steam Controller physical retest and rumble diagnostics](steam-controller-validation.md)
- [Video validation](video-validation.md)
- [HEVC/AV1 4:4:4 implementation and October 4 validation](chroma-444-validation-2026-10-04.md)
- [Pairing follow-up](pairing-fix-validation.md)
- [Cross-client session resume follow-up (deferred)](cross-client-session-resume.md)
- [Presentation latency investigation](latency-optimization-2026-09-13.md)
- [PyroWave latency investigation](pyrowave-latency-2026-09-30.md)
- [PyroWave native decoder stages and optimization](pyrowave-decoder-latency-2026-09-30.md)
- [PyroWave Metal source and GPU analysis](pyrowave-metal-analysis-2026-09-30.md)
- [PyroWave fork submodule conversion](pyrowave-submodule-2026-09-30.md)
- [Direct PyroWave bridge validation and paced comparison](pyrowave-direct-2026-10-03.md)
- [PyroWave first-packet-to-presentation breakdown](pyrowave-presentation-latency-2026-10-03.md)
- [Stream latency debugging](stream-latency-debugging.md)
- [iPad presentation latency investigation](ipad-presentation-2026-09-14.md)
- [Mobile presentation and controller routing](mobile-controller-presentation.md)
- [Mobile touch input and validation](mobile-touch-input.md)
- [Mobile system keyboard and host shortcuts](mobile-keyboard.md)
- [Stream deadlock validation](stream-deadlock-validation.md)
- [Statistics overlay validation](statistics-metal-overlay-2026-09-13.md)
- [Statistics and shortcut validation](stream-statistics-validation.md)
- [Compatibility matrix snapshot](compatibility-matrix.md)

Validation artifacts and generated reports are under [`validation/`](validation/). Scripts used by those checks remain under [`scripts/`](../../scripts/).
