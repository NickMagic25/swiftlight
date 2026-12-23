# Xcode Cloud and App Store Connect

Xcode Cloud is optional and manual for now. Local builds and GitHub Actions
generate `Swiftlight.xcodeproj` from `project.yml` with `mise run xcodegen`.
The generated bundle, including the shared scheme, is ignored by Git.
See [manual workflows](#workflows) for Apple's discovery requirements.

The repository contains the build hooks and export configuration. Workflows,
Apple account access, tester groups and registered devices are managed in Xcode
or App Store Connect. Editing this repository does not create those remote
workflows, and a local simulator run does not verify Cloud signing or delivery.

## Repository support

| Destination | Scheme | Bundle identifier | Minimum OS |
| --- | --- | --- | --- |
| Mac | `Swiftlight` | `net.edrisil.swiftlight` | macOS 14 |
| iPhone and iPad | `Swiftlight` | `net.edrisil.swiftlight` | iOS/iPadOS 17 |

The shared package supplies Core, Host, Transport and Video. The mobile app
uses UIKit and SwiftUI with the production `MoonlightAppleVideo` decoder and
Metal renderer. The mobile UI test target requires iOS 26. The tvOS compile foundation has no Cloud action.

Each Cloud action starts in a separate environment. The scripts in
[`ci_scripts/`](../../ci_scripts/) provide these steps:

- If Cloud reaches `ci_post_clone.sh`, it installs mise when needed, runs the
  `xcodegen` file task for the action's SDK and resolves Swift packages.
  Mobile archives prepare iOS device
  libraries. Other mobile actions prepare device and simulator libraries,
  because Cloud build actions can select either destination type. macOS
  actions prepare macOS libraries. iPhone and iPad use the same iOS SDK.
- `ci_pre_xcodebuild.sh` gives every Cloud build its `CI_BUILD_NUMBER`, including
  branch builds, and records `CI_COMMIT` as `GitCommitSHA` in the action's plist.
  Release tags also set the marketing version. Set
  `SWIFTLIGHT_RUN_VALIDATION=1` to run the existing SwiftPM, Python and native
  host checks before the action. That gate prepares its own macOS dependencies;
  it does not establish an iPhone or iPad runtime result.
- The app target's license-copy build phase packages the pinned third-party
  notices before signing. Missing inputs fail the build. The app also includes
  the resources appropriate to the destination, including the iOS icon and
  privacy manifest.

Both hooks require `CI_XCODE_SCHEME=Swiftlight` and dispatch using Apple's
`CI_PRODUCT_PLATFORM` (`iOS` or `macOS`) for the current action. iPad destinations
report `iOS`. A missing or unsupported platform fails before dependency setup
or version changes, so a scheme name cannot accidentally select the wrong
native libraries or plist. See Apple's [Cloud environment variable reference](https://developer.apple.com/documentation/xcode/environment-variable-reference).

Follow the [local build guide](README.md#build-and-run-the-app-with-xcode) to
prepare a checkout. Mobile commands use `mise run xcodegen
--platform ios-simulator` for Simulator and `--platform ios` for a device or
archive. `--platform all` prepares every supported native SDK variant.

## Account and product setup

1. Run `mise run xcodegen` and open `Swiftlight.xcodeproj` using a toolchain that supports the
   repository's Swift 6.3 requirement and the desired iOS SDK. Select the
   `Swiftlight` target and the intended destination. Keep automatic signing.
   Set your local team in the ignored `Local.xcconfig` as described in the
   [signing guide](signing.md). Cloud uses `CI_TEAM_ID` from the build environment.
2. In Xcode's Cloud report navigator, configure the `Swiftlight` scheme's iOS
   and macOS actions for `NickMagic25/swiftlight`. Retain the existing macOS
   distribution settings. Grant Apple's
   GitHub integration access to this repository, including its pinned recursive
   dependencies. All requested changes must be present on the remote branch
   before a Cloud build can consume them.
3. Use the existing Swiftlight App Store Connect record with bundle identifier
   `net.edrisil.swiftlight` for both macOS and iOS/iPadOS. Ensure the record has
   the iOS platform enabled and that Cloud's iOS action uses that same product.
   Both destinations use the shared identifier with their platform-specific
   plists and provisioning. Confirm the Developer team and matching App ID
   before configuring distribution.
4. Create an internal TestFlight tester group and add the intended testers.
   Register the physical iPhone and iPad UDIDs in the same Developer team for
   ad-hoc installation. TestFlight does not require UDID registration.
5. Complete any account agreements and the product's required App Store Connect
   metadata, including the actual encryption and privacy declarations. Use the
   app's behavior and [dependency licensing record](../licensing.md), not a
   placeholder answer, when preparing distribution.

Apple's [Cloud distribution setup](https://developer.apple.com/documentation/xcode/distributing-your-xcode-cloud-builds-through-testflight)
can associate or create the app record and configure internal testing. A
matching record and a successful archive are still required before testers
receive a build.

Earlier iOS builds used `net.edrisil.swiftlight.ios`. New archives and registered-device
exports use `net.edrisil.swiftlight`; the export helper rejects archives with the
earlier identifier. Existing iOS app data and Keychain credentials do not migrate
automatically across that identity change. Preserve the earlier installation and
pairing state during validation; see the [mobile migration note](../mobile.md#build-and-run).

## Workflows

Use [Manual Start](https://developer.apple.com/documentation/xcode/configuring-start-conditions)
for any Swiftlight workflow you keep in Xcode Cloud. Remove automatic branch,
pull request, tag and scheduled start conditions in the workflow settings.
These settings live in Apple's service. A repository change cannot disable
an existing automatic trigger.

Apple's [project setup requirements](https://developer.apple.com/documentation/xcode/setting-up-your-project-to-use-xcode-cloud)
expect a project or workspace and shared scheme in source control. A manual
start still requires project discovery. The post-clone hook can regenerate the
project for an existing workflow only if Cloud reaches that step. If discovery
fails, build or archive locally with the [generated project](README.md#generating-the-project).
Keep generated files out of the development branch.

For a manual build, select the shared `Swiftlight` scheme. Use the macOS or
iOS action as appropriate and set `SWIFTLIGHT_RUN_VALIDATION=1` for the full
host validation gate. For a beta, use TestFlight internal testing. A release
archive intended for external testing requires TestFlight and App Store
distribution. Keep the existing GitHub macOS release workflow in place.

Select one iPhone and one iPad on the latest available iOS/iPadOS 26 runtime.
Also run the pair on iOS/iPadOS 27 using an Xcode Cloud environment that actually
provides that SDK and runtime. If the versions cannot coexist in one environment,
use a second manual workflow with the other Xcode/runtime pair.
Do not relabel a 26 run as 27 coverage when the 27 environment is unavailable.
Pin the selected Xcode and macOS versions in the workflow so toolchain changes
are reviewable. The app targets iOS 17 and the UI test target requires iOS 26.

The UI test action exercises launch, host/settings navigation, forms and
rotation and retains screenshots in its result bundle. Test both device
families even though their executable is shared. Test results do not replace a
physical-device stream check: hardware decode, audio, local-network consent,
Keychain access and touch/controller input need an actual compatible host.

For the mobile native cryptography check, first bootstrap the simulator
libraries and boot the intended simulator, then run
`scripts/validate-mobile-crypto.sh <simulator-UDID>`. This exercises the actual
mobile static crypto build with ephemeral test data: random bytes, identity
and PKCS#12 creation, signing, tamper rejection and an AES vector. It saves
results and imported symbols under `.build/native-mobile-tests/`. It does not
use the app's Keychain or establish successful live host pairing. Keep this
as a focused local/device-tool check; the Cloud UI test action uses its normal
scheme and simulator destinations.

Apple distinguishes [build and archive actions](https://developer.apple.com/documentation/xcode/configuring-your-xcode-cloud-workflow-s-actions)
and their deployment preparation settings. Builds marked internal testing only
cannot later be promoted to external testing or the App Store; use a new release
archive for that path. External TestFlight distribution is subject to beta
review, as described in [distribution workflow configuration](https://developer.apple.com/documentation/xcode/creating-a-workflow-that-builds-your-app-for-distribution).

### Shared release versions

When manually running a Cloud release, select the same `vX.Y.Z` tag for iOS
and macOS if the workflow supports it. Pushing a `v*` tag still triggers the
GitHub macOS direct-download workflow. The Cloud pre-build
hook rejects prerelease, malformed or ambiguous versions before changing
the plist selected by the action's platform.

For example, release tag `v0.2.0` produces marketing version `0.2.0` on both
platforms. Cloud build `42` sets build `42` in the action's plist: iOS builds
update `App/Mobile-Info.plist`, and Mac builds update `App/Info.plist`. A later
branch build uses its checked-in marketing version and its own Cloud build
number. Set the mobile Cloud product's next build number above any previously
uploaded build number; do not reset its counter
while reusing an App Store Connect version. Local builds retain their checked-in
version until explicitly versioned or built by Cloud.

The numeric `CFBundleVersion` remains the Cloud build number. `GitCommitSHA`
stores the full commit hash supplied by `CI_COMMIT`; malformed hashes fail
before changing the plist. Settings → About shows the version, build number
and first seven characters of the hash, for example `0.2.0 (42, a1b2c3d)`.
Builds without commit metadata show just the version and build number. The
version helper removes any stale hash when no commit is supplied.

Run the version and dispatch regression tests locally with:

```sh
mise run xcodegen --generate-only
mise exec -- python3 -m unittest discover -s Tests/Release -v
```

## Registered-device ad-hoc delivery

A successful iOS archive can provide a signed ad-hoc IPA as a Cloud artifact.
Apple exposes its export location through `CI_AD_HOC_SIGNED_APP_PATH`; the
TestFlight export uses `CI_APP_STORE_SIGNED_APP_PATH`. These are separate signed
exports of the same universal application. Confirm that both artifacts were
actually produced in the archive's report before calling both channels ready.
See Apple's [environment variable reference](https://developer.apple.com/documentation/xcode/environment-variable-reference).

Download and retain the ad-hoc artifact from the successful Cloud archive. If a
Cloud run did not produce it, download the `.xcarchive` and export locally using
the signing account for the same team:

```sh
scripts/export-mobile-adhoc.sh \
  .build/archives/Swiftlight-iOS.xcarchive \
  .build/exports/Swiftlight-iOS-ad-hoc
```

The helper checks `Products/Applications/Swiftlight.app` in the archive and
verifies that it is the universal Swiftlight iOS device app,
then uses [`Mobile-AdHoc-ExportOptions.plist`](../../App/Mobile-AdHoc-ExportOptions.plist).
Its `release-testing` method is the current Xcode name for ad-hoc distribution.
It retains the archive's version and team, exports one universal IPA, and allows
Xcode to refresh provisioning for already registered devices. It does not
register devices or upload to App Store Connect.

Install that IPA on the registered iPhone and iPad with Xcode's device tools or
Apple Configurator and verify launch and a real stream. If the registered-device
set changes, refresh the provisioning and re-export. A simulator `.app`, an
unsigned archive, or a successful export command alone is not a physical-device
installation result. Apple's [registered-device distribution guide](https://developer.apple.com/documentation/xcode/distributing-your-app-to-registered-devices)
describes device registration, profile selection and installation.

## Mobile bundle privacy and resources

`App/PrivacyInfo.xcprivacy` records `CA92.1` for the mobile app's own saved
preferences and `35F9.1` for elapsed-time measurements and timers. These match
`MobileClientModel`'s `UserDefaults` calls and the shared diagnostic timeline's
`systemUptime` use. The app does not automatically upload diagnostic reports or
send data to an analytics service. Review the manifest when adding a dependency
or a new required-reason API; do not declare file-timestamp access merely to
silence a validation message. Inspect the final linked device binary as well
as app source, because static native dependencies can contribute API imports.
Apple documents the [allowed API categories and reasons](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype).

The mobile OpenSSL build disables stdio, POSIX file helpers, console prompts,
configuration autoloading and external module builds, and obtains secure random
bytes through Apple's system RNG. A documented [mobile-only source patch](../../patches/openssl/README.md)
omits the unused file-store registration from its default and base providers,
allowing static linking to remove the file-store object's `stat` import.
Swiftlight's pairing bridge uses memory BIOs and does not use this store.
The simulator crypto gate verifies identity/PKCS12, signatures, tamper rejection,
AES ECB/CBC/GCM vectors and unavailable file-store lookup. The relinked device
app was also checked for absent `stat`, `fstat` and `lstat` imports. Repeat these
checks after dependency changes and relinking; they do not replace signing,
privacy review or App Store Connect processing. Do not add a file-timestamp
reason merely to hide an unexpected dependency import.

The icon lives in `App/MobileAssets.xcassets`. Reproduce its opaque 1024-pixel
PNG with `CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" swift
scripts/generate-mobile-icon.swift`. The platform applies its own icon mask.
Then run `bash scripts/generate-macos-icon.sh` to update `App/AppIcon.icns`
from that same artwork. The Mac resource includes all standard sizes through
512-point @2x. Mac Xcode builds also enable App Sandbox with the network and
user-selected file permissions described in [signing](signing.md#mac-app-store-and-testflight).

## Preserve the macOS release channel

The secondary `scripts/build-app.sh` packager remains in the GitHub macOS
release workflow until the Cloud distribution migration is validated. GitHub
continues to host source and release downloads; Apple-managed signing keys
remain in Apple's service when using Cloud-managed signing.

For Homebrew-compatible direct distribution, use the Cloud Developer ID signed
export at `CI_DEVELOPER_ID_SIGNED_APP_PATH`, package and notarize the DMG, then
upload only the verified artifact and checksum to the matching GitHub Release.
Use a repository-scoped publishing credential, without exporting Apple's
cloud-managed private keys to GitHub.

Do not replace the existing GitHub `Release macOS` workflow until one Cloud
archive has packaged all required licenses, produced a signed and notarized DMG,
and passed launch on a clean Gatekeeper-enabled Mac. The shared license-copy
phase does not by itself complete this macOS migration. Preserve the existing
signing secrets until the replacement path has passed those checks.

See [cloud-managed certificates](https://developer.apple.com/help/account/certificates/cloud-managed-certificates)
and [Mac distribution packaging](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)
for the Apple-managed path.
