# Benchmarking

Keep current measurements separate from dated reports, including the [September PyroWave investigation](pyrowave-decoder-latency-2026-09-30.md). Those reports describe the source revision, route and workload they recorded. No offscreen decode result establishes end-to-end latency, Game Mode, wireless behavior or a 30-minute stream.

The [December 16 controlled source comparison](pyrowave-overhead-study-2026-12-16.md)
records a predeclared optimized ABBA campaign, its reproducible baseline and
descriptive results. It establishes no causal, equivalence or named-target verdict.

## Offline gates

Run `scripts/validate-offline.sh` for deterministic correctness. Run `.build/debug/swiftlight-replay --fixture fixtures/hevc-sdr8/manifest.json --mode paced --output artifacts/hevc-paced.json` for a synthetic arrival-paced offscreen workload. Replace fixture for HEVC10/AV1 variants. The short 128×72 fixtures prove integration/color/accounting; they are not a 4K60 workload or sufficient performance sample.

Replay JSON separates accepted/completed/output/no-display/skipped, outstanding/mailbox/GPU high-water marks, and timing samples/distributions. Offscreen completion is not displayed. A screenshot is not HDR validation. Timing collected with GPU API validation, sanitizers, or debugging overhead must remain labeled.

## Direct PyroWave decoder comparison

Build the shared modules and generate one larger test-only input outside the measurement loop:

```sh
swift build --build-system native --product swiftlight-replay
python3 scripts/prepare-pyrowave-fixtures.py --benchmark
python3 scripts/benchmark-pyrowave.py \
  --fixture .build/pyrowave-fixtures/pyrowave-3440x1440-420.bin \
  --fps 240 --frames 480 --warmup 120 --depth 10 \
  --output artifacts/pyrowave-direct-240.json
```

The probe compiles against the existing production `SwiftlightVideo` module and the native objects in its current product link list. It never finds objects with a directory wildcard. Paced admission uses fixed scheduled timestamps and capacity two, retrying the same unconsumed input after a bounded capacity wait. `--cadence saturated` instead submits as capacity permits; it has no scheduled deadline and must remain a separate experiment. Both use the production decoder. JSON serialization and the one production-renderer readback happen after the timing window.

Schema 2 reports retain each measured frame's ID, decoder generation, submission timestamps, capacity wait, admission and callback timestamps, plus the complete available Codable decode-stage record. The portable analyzer joins IDs within the no-reset generation, verifies exact warmup/measured callback and accepted/completed/output counts, bounds and post-close frame ownership, and reports count/missing/invalid coverage with nearest-rank p95/p99. Admission-to-callback measures accepted work; scheduled-arrival-to-callback, accepted-admission lateness and completion after the next scheduled interval expose pacing/backpressure separately. Observed throughput uses the first attempted measured input through the last measured callback, not requested FPS. Unavailable stages stay null. Process-wide frame ownership snapshots are object counts, not RSS or texture bytes. Optional per-output compressed-copy bytes/count are native upper bounds, with explicit coverage; they exclude decoded textures, socket memory, memory bandwidth and copies elsewhere.

The checksum fields explicitly say `last_output_frame_only` and identify the final submitted frame ID, selected independently of callback order. One RGBA32Float checksum after timing does not verify every decoded frame, a varied corpus or a live stream. Renderer statistics describe this one readback, not a rendering throughput or presentation benchmark. No network, drawable, physical display or input-to-photon latency is measured.

For a wrapper/direct comparison, retain the wrapper's matching Swift module, native archive, headers and executable before changing dependencies. Run the same immutable compressed bytes, dimensions, depth, chroma, precision, worker QoS, two-frame capacity, warmup and cadence in A–B–B–A order while other builds, streams and GPU jobs are stopped. Repeat at 120 and 240 FPS; retain per-frame samples, missing counts, p95/tails, thermal/power state, source identities and exact output hashes. A changed fork revision is an additional variable: such a comparison measures the combined source/dependency route change and cannot attribute every gain to removing a wrapper. Sequential completion waits and unpaced bursts answer different questions and must remain separate from this cadence experiment.

Use `--compile-only` to prepare both executables with the **same frozen harness source**, before the quiet measurement window. For a source comparison, point `--build-dir` at each separately preserved native SwiftPM build; the harness can encode optional new fields without requiring those properties in the baseline's static API. Each executable gets a sibling `.build.json` with exact compiler argv/version, production Swift flags, object/module/module-map/declared-header hashes, description/link-list hashes and source observations. These source reads are current observations, not retrospective proof of earlier object compiler inputs. System SDK and undeclared transitive headers are not hashed. Preserve each original build's source/pins, actual build argv, logs and pre/post hashes independently. A current harness checkout is not the baseline source provenance.

Named profiles in [pyrowave-benchmark-profiles.json](../../scripts/pyrowave-benchmark-profiles.json) bind the provisional slice05 workloads below to the exact reference compressed payload SHA-256 and byte count. They do not encode a bitrate or establish a human-agreed product target. Reference fixtures are supplied separately with their retained encoder/source provenance; the existing `prepare-pyrowave-fixtures.py --benchmark` example above generates a 3440×1440 **4:2:0** smoke fixture and cannot be substituted for either 4:4:4 profile. Both preflight and target evaluation check reference identity as well as geometry/chroma. A different same-geometry payload can run without `--profile`, but cannot claim the named target. Depth selects the production output path (8-bit/R8 versus 10-bit/R16), not new encoder content.

