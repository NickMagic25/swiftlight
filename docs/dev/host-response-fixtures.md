# Package-owned host response fixtures

This fixture pack exercises existing reusable packages without building or
launching Swiftlight or contacting a gaming PC. It uses source-informed synthetic
Sunshine, Vibepollo and Rubylight replies, following Nightjar's resource-loading
and in-process test pattern. No real host response capture was used.

## Ownership and demonstrated paths

| Boundary | Resources and tests | What executes |
| --- | --- | --- |
| Host XML | [`HostResponses/`](../../Packages/moonlight-apple-host/Tests/MoonlightGameStreamHostTests/Fixtures/HostResponses/README.md), [`HostResponseFixtureTests`](../../Packages/moonlight-apple-host/Tests/MoonlightGameStreamHostTests/HostResponseFixtureTests.swift) | The real package `HostXML` parser reads serverinfo, app lists, operation keys and XML status. |
| Host actions | The same resources and test suite, using the existing `FixtureServer` | Real `HostClient` discovery, authenticated refresh, app listing, launch, resume, running-app conflict and explicit quit sequencing; endpoint, custom-port and scoped-address assertions; permission and trust rejection. The HTTP transport is in process. |
| Loopback HTTPS | `fixtureXMLTraversesHostClientAndRealLoopbackMutualTLS` and the existing `LocalMutualTLSPeer` | On macOS 15+, real `HostClient` requests pass through `URLSessionHostTransport` and its TLS delegate to `127.0.0.1` with test identities, a pinned server certificate and an exact client-certificate check. Only HTTP discovery is scripted. |
| Controller effects and ownership | [`shared-host-feedback.json` and provenance](../../Packages/moonlight-apple-controllers/Tests/MoonlightAppleControllersTests/Fixtures/README.md), [`HostFeedbackFixtureTests`](../../Packages/moonlight-apple-controllers/Tests/MoonlightAppleControllersTests/HostFeedbackFixtureTests.swift) | Raw effect type/payload bytes enter `AdaptiveTriggerEffect.dualSense`; decoded effects and already-parsed motor values enter real package `ControllerSession`/`ControllerManager` paths with synthetic GameController profiles and output recorders. |
| Native RTSP/control wire | Root transport/common-c integration, outside both standalone packages | Supplemental validation only. Neither XML session URLs nor typed controller values exercise RTSP/control framing, byte order, encrypted delivery or transport callbacks. Native incomplete-reply validation remains incomplete and excluded from demonstrated coverage. |

The host package depends on no Swiftlight module. Its existing private HTTP/XML
implementation and test-only in-process peer remain the boundary; this work adds
no public mock transport API or host emulator. The controller package likewise
depends on no app or stream transport. Its native-source factories in these new
tests are inert, and its device/output objects are synthetic.

## Host cases

The per-family corpus includes public HTTP and authenticated free/busy serverinfo,
escaped app titles and HDR metadata, a valid empty list, launch and resume success,
explicit remote cancel and selected refusal responses. `profiles.json` records
expected fields and operation failures. Source pins, license links and synthesis
details live with the [host resources](../../Packages/moonlight-apple-host/Tests/MoonlightGameStreamHostTests/Fixtures/HostResponses/README.md).

Sunshine's selected source exposes global running-app state on public HTTP;
Vibepollo and Rubylight project public free state and caller-scoped authenticated
state. Vibepollo/Rubylight app metadata and permission explanation tiles are
distinct from Sunshine's standard entries. Rubylight's `RustHostVersion=7.9.4`
and optional empty fields are retained. Wire `appversion=7.1.431.-1` and
`GfeVersion=3.23.0.74` do not identify a host release. Selected capability values
model examples, not universal host or hardware support.

The action tests verify the difference between `gamesession` and `resume`, preserve
the returned `rtsp`/`rtspenc` URL, and keep XML protocol status separate from HTTP
status. In the loopback test, refusal XML is deliberately carried inside HTTP 200;
changing it to HTTP 401/403/503 would exercise a different transport path. A
refused operation does not retry unencrypted HTTP. Conflicting running apps do
not trigger implicit cancel; explicit quit observes a subsequent free state.
There is no invented `/status` request.

