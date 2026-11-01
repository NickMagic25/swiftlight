# Transport, audio, input, and ownership

`SwiftlightTransport` wraps the C `CStreamBridge` target. Both selectable backends use the pinned Moonlight common-c Git submodule with targeted patches for RTSP negotiation, packet transport, encryption, RTP/FEC, recovery, input and audio. **Common-C** retains the C compressed-frame flattener; **Swift (Experimental)** validates and assembles the borrowed compressed fragment chain directly into Swift-owned `Data`. This is the first boundary migrated for the rewrite, not a standalone Swift implementation of the Moonlight protocol. Decoder selection and rendering are unchanged.

`StreamSettings.transportBackend` defaults to `commonC`; older global and per-host preferences without the field retain that default. The shared Performance settings picker is available on Mac, iPhone and iPad. Connection preparation captures the selection before host launch, and `StreamTransport.backend` is immutable for that stream. Changing settings applies to the next connection, with no recompilation or automatic fallback. Both backends retain the same session lifetime: `StreamTransport` is single-use and common-c permits only one active session per process. Swift serializes `LiStartConnection` and `LiStopConnection` on a lifecycle queue. Cancellation uses only `LiInterruptConnection` while start is pending and joins start before stop. Bridge state uses explicit acquire/release atomics because the input and callback gates serve different lifetimes; neither gate is acquired while holding the other. C input APIs hold an admission mutex while using common-c, so disconnect closes admission before common-c tears down its input queue. Held keyboard, mouse and controller buttons are released before stop. Disconnect never invokes host `/cancel` or `/quit`.

## Connection route

Both backends use the same per-attempt route selection on Mac, iPhone and iPad.
`HostClient.preferredStreamRoute` probes available Ethernet interfaces before
Wi-Fi. Network.framework scopes DNS and the reachability connection to each
candidate; its numeric endpoint must still pass the existing leaf-certificate,
mutual-TLS, pairing and authenticated host-ID checks. Connectivity failures permit
trying another route. Trust, identity, permission and Keychain failures stop the
attempt rather than being hidden by another interface. A final system-route
candidate preserves other supported paths, such as VPN or cellular.

Before host launch or decoder/transport construction, a working Wi-Fi fallback
after an available Ethernet interface could not reach the computer presents the
shared SwiftUI **Use Wi-Fi Instead?** alert. **Continue on Wi-Fi** continues that
attempt; **Cancel** returns without launching the stream. When no Ethernet
interface is available, Wi-Fi connects automatically without this prompt. The prompt owns one
cancellable continuation and an attempt identifier: teardown and replacement
cancel the wait, and stale buttons/dismissals cannot resume another attempt.
On mobile it belongs to existing connection feedback, which is removed before
live video. It adds no persistent in-stream visual or per-frame work.

For a selected Ethernet/Wi-Fi interface, its index is captured in
`TransportConfiguration.networkInterfaceIndex`. The seventh common-c patch
constrains native TCP/UDP and separately created ENet control/RTSP sockets using
Darwin's `IP_BOUND_IF` or `IPV6_BOUND_IF`. A requested binding must succeed; the
socket cannot silently continue unconstrained. Selection is published only after
the stream acquires common-c's process-wide session slot and is cleared after
failure cleanup or stop joins its users. An unselected system route retains index
zero and ordinary OS routing. Endpoint/interface choices are ephemeral, do not
replace the saved computer or pairing identity, and are reconsidered on the next
connection. This is not automatic migration of an active stream after a cable or
network change. The existing debug endpoint override remains a separate explicit
test path.

The [October 17 investigation](swift-transport-benchmark-2026-10-17.md) records an
impaired Wi-Fi connection despite available Ethernet, the subsequent wired
backend comparisons, and validation still needed for this route policy.

## Compressed frame ownership

