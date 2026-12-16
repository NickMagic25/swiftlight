# moonlight-apple-host

A standalone Swift package of GameStream host services for Moonlight clients on
Apple platforms. It covers the host side up to the moment a stream starts:
addresses, server info, PIN and Apollo OTP pairing, the paired app library and
covers, launch, resume and explicit quit, unpairing, the client identity and
certificate pins, and nonsecret saved hosts. Swiftlight is its first consumer; it
depends on no Swiftlight module.

The package was extracted from Swiftlight's `SwiftlightHost` and `CHostCrypto`
modules (issue #20). The implementation moved; it was not rewritten. Trust checks,
the pairing protocol, the cryptography and every persisted identifier are unchanged.

## Products

| Product | Contents | Imports |
| --- | --- | --- |
| `MoonlightGameStreamHost` | `HostClient` (actor), `HostAddress`, `HostInfo`, `RemoteApp`, `StreamLaunchRequest`/`Response`, `RunningApplicationConflict`, `ApolloPairingCredential`, `HostError`, `HostIdentityStore`, `HostCredentialStorage`, `KeychainHostCredentialStorage`, `HostKeychainBackend`, `SavedHost`/`SavedHostStore`, `IdleHostPoller`, `HostCompatibility` | Foundation, Security, CryptoKit, ImageIO, UniformTypeIdentifiers; private `CHostCrypto` (OpenSSL libcrypto) |
| `MoonlightGameStreamDiscovery` | `BonjourHostDiscovery` (`@MainActor ObservableObject` over `NetServiceBrowser` for `_nvstream._tcp`), `DiscoveredHost` | Combine, `MoonlightGameStreamHost` |

A client that only pairs, lists apps or launches needs no Combine and can leave
the discovery product out.

## Trust and protocol

- Generation 7+ (SHA-256) Sunshine and Apollo pairing only; there is no legacy
  fallback.
- HTTPS requests require the exact pinned leaf certificate and present the client
  certificate (mutual TLS). Self-signed acceptance is scoped to one host, port and
  certificate. Redirects are always rejected.
- Wire `PairStatus` is never trusted on its own: a host counts as paired only after
  a pinned TLS connection authenticates it.
- Apollo OTP links are credentials. `ApolloPairingCredential` never encodes them and
  redacts its descriptions.
- Local disconnect is not a host operation. Only `quitApplication` sends `/cancel`,
  and `prepareApplication` makes the caller confirm a different running app first.

See Swiftlight's `docs/dev/host-protocol-details.md` for the full protocol, the
upstream revisions it was checked against and the Keychain design.

## Identity, pins and storage

`HostIdentityStore` holds one client identity (unique ID, RSA-2048 key, self-signed
certificate and an in-memory PKCS#12 import envelope) and the host certificate
pins, as non-synchronizing local items. It generates an identity only when none is
stored, and never deletes or replaces one. `prepareIdentity()` loads or creates it
ahead of the first request, so an app can surface locked or inaccessible storage
early. A locked Keychain throws; it is never treated as a missing identity.

- **Default storage** (`HostIdentityStore.shared`, `HostIdentityStore()`): Keychain
  generic-password items under service `net.swiftlight.client.identity`, account
  `identity-v1` and `host-pin:<address or host ID>`. macOS uses the login Keychain
  by default; iOS uses the data-protection Keychain (`AfterFirstUnlockThisDeviceOnly`).
  A provisioned macOS app may choose `.dataProtection`, with its access-group
  entitlement. The backend never switches silently after an error.
- **Your own namespace:** `HostIdentityStore(service:backend:)`, or
  `HostIdentityStore(storage:)` with your own `HostCredentialStorage`. Return `nil`
  only for a missing item and throw for inaccessible storage. Values are secrets or
  trust anchors: keep them local and never log them.
- **Saved hosts:** `SavedHostStore(url:)` stores only host ID, name and address as
  JSON. The default URL is `Application Support/Swiftlight/hosts.json`; new apps
  should pass their own.

### Compatibility constants

`HostCompatibility` lists the identifiers that existing Swiftlight installations
depend on. These are the Keychain service and accounts, the pairing `devicename`,
the `Swiftlight/1` User-Agent, the saved-host location, and the certificate subject
and PKCS#12 name fixed in the crypto bridge. They are the package defaults, so
Swiftlight keeps reading its existing identity and pins without re-pairing.
Changing one is a credential migration, not a cleanup.
`HostCompatibilityTests` pins every value and the identity envelope's encoding.

## What the consumer provides

- Pairing PIN/OTP entry, confirmations (such as quitting a running app), failure
  presentation and wording, polling cadence, saved-host UI and codec capability
  policy. `HostError` cases are stable codes. Their English `errorDescription` is
  a default the app may replace.
- Info.plist local-network and Bonjour keys (`NSLocalNetworkUsageDescription`,
  `NSBonjourServices` with `_nvstream._tcp`), and an ATS exception for the
  protocol's initial plain-HTTP exchange with user-entered names.
- Stable code signing, so the Keychain keeps recognising the app across updates.
  Signed relaunch and update checks belong to the consuming app.
- A storage namespace for a new app (see above).

Not public in this version: the HTTP transport, the XML parser and the TLS delegate
are implementation details. Injecting a custom transport needs a deliberate public
design (identity, pin and redirect policy) and is not offered as a seam yet.

## Native dependency

The private `CHostCrypto` target is a 112-line C bridge over OpenSSL libcrypto. It
covers RSA key and certificate generation, the PKCS#12 envelope, signing and
verification, DER conversion and AES-ECB for the pairing challenge. Apple
frameworks cover TLS, networking, storage, hashing and random numbers.

The manifest looks for OpenSSL under this package's `.build/native`:

```sh
scripts/prepare-native.sh                     # build pinned OpenSSL 3.6.4 for this Mac from verified source
scripts/prepare-native.sh --macos-prefix DIR  # or copy an existing build of the same version
scripts/prepare-native.sh --ios-include DIR   # iOS headers; the app supplies its SDK library path
```

Swiftlight's `scripts/bootstrap-dependencies.sh` stages its own verified build
there, so one OpenSSL build serves both the host bridge and the streaming
transport. A build without staged headers fails with an explicit error, never a
silent fallback.

The package uses `unsafeFlags` for those search paths. It has been checked as a
local path dependency and as a relocated copy. Remote, version-tagged or registry
consumption, prebuilt binary artifacts and iOS builds from source inside the
package are not established.

## Build and test

```sh
scripts/prepare-native.sh
swift test
cd examples/StandaloneHostClient && swift run
```

The tests use an in-process cryptographic peer, memory-only
credential storage and, on macOS 15+, a loopback TLS listener bound to `127.0.0.1`.
They contact no external host and read no stored credential or real Keychain item.
The example is an independent client over the public API with memory storage and
synthetic addresses; it makes no network request.

The package-owned [host response fixtures](Tests/MoonlightGameStreamHostTests/Fixtures/HostResponses/README.md)
exercise the existing XML parser and `HostClient` with synthetic Sunshine,
Vibepollo and Rubylight replies. See the [fixture guide](../../docs/dev/host-response-fixtures.md)
for focused standalone commands, provenance, loopback TLS scope and the separate
controller/native boundaries. A focused fixture result does not replace the full
package result or live host acceptance.

From a Swiftlight checkout, `scripts/validate-host-package.sh` copies only this
directory outside the checkout and prepares its native input there. It checks that
the package declares no dependencies and imports no Swiftlight module, then runs
the tests and the example with fresh caches. `Tests/NativeHostCrypto` is the iOS
simulator probe run by Swiftlight's `scripts/validate-mobile-crypto.sh`.

Live pairing, Keychain persistence across signed relaunch or update, Bonjour and
local-network permission, and host interoperability are app acceptance checks.
These tests do not establish them.

## Platforms

Package minima are macOS 14, iOS 17 and tvOS 17, matching Swiftlight's shared
modules. iOS and tvOS reuse the staged mobile OpenSSL headers, whose configuration
header selects each SDK; as on iOS, a tvOS consumer supplies its SDK-specific
`libcrypto` search path. The tvOS build is compiled and its tests run only on the
tvOS Simulator. The minima are not a statement of tested support.

## License and provenance

GPL-3.0, the same license as Swiftlight (see `LICENSE`). OpenSSL is Apache-2.0;
consumers ship its notice with their app. The protocol implementation was checked
against the public Artemis, Apollo, Moonlight Qt, Moonlight iOS and
moonlight-common-c revisions listed in Swiftlight's
`docs/dev/host-protocol-details.md`. Whether any code is a literal translation of
those sources has not been determined, and no alternative license is implied.