| Profile | Workload | Provisional admission-to-callback p95 budget |
| --- | --- | --- |
| `t1-uw44410-165` | 3440×1440 4:4:4, 10-bit output, 165 FPS | 3.0 ms |
| `t2-uhd44410-120` | 3840×2160 4:4:4, 10-bit output, 120 FPS | 4.17 ms |
| `t3-fhd4208-60` | 1920×1080 4:2:0, 8-bit output, 60 FPS | 8.3 ms |

Each profile defaults to 120 warmup and 2400 measured frames. Shorter `--frames` smoke runs retain their actual coverage and cannot satisfy a target requiring 2400 samples. Saturated or mismatched workloads cannot evaluate a paced target. Budget evaluation covers offscreen decode only; it is not a speedup, equivalence or display result.

For example, with matching frozen T1 bytes supplied at the path shown:

```sh
python3 scripts/benchmark-pyrowave.py --build-dir /path/to/baseline/.build/debug \
  --fixture .build/benchmark-fixtures/uw444-1134k.bin --profile t1-uw44410-165 \
  --compile-only --output artifacts/t1-baseline.json
python3 scripts/benchmark-pyrowave.py --build-dir .build/debug \
  --fixture .build/benchmark-fixtures/uw444-1134k.bin --profile t1-uw44410-165 \
  --compile-only --output artifacts/t1-candidate.json
python3 scripts/compare-pyrowave.py \
  --baseline artifacts/t1-baseline-build/pyrowave-benchmark \
  --candidate artifacts/t1-candidate-build/pyrowave-benchmark \
  --fixture .build/benchmark-fixtures/uw444-1134k.bin --profile t1-uw44410-165 \
  --repetitions 3 --output-dir artifacts/t1-abba
```

`compare-pyrowave.py` (`--wrapper`/`--direct` remain aliases) runs only the prebuilt probes in repeated A–B–B–A order. It verifies frozen binary/harness identities and matched fixture, last-frame RGB, workload, capacity, GPU, OS and power mode. Each run preserves argv, exit and stdout/stderr sidecars. Before parsing or adding analysis, it copies the exact native report bytes to a separate `.raw.json`; the invocation sidecar records that raw path and SHA-256. This includes a report emitted by a failed process. The original output path holds the augmented analysis after successful validation. An existing output or any `.raw.json`, `.invocation.json`, `.stdout.log` or `.stderr.log` sidecar prevents reuse of the run path, including a failed attempt that produced no report. Failed, incomplete or mismatched work cannot contribute a fast result. Comparison JSON retains per-run distributions, coverage, deadline misses, thermal states and descriptive median run-mean deltas/ranges. Missing baseline resource/loss fields remain unavailable. Thermal changes, debug/sanitizer instrumentation, background work and short trials still limit attribution: this tool does not perform statistical equivalence testing or issue a no-regression verdict. Compilation and fixture encoding never run between variants.

Run portable tooling checks with `python3 -m unittest discover -s Tests/PyrowaveBenchmark -v`; they do not access Metal or establish decode performance.

To run these probes on another Mac without a source checkout or Xcode, package them with the [portable benchmark kit](benchmark-kit.md).

## Live baseline procedure

1. Pair through the app, using the same Sunshine/Apollo encoder, scene and display configuration as reference clients. Select HEVC SDR at 3840×2160 60 FPS and fixed bitrate; record host/encoder/client commits, macOS build, physical display mode, scale, refresh and network.
2. Warm up, then record at least three equal-duration trials using Instruments System Trace/Metal profiling. Include complete-frame assembly, admission, prepare, VT call, VT submit-to-callback, handoff, texture import, GPU execution, presentation wait, actual drawable timestamp and input/audio timing separately.
3. Compute p50/p95/p99, missing/presented/skipped counts, queue high-water, CPU/GPU use and memory. Calibrate all clocks with paired readings. Reject comparisons that call enqueue/command completion displayed or conflate predicted and actual presentation.
4. Repeat AV1 and supported10-bit/HDR paths. Validate HDR visually on the destination display with black/100–203-nit white/highlight ramps. Test same SDR content on HDR and SDR display.
5. Compare wired Ethernet and Wi-Fi, then controlled loss/reordering/path change/VPN/IPv6. Record actual socket route, not only global NWPath. Measure wired/Bluetooth audio separately.
6. Run 30 minutes at target workload, logging thermal/Low Power Mode, memory, queue bounds and frame delivery. Test display disconnect, sleep/wake, held-input disconnect, audio route change and repeated starts/stops.
7. Use native full screen and system overlay to verify Game Mode activation; compare matched enabled/disabled trials. Eligibility plist is not activation evidence.

Keep canonical output baseline. Native/lossless promotion requires an explicit reviewed decoder package API, direct Metal sampling/readback validation (including packed10-bit), and repeated measured benefit without worse tails/power. Prior decoder gains are context only and are not Swiftlight results.
