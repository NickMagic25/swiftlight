# Swift transport handoff and Ethernet route investigation — October 17, 2026

Exploratory live measurements found a shorter compressed-frame handoff with the
experimental Swift backend. They also identified a separate route problem: the
initial media socket used Wi-Fi while a 2.5 Gb/s Ethernet interface was available.
The later wired captures substantially reduced network loss and RTT. These runs
do not establish a complete Swift protocol rewrite, a universal latency gain or
physical display acceptance.

## Implementation and evidence scope

The backend picker changes compressed-frame validation and assembly only. Swift
copies the borrowed fragment chain directly into owned `Data`, removing the
Common-C intermediate C staging buffer/copy. RTSP, RTP/FEC, encryption, recovery,
input and audio still use common-c; native decoding and Metal rendering are the
same. Both backends are selectable in one binary and apply on reconnect.

The live A–B–B–A series used the same running macOS Release binary, before the
new automatic route-selection code was added. Its recorded SHA-256 is
`ee173e116c51181205e9f1aeef218eafa07dcc46efe52112efd80902b1c70486`.
The source tree was dirty, so a Git HEAD alone does not identify that build.
Raw exports, CPU/system-counter samples, binary attribution and sanitized analysis
are retained under the ignored local directory
[`artifacts/transport-benchmark-2026-10-17/`](../../artifacts/transport-benchmark-2026-10-17/).
The numerical source is
[`live-safe-summary.json`](../../artifacts/transport-benchmark-2026-10-17/live-safe-summary.json),
with full per-run distributions in
[`live-analysis.json`](../../artifacts/transport-benchmark-2026-10-17/live-analysis.json).
These private local artifacts are not repository fixtures.

All wired requests used 3440×1440, PyroWave HDR10 4:4:4, 165 FPS and a fixed
1,000 Mbps setting. Presentation was immediate, VSync off, three drawables and
native full screen; audio requested 7.1 with System Spatial Audio. Settings matched
except the transport backend, and exported presentation runtime/render options
matched. Observed mean access-unit sizes were closely matched at 0.7544–0.7553 MB;
these exclude transport/FEC overhead and are not measured wire throughput.

## Route diagnosis

The initial Swift capture reported video interface `en0` (Wi-Fi), cumulative loss
20,419/27,320 frames (**74.74%**), recent RTT mean **45.48 ms** and only **22.77**
distinct confirmed presentation instants/s in its final timing population. Input
was released, the statistics panel was visible, and save-panel interactions
occurred. It is diagnostic evidence of an impaired route, not a steady benchmark.

On its 759 frames with complete transport/decode/presentation paths, first packet
→ decisive packet averaged **8.799 ms**, out of **9.041 ms** first packet →
decoder admission and **16.021 ms** first packet → presentation. Combined queue
offer → admission averaged **0.151 ms**. Thus most measured transport delay
preceded frame handoff; optimizing the assembler could not repair that loss path.
The other 265 presented records lacked decisive-packet stages because they were
partial frames; missing measurements were not treated as zero.

The four subsequent exports confirmed video interface `en6` (Ethernet). Recent
RTT was approximately **1 ms** and cumulative frame loss was **0.087–0.249%**.
This supports investigating the route before attributing the initial failure to
the Swift assembler. The route change and changed interaction state were not an
isolated networking experiment.

## Wired backend observations

Queue offer → decoder admission combines both backend handoff subintervals on
each frame. This is the comparable boundary: Common-C stamps handoff before its
extra Swift `Data` copy, while Swift stamps after its direct owned assembly.
Do not compare either handoff subinterval alone as identical CPU work.

| Run | Backend | Offer → admission mean / p95 / p99, ms | Whole-app CPU, % of one core | Cumulative network loss |
| --- | --- | ---: | ---: | ---: |
| Swift 1 | `swiftNative` | 0.073 / 0.157 / 0.192 | 38.93 | 16/18,303 (0.087%) |
| Common-C 1 | `commonC` | 0.320 / 0.402 / 0.560 | 52.67 | 47/18,843 (0.249%) |
| Common-C 2 | `commonC` | 0.339 / 0.657 / 1.046 | 66.40 | 35/14,574 (0.240%) |
| Swift 2 | `swiftNative` | 0.074 / 0.162 / 0.208 | 36.41 | 19/13,344 (0.142%) |

Each row has 1,024 recent presented-frame records for the combined handoff
measurement. Whole-app CPU is the process CPU-time delta divided by a separately
sampled approximately 25-second wall interval. It includes UI, audio, decode and
render work; it is not transport-worker CPU or allocation profiling and is not
necessarily concurrent with the final timing window.

| Run | First packet → presentation mean / p95 / p99, ms | Decode admission → callback mean, ms | Render GPU end → presentation mean, ms | Distinct presentation instants/s |
| --- | ---: | ---: | ---: | ---: |
| Swift 1 | 10.879 / 13.641 / 19.968 | 2.812 | 3.312 | 156.39 |
| Common-C 1 | 12.611 / 18.400 / 24.144 | 3.458 | 3.456 | 131.24 |
| Common-C 2 | 19.366 / 26.585 / 29.838 | 6.067 | 4.851 | 107.84 |
| Swift 2 | 8.133 / 11.009 / 15.001 | 2.362 | 1.526 | 155.71 |