For an explicit HEVC/AV1 4:4:4 request, connection preparation intersects separate host and device 8-bit/10-bit profile capabilities before launch. Server codec-mode bits (`0x00080000`/`0x00100000` for HEVC, `0x00200000`/`0x00400000` for AV1) are distinct from negotiated video-format bits (`0x400`/`0x800` and `0x4000`/`0x8000`). Transport advertises only the selected profile. The setup callback carries its exact chroma and depth into the native decoder, whose output must preserve that sampling. The existing common-c implementation already negotiates these formats; both handoff backends retain that capability contract.

The renderer advertises `CAPABILITY_PULL_RENDERER` without direct-submit or reference-frame-invalidation capabilities. A dedicated pthread calls `LiWaitForNextVideoFrame` and routes the complete access unit, including HEVC parameter sets, through the selected assembler before calling the decoder admission closure synchronously. No video decoding occurs on a receive thread. The closure returns success only after the selected native decoder has acquired the compressed bytes; then `LiCompleteVideoFrame(handle, DR_OK)` relinquishes the common-c frame. Rejection, malformed input, cancellation and overflow converge on exactly one `LiCompleteVideoFrame(handle, DR_NEED_IDR)`.

Both assemblers enforce a 32 MiB AU limit, a 65,536-entry validation bound and one AU undergoing decoder admission. The Common-C path flattens into a reusable C buffer and then copies into value-owned `Data`. The Swift path validates the chain and copies fragments directly into value-owned `Data`, without allocating or copying through that C staging buffer. It preserves fragment boundaries, lost/record-start flags, HDR metadata and frame timing fields. Each path holds one borrowed C frame handle, or briefly two while polling a replacement before completing the older PyroWave handle. Borrowed fragment pointers remain valid only during the synchronous callback and never escape into the owned frame.

MoonlightAppleVideo's HEVC/AV1 submit-copy still acquires its own bytes; the direct PyroWave bridge passes bounded intact ranges to the pinned native parser and completes its compressed upload before returning. The Swift path therefore removes one intermediate copy, not all compressed-data copies or decoder uploads. The app closes decoder admission, waits for the transport worker to join, then drains/destroys the decoder. Capacity waits belong in the decoder adapter and retain the same compressed AU; obsolete decoded presentation frames may be replaced, compressed reference frames may not be arbitrarily dropped. Runtime performance and live-host compatibility remain separate validation gates.

Explicit PyroWave streams use the same RTP, encryption, FEC and pull-worker ownership path in both backends. The fifth common-c patch negotiates the four PyroWave profiles with `bitStreamFormat=3`, record-framing features, and the matching chroma/bit-depth masks. An explicit incompatible advertised bitstream revision fails the RTSP handshake; a legacy host without the advertisement remains permitted with compatibility unverified. An unavailable selected profile fails instead of falling back to another profile or codec. PyroWave payloads bypass NAL processing and retain exact last-payload trimming. Frames are independent and the explicit keyframe-request API is a no-op for this codec.

After setup selects PyroWave, the pull worker selects the newest queued AU before decoder admission, with at most 15 polls per selection so continuous reception cannot starve admission. Each replaced handle completes exactly once with `DR_OK` and increments `compressedStaleSkips`; it remains an acquired AU and does not increment network loss. The selected AU retains its own sequence header, timestamps, HDR metadata and fragment sideband. The direct bridge clears native PyroWave state before submitting each frame, including the first; codec acceptance and decode readiness use the pinned decoder's native API. This selection also applies to queued partial PyroWave AUs; the bridge preserves bounded intact ranges and loss boundaries, while useful partial decoding remains the decoder's responsibility. Already admitted work keeps its terminal completion. HEVC and AV1 retain FIFO admission even when PyroWave was among the offered formats. Queue selection, PyroWave sideband interpretation and keyframe suppression use the successfully negotiated format.

After FEC recovery, an incomplete PyroWave block can be delivered with zero-filled lost data packets when the next block or frame arrives. Missing first packets and entirely missing FEC blocks still drop that frame. `CompressedVideoFrame.pyrowaveFragments` retains every RTP payload boundary, including normal, lost and record-start buffers, and `pyrowaveCriticalPackets` carries the host's required coarse-data prefix. Both arrays and flattened compressed bytes become value-owned before the borrowed callback returns. Record parsing and partial-decode acceptance remain in the pinned native PyroWave parser, reached through `CPyrowaveBridge`. Confirmed network-loss counters include partial frames with unrepaired packet loss, even if their remaining records are useful to the decoder; complete-reassembly counters exclude them.

