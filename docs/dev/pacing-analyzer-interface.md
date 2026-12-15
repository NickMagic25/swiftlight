# Portable pacing analyzer interface v1

Prepare once on a Mac with the repository and selected Xcode/Swift toolchain:

```sh
python3 scripts/prepare-pacing-analyzer.py --output /tmp/new-pacing-analyzer
```

The output is that directory itself, containing `pacing-analyzer` and `analyzer.json`.
Existing directories are rejected. Preparation compiles the actual production
`PacingCaptureSnapshot`, `PacingRunEvaluation.evaluate` and
`PacingExperimentEvaluation.compare` with the CLI; it adds no metric engine.
There are no fixture or app requirements for preparation. Failed preparation may
leave an incomplete new output; quarantine it and choose a new directory.
Tool failure details stay under ignored `.build/pacing-analyzer-preparation/`.

The optimized Mach-O targets macOS 14.0 for the preparation process's actual arm64
or x86_64 architecture. Preparation checks architecture, minimum-OS load command,
system-only dependencies and runtime search paths. Foundation, CommonCrypto in
libSystem and the system Swift runtime are used. Copy the whole directory to a
compatible Mac: execution needs no source checkout, Python, Swift compiler, Xcode
or OpenRig. A macOS 14 deployment target is not an executed macOS 14 runtime test;
the Swiftlight capture app has its own newer platform requirements.

For optimized opt-in app preparation and manual collection, see
[pacing capture app](pacing-capture-app.md). Real Mac displays, iPhone and iPad
remain manual collection/export adapters. This analyzer neither launches an app
nor changes a pacing mode, display, power setting, pairing or permission.

## Checked analyzer identity

```sh
/tmp/new-pacing-analyzer/pacing-analyzer --interface
```

The interface is `swiftlight.pacing-analyzer/1`. The typed checked sidecar contains:

- `executable` and actual `executable_sha256`;
- `source_revision`, plus a `source_sha256` map binding the CLI, production capture
  and evaluation sources and preparer, including uncommitted source bytes;
- `source_manifest_sha256`: SHA256 of the map's UTF-8 JSON with sorted keys and
  compact separators (Python `json.dumps(map, sort_keys=True, separators=(',', ':'))`);
- `compiler_version`, exact `flags`, `architectures`, `minimum_macos`,
  `build_configuration`, `max_input_bytes` and `capabilities`.

The additive `format-capture` capability is advertised as
`"capabilities": ["format-capture"]` in both the checked sidecar and `--interface`.
Consumers needing sharing derivatives must require that capability. Older v1
analyzers without it remain analysis tools; do not fall back to copying an envelope
into a share payload. The interface name remains `swiftlight.pacing-analyzer/1`.

`MacOSX.sdk` and `ModuleCache` in the flags are preparation-local relative names;
the SDK alias points to the selected `xcrun --sdk macosx` SDK. Neither is needed at
runtime. Build metadata is compiled into the executable and compared with the
typed sidecar; the executable-file hash is separately checked on every command.
This is provenance/accounting, not signed attestation of an executing image or
cryptographic proof of historical compiler reads. Keep raw source and build
identities when preparing a kit. Unknown arbitrary sidecar fields are not echoed.

## Analyze a capture

```sh
/tmp/new-pacing-analyzer/pacing-analyzer analyze --input capture.json --output new-analysis.json
```

Input may be raw pacing schema 1 or an existing Mac/mobile diagnostics envelope
with a schema-1 `pacingCapture`. Incoming schema values are explicitly probed before
typed decoding. The analyzer hashes the same bounded bytes it decodes. It does not
rewrite captures or echo their path, unrelated envelope fields or arbitrary errors.
Single-run analysis is descriptive and always returns top-level `defer` with
`campaignRequired`; the production evaluation retains its actual score, accounting,
coverage, latency populations, completeness and reasons.

Capture input is capped at **1 GiB (1,073,741,824 bytes)**, declared in the interface.
Stat and descriptor checks precede Data allocation; limited reads reject growth,
shrinkage, devices, directories and symlinks. Manifest input is capped at 64 KiB and
campaign JSON at 1 MiB. A file exceeding a cap fails explicitly; do not split or
concatenate independently warmed chunks or shorten the scoring denominator. The
finite byte cap does not promise every maximally filled profile fits, or a fixed
resident-memory footprint. Plan storage for the selected trial and available Mac.

## Format a typed sharing derivative

```sh
/tmp/new-pacing-analyzer/pacing-analyzer format-capture --input original-envelope.json --output new-sharing-capture.json
```

This command uses the same bounded read, explicit raw/inner schema-1 probe, typed
decode and production evaluation validation as `analyze`. Its output is **only**
the production `PacingCaptureSnapshot`, encoded with sorted object keys. It is
valid raw input for `analyze`; it adds no analysis/identity wrapper. Incomplete
valid captures remain incomplete; their scoring, terminal accounting, observations
and exclusions are preserved. Unsupported schemas, malformed fields/bounds,
overwrite and analyzer identity mismatch retain the existing nonzero safe errors.

