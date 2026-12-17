# Host response fixture provenance

Authored 2026-12-16. These are independently synthesized XML responses informed
by fixed host emitter implementations. They are ordinary test resources for the
standalone `MoonlightGameStreamHost` package, loaded through `Bundle.module` by
`HostResponseFixtureTests`. They are not recordings from a running host.

## Sources and attribution

| Family | Inspected source revision | Response sources | License |
| --- | --- | --- | --- |
| Sunshine | `62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c` | [`src/nvhttp.cpp`](https://github.com/SunshineStream/Sunshine/blob/62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c/src/nvhttp.cpp#L1255-L1617), [`src/nvhttp.h`](https://github.com/SunshineStream/Sunshine/blob/62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c/src/nvhttp.h#L34-L43) | [GPL-3.0-only](https://github.com/SunshineStream/Sunshine/blob/62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c/CMakeLists.txt#L32) |
| Vibepollo | `227cd5ef792e80fdbaf23a281bd705a392ad67be` | [`src/nvhttp.cpp`](https://github.com/Nonary/Vibepollo/blob/227cd5ef792e80fdbaf23a281bd705a392ad67be/src/nvhttp.cpp#L4216-L6781), [`src/nvhttp.h`](https://github.com/Nonary/Vibepollo/blob/227cd5ef792e80fdbaf23a281bd705a392ad67be/src/nvhttp.h#L41-L50) | [GPL-3.0-only](https://github.com/Nonary/Vibepollo/blob/227cd5ef792e80fdbaf23a281bd705a392ad67be/CMakeLists.txt#L18) |
| Rubylight | `b138e533a82fa772e659e86f9a46cf746ed54089` | [`nvhttp.rs`](https://github.com/RamazanKara/Rubylight/blob/b138e533a82fa772e659e86f9a46cf746ed54089/rust/host/stream/src/nvhttp.rs), [`nvhttp/serverinfo.rs`](https://github.com/RamazanKara/Rubylight/blob/b138e533a82fa772e659e86f9a46cf746ed54089/rust/host/stream/src/nvhttp/serverinfo.rs), [`nvhttp/launch.rs`](https://github.com/RamazanKara/Rubylight/blob/b138e533a82fa772e659e86f9a46cf746ed54089/rust/host/stream/src/nvhttp/launch.rs), [`nvhttp/quit.rs`](https://github.com/RamazanKara/Rubylight/blob/b138e533a82fa772e659e86f9a46cf746ed54089/rust/host/stream/src/nvhttp/quit.rs) | [GPL-3.0-only](https://github.com/RamazanKara/Rubylight/blob/b138e533a82fa772e659e86f9a46cf746ed54089/Cargo.toml#L16-L21) |

The resource-loading and in-process test pattern was informed by
[Nightjar at `3c752f7eae742352d7dedf5c0e5384f539d0bf61`](https://github.com/RamazanKara/nightjar/tree/3c752f7eae742352d7dedf5c0e5384f539d0bf61/app/src/test/resources/protocol),
including `NvHTTPParityTest`, `TestHosts` and `TestHttpServer`. Nightjar ships
[GPL v3](https://github.com/RamazanKara/nightjar/blob/3c752f7eae742352d7dedf5c0e5384f539d0bf61/LICENSE.txt).
No upstream fixture, test implementation or expressive response text was copied
or adapted. Field names, protocol constants and independently chosen synthetic
values were used. This note does not imply a different license for the package.

`appversion=7.1.431.-1` and `GfeVersion=3.23.0.74` are protocol compatibility
constants, not release versions. Rubylight's source package version at this pin
is `7.9.4`; that appears separately as `RustHostVersion`. No Sunshine or
Vibepollo release version is inferred from the wire constants.

## Resource shapes

Each family has HTTP/public, authenticated free and authenticated busy serverinfo,
an app list, successful launch/resume/cancel and selected failure responses.
`profiles.json` provides the synthetic expected values, source pins and the
operation/failure matrix. The common `empty-applist.xml` is a valid empty list.

| Family | Deliberately retained distinctions |
| --- | --- |
| Sunshine | Public HTTP may expose the global running app while remaining unpaired. App entries have the standard title/ID/HDR fields. Busy-launch refusal uses XML 400 with `resume=0`; launch and resume success use different keys. |
| Vibepollo | Public HTTP projects free state; authenticated replies carry caller-scoped state, permissions and a selected PyroWave hint. App entries have UUID/IDX/ArtVersion. Permission tiles, XML 403, conflict 409 and confirmation 410 remain distinct from success. No `HostPlatform` field is invented. |
| Rubylight | Public HTTP projects free state. Authenticated replies include `RustHostVersion`, `HostPlatform` and empty restricted fields. App metadata and permission tiles are retained, as are XML authentication 401, missing-app 404, unavailable-resume 503 and cancel refusals. Optional launch-warning fields are additive. |

Capabilities and numeric hints are synthetic examples for the selected paths,
not universal claims about an OS, route or every build of a host family. The
family directories identify provenance; they do not add a production family
classifier. No generic `/status` endpoint is invented: state is represented by
serverinfo and operation results. `/cancel` means explicit remote quit, not local
disconnect.

## Synthesis, privacy and execution boundary

Names, IDs, application titles/UUIDs and metadata were newly authored. Addresses
use documentation values; the MAC is an all-zero sentinel. These are intentional
rewrites of identity and route fields, not exact serializer captures. No owner
address, hostname, identity, certificate, private key, serial, PIN, OTP, pairing
link, session credential or media was imported. No real capture was used.

For actual loopback HTTPS, only `<HttpsPort>48184</HttpsPort>` is replaced with the
listener's ephemeral port. The existing peer creates test-only identities and
the vault keeps pins in memory. Public `PairStatus` never seeds trust. Wrong
certificate pins, changed authenticated identities, legacy pairing generations,
invalid ports and malformed XML remain rejection controls.

Direct XML tests exercise `HostXML`; scripted replies exercise real `HostClient`
operations through the existing `FixtureServer`. Strict scripts fail on missing
or exhausted replies. A separate loopback case sends the XML over the production
`URLSessionHostTransport` with an exact client-certificate check and pinned server
leaf. Protocol refusal codes remain XML attributes within HTTP 200 replies. The
scripted in-process transport alone does not establish TLS behavior.

See the [package README](../../../../README.md#build-and-test) for native
preparation and the [fixture guide](../../../../../../docs/dev/host-response-fixtures.md)
for ordinary commands and the controller/native ownership boundaries. These
resources do not prove live host interoperability, signed-app Keychain behavior,
streaming, HDR, physical display latency or controller output.