All codecs capture `hdrActive` and optional `TransportHDRMetadata` from the control channel when the decode unit is assembled. A scoped common-c publication gate captures active state and metadata together; the bridge copies these values with the AU before invoking Swift. HEVC and AV1 use only the mastering-display and content-light values as per-AU fallbacks for missing bitstream or CoreVideo metadata; host HDR state does not override their decoded transfer function, primaries, range or chroma location. PyroWave also uses the captured HDR state to describe its GPU planes. Chromaticities retain their 1/50000 units, minimum luminance its 1/10000-nit units, and other luminance/light values their nit units. Optional host values remain zero. The same synchronization protects the official HDR getters and async event reader. No event-delivery ordering is used to color a queued AU. HDR control messages have no frame ID, so dynamic transitions still expose the latest reported state at assembly rather than a verified encoder-to-frame association.

The PyroWave SDR fallback requests Rec.709 in `encoderCscMode`, including 10-bit profiles. [Vibepollo's color selection](https://github.com/Nonary/Vibepollo/blob/master/src/video_colorspace.cpp) overrides that request with BT.2020 PQ when the host display and request actually enable HDR; otherwise it follows the requested SDR matrix. Requesting Rec.2020 merely because the profile is 10-bit would instead yield BT.2020 SDR on an SDR host, whose transfer differs from PQ.

The production `consume_frame` owner is the same code used by the deterministic native and Swift tests. Six cases cover successful acquisition, decoder rejection, inconsistent length, cancellation after acquisition, oversize input and a cyclic fragment chain. Every acquired handle completes once; rejected malformed input never reaches the decoder closure.

Ten native queue-selection cases cover a single AU, a queued burst, continuous replenishment beyond the poll bound, HEVC/AV1 FIFO admission, cancellation before and during selection, decoder rejection after local replacement, and mixed offered masks that negotiate HEVC or AV1. They verify exact-once handle completion, local skip accounting, selected-AU identity and sequence-header preservation, and codec-scoped sideband interpretation.

## Compare the backends

Use one signed Release build for performance comparisons. The selector also
works in Debug, where Swift optimization and instrumentation overhead can change
the result; common-c is already compiled with optimization in Debug. Keep build
configuration and profiling overhead fixed throughout an A/B series.

The selector supports comparisons in one app binary. This milestone changes
compressed-frame validation and assembly only; measured differences cannot be
attributed to an Apple networking implementation or a complete common-c rewrite.
No latency, power or throughput improvement is established merely by removing
the staging copy. The [October 17 measurements](swift-transport-benchmark-2026-10-17.md)
show a shorter local handoff in exploratory wired runs, with explicit limits on
the broader CPU, cadence and latency comparison.

1. Keep the app build, device, host, network route, codec/profile, resolution,
   frame rate, bitrate, HDR mode, audio, display, full-screen state, pacing and
   drawable count fixed. Use a repeatable host scene. Keep statistics-overlay,
   controls and input-capture states matched; run separate hidden/visible trials
   if both are relevant.
2. Select **Settings → Performance → Transport backend → Common-C**, save for
   the same computer or global default being tested, disconnect and start a new
   stream. Allow a consistent warmup, then collect a fixed-duration baseline.
   Record CPU use and allocations separately with matched profiling settings.
3. Save that stream's diagnostics before the next attempt overwrites them.
   Confirm `settings.transportBackend` is `commonC` and
   `actualTransportBackend` is `commonC`. On macOS use **Export Last Stream
   Diagnostics…**; mobile uses the existing opt-in debug capture described in
   [the export schema](diagnostic-exports-schema.md#mobile-debug-comparison-captures).
   A report without an actual backend field does not confirm a completed trial.
4. Select **Swift (Experimental)**, save and reconnect in the same binary.
   Repeat the scene, warmup and collection. Confirm both backend fields are
   `swiftNative`. A failed attempt retains the requested setting and reports
   only the actual backend if a transport was constructed; it does not switch
   back to Common-C automatically.
5. Alternate baseline/candidate order over repeated trials. Compare CPU time,
   allocation rate, frame delivery, confirmed network loss, local compressed
   skips, decoder drops, presentation skips and queue depth. Compare medians and
   p95/p99 only from equivalent, sufficiently large populations. Join transport,
   decoder and presentation milestones by the same frame identity; do not
   subtract independently averaged windows. Report missing stages as unavailable.
6. Exercise HEVC, AV1 and PyroWave separately, including applicable chroma/HDR
   profiles and PyroWave partial frames. Confirm reconnect, cancellation,
   failure and local disconnect on each implemented client. Native harnesses,
   simulator checks and successful builds do not establish live-host, physical
   display or device acceptance. Confirmed drawable presentation is distinct
   from physical scanout and input-to-photon latency.

## Clock domains and route evidence

common-c's Darwin `PltGetMicroseconds` is `(CLOCK_UPTIME_RAW - start_ns) / 1000`. MoonlightAppleVideo's `mav_monotonic_time_ns` is absolute `CLOCK_UPTIME_RAW` nanoseconds. A minimal patched accessor returns immutable `start_ns`; the bridge adds it to receive/enqueue microseconds to expose `receiveUptimeNanoseconds` and `enqueueUptimeNanoseconds`. The conversion has less than one microsecond of floor quantization. RTP presentation timestamps remain in a separate 90 kHz/first-capture domain and must not be subtracted from the uptime clock.

Each decode unit also retains transport milestones from that same frame. `lastRequiredPacketReceiveTimeUs` samples entry to the userspace RTP queue for the accepted packet that makes the final FEC block recoverable, including parity when recovery is needed. It excludes kernel arrival, socket delivery and decryption before the queue entrypoint; the first-packet clock now samples that same entrypoint. Duplicates, reconstructed packets and synthetic lost packets never advance it. It is unavailable for any partial frame because missing packets never arrived. `fecReadyTimeUs` samples completion of final-block reconstruction or loss synthesis and ordering, immediately before whole-frame depacketization. For multi-block frames, all packet entries carry the same final-frame milestones, so early completed blocks cannot be mistaken for frame readiness.

The existing `enqueueTimeUs` remains decode-unit creation after depacketization. `queueOfferTimeUs` is sampled immediately before the actual blocking-queue offer or direct-submit callback, after HDR snapshot and keyframe bookkeeping. The Common-C path records `transport_handoff_uptime_ns` immediately before the synchronous Swift callback, after C AU validation and flattening. The Swift path replaces the raw callback stamp after Swift validation and assembly, before decoder admission, using `sf_stream_uptime_nanoseconds()` in the same uptime domain. In both paths queue-offer → handoff includes compressed-frame assembly, while handoff → decoder admission excludes it; the original Common-C Swift `Data` copy still falls after its handoff stamp. These existing boundary differences must be considered when comparing individual stages. All absolute bridge milestones use the same uptime conversion; zero is unavailable. `payload_bytes` is the exact depacketized AU length, excluding transport headers/parity. Partial frames include zero-filled missing payload placeholders and carry `transport_partial`, so this value is not wire throughput or intact received bytes. The measurements separate packet availability, final FEC/order work, depacketization, queue publication and pull-worker handoff; the receipt span still combines host packet pacing, network delivery, receiver scheduling and earlier-block FEC/order work performed before later packets enter the single receiver. Last-required to final readiness isolates work after the final decisive packet, not cumulative FEC CPU time for all blocks.

`StreamTransport.diagnostics` reads common-c RTT and variance, pending video/audio, and local audio queue counters. A minimal `VideoStream.c` accessor uses `getsockname` on the actual bound video UDP socket. The address is matched against `getifaddrs` to identify its interface. This does not infer an existing media socket's route from a global `NWPathMonitor`. The fourth targeted patch exposes complete RTP frame and confirmed network-loss counters. Host processing and reassembly summaries use bounded recent windows; frame-arrival variation is separately labeled. See [stream statistics](stream-statistics-implementation.md) for exact units, exclusions and offline evidence. Unmeasured Wi-Fi signal strength, wire throughput and one-way latency remain unavailable.

## Initial Swift handoff validation — October 15, 2026

The first rewrite checkpoint passed `scripts/validate-ci.sh`, the separate
native ThreadSanitizer harness, and `scripts/validate-offline.sh` with hardware
VideoToolbox/Metal fixture checks. Swift AddressSanitizer ran the 11 assembler
and five backend ownership tests, including heap-backed byte ownership after
the borrowed source is overwritten/released. Production-boundary tests exercise
both paths for exact-once completion, decoder rejection, malformed/cyclic input,
cancellation, PyroWave loss boundaries and retained HDR/timing metadata.

The Xcode `Swiftlight` macOS Debug app built with ad-hoc signing. The same scheme
built for Simulator, and `testTransportBackendCancelSaveAndPersists` passed on
iPhone 18 Pro and iPad Pro 13-inch (M5), both using iOS/iPadOS 27.0 Simulator.
The UI test exercises both menu choices, Cancel, Save, relaunch persistence and
restoration of the original preference. Exported screenshots were inspected.
macOS UI automation timed out, so its launched settings/keyboard inspection
remains unverified. No physical device stream, live-host backend comparison,
measured performance improvement or distribution acceptance is established.

Apple's current [macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos),
[iOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-ios),
[iPadOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-ipados),
[picker](https://developer.apple.com/design/human-interface-guidelines/pickers) and
[accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility)
guidance, plus [SwiftUI Picker](https://developer.apple.com/documentation/swiftui/picker),
were consulted on October 15. The shared control uses a labeled native menu with
an explicit selected value and nearby scope/reconnect explanation.

## Audio

The selected Stereo, 5.1 Surround or 7.1 Surround setting drives both the host launch/resume request and common-c audio configuration. Stereo and Direct remain the defaults. The Opus multistream mapping supplied by common-c is passed unchanged to the pinned libopus decoder. common-c defines its output order as front left, front right, center, LFE, back left, back right, side left, side right; stereo and 5.1 use the first two and six channels respectively. Apple output formats explicitly describe the corresponding channel layout. Physical headphone channel count does not prevent a surround request.

common-c retains its packet loss/jitter queue and calls Opus decoding on its audio decoder worker, never on the Core Audio callback. Missing packets use Opus PLC. Both output modes consume native interleaved Float32 PCM from this decoder. Direct uses the default-output Audio Unit on macOS (RemoteIO conditional scaffolding for future Apple platforms). Its lock-free single-producer/single-consumer ring holds at most 2,048 sample frames (42.67 ms at 48 kHz), independent of channel count. Atomic acquire/release indices protect occupied cells. The producer rejects a whole arriving decoded packet on overflow; it never overwrites unread storage or advances the consumer index. The Audio Unit callback copies available samples and emits silence on underrun, with no allocation, locks, network calls or Opus work. Overflow and underrun sample frames are counted. The queue size is an initial bounded policy, not a measured optimum.

System Spatial Audio uses `AVSampleBufferAudioRenderer` attached to an `AVSampleBufferRenderSynchronizer` before playback. Correctly described multichannel PCM is timestamped on the audio sample timeline and the renderer's `allowedAudioSpatializationFormats` is `.multichannel`. It consumes the same bounded PCM ring in 960-frame batches (20 ms at 48 kHz). Preroll is collected while paused; its route floor sums public Core Audio device latency, stream latency, safety offset and buffer frames, converts them to 48 kHz and rounds to whole batches with an 80 ms minimum. Playback starts at that floor; Apple's sufficient-media signal is diagnostic-only. The running target is the accepted preroll plus one batch, capped at 480 ms; a whole batch can extend submitted PCM to the 500 ms cap. Together with the 42.67 ms ring, the maximum software bound is 542.67 ms, excluding system/device latency. The earlier AirPods route floor of 180 ms and running target of 200 ms are buffering estimates, not measured end-to-end latency. Preroll begins with real PCM, then may pad input gaps at realtime pace; running gaps are padded while leaving one batch interval for collection. Missing frames count as ring underruns.

Stereo is independently gated to Direct in settings and transport so a saved stereo/spatial combination cannot add another spatial effect to a host headphone mix. Apple's renderer controls physical output and eligible spatialization; selecting this backend is not proof that Spatial Audio, Head Tracked or Personalized Spatial Audio is active. It does not replace the Metal video renderer, introduce AVPlayer, request head-pose/profile entitlements or implement a custom virtual-speaker engine.

Direct output observes macOS output-device, nominal-sample-rate, stream-layout and device-alive properties on a dedicated serial control queue. Route changes discard stale PCM and rebuild direct output while retaining Opus history. System output coalesces AVFoundation automatic-flush and output-configuration notifications, requests a normal pause that preserves its synchronizer epoch, and waits for both effective rates to acknowledge the pause. It then flushes submitted audio, drops old ring PCM, and collects new preroll at the stopped playhead. Resume requires both the route-derived preroll floor and effective-rate acknowledgment. Actual unplayed sample-buffer intervals determine submitted-frame counts. A host-monotonic stale-input watchdog discards ring data without rebuilding the graph.

A bounded recovery timeout or renderer failure permits one audio renderer/synchronizer replacement per stream. Generation checks reject callbacks from retired renderers. The replacement does not reconnect video or recreate the host stream. A second unrecovered failure emits an explicit audio error; it does not enter an indefinite replacement loop or substitute another backend. The rewritten native offline suite, all six real-output smoke paths with running-state assertions, and an independent forced replacement/teardown harness passed under AddressSanitizer/UndefinedBehaviorSanitizer. The integrated Swift suite passed 102 tests after the rewrite.

Direct downmixes locally when the selected output has fewer physical speaker channels. Source negotiation remains unchanged across routes. Removal of listeners and draining the control queue precede context destruction. Application sleep/suspension uses the app session lifecycle. The user confirmed audible 7.1 Direct and System Spatial Audio on AirPods, including recovery that stayed audible after repeated Fixed/Off/Head Tracked changes on the signed final build. Logs showed 180 ms preroll, a 200 ms running target, active effective rates and advancing real PCM; observed mode changes recovered within the same renderer generation. Channel isolation, head-pose quality, other devices, physical latency and 30-minute drift testing remain pending. The mobile adapter configures AVAudioSession and disconnects locally on interruption or an incompatible route change; physical iPhone/iPad audio acceptance remains separate. tvOS audio-session integration is future work. See [audio settings and physical acceptance](audio-implementation.md).

## Input and Apollo permissions

Input is forwarded independently of decoder backpressure. Keyboard VK values are normalized to the GameStream `0x8000 | VK` representation before enqueueing; the same normalized key is stored and used for held-key release. Stream configuration takes optional authenticated Apollo `Permission` bits. A missing field means a standard host; explicit zero denies all input. Controller (`0x100`), native touch (`0x200`), mouse (`0x800`) and keyboard (`0x1000`) paths are gated in C before enqueueing. These constants are verified against [Apollo `src/crypto.h`](https://github.com/ClassicOldSong/Apollo/blob/adc5c5a0bd80831ce495434bb16aee2cd4175fb8/src/crypto.h) at `adc5c5a0bd80831ce495434bb16aee2cd4175fb8`; native touch has its own grant and does not borrow the mouse or pen grant. No pen path is advertised. The macOS app owns keyboard mapping, capture and GameController hot-plug/haptics. Core transport keeps held-state release bookkeeping.

`StreamTransport.nativeTouchAvailability` checks the active stream, authenticated touch permission and negotiated `LI_FF_PEN_TOUCH_EVENTS` feature under the C input-admission mutex. It distinguishes supported, unsupported, denied and not streaming. `touch(event:id:x:y:pressure:)` forwards explicit down/move/up/cancel phases through common-c's `LiSendTouchEvent`, validating finite coordinates and pressure within 0...1. Pressure 0 means unknown; contact area is unknown (0) and rotation uses `LI_ROT_UNKNOWN`. Only successfully enqueued down events own one of 16 bounded native contact slots. Duplicate down and stale move/up/cancel are rejected. A failed terminal enqueue keeps ownership for subsequent cleanup. Previously accepted contacts may cancel after a permission/capability change, without sending new motion data. `releaseAllInputs` sends `CANCEL_ALL` for owned contacts before stop closes common-c admission and retires their local IDs even if the cancellation enqueue fails. Platform input adapters decide when to use native touch or mouse behavior; this shared bridge does not create UI or establish physical touch/host interoperability.

`sendText(_:)` borrows at most 4096 UTF-8 bytes through `LiSendUtf8TextEvent`, with active keyboard permission checked before admission. Empty text is a no-op only for an active, allowed stream. Native validation rejects malformed/truncated UTF-8, overlong encoding, surrogate scalars, values above U+10FFFF, embedded NUL and oversized payloads. The Swift adapter copies at most 4097 bytes so an oversized paste is rejected without an unbounded intermediate allocation. The pinned common-c API uses its ordinary reliable UTF-8 packet path for text and has no negotiated text-capability query; sender errors propagate. Queue success does not confirm insertion or text-field focus on the host. The platform adapter owns marked-text/IME composition and supplies only committed text; printable keyboard mapping remains a shared app/core decision.

`keyStroke(_:modifiers:)` normalizes a raw or `0x8000`-marked Win32 VK and sends the whole down/up gesture under the C input mutex. It validates an 8-bit VK and Shift/Ctrl/Alt/Meta mask, acquires only missing requested modifier families, and preserves existing left/right/generic physical modifier keys. An already held primary key or equivalent modifier is rejected instead of synthesizing an unmatched release. `keyChord(_:)` uses the same transaction for Windows, Alt–Tab, Alt–F4, Backspace and Return. Newly admitted keys are released in reverse order on success or partial enqueue failure. Failed releases retain held-key bookkeeping so `releaseAllInputs` can retry terminal cleanup before stop; new events still require the keyboard permission. These are bounded queue-admission operations without sleeps, not host acknowledgments. Tests with injected key/text senders cover UTF-8 boundaries, permission/lifecycle gates, wire normalization, physical-modifier preservation, rollback and concurrent transaction serialization. Physical software-keyboard input, host layout/shortcut behavior and composition acceptance require live checks.

## Pins and patches

- moonlight-common-c: `62e066388f1a1b133e0bee947b9a374311a3354b` (GPL-3.0), actual pristine submodule at `Dependencies/moonlight-common-c`.
- `scripts/prepare-common-c.py` verifies pinned committed source and applies `patches/moonlight-common-c/series` into the ignored generated build tree; the submodule remains pristine.
- Its ENet: `aca87840b57f045a1f7f9299e4b1b9b8e2a5e2f1` (MIT), nested Git submodule.
- Its nanors: `b1e3c22ca0cdc0bb83e3cd6ed1a2fc77869ed99a` (MIT), nested Git submodule.
- Opus 1.5.2, SHA256 `65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1`.
- OpenSSL 3.6.4, SHA256 `9bffaa1ad1e07b354c21bd3324ec02fa15579f45a7d0494b3e74bc449b7333ef`.

`Connection.c` has a scoped lifetime patch: the termination callback thread remains joinable and is joined after media/control threads and before platform cleanup. Upstream detaches it, which could let late termination delivery observe a new process-global session. The internal cancellation flag is atomic, and termination notification uses an atomic exchange so concurrent failures cannot create two competing callback threads. The matching internal declaration is in `Limelight-internal.h`. Swiftlight event callbacks enqueue orchestration and must never call stop inline. Two additional read-only accessors expose the common-c clock epoch and bound video socket address. The original three patches apply to both the audited Qt reference `874ac954` and selected upstream `62e0663`. A fourth patch, developed against `62e0663`, records complete and irrecoverable RTP frame outcomes using per-queue atomics and a gated read-only accessor. A fifth ports the PyroWave protocol from Nonary's common-c revision `927eba9`, adapting it to retain the selected upstream's newer recovery fixes and the existing counters. A sixth adds per-frame transport milestones without changing queue admission or FEC/recovery policy. A seventh binds a selected Darwin interface to native and ENet sockets before network traffic. All seven are separately reviewable under `patches/moonlight-common-c`; the standalone native validator prepares and verifies the generated tree before compiling.

## Reproduce offline validation

```sh
scripts/bootstrap-dependencies.sh
CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" swift test --disable-sandbox --filter TransportTests
scripts/validate-transport-native.sh
SWIFTLIGHT_SANITIZERS=thread scripts/validate-transport-native.sh
```

The native command compiles owned code and the generated upstream transport with AddressSanitizer/UndefinedBehaviorSanitizer by default. It exercises exact frame completion and stereo ring wrap, overflow, silence, route-discard and 100,000 concurrently transferred ordered frames. It also validates exact clock mapping, Apollo input gates, a deliberately blocked callback racing context retirement, and 1,000 repeated callback-context retirements. It never creates a host connection or opens an audio device. It emits JSON at `.build/native-transport-tests/results.json`. TSan is a separate run; an inability to initialize a sanitizer is not a test pass. This harness uses pinned native libraries for the current Mac architecture and macOS 14 deployment target. Mobile builds use separate iOS device and simulator slices prepared by `scripts/bootstrap-dependencies.sh --platform ios` and `--platform ios-simulator`, with platform audio-session/route adapters. The Mac harness does not execute those iOS output paths; tvOS builds remain future work. See [dependency preparation](dependencies.md#ios-native-libraries-and-openssl).

## Executed local evidence (2026-09-12)

- `swift test --disable-sandbox --manifest-cache none --skip-build --filter TransportTests` after rebuilding the test binary, with workspace module cache: 7 XCTest tests, 0 failures. The skip-build invocation isolated transport tests while the new app preview was still being added; full final application verification is recorded in the implementation report.
- `scripts/validate-transport-native.sh`: always-on CHECK assertions; ASan+UBSan PASS for all six AU ownership cases, 100,000 ordered stereo frames, route queue discard, clock mapping, permissions, normalized keyboard send/release, 20,000 deterministic cancellation phases, 100,000 concurrent cancellation/state publications, and callback retirement (including blocked callback versus teardown).
- `SWIFTLIGHT_SANITIZERS=thread scripts/validate-transport-native.sh`: same native suite PASS under TSan.
- `xcrun clang --analyze -std=gnu11 -fblocks -Wall -Wextra -Werror ...` on owned `AudioRing.c`, `AudioOutput.c` and `StreamBridge.c`: no findings or warnings. Analyzer plist artifacts reside under `.build/native-transport-tests/`.
- This initial implementation baseline used the installed Xcode macOS 26.5 SDK and arm64 host; native audio playback, real default-device switching and live Sunshine/Apollo packet flow had not yet been executed. Subsequent live results are recorded in [stream validation](stream-deadlock-validation.md) and [audio validation](audio-implementation.md#physical-acceptance-matrix).

The native harness uses an always-on CHECK macro; `NDEBUG` applies only to common-c's ordinary release assertions and cannot eliminate test expressions or thread creation.

PyroWave's no-host native cases additionally exercise the actual SDP for every profile, exact mutual-profile selection, bitstream-revision parsing, short-header stripping, last-payload trimming, record-start and lost-fragment preservation, critical count, malformed-header rejection followed by an independent frame, and partial RTP delivery across single and multiple FEC blocks. They verify that a missing first packet or entire FEC block still drops the frame. These checks exercise the production transport; live host interoperability and decoder/presentation performance require separate acceptance.
