# Prepare and collect app pacing captures

This is the app adapter for the [portable benchmark kit](pacing-benchmark-kit.md). The analyzer can run without Swiftlight's source or build tools. Preparing an app still requires this checkout, its pinned dependencies and the Xcode/toolchain described in the [build guide](README.md#build-and-run-the-app-with-xcode). Preparation compiles the primary `Swiftlight.xcodeproj` / `Swiftlight` scheme. It does not launch, install, sign, pair, connect to a host or establish live presentation acceptance.

## Prepare a new optimized app

Run from the **capture/analyzer checkout** root, using a destination that does not exist. The separate toolkit checkout owns `prepare-benchmark-kit.py`; see the [two-checkout setup](pacing-benchmark-kit.md#prepare-from-two-checkouts).

```sh
python3 scripts/prepare-pacing-capture.py --output artifacts/capture-mac-01 --sdk macosx
python3 scripts/prepare-pacing-capture.py --output artifacts/capture-simulator-01 --sdk iphonesimulator
python3 scripts/prepare-pacing-capture.py --output artifacts/capture-device-01 --sdk iphoneos
```

Each invocation bootstraps that SDK's dependencies, then requests a Release `-O`, whole-module, single-architecture build with `SWIFTLIGHT_BENCHMARK_CAPTURE` and signing disabled. Device compilation uses arm64; Mac and simulator compilation use the build machine's architecture. `--skip-bootstrap` uses already prepared native inputs and still records their actual hashes. A missing library fails preparation. Existing directories, files and symlinks are refused rather than overwritten.

The output directory contains `Swiftlight.app`, `capture.json`, `source-manifest.json`, `native-inputs.json`, `app-files.json` and `executable-dependencies.txt`. `capture.json` identifies the actual prepared executable SHA256, dirty-tree source manifest SHA256 as well as Git revision, pinned submodule status, prepared native input hashes, compiler/Xcode/SDK versions, architecture, actual checked optimization/compilation conditions and unsigned compile-only scope. The source and bundle manifests contain relative names and hashes, not source contents. Raw command lines, build settings, logs and Derived Data stay outside the portable directory in the checkout's ignored `.build/pacing-capture-preparation/<unique>/`. On failure, a safe `failure.json` is retained in the new output directory; private build material is retained in that ignored workspace.

For the ordinary Release control, prepare another new destination:

```sh
python3 scripts/prepare-pacing-capture.py --output artifacts/ordinary-release-01 --sdk macosx --ordinary-release
```

This control omits the capture compilation condition. Runtime environment flags cannot activate pacing capture in an ordinary Release. Normal Debug retains the existing capture defaults and old latency trial behavior. Optimized capture does not activate the old latency overrides, latency checkpoints or UIKit hierarchy capture. The CPU gate check is `python3 Tests/PacingReplay/test_capture_adapters.py`; it compiles the actual gate and lifecycle methods under all three modes with scalar collaborators, not a running app.

## Owner preparation before a measured run

The unsigned result is a compile-only artifact. It is not a signed, installed or live-device-ready app. The owner must arrange the intended stable signature, permissions and installation using the existing [signing guide](signing.md), [mobile guide](../mobile.md) and Xcode tooling before measurement. Device builds need owner provisioning/signing; simulator compilation does not establish an iPhone or iPad run. Do not replace an executable inside a running or installed app. Quit a previous instance before deliberately launching a separate prepared build.

Signing or resigning can change executable bytes. Hash the exact resulting app used for the campaign after that preparation, and use that SHA256 in `app_executable_sha256`; do not reuse the unsigned `capture.json` executable hash for a changed binary. Retain the matching source manifest SHA256 in `app_source_sha256`. For example, after owner preparation, using the actual local app paths:

```sh
shasum -a 256 /path/to/Swiftlight.app/Contents/MacOS/Swiftlight
shasum -a 256 /path/to/mobile/Swiftlight.app/Swiftlight
```

Keep provisioning material, signing identities, device identifiers, host details and raw build logs private. Portable campaign metadata uses the kit's nonsecret opaque machine/display labels and hashes. An unsigned receipt cannot attest to the owner-signed binary's runtime settings, permissions or actual display path.

## Enable and collect one whole run

Both compile support and runtime opt-in are required. Before each trial, record its display case, run kind, repetition and cadence reference in the prepared app's process environment. These fields are comparison inputs, not merely optional labels. The two enable flags alone default to an unclassified display, unavailable/infeasible reference and repetition 1; those captures cannot produce a complete eligible comparison.

For an initial **descriptive** steady trial on a MacBook ProMotion display, set the following through the owner's Run scheme or chosen launch mechanism:

```text
SWIFTLIGHT_PACING_CAPTURE=1
SWIFTLIGHT_PACING_PROFILE=benchmark240-v1
SWIFTLIGHT_PACING_DISPLAY_CASE=macBookProMotion
SWIFTLIGHT_PACING_REPETITION=1
SWIFTLIGHT_PACING_RUN_KIND=steady
SWIFTLIGHT_PACING_REFERENCE=unavailable
SWIFTLIGHT_PACING_REFERENCE_FEASIBLE=0
SWIFTLIGHT_PACING_REFERENCE_INFERRED=0
```

Remove any inherited `SWIFTLIGHT_PACING_SLOT_SECONDS` for this unavailable-reference trial. Change the display case to the actual case, and set repetition 2 or 3 **before** each corresponding launch. Choose the existing pacing mode in the app: **On decoded frame** records `immediate`; **Display paced** records `displayLink`. There is no pacing-mode environment switch. Keep the planned source rate fixed across compared modes and repetitions.

This version provides **no independent reference-calibration procedure**. If the owner has no separately justified feasible reference, leave the reference unavailable and feasibility false. For an otherwise valid, in-range capture, each trial's analysis then reports `unavailableReference`, zero eligible seconds and an incomplete window, even after a long recording. Once the other comparison prerequisites are met, the campaign currently returns aggregate `defer` with `incompatibleRuns` because it has no eligible fitted-period cohort; missing metadata or other condition failures can produce different aggregate reasons. Per-trial `cadenceBelowTarget`, `coverageBelowTarget` and `insufficientEligibleWindow` reasons follow from that lack of eligible evidence; they do not measure performance against a feasible reference. The descriptive workflow still tests collection, identities, accounting and import. Do not spend a full comparison campaign expecting the enable flags alone to create eligible timing evidence.

The exact profile uses finite limits of 262144 source records, pending joins and dedup keys each; 524288 presentation attempts; 65536 metadata/exclusion entries; 901 aggregate bins; and 900 seconds from the first observation. Omit the profile only when intentionally using the old 65536-frame/attempt, 1200-second defaults. Empty, misspelled or unknown profile values disable capture and emit the safe `unsupportedProfile` message in the `PacingCapture` log category; they never silently select another budget. A profile does not change renderer pacing, settings, scoring, warmup or required eligible duration. Reaching any limit keeps an immutable prefix with a stop reason; it cannot establish a passing whole run.

The following values select the declared plan; they do not control the display or establish the truth of a declaration:

| Variable | Values / meaning |
| --- | --- |
| `SWIFTLIGHT_PACING_DISPLAY_CASE` | `externalAdaptiveSyncMac`, `macBookProMotion`, `iPadPro`, `iPhoneProMotion`; omitted is `unclassified` |
| `SWIFTLIGHT_PACING_RUN_KIND` | `steady`, `transition`, `variableSource` |
| `SWIFTLIGHT_PACING_REPETITION` | `1`, `2`, `3`; set separately for every recorded trial |
| `SWIFTLIGHT_PACING_REFERENCE` | `unavailable`, `continuous`, `quantized`, `intentionallyRetimed`; omitted is `unavailable` |
| `SWIFTLIGHT_PACING_SLOT_SECONDS` | Declared finite slot from 0.001 to 1 second, when relevant |
| `SWIFTLIGHT_PACING_REFERENCE_INFERRED` | `1` labels an inferred reference; mobile quantized references are always inferred |
| `SWIFTLIGHT_PACING_REFERENCE_FEASIBLE` | `1` attests a separately established feasible reference |

Do not declare a reference feasible just because an observed sequence looks regular. Source frame identity, RTP provenance, generation and valid presentation timestamps remain required for the relevant cadence/accounting populations. Clock calibration is required for cross-clock latency and Build's baseline-relative latency comparison; a complete cadence/coverage result can support Drop without those latency samples. Requested FPS, display traits and GPU completion do not substitute for confirmed presentation or physical scanout. Capture overhead has not been measured merely by enabling this optimized path.

A separately justified reference must be established **before** mode comparison, outside the capture being scored, for the actual device, display route, source rate and intended cadence. Retain the method, conditions, uncertainty and limitations privately with the campaign. A model's advertised maximum refresh rate, requested FPS or fitted intervals from this same recording are not such evidence. If that evidence does not exist, use the unavailable example above.

Only when such evidence already exists, declare its actual kind. A `continuous` reference is accepted only for a Mac case with recorded zero update granularity and valid min/max intervals that include the source period; remove any unused slot variable. For a `quantized` reference, also set `SWIFTLIGHT_PACING_SLOT_SECONDS` to the independently justified slot period (finite, 0.001–1 second); set `SWIFTLIGHT_PACING_REFERENCE_INFERRED=1` when inferred. Mobile quantized references are always marked inferred, and an inferred label does not establish feasibility. Set `SWIFTLIGHT_PACING_REFERENCE_FEASIBLE=1` only to attest the retained independent evidence. Keep the complete reference declaration, including slot and inferred label, identical across compared trials. Runtime contradictions can still force Defer. Existing app modes supply no intentional retiming schedule; selecting `intentionallyRetimed` does not add one.

On Mac, an owner can launch the exact separately prepared app executable with the environment, after completing signing/permission preparation:

```sh
env -u SWIFTLIGHT_PACING_SLOT_SECONDS \
  SWIFTLIGHT_PACING_CAPTURE=1 SWIFTLIGHT_PACING_PROFILE=benchmark240-v1 \
  SWIFTLIGHT_PACING_DISPLAY_CASE=macBookProMotion \
  SWIFTLIGHT_PACING_REPETITION=1 SWIFTLIGHT_PACING_RUN_KIND=steady \
  SWIFTLIGHT_PACING_REFERENCE=unavailable \
  SWIFTLIGHT_PACING_REFERENCE_FEASIBLE=0 SWIFTLIGHT_PACING_REFERENCE_INFERRED=0 \
  /path/to/Swiftlight.app/Contents/MacOS/Swiftlight
```

Select the existing immediate or display-link pacing setting, collect the planned single session, then disconnect locally or otherwise complete that session normally. Final diagnostics freeze before input release, admission close and native teardown. One terminal envelope is retained at the process temporary directory's `SwiftlightLatency/stream-<time>-<suffix>.json`; on a normal terminal-launched Mac process this is under `$TMPDIR/SwiftlightLatency`. The existing **Export Last Stream Diagnostics** action also exports the retained terminal attempt. Prefer that action when the app's actual sandbox/process temporary path differs from the shell's. Copy the terminal envelope as a new immutable trial file; do not concatenate periodic snapshots or edit it in place.

```sh
ls -lt "${TMPDIR%/}/SwiftlightLatency/"
cp "/actual/temporary/SwiftlightLatency/stream-SELECTED.json" "/new/trials/mac-immediate-r1.json"
shasum -a 256 "/new/trials/mac-immediate-r1.json"
```

On iPhone/iPad, put the complete per-trial environment above in the owner's Run scheme before launching the correctly signed/installed capture build, using `iPhoneProMotion` or `iPadPro` for the actual case and the correct repetition. Reference unavailability remains explicit; selecting a mobile case does not justify slots. Pacing-only sessions do not emit the old 20/30/40-second latency checkpoints. Completing/disconnecting a session freezes exactly one terminal capture before clearing pipeline/transport owners, then waits for its queued write during teardown. The file is in the app data container at `Library/Application Support/SwiftlightLatency/mobile-<time>-<run>-1.json`. The trailing `-1` is the file's terminal sample number, **not** the plan's repetition; inspect the recorded plan rather than deriving repetition from this filename. The mobile writer retains the newest 32 mobile JSON files, so retrieve each planned run before it can age out. Do not force-kill the app while a terminal write is still pending.

For an already running, owner-selected simulator, locate its installed app's data container and copy the selected terminal file (these are manual commands, not preparation actions):

```sh
xcrun simctl get_app_container <SIMULATOR-UDID> net.edrisil.swiftlight data
cp "/returned/container/Library/Application Support/SwiftlightLatency/mobile-SELECTED-1.json" "/new/trials/ipad-display-link-r1.json"
shasum -a 256 "/new/trials/ipad-display-link-r1.json"
```

For a physical iPhone or iPad, use Xcode's **Devices and Simulators** window to download that app's container after the run. Copy only the selected `AppData/Library/Application Support/SwiftlightLatency/mobile-…-1.json`, not the whole container, into the portable trial directory. Device container retrieval and signing availability depend on the owner's deployment/provisioning path. Neither a simulator file nor a successful device SDK build replaces separate real iPhone and iPad presentation gates.

Supply each file's actual SHA256, exact app executable/source hashes and declared matching conditions to the [campaign interface](pacing-benchmark-kit.md). Keep the original terminal envelope bytes: the analyzer unwraps its `pacingCapture` population, which is independent of the envelope's bounded recent renderer summaries and their latency caveat. A missing terminal file, invalid profile, truncated capture or unavailable timing remains missing evidence. No automatic upload is added.

## Match the import to the recorded trial

Use **one campaign per device, display and source rate**, with the same run kind, reference and fixed conditions. Use separate campaigns for a different source rate, a different variable-source pattern or a transition protocol. Each mode/repetition pair may occur only once. Do not pool the 60 fps and 120 fps runs or multiple devices into one campaign.

Before importing, prepare the kit's declared fixed-conditions JSON. Reuse exactly that file for compared trials; record the source rate in its `client_settings` label, for example `"client_settings": "120fps fixed codec resolution bitrate HDR"`. Use only the toolkit's allowed nonsecret labels; keep mode and repetition out of the fixed-conditions file. For pacing campaigns, the Mac importing the files is deliberately **not observed**: import does not collect `environment-before.json` or `environment-after.json`. Collection-device conditions come from the capture's recorded observations and the owner's explicit declarations; missing collection-device facts remain unavailable.

For the MacBook example above, if the app was set to **On decoded frame**, the import labels must be `--mode immediate --repetition 1 --display-case macBookProMotion`. If the app was set to **Display paced**, use `--mode displayLink`. Repetitions 2 and 3 require separately launched captures whose plans already record 2 and 3. Do not relabel repetition-1 bytes to fill those slots or edit the original JSON. Wrong labels fail with `campaign.modeMismatch`, `campaign.repetitionMismatch` or `campaign.displayCaseMismatch`.

## Read the comparison's disposition

- **Drop** means an existing mode meets the cadence/coverage criteria in all three complete matched repetitions, so this evidence does not justify building the proposed source-paced owner. It does not discard the capture or certify physical VRR.
- **Defer** means the evidence does not support that decision: for example the reference is unavailable, repetitions/windows are incomplete, conditions conflict, or experimental evidence is missing. More wall time cannot repair an unavailable reference or incorrect trial metadata.
- **Build** requires both existing-mode baselines to fail consistently, three complete passing `experimentalSourcePaced` repetitions and the required baseline-relative latency evidence. The current app has no native `experimentalSourcePaced` setting, so **a real Build campaign is unreachable in this version**. The synthetic Build control tests the analyzer only.

With independently justified reference evidence the current app can reach Drop or Defer. Without that prerequisite, expect Defer. None of these dispositions authorizes a default change or establishes physical scanout, HDR or input-to-photon acceptance.
