# Pacing measurement and experimental policy core

The existing **On decoded frame** and **Display paced** modes keep their current
presentation, admission and buffering behavior. This implementation adds a shared
bounded measurement core, local debug capture and deterministic policy/replay tools.
It does not activate source-paced presentation, alter rate hints, or establish VRR
engagement, scanout, HDR or input-to-photon acceptance.

`StreamPacingCapture.swift` owns scalar records and finite joins.
`StreamPacingEvaluation.swift` analyzes those records and compares declared matched
repetitions. `ExperimentalPacingPolicy.swift` is a pure proposal generator for a
future standalone presentation owner. It requires explicit opt-in, complete measured
evidence, a feasible reference and an eligible owner; a display-link owner cannot
receive a timed plan. No app currently submits that policy's proposed target.
The current policy permits timed proposals only for fullscreen external adaptive-sync
Mac displays with a continuous variable interval and an in-range fitted source period.
MacBook, iPad and iPhone measurement is supported; their timed proposals remain deferred
even when measurement criteria pass.

## Source, clocks and accounting

The source reference is the host's raw32-bit90kHz RTP schedule. Media PTS is never
used because common-c can synthesize it from receive time. Regular RTP is evidence
of schedule consistency, not capture-clock origin. The core unwraps RTP, detects
discontinuities, fits rate epochs and retains variable-source observations.

Each source frame gets a capture-local token before decoder submission, including
possible inline callbacks and would-block retries. Actual native generation binds
from callback evidence; it stays unavailable when no such evidence exists. Tokens
are not native pointers and do not retain compressed data or media owners. Session
epochs, host frame IDs, native generation, render submission IDs and drawable IDs
remain distinct. Missing ID spans and their boundaries remain visible.

Admitted and decoded are overlapping stage totals. They are not added to the
terminal conservation equation. Each intended frame has one terminal result:
distinct positive presentation, known termination before presentation, explicit zero,
two-second censored join, or unknown. Repeated positive presentations are separate.
If a newer frame replaces an already selected frame, including one retained across
a failed drawable acquisition or HDR transition, replacement records `selectionReplaced`
only when that exact token/generation has never
had a render attempt or terminal result. A genuinely outstanding presentation stays
unresolved until its actual report or timeout; replacing a redraw cannot erase it.
An explicit zero is not a missing callback. Late callbacks cannot revive a frozen
prefix or an expired nonpositive join. Recorded censored frames remain in coverage;
there is no zero-censor acceptance threshold.

First-packet, enqueue, admission and decode values use the decoder's monotonic clock.
Raw `presentedTime` remains Core Animation host time. Renderer stages and same-frame
full-path latency enter the common local domain only with the existing measured
clock calibration and at most1ms sampling uncertainty. Unavailable samples remain
absent. GPU completion and positive drawable presentation remain different facts.

The declared cadence reference controls the operational score. Continuous Mac
updates require actual runtime traits. A slot reference quantizes the source
*schedule*, preserving patterns such as90fps on120Hz slots; independently rounding
every interval would be wrong. Unknown mobile granularity remains inferred. Raw
source and inferred-slot views are kept distinct. Intentional retiming must record
its intended per-frame schedule and allowance separately from RTP.

## Explicit local debug capture

Capture is disabled by default and unavailable in ordinary Release. The separately
prepared optimized benchmark build is another explicit opt-in; see
[portable capture preparation](pacing-benchmark-kit.md) and the
[standalone analyzer interface](pacing-analyzer-interface.md). Set environment
variables on the selected prepared or Debug launch configuration; they do not persist Settings:

| Variable | Meaning |
| --- | --- |
| `SWIFTLIGHT_PACING_CAPTURE=1` | Enable one bounded whole-run capture for this session. |
| `SWIFTLIGHT_PACING_PROFILE=benchmark240-v1` | Select the larger finite whole-run profile. Omit this variable for the legacy Debug/default budgets; unsupported profile values fail closed. The optimized capture build is still an explicit preparation step. |
| `SWIFTLIGHT_PACING_DISPLAY_CASE` | `externalAdaptiveSyncMac`, `macBookProMotion`, `iPadPro`, or `iPhoneProMotion`. Unspecified is `unclassified`, which cannot support a case decision. |
| `SWIFTLIGHT_PACING_REFERENCE` | `continuous`, `quantized`, or `intentionallyRetimed`; unspecified is unavailable. Existing modes do not supply an intentional retiming schedule. |
| `SWIFTLIGHT_PACING_SLOT_SECONDS` | For a quantized reference, an independently established feasible slot period in seconds. Do not substitute requested/max FPS for an observation. |
| `SWIFTLIGHT_PACING_REFERENCE_INFERRED=1` | Label an inferred reference. Mobile quantized references are always labelled inferred. |
| `SWIFTLIGHT_PACING_REFERENCE_FEASIBLE=1` | Explicitly attest that the chosen reference was established before comparing modes. This flag alone is not measurement or physical proof. |
| `SWIFTLIGHT_PACING_RUN_KIND` | `steady`, `transition`, or `variableSource`; default `steady`. |
| `SWIFTLIGHT_PACING_REPETITION` | Repetition1–3. |