Positive and rejection controls share the production parser/client paths:
unauthenticated pairing claims stay untrusted, changed pins and authenticated
host IDs reject, scoped IPv6 and custom ports remain attached to the contacted
endpoint, malformed XML/ports reject, and legacy pairing remains unsupported.
Strict scripted reply queues fail when exhausted instead of substituting a
success response. These checks do not alter production identity, certificate,
redirect, scope or port policy.

## Controller cases and remaining boundary

The three pinned hosts share the relayed feedback layout, so the controller corpus
records all three revisions beside one set of synthetic values. Twelve raw
blocks cover simple feedback/Stiff01, partial and zero force, empty/off, factory
feedback with independent zone levels, unsupported Click/simple weapon, and
malformed/unknown blocks. Literal expected values are compared with the real
`MoonlightControllerCore` decoder.

Real package sessions then exercise independent left/right application, explicit
off, pause, departed attachment rejection and session replacement with a current
session positive control. Asymmetric rumble values exercise handle and trigger
routing, normalization and zero-stop behavior. A decoded effect does not grant an
unsupported controller route.

The package reports unsupported/malformed effects; the app adapter owns converting
those results to off. The tests prove rejection and explicit off routing, not
automatic clearing of an earlier host effect. Optional sides at the package API
do not prove parsing of the wire's side flags. Rumble values are already parsed.
Control packet framing, controller numbers, side flags, encrypted delivery and
native callback/session admission remain transport responsibilities. No parser
is copied into a package test to manufacture that coverage.

## Ordinary standalone commands

Use Swift 6.3 on macOS. The host package needs its pinned OpenSSL input staged
under its own `.build/native`; see the [native preparation options](../../Packages/moonlight-apple-host/README.md#native-dependency).
Its preparation script can build from verified source without an app bootstrap.
If the matching native input is already staged, it need not be prepared again.

From `Packages/moonlight-apple-host`:

```sh
scripts/prepare-native.sh
mkdir -p .build/ModuleCache
CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" swift test --disable-sandbox --manifest-cache none --jobs 2 --filter HostResponseFixtureTests
```

The full host package suite is a separate check:

```sh
CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" swift test --disable-sandbox --manifest-cache none --jobs 2
```

From `Packages/moonlight-apple-controllers`, which needs no native bootstrap:

```sh
mkdir -p .build/ModuleCache
CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" swift test --disable-sandbox --manifest-cache none --jobs 2 --filter HostFeedbackFixtureTests
CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" swift test --disable-sandbox --manifest-cache none --jobs 2 --filter '(HostFeedbackFixtureTests|DualSenseCoreTests|DualSenseRouteTests|GenericControllerQualificationTests)'
```

These are ordinary package commands, not claims about their most recent result.
Record the exact source, command, environment restrictions, skipped cases and
failures for each execution. A focused fixture pass does not establish a passing
full package suite; retain artwork failures and baseline comparisons as separate
observations without inferring their cause. The loopback test is availability
gated and must be reported as skipped when it cannot run.

## Privacy and acceptance limits

All committed response identities, application metadata and route values are
newly synthetic. XML addresses use documentation ranges; actual network requests
use the loopback listener only. Test-only cryptographic identities and memory vaults
do not read or replace owner Keychain items, persisted pins, saved hosts or app
settings. Raw captures, credentials, private keys, pairing links, serials and
media are not fixture inputs.

The pack establishes only the software paths actually executed. It does not
establish a live Sunshine/Vibepollo/Rubylight compatibility result, production
pairing, signed relaunch persistence, local-network permission, Bonjour,
physical-controller effects, streaming quality, HDR, presentation or physical
latency. See [host protocol details](host-protocol-details.md),
[transport ownership](transport.md) and the [manual acceptance gates](manual-validation.md)
for the remaining consumer checks.
