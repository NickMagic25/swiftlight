# Dependency licensing and distribution

Swiftlight's existing repository LICENSE is GPL-3.0. This is a GPL source distribution, not an App Store distribution/signing approval. Consult the incorporated license text for obligations; distribution must preserve corresponding-source availability, licenses and notices.

| Component | Source / version | License / notice |
|---|---|---|
| Swiftlight | this source tree | repository LICENSE, GPL-3.0 |
| MoonlightAppleVideo | first-party `Packages/moonlight-apple-decoder/` source in this repository | [decoder LICENSE](../Packages/moonlight-apple-decoder/LICENSE), GPL v3; local SwiftPM/CMake package |
| 2026 Steam Controller input | [Nonary/moonlight-qt HID protocol and decoder](https://github.com/Nonary/moonlight-qt/tree/41784d6c09c79f0cf03aea57dcb3a7262916f47e/app/streaming/input/steamcontroller) | GPL-3.0-or-later. Swiftlight's controller package (`Packages/moonlight-apple-controllers`) adapts the report layout and mappings in Swift (`SteamControllerReport.swift`). |
| 2026 Steam Controller features | [Nonary/moonlight-qt controller core, link and attributes](https://github.com/Nonary/moonlight-qt/tree/61cff94a0af7d3f2db7cb8819cba5f15e8619156/app/streaming/input/steamcontroller) | GPL-3.0-or-later. The controller package adapts the IMU, battery, haptic, settings, attribute and output-queue contracts in Swift (`SteamControllerFeatures.swift`). |
| Steam Controller Bluetooth LE layout | [libsdl-org/SDL iOS HID backend](https://github.com/libsdl-org/SDL/blob/9a8de4ad52eb405b8a42fb15ed78b64d435c37e0/src/hidapi/ios/hid.m) | zlib. Used as a reference for the GATT service, characteristic and report-ID layout in `SteamControllerBLELink.swift` and `SteamControllerBluetoothCentral.swift`; no SDL code is copied or linked. |
| GameController motion axes | [libsdl-org/SDL Apple joystick backend](https://github.com/libsdl-org/SDL/blob/9a8de4ad52eb405b8a42fb15ed78b64d435c37e0/src/joystick/apple/SDL_mfijoystick.m) | zlib. Used as a reference for the gyroscope and accelerometer axes, units and gyroscope requirement in the controller package (`GameControllerSensors` in `SteamControllerFeatures.swift`, `GameControllerDevices.swift`); no SDL code is copied or linked. |
| Codec profile probe samples | Small encoded access units derived from Moonlight Qt's codec test samples; provenance retained with the decoder source | GPL v3, Moonlight Qt contributors; codec sample data only |
| PyroWave (Swiftlight direct backend) | `56b007143b471def3e41d5e74d10f73dfc8c8df1` | [NickMagic25/pyrowave](https://github.com/NickMagic25/pyrowave), fork of Themaister/pyrowave; MIT; Swiftlight `Dependencies/pyrowave/LICENSE` |
| PyroWave (standalone decoder backend) | `488564aa2b5ffca0377938c27a1b67fce817c5b9` | Same fork; MIT; `Packages/moonlight-apple-decoder/Dependencies/pyrowave/LICENSE` |
| moonlight-common-c | 62e066388f1a1b133e0bee947b9a374311a3354b | Git submodule LICENSE.txt; GPL v3; explicit targeted patch series |
| ENet | aca87840b57f045a1f7f9299e4b1b9b8e2a5e2f1 | recursive submodule LICENSE; MIT |
| nanors | b1e3c22ca0cdc0bb83e3cd6ed1a2fc77869ed99a | recursive submodule licenses, Reed-Solomon implementation and dependencies |
| Opus | 1.5.2 | BSD-style COPYING in downloaded source; statically built, audio only |
| OpenSSL | 3.6.4 | Apache-2.0 LICENSE.txt in downloaded source; statically built crypto |

Bootstrap verifies pinned archive hashes before compilation and stages the same OpenSSL build for the first-party host package (`Packages/moonlight-apple-host`), whose standalone `prepare-native.sh` uses the same pinned version and hash. Preserve Opus/OpenSSL license copies when distributing the built app. The app bundle build copies notices into Resources. Apple system frameworks are linked through public SDKs. No FFmpeg, Qt, SDL, copied upstream client video decoder, software video decoder or alternative VideoToolbox path is linked into Swiftlight.

The direct PyroWave submodule references a published immutable fork commit.
Its production Metal decoder is built by `CMetalPyrowave` and exposed through
`CPyrowaveBridge`; the encoder and CLI experiment sources are excluded.
Both app packaging paths copy its MIT notice to `Licenses/PyroWave.txt`; a
missing submodule notice fails packaging. See
[dependency maintenance](dev/dependencies.md#direct-pyrowave-dependency).

The existing replay fixture images are deterministically generated patterns created for this repository. Fixture manifests/provenance document encoders and commands. The small profile probe access units retain their separate Moonlight Qt source attribution and provenance. Encoder tooling is used only offline to prepare test media, never shipped as a decoder dependency.