Typed re-encoding drops unknown outer fields and unknown fields at every nested
Snapshot/plan/reference/budget/frame/attempt/runtime/display/exclusion/aggregate
level. It also removes the rest of a diagnostics envelope rather than classifying
arbitrary outer data as safe. In the current Snapshot schema, variable textual
values are closed enums. `sourceClock`, `localClock` and `presentationScope` are
compiled constant strings; incoming replacements are not copied. There is no
decoded free-form string payload in this projection. Any future schema adding
free-form strings needs an explicit sharing-field review before enabling them.

Keep byte-identical original local imports. Use this separate derivative only at
the sharing boundary and record SHA256 of both original and exported bytes with
the transformation scope. Formatting is not a byte-preserving export and does
not certify unrelated kit files, sidecars, local build provenance, or the truth
of caller-declared measurements. Sorted-key encoding is the versioned typed
projection, not a claim of cross-platform cryptographic JSON canonicalization.

Software controls compare every production evaluation value before and after
formatting. Only the unspecified ordering of enum-key dictionary serialization
is normalized for those comparisons; chronological arrays and values are not
sorted away. To include retained actual Mac/mobile serializer outputs in the
tests, set `PACING_ANALYZER_PRODUCER_INPUT_DIR` to a local directory containing
`mac.json` and `mobile.json`. The author check reuses hash-verified output of the
complete production serializers with documented CPU platform/clock/path facades;
it is not an app/device capture. Without supplied producer inputs that one test
is explicitly skipped, rather than relabelled as an executed producer check.

## Compare a campaign

```sh
/tmp/new-pacing-analyzer/pacing-analyzer compare --campaign campaign.json --output new-comparison.json
```

Campaign schema (all shown names are literal interface fields):

```json
{
  "interface": "swiftlight.pacing-campaign/1",
  "matched_conditions_verified": false,
  "trials": [{
    "mode": "immediate",
    "repetition": 1,
    "display_case": "externalAdaptiveSyncMac",
    "capture_path": "captures/trial-1.json",
    "capture_sha256": "unavailable",
    "machine_token": "unavailable",
    "display_token": "unavailable",
    "conditions_sha256": "unavailable",
    "app_executable_sha256": "unavailable",
    "app_source_sha256": "unavailable"
  }]
}
```

At most nine unique `(mode, repetition)` tuples are allowed: the production modes
`immediate`, `displayLink`, `experimentalSourcePaced`, repetitions 1–3. Labels must
equal each raw capture plan. The real app currently collects only its two existing
modes; the experimental logical mode is not activated by this interface.
Capture paths resolve relative to the campaign and are omitted from reports.

Use nonsecret user-assigned `machine_token`/`display_token` values, 1–64 ASCII
letters/digits/underscore/hyphen, rather than hardware UUIDs or network identities.
Known digests must be lowercase 64-character SHA256. Required identities may be
missing or explicitly `unavailable`, which yields a valid `Defer`. A known capture
hash mismatch is an input failure. Available machine/display/conditions/app hashes
must agree across **all** modes and repetitions; an unavailable middle observation
cannot hide known disagreement. Metadata mismatch yields `Defer` before production
comparison. Fixed-conditions canonical JSON stays in the enclosing kit's private
sidecar; pass its digest only. Exclude the intentionally varied mode/repetition
labels from that fixed-conditions digest. No arbitrary sidecar data is imported.

Operational comparison requires declared warmup of at least 120 seconds and a
required eligible window of at least 300 seconds for steady/variable runs or 120
per transition phase, with `liveAPIReported` evidence kind. Short declared protocol
is a valid `Defer` with `protocolMismatch`. Production scoring still decides actual
complete windows, repetitions, recovery, cohort compatibility and baseline-relative
latency. An attestation never overrides available recorded display contradictions.
Valid incomplete/truncated/missing-metadata experiments return exit 0 with explicit
`Defer` reasons. Reports include per-trial production evaluations, metadata status,
the actual production comparison when applicable, `analyzer_interface`,
`executable_sha256` and `physical_acceptance_established: false`.

## Failure and software controls

All output files must be new. Invalid arguments/schema/structure, capture hash
mismatch, duplicate trial or output overwrite returns nonzero and a stable safe
code such as `capture.schemaUnsupported`, `capture.hashMismatch`,
`campaign.modeMismatch`, `campaign.duplicateTrial`, `output.exists` or
`manifest.hashMismatch`, followed by a fixed explanation. No path, raw JSON or
declared input value is included. Preserve failed runs rather than treating them
as successful performance samples.

```sh
python3 Tests/PacingAnalyzer/test_analyzer.py
python3 Tests/PacingAnalyzer/prepare_fixtures.py --output .build/pacing-analyzer-synthetic/corpus-v1 --full-profile
```

These CPU controls generate state through the actual production reducer and call
the actual evaluator. The retained corpus includes complete 421-second positive
Drop/Build controls, metadata and hash negatives, short/truncated data, and a
separate 101,040-record 421-second 240 fps capacity control. Its positive campaigns
use small 2 fps timelines to test complete windows efficiently. Their
`liveAPIReported` labels and all app/machine/display identities are explicitly
injected. No app, real API, display or live streaming was used. The Build control
is a logical regression, not an implemented native presentation mode. Tool
correctness does not establish speedup, overhead, physical VRR/HDR, scanout,
input-to-photon, device streaming or distribution acceptance.
