# Portable benchmark kit

The benchmark kit packages Swiftlight's existing measurement tools into one directory. You prepare it once, in a source checkout, and then run it on any compatible Mac.
- **What it runs:** the frozen PyroWave offscreen decode probes from [Benchmarking](benchmarking.md), and a separately prepared pacing analyzer for captures recorded by the app (see [Pacing measurement](https://github.com/NickMagic25/swiftlight/blob/498f7c5d0fbfafff9ae54ae70927f9adc087cb46/docs/dev/pacing-measurement.md)).
- **What it needs at measurement time:** only the kit directory and Python. It does not need the source checkout, Xcode, a Swift toolchain or OpenRig.
- **What it adds:** no decoder, renderer or scoring logic. It packages, verifies, runs and archives the existing tools.

Use it for three experiments, and keep them separate:

| Experiment | What it measures | How the data is collected |
| --- | --- | --- |
| Offscreen PyroWave decode | Production decoder admission-to-callback timing on fixed compressed fixtures | The kit runs the frozen probe itself |
| Physical-display pacing | Frame pacing on a real Mac, iPad or iPhone display | You run the app manually, then import its capture file |
| Live streaming | End-to-end behavior with a real host | Manual; see the live baseline procedure in [Benchmarking](benchmarking.md) |

Correct tools and a passing smoke run say nothing about speed, live loss, physical VRR, scanout, HDR or input-to-photon latency.

## Prerequisites

**To prepare a kit** (source checkout):
- Xcode with the macOS SDK.
- `scripts/bootstrap-dependencies.sh --platform macos`.
- An optimized native SwiftPM build of each variant you want to compare:

  ```sh
  swift build -c release --build-system native --product swiftlight-replay
  ```

  For a baseline/candidate comparison, keep each variant's build directory and its source and pins as you built them.

**To run a kit** (measurement Mac):
- An Apple silicon Mac running macOS 14 or later. The prepared probe targets `arm64-apple-macosx14.0`, and `swiftlight-kit info` shows each variant's target.
- `python3` version 3.9 or newer on `PATH`, from python.org, Homebrew or the Command Line Tools. Nothing else.
- The fixtures packaged in the kit. Named reference fixtures are not published with the source. If you don't have them, prepare the kit with your own fixture and run without `--profile`.

## Prepare a kit

From the repository root, after the release build above:

```sh
python3 scripts/prepare-benchmark-kit.py --output ../kits/swiftlight-kit-2026-12 --lane optimized \
  --variant baseline=/path/to/baseline/.build/release \
  --variant candidate=.build/release \
  --fixture t3=/path/to/fhd420-415k.bin \
  --fixture-provenance t3=/path/to/fhd420-415k.provenance.json \
  --fixture-notice t3=Dependencies/pyrowave/LICENSE \
  --pacing-analyzer /path/to/pacing-analyzer
```

**Lanes:**
- `--lane optimized` accepts only Release (`-O`) production modules without sanitizers, with the probe harness compiled with `-O`. Every variant must use the same compiler, harness source and harness flags. Only this lane can produce runs eligible for a descriptive performance comparison.
- `--lane correctness` accepts Debug or sanitized builds. Every report from such a kit says its timings are not performance evidence.

**Fixtures:**
- Each `--fixture NAME=FILE` needs a `--fixture-provenance NAME=FILE` record describing how the bytes were produced: encoder, source revision, content. Add `--fixture-notice` for any license that applies.
- The kit decides which named profiles a fixture can serve from its exact SHA-256 and size. The file name doesn't count. A generated smoke fixture, such as one from `prepare-pyrowave-fixtures.py --benchmark`, never qualifies a named profile.

**Pacing analyzer (optional):** `--pacing-analyzer` takes a directory prepared by the pacing analyzer's own preparation command, `python3 scripts/prepare-pacing-analyzer.py --output <dir>`. That script lives in the **pacing capture checkout**, a different source checkout from the one that holds this kit's scripts; point `--pacing-analyzer` at the directory it wrote.
- The analyzer implements interface `swiftlight.pacing-analyzer/1`. Preparation checks its `analyzer.json` and the executable hash, and runs `--interface`.
- It records the analyzer's optional capabilities. With `format-capture`, the kit can share a typed copy of each capture (see [Export](#report-and-export)).
- Without an analyzer, the kit's pacing commands report that the analyzer is unavailable.

**What preparation does:**
1. Compiles every probe and copies everything into `<output>.partial`.
2. Writes `kit.json` and `SHA256SUMS`.
3. Renames the directory to `<output>` only when everything succeeded.

It never overwrites an existing kit. It refuses a probe that links any non-system library, because such a probe would not relocate. A kit with one 1080p fixture is about 4 MB.

### Kit layout

```text
swiftlight-kit-2026-12/
  swiftlight-kit                 entry point (shell, runs tools/swiftlight_kit.py)
  kit.json                       lane, variants, fixtures, analyzer, prerequisites, tool hashes
  SHA256SUMS                     every other file
  bin/pyrowave/<variant>-build/  pyrowave-benchmark, its .build.json manifest, compile logs
  fixtures/<name>.bin            plus <name>.provenance.* and <name>.notice.txt
  pacing-analyzer/               pacing-analyzer and analyzer.json (when supplied)
  tools/                         swiftlight_kit.py, pyrowave_benchmark.py, compare-pyrowave.py, profiles
  licenses/                      Swiftlight, PyroWave and decoder licenses
```

Copy or move the whole directory to the measurement Mac, for example with `ditto` or a ZIP.

A kit is for your own machines. Its compile records in `bin/pyrowave/*/` contain the preparing Mac's absolute source paths, including your home folder. To share results, share the ZIP from [`export`](#report-and-export), not the kit.

## Run

Always check the kit first:

```sh
./swiftlight-kit verify      # every file against SHA256SUMS; any change or extra file fails
./swiftlight-kit info        # lane, variants, fixtures, qualified profiles, analyzer
./swiftlight-kit environment # what will be recorded about this Mac
```

Every measurement creates a new **campaign** directory:
- Put it outside the kit. A campaign is never reused or overwritten.
- Each campaign records the kit identity and your declared conditions.
- **PyroWave campaigns** measure the Mac they run on, so they also record its environment before (`environment-before.json`) and after (`environment-after.json`). The observation covers macOS version and build, hardware model, CPU, memory, load, power source, Low Power Mode, thermal limits and displays (name, resolution, refresh). It records no host name, user name, serial number or path.
- **Pacing campaigns** import captures recorded on another device, so they record nothing about the Mac that imports them. The collection device is identified only by each trial's machine and display tokens.
- When a campaign closes, the kit writes `inventory.json` with the SHA-256 of every campaign file. Reports and exports check it. It is a local consistency record: it is not signed and does not prove anything to someone who can edit the folder.

**Declared conditions** go in a JSON file passed with `--conditions`:
- Save it outside the kit, next to your campaigns, for example `~/bench/conditions.json`, and pass that path. A file inside the kit makes `verify` fail, and a relative path is read from your current directory, not from the kit.
- Allowed keys: `power_source`, `low_power_mode`, `scene`, `host_encoder`, `client_settings`, `display_mode`, `network`, `quiet_window`, `notes`.
- Values are short labels. Values that look like an IP address, URL or account are rejected.
- Use the same file for every trial you intend to compare.

```json
{"power_source": "AC", "quiet_window": "yes", "scene": "offscreen fixture", "notes": "no other apps open"}
```

### Offscreen PyroWave decode

```sh
# Repeated runs of one variant on your own fixture (descriptive, no named target)
./swiftlight-kit pyrowave run --campaign ~/bench/t3-run --variant candidate --fixture t3 \
  --fps 60 --depth 8 --frames 2400 --warmup 120 --repetitions 3 --conditions ~/bench/conditions.json

# Matched A-B-B-A comparison of two variants, against a named profile.
# --profile needs the profile's reference fixture in the kit; `info` lists what each fixture qualifies.
./swiftlight-kit pyrowave compare --campaign ~/bench/t3-abba --baseline baseline --candidate candidate \
  --fixture t3 --profile t3-fhd4208-60 --repetitions 3 --conditions ~/bench/conditions.json
```

- **What runs:** the existing `run_probe` and `compare-pyrowave.py`, with all their checks. A profile sets FPS, depth, 120 warmup frames and 2400 measured frames.
  - Without `--profile`, pass `--fps`, `--depth`, `--frames` and `--warmup` yourself. The result is descriptive and is not checked against any target.
- **Run times:** each run takes about warmup plus measured frames divided by FPS, plus process start. With the profile defaults:
  - `t1-uw44410-165`: about 16 s per run;
  - `t2-uhd44410-120`: about 21 s per run;
  - `t3-fhd4208-60`: about 42 s per run.

  Three A-B-B-A cycles are 12 runs, so plan about 4 minutes for T1 and about 9 minutes for T3, plus quiet time between experiments.
- **Expected runs:** the campaign records every run it will attempt (`expected_runs`), so a report can tell a run that never happened from one whose files went missing.
- **Failures:** a failed or invalid run stops the campaign. The campaign is marked `failed` in `status.json`, the runs it didn't reach are reported as not attempted, and every attempt's argv, exit code, logs and raw report bytes are kept.

### Physical-display pacing (imported app captures)

Collect captures by hand on each display, with the capture-enabled build, following the per-trial launch and import steps in [Pacing capture app](https://github.com/NickMagic25/swiftlight/blob/498f7c5d0fbfafff9ae54ae70927f9adc087cb46/docs/dev/pacing-capture-app.md#enable-and-collect-one-whole-run). [Pacing measurement](https://github.com/NickMagic25/swiftlight/blob/498f7c5d0fbfafff9ae54ae70927f9adc087cb46/docs/dev/pacing-measurement.md) explains how a reference is justified, what Defer, Drop and Build mean, and why each campaign is one device, one display and one source rate. Both guides are in the pacing capture checkout. The labels you give the kit must equal the values the capture was recorded with. Then import, analyze and compare:

```sh
./swiftlight-kit pacing import --campaign ~/bench/mbp-pacing --capture ~/Downloads/capture.json \
  --mode displayLink --repetition 1 --display-case macBookProMotion \
  --machine-token my_mbp --display-token builtin \
  --app-executable-sha256 <sha256 of the app binary> --conditions ~/bench/pacing-conditions.json
./swiftlight-kit pacing analyze --campaign ~/bench/mbp-pacing
./swiftlight-kit pacing compare --campaign ~/bench/mbp-pacing --attest-matched-conditions
```

- **Import:** checks every argument and the conditions file first; a rejected import writes nothing, so you can correct it and run the same command again. A failed or cancelled import removes what it wrote. Only if the process is killed mid-copy or the Mac loses power can a hidden `captures/.<trial>.partial` file remain; the kit then refuses to import that trial again, and export stops on the file. Start a new campaign for the trial set, and keep the old one unmodified as evidence. A valid import copies the capture byte for byte, makes it read-only and records its SHA-256 and the trial metadata. A trial (mode, display case and repetition) is never replaced.
- **Mode and display case:** `--mode` is the pacing mode recorded in the capture: `immediate` (On decoded frame), `displayLink` (Display paced) or `experimentalSourcePaced`. `--display-case` is `externalAdaptiveSyncMac`, `macBookProMotion`, `iPadPro`, `iPhoneProMotion` or `unclassified`. Both must match what the capture recorded, or the analyzer rejects the campaign.
- **Tokens:** machine and display tokens are labels you choose, 1–64 letters, digits, `_` or `-`. Don't use hardware IDs.
- **App identity:** the analyzer compares the app identities across trials, never against its own.
  - **`--app-executable-sha256`** is the SHA-256 of the app executable you actually ran. If you signed or re-signed the app after preparing it, use the signed executable's hash, not the unsigned build's.
  - **`--app-source-sha256`** is the `source_manifest_sha256` from the app's own capture preparation record, which identifies the full app source snapshot.
  - An identity left as `unavailable` makes the analyzer Defer.
- **Analyze:** runs the packaged analyzer once per capture and keeps each attempt. If the analyzer has the `format-capture` capability, it also writes a typed sharing copy of each capture to `captures-shared/`.
- **Compare:** writes `pacing-campaign.json` (`swiftlight.pacing-campaign/1`) and asks the analyzer for its Defer, Drop or Build result.
  - Use `--attest-matched-conditions` only if you actually kept host, scene, network and power matched. Recorded contradictions still force Defer.
  - With no justified reference, as for most real recordings, expect Defer. The campaign-level reason then reads `incompatibleRuns`, and each trial lists its own reasons, such as `unavailableReference`, with zero eligible seconds. The kit reports both levels as the analyzer gives them.
  - A campaign gets one comparison attempt. That attempt **closes** the campaign, whether the analyzer accepted or rejected it: the kit writes `status.json` (`compared` or `comparison-rejected`) and `inventory.json`, and refuses any further import or analyze. For a different trial set, start a new campaign.

## Report and export

```sh
./swiftlight-kit report --campaign ~/bench/t3-abba
./swiftlight-kit export --campaign ~/bench/t3-abba --output ~/bench/t3-abba-results.zip
```

**`report`** writes `reports/report-<time>.json` and `.md` from the campaign's current evidence. Saved reports are a local history; the kit never reads them back. For PyroWave campaigns a report includes:
- every expected run, marked valid, failed, not attempted or unavailable;
- per-run admission-to-callback count, missing samples, mean, p95, p99, maximum, deadline misses and the profile target status;
- run-to-run ranges;
- the A-B-B-A median run means and their difference.

The report says whether the campaign is **eligible for a descriptive performance comparison**. That requires all of the following:
- an optimized kit;
- an unchanged kit;
- a complete campaign in which every expected run is valid;
- evidence that reconciles (below);
- at least the profile's minimum measured frames (2400 by default) in every run;
- at least three valid runs per variant;
- a declared quiet window;
- no change in power source, Low Power Mode or thermal limits between the before and after observations.

Eligible means the data is complete enough to compare. It is never a speedup, equivalence or no-regression verdict.

**Evidence checks.** Reports never trust derived files. For PyroWave, every value is recomputed from each run's retained raw report, after checking that report against the hash recorded when it ran. For pacing, the imported captures, trial records, analyses and comparison must be exactly the set that was compared. Any of these makes the campaign ineligible, with an `evidence integrity:` reason that names the file:
- a raw report or capture whose bytes changed;
- a missing run or trial, or one added after the campaign closed;
- a saved analysis or `comparison.json` that doesn't match what the raw data gives;
- any file that differs from `inventory.json`.

The reported numbers always come from the recomputation.

Pacing reports list each imported trial and whether its analysis succeeded. They then show the analyzer's comparison:
- its disposition (`defer`, `drop` or `build`), reasons and metadata status;
- for each trial, completeness, cadence score and eligible seconds, exactly as the analyzer reported them.

The kit adds no score of its own. A pacing campaign is eligible only when every capture analyzed and the analyzer returned `drop` or `build`. A `defer` is reported with the analyzer's reasons and is never upgraded. A Build result still does not establish physical VRR, scanout or HDR, and it is not a reason to change app defaults.

**`export`** writes a ZIP of an explicit list of files the kit itself wrote, plus a report it builds at that moment:
- `REPORT.json` and `REPORT.md`: the one current report, built by export from the campaign's evidence with the same checks as `report`. Saved reports in `reports/` are **not** exported, because a saved report can be out of date or edited. The manifest lists them by name and SHA-256 under `local_reports_not_exported`, and they stay in your campaign folder.
- campaign, status, environment and inventory files;
- PyroWave: per-run invocation, stdout/stderr, raw and analyzed reports, and the A-B-B-A comparison;
- pacing: trial records, analyses, `pacing-campaign.json`, the comparison, and analyzer logs;
- the kit's `kit.json`;
- an `EXPORT-MANIFEST.json` with the local and exported SHA-256 of every file (content made at export has no local hash), and the evidence-check result, which is the same list as in `REPORT.json`.

**Imported captures are never exported as imported.** A capture file can carry fields the analyzer doesn't use, from the app or from anything else that wrote it, so the original stays in your campaign folder. Instead:
- if the kit's analyzer has `format-capture`, export checks each imported capture against the SHA-256 recorded at import, then has the analyzer make a fresh typed copy: its re-encoding of the production capture snapshot. The ZIP contains that copy as `captures-shared/<trial>.json`. The envelope and any field the production type doesn't define are left out.
- the copies `analyze` saved in `captures-shared/` are for local use and are never exported, even if they match; a changed one can't reach the ZIP.
- if the capture changed after import, the analyzer can't format it, or the analyzer has no `format-capture`, that trial's capture is omitted and the manifest says why.

The manifest's `captures` list gives, for each trial, the imported capture's SHA-256 (`original_sha256`), the SHA-256 of the copy in the ZIP (`shared_sha256`, or none), the saved local copy's SHA-256 and whether it matches the exported copy, and how the copy was made.

Other rules:
- Local paths in kit-written records are replaced with `<CAMPAIGN>`, `<KIT>`, `<HOME>` and `<USER>`. This includes where the campaign and kit were when they ran, which `campaign.json` records, so a campaign you moved or copied still exports cleanly. Export stops if any other absolute path under `/Users`, `/home`, `/private`, `/var`, `/tmp` or `/Volumes` remains.
- Export stops if the campaign folder holds a file the kit didn't write.
- If the evidence checks fail, export still writes the ZIP. `REPORT.json` then says not eligible with the `evidence integrity:` reasons, the manifest lists the same problems, and export prints a warning.
- Fixtures and binaries are never included, and an existing ZIP is never overwritten. The campaign directory itself is left unchanged.

These rules cover what the kit controls. They are not a general privacy review of everything you type into labels and notes.

## Troubleshooting

| Message | Meaning |
| --- | --- |
| `kit verification failed` | A kit file changed, is missing, or was added. Re-copy the kit. Don't edit it. |
| `campaign directory already exists` | Choose a new campaign directory. Earlier results stay as they are. |
| `fixture does not qualify named profile` | The fixture's bytes are not the reference bytes for that profile. Run without `--profile` for a descriptive measurement. |
| `Python 3.9 or newer is required` | Install Python 3 and make it available as `python3`. |
| `prepared without a pacing analyzer` | Prepare a kit with `--pacing-analyzer`. |
| `imports and analyses are closed` | The campaign's comparison was already attempted. Start a new campaign for a different trial set. |
| `an earlier import was interrupted` | A copy stopped midway and left `captures/.<trial>.partial`. Start a new campaign for this trial set and keep this one unmodified as evidence. |
| `No such file or directory: 'conditions.json'` | The conditions path is read from your current directory. Pass the full path, for example `~/bench/conditions.json`. |
| `already imported; trials are never replaced` | That mode, display case and repetition already has a capture. Check the labels, or start a new campaign. |
| `evidence integrity: ...` (in a report) | A campaign file changed, went missing or was added after it was written. The campaign can't be used for comparison; keep it as evidence and measure again. |
| `export stopped: files the kit did not write` | Move the named files out of the campaign folder, then export again. For a `.partial` file, see "an earlier import was interrupted" instead. |
| `not an optimized measurement build` (prepare) | Build with `swift build -c release --build-system native`. Or use `--lane correctness` and accept that its timings are not performance evidence. |
| `links non-system libraries and would not relocate` (prepare) | The probe picked up a library from a build directory. Rebuild from a clean native release build. |

Run the kit's own tests with `python3 -m unittest discover -s Tests/BenchmarkKit -v`. They use a fake probe and a stub analyzer, so they exercise only the kit's plumbing.
