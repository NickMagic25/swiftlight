# Shared host feedback fixtures

Authored 2026-12-16. These independently synthesized values model the common
controller feedback semantics in the following fixed host sources:

| Host | Revision and source | License |
| --- | --- | --- |
| Sunshine | [`62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c`, `src/stream.cpp`](https://github.com/SunshineStream/Sunshine/blob/62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c/src/stream.cpp#L176-L220) | GPL-3.0-only |
| Vibepollo | [`227cd5ef792e80fdbaf23a281bd705a392ad67be`, `src/stream.cpp`](https://github.com/Nonary/Vibepollo/blob/227cd5ef792e80fdbaf23a281bd705a392ad67be/src/stream.cpp#L417-L465) | GPL-3.0-only |
| Rubylight | [`b138e533a82fa772e659e86f9a46cf746ed54089`, `rust/host/stream/src/stream/control/haptics.rs`](https://github.com/RamazanKara/Rubylight/blob/b138e533a82fa772e659e86f9a46cf746ed54089/rust/host/stream/src/stream/control/haptics.rs#L267-L299) | GPL-3.0-only |

The resource-loading and production-boundary test pattern was informed by
[Nightjar at `3c752f7eae742352d7dedf5c0e5384f539d0bf61`](https://github.com/RamazanKara/nightjar/tree/3c752f7eae742352d7dedf5c0e5384f539d0bf61/app/src/test/resources/protocol)
(GPL v3). No Nightjar or host source, tests or expressive response text was copied
or adapted. Protocol constants and newly chosen synthetic values are used here.
The effect interpretations are the existing package decoder's documented
DualSense contract; these hosts relay the game-selected modes and ten parameters,
so Stiff/simple feedback and Click do not identify a distinct host family.

`shared-host-feedback.json` is a test envelope, not a control-wire packet. Its
effect `type` and raw `payload` bytes enter the real
`AdaptiveTriggerEffect.dualSense(type:payload:)` decoder. Literal expected strengths
are independent oracles. Stiff01, partial feedback, zero force, empty/off and a
two-zone factory feedback effect are positive controls. Click/simple weapon stays
unsupported. Short/long blocks, an invalid mask and an unknown mode are authored
rejection controls, not claims that any host emits invalid data.

The same tests deliver decoded effects and explicit off to real
`ControllerSession` instances through synthetic GameController profiles and the
existing output recorders. Optional left/right values exercise independent side
selection at this typed boundary. Rumble values exercise actual handle/trigger
routing and stop, pause and stale session/attachment admission. Native-source
factories are inert; no device enumeration, native HID/Bluetooth source, PC,
Keychain, app build or UI is needed.

The package owns no control-wire header, byte-order, controller-number or
`0x08`/`0x04` side-flag parser. Its rumble inputs are already parsed values. The
app's policy that converts unsupported/malformed effect results to off is outside
this package: these tests prove those blocks produce no decoded effect and that
explicit off routes correctly, not automatic host-block clearing. Raw framing,
encrypted delivery, transport callback admission and real device/host output are
separate gates. These mocks establish no physical haptics or live compatibility.

All fields were newly authored. There are no captures, identities, addresses,
pairing values, credentials, certificates, keys, serials or media to sanitize.

Run from this package directory on macOS (Swift 6.3):

```sh
CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" swift test --disable-sandbox --manifest-cache none --filter HostFeedbackFixtureTests
```