Set display case, run kind, repetition and reference **for each launch**; the enable
flags alone default to unclassified/unavailable/infeasible/repetition1. Import mode,
display case and repetition must match the actual capture plan. See the complete
[per-trial launch and import guide](pacing-capture-app.md#enable-and-collect-one-whole-run).
This version supplies no independent reference-calibration procedure. Unless the
owner already has separately justified reference evidence for this device/display
and source rate, leave feasibility false. For otherwise valid, in-range captures,
each trial reports `unavailableReference`, zero eligible seconds and an incomplete
window. Once other comparison prerequisites
are met, the campaign currently returns aggregate `defer` / `incompatibleRuns`
because no eligible fitted-period cohort exists; missing metadata or condition
failures can produce different aggregate reasons. Per-trial below-target reasons follow from missing eligible evidence,
not measured performance against a feasible reference. Neither this same capture's
fitted cadence nor a model's maximum refresh rate justifies setting the feasible flag.

Use the existing pacing selection for each trial. The observed native mode is
recorded; changing it after presentation has begun stops the capture. Mac uses the
existing diagnostics finalization/export. Mobile's explicit pacing trial writes one
end-of-session file through the existing local `SwiftlightLatency` debug writer,
instead of concatenating its old20/30/40-second checkpoints. Both freeze values
before native teardown. A live prefix export is descriptive, not a finished run.
No upload, new visible setting, overlay or per-frame SwiftUI publication is added.

The legacy/default profile has a declared bound: at most65,536 frames, pending joins, dedup keys,
presentation attempts and combined metadata/exclusion entries,65,537 one-second bins,
and1,200 seconds. At any bound, all storage stops and the prefix is flagged. Repeats
consume presentation-attempt capacity. The replay tool reports actual Swift value
strides and array payload bytes, not a guessed resident-memory footprint; dictionary,
allocator and app capture overhead still need separate measurement.

At120fps,120 seconds of warmup plus300 scored seconds uses50,400 source records.
At240fps it needs100,800, which cannot fit the legacy budget: that capture must
Defer. Do not shorten the denominator or overwrite a ring to call it complete.

The explicit `benchmark240-v1` profile instead permits262,144 source/pending/dedup
records,524,288 attempts,65,536 combined metadata/exclusion entries,901 aggregate
bins and900 seconds. The complete prescribed trial, including warmup, exclusions
and boundary padding, must fit all of these limits. Repeats consume attempts. A
cap still freezes the prefix and makes the run incomplete; it never combines
independently warmed chunks. This profile's capacity is a software bound, not a
measurement of capture overhead or available device memory.

The capture contains bounded scalar frame/timing and display/power/thermal facts.
It adds no host address, saved-host identity, app name, pairing material, input event
or media. Existing [diagnostic privacy rules](diagnostic-exports-schema.md) apply.

## Deterministic replay and analysis

This tool compiles the actual pure production core without a decoder, app, GPU,
network or display action:

```sh
mkdir -p artifacts/pacing
python3 scripts/replay-pacing.py --scenario perfect --output artifacts/pacing/perfect.json
python3 scripts/replay-pacing.py --scenario half-delivery --output artifacts/pacing/half.json
python3 scripts/replay-pacing.py --scenario censored --output artifacts/pacing/censored.json
python3 scripts/replay-pacing.py --scenario ninety-on-120 --output artifacts/pacing/slots.json
python3 scripts/replay-pacing.py --scenario transition --output artifacts/pacing/transition.json
```

Other scenarios are `explicit-zero`, `truncated`, `unavailable-reference`, `rtp-wrap`
and `variable-source`. `--capture-output <path>` retains a synthetic raw capture;
`--evaluation-output <path>` retains the detailed epoch/accounting/latency analysis.
The ignored `.build/pacing-replay/identity.json` binds the binary, compiler flags and
production source hashes. Replay establishes software effects, not physical display
acceptance or a measured performance improvement.

To analyze a local raw capture or its Mac/mobile diagnostics envelope:

```sh
python3 scripts/replay-pacing.py --input capture.json --output artifacts/pacing/analysis.json
```

The legacy replay command has a128MiB input limit. Prepared high-FPS campaigns use
the standalone `pacing-analyzer` instead, with its declared finite input limit and
executable/source identity. It runs without Swift, Xcode or a source checkout at
measurement time on a compatible Mac. Campaign matching adds explicit machine,
display, fixed-condition and prepared-app identities while retaining the same
production evaluation/comparison code and unknown/Defer rules.

The evaluator retains complete eligible windows and the union of overlapping
exclusions. Operational comparisons require300 eligible scored seconds for every
steady repetition, or120 eligible seconds in every prescribed transition phase
including recovery observations. Settling and HDR/display exclusions extend wall
time. A passing surviving prefix cannot replace missing data. All three repetitions
per compared mode are required. The proposed99.5% score and99.5% coverage remain
Apple-side criteria, not claimed Nonary parity. The score is time weighted;0.6s over
120s means equivalent severity-weighted loss, not necessarily0.6s of actual failures.

`PacingExperimentEvaluation.compare` defaults to Defer until the caller explicitly
verifies matched host/scene/network/power conditions. Available contradictory runtime
conditions must not be hidden by that attestation. Available recorded display
conditions must agree across the
compared modes and repetitions. Recorded range, granularity, maximum FPS, drawable
count and fullscreen contradictions force Defer; missing fields stay unavailable
and cannot bridge two contradictory known observations. Existing-mode success can Drop
the need for the proposed source-paced owner: one existing mode must pass all three
complete matched repetitions. Defer means insufficient/incompatible evidence,
including unavailable reference or missing experimental trials. Build additionally
requires both existing baselines to fail consistently, three passing complete
experimentalSourcePaced repetitions and baseline-relative latency evidence. The app
has only immediate/display-link settings, so a real Build result is unreachable in
this version; the synthetic Build fixture is only a software control. No disposition
authorizes an app default change or establishes physical VRR.

## Four-display final handoff

Build, sign and run the selected Debug candidate using the normal owner-controlled
host/pairing flow. These are human/device validation steps, not accomplished by the
software replay or SDK builds:

| Case | Facts to establish before the trial |
| --- | --- |
| External adaptive-sync Mac | Supported display/link and Variable-refresh mode; actual min/max/granularity; fullscreen/windowed and VSync state. Do not infer engagement from API availability or the cable alone. |
| MacBook ProMotion | Actual current interval/granularity, fullscreen state, power and thermal state. Do not assume continuous or stepped behavior from the model name. |
| iPad Pro | Actual achieved rates and inferred slots for the chosen device/OS, display route/Stage Manager and power/thermal state. Maximum FPS is not an achieved rate. |
| iPhone ProMotion | Same, plus applicable high-refresh declaration and Low Power state. Keep this result separate from iPad. |

Use one campaign per device, display **and source rate**, with the same run kind,
reference and fixed conditions. Each mode/repetition tuple occurs only once. Keep
variable-source patterns and transition protocols in separate campaigns; do not
pool the 60fps/120fps/off-divisor trials. On each case compare existing immediate
and display-link modes first: same host,
scene, codec, resolution, bitrate, HDR, route, AC/Low Power/thermal conditions; HUD off;
alternate mode order;120s warmup plus300 eligible seconds, three repetitions at60,
120 and an off-divisor source rate, plus variable-source analysis. Plan finite budgets
before launching. Extend the wall time for interval-boundary padding as well as
exclusions; exactly seven wall-clock minutes can leave less than300 seconds of
eligible cadence pairs. Capture-on/off overhead is an additional matched check; portable
replay does not measure app/render overhead.

Matching conditions alone are insufficient: recorded Low Power Mode on or a
nonnominal thermal state forces Defer, even when it matches across trials.
Recorded fullscreen false also forces Defer for Mac cases. Leave unavailable
observations unavailable rather than inventing nominal values.

For60→120→60, extend each wall-time phase for settling/exclusions and require every
recovery observation plus120 eligible seconds per phase. Keep cold versus warm
returns, direct remembered restoration and linear release distinct. Do not activate
timed presentation until its specific evidence/owner eligibility is met. A nominal
two-period allowance is a horizon, not a drawable progress or wall-time guarantee.
GPU leases still end at command completion; timed presentation would not cancel on
reset and would need its own later standalone owner.

Retain absent/zero/censored joins, tails, coverage, full-path latency and all resource
limits in the result. API-reported presentation, HUD traces, offscreen decode and SDK
compilation do not establish on-glass scanout, HDR quality, photons or distribution
acceptance. No such physical outcome is claimed by this implementation.
