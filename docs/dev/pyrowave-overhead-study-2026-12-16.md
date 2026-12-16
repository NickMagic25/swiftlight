# Controlled offscreen PyroWave source comparison — 2026-12-16

This is a descriptive comparison of a reconstructed historical baseline and
MR26 production source. The kit accepted all twelve runs as complete, matched
and long enough for descriptive comparison. This is not a speedup, equivalence,
no-regression, acceptable-overhead or causal instrumentation-cost verdict.
Strict named-reference qualification remains **Defer**.

## Question and observed result

With the same optimized harness, compiler, immutable input and completed work,
what admission-to-callback and available stage distributions occur for the two
declared source states? The observed median run means were **4.217 ms baseline**
and **4.205 ms MR26**, a descriptive difference of approximately **-0.012 ms**.
Per-run distributions and cycle variation are retained in the
[machine-readable summary](measurements/pyrowave-overhead-2026-12-16.json).

The earlier Debug/offscreen study used one ABBA cycle with 120 warmup and 480
measured frames per run. It reported 3.271197 ms baseline versus 3.947847 ms candidate
median run means. That short observation remains unresolved. The current study
uses fresh Release/-O builds, a newer compiler/OS and longer trials; its changed
median difference does not explain or clear the earlier result.

## Exact comparison

| Input | Identity |
| --- | --- |
| Baseline source A | `d528f44b3d115a088b06162cb02ab8467a197474` plus prerequisite patch `dbacc4e899e1eb266f5285a982efa63a62c94194c5ee865380fe3468e6a05e82`; all 576 recorded source files match manifest `dc7c43f8340be933be444a0996f73fa85913e0dbbb021eb454c93fdfc114e96f` |
| Candidate source B | MR26 `47ce8825529d9379e75bdd614dcfb64df074b9b3`, tree `d95db0cb45dffc4cab3c70694ce513a12590f594` |
| Harness | `52c928e048cd21dd7d76910459bbf8b19ec5a7920fb8377ac79f425c7d808f08`, compiled with `-O` for both |
| A executable | `f07d6d016bc19008c7b90b968f06856369a57e743f5d07bf7e6ec83adea702cd` |
| B executable | `a00a4e950a7edb033962f3db020da942fa85c3b6f6a2e8eb4baf5fc7185c7f9b` |
| Kit SHA256SUMS | `77d64b336ea08747d09d7f60c21bf4241d5cbc83cb46fef0dd7e46553f20de29` |
| Compressed input | 1,133,976 bytes, SHA256 `6124aa67330b1e4f07a59f400b21ceacdd01b9ee5028c3e98242a290c8a7d068`, 3440×1440 / 4:4:4 |

Both source states were freshly built with Apple Swift 6.4.4, native SwiftPM
Release/-O, two build jobs and no sanitizers. Their five dependency pins were
identical and clean. The probe links the production video objects selected from
the product link list, not a directory wildcard. Compilation and fixture
preparation happened before the quiet window. The macOS 14 target is a deployment
target; execution was on macOS 27.3 build 26C62, Mac15,3/Apple M3 with ten GPU cores
and 16 GiB memory. No old-runtime or distribution acceptance follows.

The input is retained synthetic 8-bit gradient/checker/line-art/hash-noise content
from the earlier fixture work. Ten-bit decoder output does not make it HDR
content. The writer source/executable identities and attributed `56b0071` build
context survive, but the original command-bearing generation receipt and
fixture-specific calibration were not established. `186f0393` is a declared wire
compatibility context, not a verified writer executable revision. The bytes
match T1's hash/size preflight; that alone does not justify a named reference.
The campaign selected no `--profile`, so the engine reports `target=not_selected`.

## Collection and accounting

The predeclared order was **ABBA / ABBA / ABBA**, six runs per arm. Each process
used 120 warmup frames followed by 2,400 measured frames at 165 FPS, paced admission,
10-bit output and capacity two. Warmup and measured work shared one decoder,
without a reset. All attempts and sidecars were retained; no run was repeated.

