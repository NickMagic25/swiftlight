# Synthetic native host response fixtures

These newly authored resources exercise Swiftlight's pinned common-c production
parsers. Their file-loading/in-process test structure is informed by
[Nightjar at `3c752f7eae742352d7dedf5c0e5384f539d0bf61`](https://github.com/RamazanKara/nightjar/tree/3c752f7eae742352d7dedf5c0e5384f539d0bf61/app/src/test/resources/protocol).
No Nightjar fixture/test text, host capture, certificate, key, identity or media
was copied. Nightjar is GPL-3.0; the host implementations below declare GPL-3.0-only.
Existing repository and dependency license notices continue to apply.

Response shapes were inspected at these fixed host revisions on 2026-12-16:

| Host | Revision | Source of the represented shapes |
| --- | --- | --- |
| Sunshine | `62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c` | [`src/rtsp.cpp` replies](https://github.com/SunshineStream/Sunshine/blob/62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c/src/rtsp.cpp#L843-L1025), [`src/stream.cpp` motor structures](https://github.com/SunshineStream/Sunshine/blob/62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c/src/stream.cpp#L176-L220), [adaptive structure](https://github.com/SunshineStream/Sunshine/blob/62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c/src/stream.cpp#L258-L272), [adaptive encoding](https://github.com/SunshineStream/Sunshine/blob/62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c/src/stream.cpp#L1139-L1154) |
| Vibepollo | `227cd5ef792e80fdbaf23a281bd705a392ad67be` | [`src/rtsp.cpp` replies](https://github.com/Nonary/Vibepollo/blob/227cd5ef792e80fdbaf23a281bd705a392ad67be/src/rtsp.cpp#L2096-L2278), [`src/stream.cpp` feedback structures](https://github.com/Nonary/Vibepollo/blob/227cd5ef792e80fdbaf23a281bd705a392ad67be/src/stream.cpp#L417-L465) |
| Rubylight | `b138e533a82fa772e659e86f9a46cf746ed54089` | [`rtsp_server.rs` replies](https://github.com/RamazanKara/Rubylight/blob/b138e533a82fa772e659e86f9a46cf746ed54089/rust/host/stream/src/rtsp_server.rs#L252-L388), [`wire/rtsp.rs` serialization](https://github.com/RamazanKara/Rubylight/blob/b138e533a82fa772e659e86f9a46cf746ed54089/client/protocol/wire/src/rtsp.rs#L125-L142), [`haptics.rs` motor state/gates](https://github.com/RamazanKara/Rubylight/blob/b138e533a82fa772e659e86f9a46cf746ed54089/rust/host/stream/src/stream/control/haptics.rs#L267-L299), [feedback encoding](https://github.com/RamazanKara/Rubylight/blob/b138e533a82fa772e659e86f9a46cf746ed54089/rust/host/stream/src/stream/control/haptics.rs#L375-L420) |

The resources are synthetic protocol examples, not exhaustive replies copied from
these hosts. Sequence numbers, controller indices, motor values, SDP session
names and port numbers are authored test values.
`DEADBEEFCAFE;timeout = 90` is the static SETUP shape in the inspected
implementations, not an owner session. There are no dynamic ping/connect tokens.
Truncated control-message slices are authored client rejection controls; they do
not claim that a host emits malformed messages. Incomplete/malformed RTSP inputs
are excluded from this ordinary runner after an initial author ASan run stopped
on a memory-safety failure in the existing RTSP parser. That validation leg is
incomplete, with restricted evidence retained privately; no parser-safety or
remote-exploitability claim follows, and no production repair is included here.

## Resource representation and assertions

Every `.hex` resource contains hexadecimal octets separated by whitespace. The
loader does only byte decoding; it has no RTSP or feedback parsing logic. This
keeps header CRLF and distinct SDP line endings visible and stable in Git.

| Files | Assertions through production code |
| --- | --- |
| `rtsp/sunshine-options`, `rubylight-options` | RTSP/1.0 response, status/reason, CSeq and Rubylight Public list |
| `rtsp/vibepollo-describe`, `rubylight-describe` | Content length, unchanged LF versus CRLF minimal synthetic SDP, Rubylight Content-Type |
| `rtsp/shared-setup` | Session timeout suffix and the single `server_port` Transport option shape shared by all three hosts |
| `rtsp/*-refused` | Preserve the distinct 403/400/405 status and reason; parsing a refusal does not accept a handshake |
| `control/rumble-*`, `trigger-rumble-*` | Exact controller and asymmetric little-endian motor values; explicit zero |
| `control/adaptive-*` | Preserve flags, left/right mode order and all ten bytes per side; off/zero, unsupported modes and unselected flags remain opaque here |

RTSP cases call the actual `parseRtspMessage`, `getOptionContent`, serializer and
`freeMessage`; overwrite of the original input tests parser-owned storage. The
minimal SDP is a parser boundary fixture, not a complete negotiated codec offer.
The test does not enter the live `RtspConnection.c` handshake, Session/port
negotiation, TCP/ENet framing, encrypted RTSP or its 1 MiB receive bound. It does
not impose stricter numeric/header semantics than the current parser.

Control resources start at the actual decoded V1 boundary: a two-byte
little-endian type followed by the host's inner payload. For encrypted control,
the production receive path authenticates/decrypts a V2 envelope and removes the
length field before this boundary (`decryptControlMessageToV1`). These fixtures
do not test encryption, the outer length field, ENet or network delivery. The
shared layouts are ordinary rumble `0x010b` (reserved marker + controller + two
motors), trigger rumble `0x5500` and adaptive triggers `0x5503` (controller,
flags, left mode, right mode, left ten bytes, right ten bytes).

`LiHostControlCallbackSelfTest`, compiled only with
`LC_STEAM_CALLBACK_SELF_TEST`, temporarily installs listeners around the existing
real `queueAsyncCallback`, classed queue and dispatcher. Tests cover every strict
packet prefix, malformed-before/after-valid preservation, latest zero/off,
independent controllers/sides, an empty drain and a subsequent positive drain.
This helper must run in an isolated process without a connection or concurrent
self-test. It restores the listener and packet-table globals it installs.

No C parser assertion claims that an unsupported adaptive effect is rendered.
`TransportTests.testBridgeLightAndTriggerEffectsDecodeExactly`,
`ControllerHubTests.hostAdaptiveTriggerBlocksDecodeEachValidSide` and the
controller package's `DualSenseRouteTests` cover later payload/effect routing and
unsupported/malformed-to-off behavior. The maintained native suite's
`sf_stream_validate_controller_extensions` separately tests active versus retired
bridge delivery. These are distinct boundaries, not one raw-to-hardware test.
The Mac/mobile coordinator generation guards remain a separate callback admission
boundary; this C program does not construct either app coordinator.

## Run

After normal dependency preparation, from the repository root:

```sh
scripts/validate-host-responses-native.sh
SWIFTLIGHT_SANITIZERS=thread scripts/validate-host-responses-native.sh
```

The first command defaults to ASan + UBSan. Both compile actual prepared common-c
sources and execute only in-process parsers/queues; they open no sockets, audio,
controllers, app or host session. The existing native/Swift affected checks remain
separate integration checks. Software results establish no real-host, controller,
OS-permission, haptic/adaptive output or streaming compatibility.