These rows use each run's 1,024-record presentation population. Complete transport
paths exist for 1,024 / 1,023 / 1,024 / 1,023 frames respectively; on those matched
frames, first packet → decisive packet means are **2.929 / 3.153 / 3.132 / 3.127 ms**.
The Swift rows show approximately **0.25–0.27 ms** less local offer → admission
delay than the Common-C rows. Larger end-to-end differences also include changed
decode/GPU/presentation timings and cannot be assigned solely to the removed copy.
Confirmed presentation instants remain distinct from physical scanout.

Session durations were **115.0 / 117.9 / 91.4 / 83.9 seconds**. Their final timing
windows span approximately **6.5 / 7.7 / 9.1 / 6.6 seconds**, not the whole session.
Overlay/input capture at export were **on/on, on/on, off/off, off/on**. Even equal
export state does not prove a fixed state throughout the recent window. These
differences and unequal durations prevent treating the series as controlled,
equal-duration trials or pooling the rows into one backend population.

Global UDP socket-buffer-drop deltas during the CPU intervals were **0 / 9,894 /
0 / 0**. They cover all processes and interfaces and cannot be attributed to this
stream. The legacy `networkJitterMilliseconds` value is first-packet arrival
variation relative to RTP timing, smoothed by EWMA/16. It includes host pacing and
receiver scheduling; it is not an isolated Ethernet-jitter measurement.

## Route behavior added after measurement

Every new stream attempt probes Ethernet first, then Wi-Fi, retaining existing
certificate pinning, mutual TLS and host-identity verification. If an available
Ethernet interface cannot reach the computer and Wi-Fi is the working fallback,
a native SwiftUI **Use Wi-Fi Instead?** alert appears before launch.
**Continue on Wi-Fi** accepts that attempt; **Cancel** allows checking the wired
connection. With no Ethernet interface available, Wi-Fi connects automatically
without this prompt. The alert is shared across Mac, iPhone and iPad during connection, with no
added live-stream overlay or per-frame UI publication.

The chosen interface constrains common-c sockets for that attempt. Binding failure
does not silently create an unconstrained socket. A new connection reevaluates
interfaces; this change does not promise seamless migration during an active
stream. Numeric endpoints/interface indexes are ephemeral, and saved computer
addresses and pairing identities are retained. Other system-routed paths remain
available after the explicit Ethernet/Wi-Fi candidates. See the
[route contract](transport.md#connection-route).

The earlier wired backend series predates this routing change and cannot validate
its live behavior. Current automatic Ethernet selection, Wi-Fi fallback and
Cancel/Continue acceptance require separate runs with the rebuilt application.

## Review and validation notes

On October 17, current Apple [Alerts](https://developer.apple.com/design/human-interface-guidelines/alerts),
[Feedback](https://developer.apple.com/design/human-interface-guidelines/feedback)
and [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility)
guidance informed an actionable connection-stage choice, brief truthful text,
native accessible controls and keyboard/touch cancellation. The platform guidance
for [macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos),
[iOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-ios)
and [iPadOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-ipados),
plus the [SwiftUI alert API](https://developer.apple.com/documentation/swiftui/view/alert(_:ispresented:actions:message:)),
were read. No new notification permission, automatic timer or stream composition
surface is needed.

Current October 17 checks:

- The enhanced latency analyzer's **13 tests passed**, covering same-frame paths,
  missing/invalid stages, backend attribution, measured zero RTT,
  arrival-variation values and bounded build/interface metadata.
- Shared focused checks passed: **7 host-route policy tests**, **12 connection
  preparation tests** and **4 Wi-Fi prompt lifecycle tests**. The latter cover
  exact-once Continue, user/task cancellation, an already-cancelled replacement
  and stale actions after replacing a prompt. See the
  [focused log](../../artifacts/transport-benchmark-2026-10-17/route-tests.log)
  and [full gate log](../../artifacts/transport-benchmark-2026-10-17/route-validate-ci.log).
- `scripts/validate-ci.sh` passed its host-independent checks and decoder audit.
  Its hardware tests and audible playback are disabled by design.
- The signed **macOS Release** Xcode build and **generic iOS Simulator Debug**
  Xcode build succeeded. See the
  [Mac log](../../artifacts/transport-benchmark-2026-10-17/route-macos-build.log)
  and [Simulator log](../../artifacts/transport-benchmark-2026-10-17/route-ios-build.log).
  Compilation does not establish a physical iPhone/iPad stream or mobile fallback
  interaction.
- The native transport harness passed with **ASan/UBSan** and in a separate
  **TSan** run, including selected-interface socket/lifetime checks. These are
  local ownership/concurrency checks, not live-host acceptance.

Fresh-app live verification is blocked by macOS Local Network permission policy:
system-level Ethernet probes reach the host, while requests from the rebuilt app
receive a policy prohibition. The new application's actual selected media socket,
automatic Ethernet choice with Wi-Fi available, and real Wi-Fi Continue/Cancel
flow remain pending until the app is allowed local-network access. A standalone
Mac harness compiles the production notice for isolated UI inspection; it cannot
prove host authentication or socket routing. No pairing identity was replaced to
work around the permission gate.

Simulator/harness checks cannot establish physical iPhone/iPad networking, HDR,
display latency or audio acceptance. Those remain separate device gates.

For a new comparison, use the [same-binary procedure](transport.md#compare-the-backends)
with equal durations, fixed scene/visibility/input, repeated alternating order,
actual socket-route confirmation and sufficiently large per-frame populations.
Keep host pacing, NIC/kernel arrivals, allocation profiling, thermal state and
physical presentation as distinct evidence rather than inferring them from
requested bitrate or a configured 2.5 Gb/s link.