The lead collected sibling quiet-readiness and sent explicit GO. Author START
was recorded at 14:14:39 UTC, including a 30-second explicit settling wait plus
coordination/tool overhead. Collection ran **14:15:47.853–14:18:55.577 UTC**,
exit 0, within its 330-second own-process bound and seven-minute window. END was
sent before analysis; the lead's interrupted turn delayed the sibling release
broadcast until 14:31 UTC. No measurement process remained after collection.

All 12 attempts succeeded, with 30,240 accepted/completed/output frames:
1,440 warmup and 28,800 measured. Each run contains measured IDs 121–2520 once,
generation 1, capacity high-water two and zero live owners after close. There
were no rejected, failed, cancelled, dropped, hidden or skipped outputs.
Four whole-process would-block attempts occurred, all in the candidate. Three
were measured attempts in runs 07 and 10, with 8.222416 ms of measured capacity
wait. Run 11 contributes one warmup attempt by subtraction; its event ID and wait
duration were not retained. The whole-process wait duration remains unavailable.
The same unconsumed inputs were retried, and these events were not removed as
outliers or relabelled dropped outputs.

| ABBA cycle | Baseline median run mean ms | Candidate median run mean ms | Difference ms |
| --- | ---: | ---: | ---: |
| 1 | 4.206987 | 4.176672 | -0.030315 |
| 2 | 4.159280 | 4.236687 | +0.077407 |
| 3 | 4.231076 | 4.229547 | -0.001529 |

Baseline run means range from 4.096139 to 4.251185 ms; candidate means range
from 4.165209 to 4.264751 ms. Per-run primary p95 ranges are 4.635583–4.689792 ms
and 4.620666–5.060084 ms, respectively. Cycle differences change sign. Neither
that sign change nor the overlapping ranges establishes equivalence or cause.

| Stage, median of six run means | Baseline ms | Candidate ms |
| --- | ---: | ---: |
| Swift preparation | 0.083164 | 0.085065 |
| Backend preparation | 0.149862 | 0.149150 |
| Backend call | 0.129695 | 0.129094 |
| GPU queue | 0.417361 | 0.418227 |
| GPU execution | 3.260410 | 3.254392 |
| GPU end to callback | 0.165292 | 0.165833 |

Every listed engine stage has full measured coverage in these runs. Related
Codable fields can describe the same intervals; do not add aliases or subtract
stage medians as though they were one frame. The summary retains each run's count,
missing/invalid counts, mean, median, p95, p99 and maximum. Scheduled completion
misses range from 757 to 1,133 per run, despite full output accounting; these are
synthetic schedule deadlines, not physical display misses. Measured output rates
are approximately 165 outputs/s, computed from actual timestamps.

Only campaign before/after observations describe its conditions: AC power,
Low Power Mode off and recorded per-run thermal state. Absent thermal-limit
observations stay unavailable. Background OS activity was not controlled.
No unrecorded conditions are inferred. The declared network/encoder labels
describe their absence from this offscreen experiment, not observed NIC or
remote-host state. The display label describes a probe without a drawable,
not a display-setting or physical-presentation observation.

The primary endpoint is the native callback timestamp, stamped before later
Swift completion conversion, timing/loss bookkeeping and harness append. Their
direct same-frame CPU cost is outside admission-to-callback; indirect effects
on later work remain possible. The harness has no capture-off switch. This
source comparison does not isolate instrumentation cost. An unchanged native/GPU
source stage does not establish the cause of a timing change.

The complete measured ID/generation joins, primary and stage coverage,
accepted/completed/output counts, capacity/ownership, scheduled deadline counts
and observed throughput are included in the summary. Stage times preserve their
native clock/calibration meanings. Missing optional baseline resource fields
remain unavailable. There is no packet-loss injection or network session here;
receive-buffer changes and live loss benefit are not exercised.

## Reproduce without OpenRig during collection

Use the ordinary [portable kit workflow](benchmark-kit.md) and
[probe instructions](benchmarking.md). The
[compressed baseline source patch](measurements/pyrowave-overhead-2026-12-16-baseline.patch.gz)
contains the exact existing prerequisite, not a production change to MR26.
The gzip archive is SHA256 `180880281100b5c40be131a2bdcc97d6f2798e87112824e2fdaf412da04a0136`.
Decompression must yield SHA256 `dbacc4e899e1eb266f5285a982efa63a62c94194c5ee865380fe3468e6a05e82`.
Apply it only to a separate checkout of exact `d528f44`. Initialize its pins and
bootstrap normally. Keep MR26 in a separate checkout. Build both with:

```sh
swift build --disable-sandbox --manifest-cache none -c release --build-system native --product swiftlight-replay --jobs 2
```

Prepare an optimized kit from both Release directories with the **same frozen
MR26 harness/tooling**, the exact retained input, its provenance and license.
The original compressed input is not distributed in this report. If it is
unavailable, this exact workload cannot be repeated; do not generate substitute
bytes and call them the same trial or a named reference.

After compilation/correctness checks, coordinate a quiet window. Put observed
condition labels in an external JSON file; do not change power/display/network
settings to force eligibility. With no source checkout, Xcode or OpenRig needed
by the prepared collection tools:

```sh
./swiftlight-kit verify
./swiftlight-kit pyrowave compare --campaign /path/to/new-campaign --baseline baseline --candidate candidate --fixture legacy-uw444 --fps 165 --depth 10 --frames 2400 --warmup 120 --repetitions 3 --conditions /path/to/conditions.json
```

After END/release, generate a report and filtered export. Do not reuse an
attempted run path or share a raw kit/compiler log directory. The filtered export
is SHA256 `478c57d7817c6b87564b6b6298abf0a5e414a52df51d27d781b7c1fc00939e71`;
it contains recomputed reports and filtered evidence, not fixtures or binaries.
Integrity is a consistency check, not a signed attestation.
Summary per-run file hashes identify original campaign bytes. Filtering can
change invocation or analyzed bytes; use `EXPORT-MANIFEST.json` to join their
original and filtered hashes. Build-manifest hashes in invocation records are
canonical-JSON digests, not literal manifest-file digests.

Reanalyze the retained originals without collecting more data:

```sh
python3 scripts/analyze-pyrowave-study.py --campaign /path/to/original-campaign --kit /path/to/original-kit --output-dir /path/to/new-analysis
```

This study-specific helper checks all twelve raw reports, their recorded hashes,
the sealed campaign and kit, and recomputes the saved analyses with the packaged
engine. It writes JSON, Markdown and CSV into a new directory outside both
inputs; existing output is refused. It runs no probe, build or GPU work. Use the
original private campaign and kit, whose local inventory is preserved, rather
than substituting filtered export bytes. Original kits can contain workstation
paths and must remain private. Python 3.9+ syntax is supported; execution was
checked with the recorded Python runtime in the author receipt.

The retained historical manifests use two digest conventions: invocation
sidecars store canonical-JSON hashes, while file inventories hash literal bytes.
Recomputing canonical hashes matches all four old invocation records. No
historical evidence was repaired, and this reconciliation does not add
retrospective compiler-input provenance.

## Limits

Run/cycle variability is descriptive. Frames within a run are not independent
experimental replications; no significance, equivalence or causal test was
performed. The one final submitted frame's production-renderer checksum checks
that frame only, not every frame or a varied corpus. Offscreen completion is not
presentation, scanout, physical latency, live host compatibility, VRR/HDR quality,
mobile behavior or sustained power/thermal acceptance. No default, codec, shader,
dependency pin, loss policy, owner app/device or setting was changed. No further
campaign or optimization is selected by these observations.
