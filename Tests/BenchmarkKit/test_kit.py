"""Portable benchmark kit behavior with a fake probe and a stub pacing analyzer.

No Metal, decoder or app is used: the fake probe writes schema-2 reports and the
stub analyzer implements the agreed swiftlight.pacing-analyzer/1 CLI. These tests
prove kit plumbing (verification, immutability, failure records, gating, export),
not decode or pacing behavior.
"""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import stat
import sys
import tempfile
import unittest
import zipfile

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
RUNTIME_TOOLS = ["swiftlight_kit.py", "pyrowave_benchmark.py", "compare-pyrowave.py", "pyrowave-benchmark-profiles.json"]

FAKE_PROBE = r'''#!/usr/bin/env python3
import hashlib, json, os, sys
fixture, fps, frames, warmup, depth, output, cadence = sys.argv[1:8]
fps, frames, warmup, depth = float(fps), int(frames), int(warmup), int(depth)
if os.environ.get("FAKE_PROBE_FAIL"):
    sys.stderr.write("simulated decoder failure\n"); sys.exit(17)
data = open(fixture, "rb").read()
first, second = int.from_bytes(data[:4], "little"), int.from_bytes(data[4:8], "little")
rows, submissions = [], []
for identifier in range(warmup + 1, warmup + frames + 1):
    scheduled = 1_000_000_000 + identifier * int(1e9 / fps)
    rows.append({"frame_id": identifier, "generation": 1, "admission_ns": scheduled + 500_000,
                 "callback_ns": scheduled + 2_000_000 + (identifier % 7) * 10_000})
    submissions.append({"frame_id": identifier, "scheduled_ns": scheduled, "first_attempt_ns": scheduled + 100_000,
                        "accepted_return_ns": scheduled + 600_000, "capacity_wait_ns": 0})
total = frames + warmup
report = {"benchmark_schema_version": 2, "decoder_generation": 1, "observed_outputs_including_warmup": total,
          "measured_frames": frames, "warmup_frames": warmup, "requested_fps": fps, "schedule_mode": cadence,
          "capacity": 2, "samples": rows, "submissions": submissions, "checksum_scope": "last_output_frame_only",
          "checksum_frame_id": total, "rendered_rgba32float_sha256": "b" * 64,
          "width": (first & 0x3fff) + 1, "height": ((first >> 14) & 0x3fff) + 1,
          "chroma": "444" if second & (1 << 26) else "420", "bit_depth": depth,
          "fixture_sha256": hashlib.sha256(data).hexdigest(), "compressed_bytes": len(data),
          "executable_sha256": hashlib.sha256(open(sys.argv[0], "rb").read()).hexdigest(),
          "gpu_device": "Fake GPU", "os": "Fake OS", "low_power_mode": False,
          "thermal_state_before": 0, "thermal_state_after": 0,
          "frame_ownership": {"before": {"live": 0}, "after_close": {"live": 0}},
          "decoder_statistics": {"accepted": total, "completed": total, "output": total, "outstanding": 0, "failed": 0,
                                 "cancelled": 0, "dropped": 0, "rejected": 0, "noDisplay": 0,
                                 "skippedForPresentation": 0, "outstandingHighWater": 2}}
open(output, "w").write(json.dumps(report))
'''

STUB_ANALYZER = r'''#!/usr/bin/env python3
"""Stub of the agreed v1 CLI for kit plumbing tests only; it scores nothing."""
import hashlib, json, sys
from pathlib import Path
me = hashlib.sha256(open(sys.argv[0], "rb").read()).hexdigest()
args = sys.argv[1:]
CAPABILITIES = []  # replaced per kit
if args == ["--interface"]:
    print(json.dumps({"interface": "swiftlight.pacing-analyzer/1", "executable": "pacing-analyzer", "executable_sha256": me,
                      "capabilities": CAPABILITIES}))
    sys.exit(0)
def option(name):
    return args[args.index(name) + 1]
output = Path(option("--output"))
if output.exists():
    sys.stderr.write("refusing to overwrite\n"); sys.exit(3)
if args[0] == "analyze":
    data = json.loads(Path(option("--input")).read_text())
    if "pacingCapture" not in data:
        sys.stderr.write("unsupported capture\n"); sys.exit(2)
    output.write_text(json.dumps({"analyzer_interface": "swiftlight.pacing-analyzer/1", "executable_sha256": me, "stub": True,
                                  "capture_sha256": hashlib.sha256(Path(option("--input")).read_bytes()).hexdigest()}))
elif args[0] == "format-capture" and "format-capture" in CAPABILITIES:
    data = json.loads(Path(option("--input")).read_text())
    if "pacingCapture" not in data:
        sys.stderr.write("unsupported capture\n"); sys.exit(2)
    # A real analyzer re-encodes the decoded production snapshot; the stub keeps only one known key.
    output.write_text(json.dumps({"schemaVersion": data["pacingCapture"].get("schemaVersion"), "typed": True}, sort_keys=True))
elif args[0] == "compare":
    campaign_path = Path(option("--campaign"))
    campaign = json.loads(campaign_path.read_text())
    for trial in campaign["trials"]:
        capture = campaign_path.parent / trial["capture_path"]
        if hashlib.sha256(capture.read_bytes()).hexdigest() != trial["capture_sha256"]:
            sys.stderr.write("capture hash mismatch\n"); sys.exit(2)
    disposition = "drop" if campaign["matched_conditions_verified"] else "defer"
    output.write_text(json.dumps({"analyzer_interface": "swiftlight.pacing-analyzer/1", "executable_sha256": me,
                                  "disposition": disposition, "reasons": [] if disposition == "drop" else ["stub"],
                                  "physical_acceptance_established": False,
                                  "matched_conditions_verified": campaign["matched_conditions_verified"],
                                  "trials": [{key: trial[key] for key in ("mode", "repetition", "display_case", "capture_sha256")}
                                             for trial in campaign["trials"]]}))
else:
    sys.stderr.write("unknown command\n"); sys.exit(2)
'''


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def header_fixture(path, width=1920, height=1080):
    path.write_bytes(((width - 1) | ((height - 1) << 14)).to_bytes(4, "little") + (0).to_bytes(4, "little"))


def executable(path, text):
    path.write_text(text)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def build_kit(root, lane="optimized", analyzer=False, capabilities=()):
    """A structurally real kit whose probe and analyzer are fakes."""
    kit = root / "kit"
    (kit / "tools").mkdir(parents=True)
    for name in RUNTIME_TOOLS:
        shutil.copyfile(SCRIPTS / name, kit / "tools" / name)
    variants = {}
    for name in ("baseline", "candidate"):
        directory = kit / "bin" / "pyrowave" / f"{name}-build"
        directory.mkdir(parents=True)
        probe = directory / "pyrowave-benchmark"
        executable(probe, FAKE_PROBE + f"# variant {name}\n")
        manifest = {"executable_sha256": sha(probe), "harness_sha256": "h" * 64, "compiler_version": "fake swiftc",
                    "harness_flags": ["-O"]}
        probe.with_suffix(".build.json").write_text(json.dumps(manifest))
        variants[name] = {"executable": str(probe.relative_to(kit)), "executable_sha256": sha(probe)}
    (kit / "fixtures").mkdir()
    header_fixture(kit / "fixtures" / "small.bin")
    fixtures = {"small": {"file": "fixtures/small.bin", "sha256": sha(kit / "fixtures" / "small.bin"), "bytes": 8,
                          "width": 1920, "height": 1080, "chroma": "420", "qualifies_profiles": []}}
    pacing = None
    if analyzer:
        (kit / "pacing-analyzer").mkdir()
        tool = kit / "pacing-analyzer" / "pacing-analyzer"
        executable(tool, STUB_ANALYZER.replace("CAPABILITIES = []", f"CAPABILITIES = {list(capabilities)!r}"))
        pacing = {"directory": "pacing-analyzer", "executable": "pacing-analyzer",
                  "interface": "swiftlight.pacing-analyzer/1", "executable_sha256": sha(tool),
                  "capabilities": list(capabilities)}
    (kit / "kit.json").write_text(json.dumps({"kit_format": 1, "label": "test", "lane": lane, "variants": variants,
                                              "fixtures": fixtures, "pacing_analyzer": pacing}))
    lines = [f"{sha(p)}  {p.relative_to(kit)}" for p in sorted(kit.rglob("*")) if p.is_file()]
    (kit / "SHA256SUMS").write_text("\n".join(lines) + "\n")
    return kit


def load_runtime(kit):
    spec = importlib.util.spec_from_file_location(f"kit_runtime_{abs(hash(str(kit)))}", kit / "tools" / "swiftlight_kit.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.environment = lambda: {"observed_utc": "fixed", "power_source": "AC Power", "low_power_mode": False, "thermal": {}}
    return module


def call(module, *argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = module.main(list(argv))
    return code, out.getvalue(), err.getvalue()


def latest_report(campaign):
    return json.loads(sorted((campaign / "reports").glob("*.json"))[-1].read_text())


class KitTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)

    def tearDown(self):
        self.temporary.cleanup()

    def test_verify_detects_changed_missing_and_unlisted_files(self):
        kit = build_kit(self.root)
        runtime = load_runtime(kit)
        self.assertEqual(call(runtime, "verify")[0], 0)
        (kit / "tools" / "extra.py").write_text("")
        (kit / "fixtures" / "small.bin").write_bytes(b"changed!")
        (kit / "licenses").mkdir()
        code, _, error = call(runtime, "verify")
        self.assertEqual(code, 1)
        self.assertIn("unlisted file: tools/extra.py", error)
        self.assertIn("checksum mismatch: fixtures/small.bin", error)

    def test_tampered_kit_refuses_to_start_a_campaign(self):
        kit = build_kit(self.root)
        runtime = load_runtime(kit)
        (kit / "bin/pyrowave/baseline-build/pyrowave-benchmark.build.json").write_text("{}")
        code, _, error = call(runtime, "pyrowave", "run", "--campaign", str(self.root / "c"), "--variant", "baseline",
                              "--fixture", "small", "--frames", "4", "--warmup", "1")
        self.assertEqual(code, 1)
        self.assertIn("checksum mismatch", error)
        self.assertFalse((self.root / "c").exists())

    def test_short_smoke_run_is_valid_but_not_comparison_evidence(self):
        kit = build_kit(self.root)
        runtime = load_runtime(kit)
        campaign = self.root / "smoke"
        code, _, error = call(runtime, "pyrowave", "run", "--campaign", str(campaign), "--variant", "baseline",
                              "--fixture", "small", "--fps", "60", "--depth", "8", "--frames", "10", "--warmup", "2",
                              "--repetitions", "2")
        self.assertEqual(code, 0, error)
        self.assertEqual(json.loads((campaign / "status.json").read_text())["status"], "complete")
        self.assertEqual(len(list((campaign / "runs").glob("*.raw.json"))), 2)
        self.assertEqual(call(runtime, "report", "--campaign", str(campaign))[0], 0)
        body = latest_report(campaign)
        self.assertFalse(body["performance_comparison_eligible"])
        reasons = " ".join(body["ineligibility_reasons"])
        self.assertIn("at least 2400 per run", reasons)
        self.assertIn("at least 3 each", reasons)
        self.assertIn("no quiet measurement window: conditions declared quiet_window nothing", reasons)
        self.assertEqual(body["pyrowave"]["valid_runs"], 2)

    def test_complete_quiet_optimized_runs_are_eligible_for_descriptive_comparison(self):
        kit = build_kit(self.root)
        runtime = load_runtime(kit)
        conditions = self.root / "conditions.json"
        conditions.write_text(json.dumps({"quiet_window": "yes", "power_source": "AC"}))
        campaign = self.root / "abba"
        code, _, error = call(runtime, "pyrowave", "compare", "--campaign", str(campaign), "--baseline", "baseline",
                              "--candidate", "candidate", "--fixture", "small", "--fps", "60", "--depth", "8",
                              "--frames", "2400", "--warmup", "10", "--repetitions", "2", "--conditions", str(conditions))
        self.assertEqual(code, 0, error)
        call(runtime, "report", "--campaign", str(campaign))
        body = latest_report(campaign)
        self.assertTrue(body["performance_comparison_eligible"], body["ineligibility_reasons"])
        self.assertEqual(body["pyrowave"]["abba"]["order"], ["baseline", "candidate", "candidate", "baseline"] * 2)
        self.assertIn("never a speedup", body["eligibility_meaning"])

    def test_compare_refuses_probes_with_different_harness_optimization(self):
        kit = build_kit(self.root)
        manifest_path = kit / "bin/pyrowave/candidate-build/pyrowave-benchmark.build.json"
        manifest = json.loads(manifest_path.read_text())
        manifest_path.write_text(json.dumps(dict(manifest, harness_flags=[])))
        lines = [f"{sha(p)}  {p.relative_to(kit)}" for p in sorted(kit.rglob("*")) if p.is_file() and p.name != "SHA256SUMS"]
        (kit / "SHA256SUMS").write_text("\n".join(lines) + "\n")
        runtime = load_runtime(kit)
        campaign = self.root / "mismatch"
        code, _, error = call(runtime, "pyrowave", "compare", "--campaign", str(campaign), "--baseline", "baseline",
                              "--candidate", "candidate", "--fixture", "small", "--fps", "60", "--depth", "8",
                              "--frames", "4", "--warmup", "1")
        self.assertEqual(code, 1)
        self.assertIn("same harness optimization flags", error)
        self.assertEqual(json.loads((campaign / "status.json").read_text())["status"], "failed")
        self.assertEqual(list((campaign / "runs").glob("*.json")) if (campaign / "runs").exists() else [], [])

    def test_correctness_lane_is_never_eligible(self):
        kit = build_kit(self.root, lane="correctness")
        runtime = load_runtime(kit)
        conditions = self.root / "conditions.json"
        conditions.write_text(json.dumps({"quiet_window": True}))
        campaign = self.root / "debug"
        call(runtime, "pyrowave", "run", "--campaign", str(campaign), "--variant", "baseline", "--fixture", "small",
             "--fps", "60", "--depth", "8", "--frames", "2400", "--warmup", "2", "--repetitions", "3",
             "--conditions", str(conditions))
        call(runtime, "report", "--campaign", str(campaign))
        body = latest_report(campaign)
        self.assertFalse(body["performance_comparison_eligible"])
        self.assertEqual(body["ineligibility_reasons"], [
            "kit lane is correctness-only (Debug/sanitized or unmatched); timings are not performance evidence"])

    def test_failed_probe_is_kept_as_failed_evidence_and_blocks_eligibility(self):
        kit = build_kit(self.root)
        runtime = load_runtime(kit)
        campaign = self.root / "failed"
        os.environ["FAKE_PROBE_FAIL"] = "1"
        try:
            code, _, error = call(runtime, "pyrowave", "run", "--campaign", str(campaign), "--variant", "baseline",
                                  "--fixture", "small", "--fps", "60", "--depth", "8", "--frames", "4", "--warmup", "1")
        finally:
            del os.environ["FAKE_PROBE_FAIL"]
        self.assertEqual(code, 1)
        self.assertIn("kept as failed evidence", error)
        self.assertEqual(json.loads((campaign / "status.json").read_text())["status"], "failed")
        invocation = json.loads(next((campaign / "runs").glob("*.invocation.json")).read_text())
        self.assertEqual(invocation["exit_code"], 17)
        self.assertEqual(next((campaign / "runs").glob("*.stderr.log")).read_text(), "simulated decoder failure\n")
        call(runtime, "report", "--campaign", str(campaign))
        body = latest_report(campaign)
        self.assertFalse(body["performance_comparison_eligible"])
        self.assertIn("campaign status is failed", body["ineligibility_reasons"])

    def test_campaigns_are_never_reused_or_placed_inside_the_kit(self):
        kit = build_kit(self.root)
        runtime = load_runtime(kit)
        (self.root / "existing").mkdir()
        for target in (self.root / "existing", kit / "inside"):
            code, _, error = call(runtime, "pyrowave", "run", "--campaign", str(target), "--variant", "baseline",
                                  "--fixture", "small", "--frames", "4", "--warmup", "1")
            self.assertEqual(code, 1, target)
        self.assertEqual(list((self.root / "existing").iterdir()), [])
        self.assertEqual(call(runtime, "verify")[0], 0)

    def test_named_profile_requires_qualifying_fixture_bytes(self):
        kit = build_kit(self.root)
        runtime = load_runtime(kit)
        code, _, error = call(runtime, "pyrowave", "run", "--campaign", str(self.root / "c"), "--variant", "baseline",
                              "--fixture", "small", "--profile", "t3-fhd4208-60")
        self.assertEqual(code, 1)
        self.assertIn("does not qualify named profile t3-fhd4208-60", error)

    def test_declared_conditions_reject_addresses_unknown_keys_and_long_values(self):
        kit = build_kit(self.root)
        runtime = load_runtime(kit)
        for value in ({"host_encoder": "box at 10.0.0.4"}, {"network": "fe80::1"}, {"notes": "see https://example"},
                      {"notes": "me@example"}, {"colour": "blue"}, {"notes": "x" * 201}, {"scene": ["list"]}):
            path = self.root / "conditions.json"
            path.write_text(json.dumps(value))
            with self.assertRaises(runtime.KitError, msg=value):
                runtime.declared_conditions(path)
        path.write_text(json.dumps({"scene": "desk", "network": "wired", "quiet_window": "yes"}))
        self.assertEqual(runtime.declared_conditions(path)["network"], "wired")

    def test_export_replaces_local_paths_excludes_binaries_and_refuses_overwrite(self):
        kit = build_kit(self.root)
        runtime = load_runtime(kit)
        campaign = self.root / "smoke"
        call(runtime, "pyrowave", "run", "--campaign", str(campaign), "--variant", "baseline", "--fixture", "small",
             "--fps", "60", "--depth", "8", "--frames", "4", "--warmup", "1", "--repetitions", "1")
        output = self.root / "results.zip"
        self.assertEqual(call(runtime, "export", "--campaign", str(campaign), "--output", str(output))[0], 0)
        with zipfile.ZipFile(output) as archive:
            names = archive.namelist()
            text = "".join(archive.read(name).decode() for name in names)
        self.assertIn("campaign/EXPORT-MANIFEST.json", names)
        self.assertIn("campaign/kit.json", names)
        self.assertFalse(any(name.endswith((".bin", "pyrowave-benchmark")) for name in names))
        self.assertNotIn(str(self.root), text)
        self.assertIn("<CAMPAIGN>", text)
        before = output.read_bytes()
        self.assertEqual(call(runtime, "export", "--campaign", str(campaign), "--output", str(output))[0], 1)
        self.assertEqual(output.read_bytes(), before)

    def test_pacing_without_analyzer_is_reported_unavailable(self):
        kit = build_kit(self.root)
        runtime = load_runtime(kit)
        capture = self.root / "capture.json"
        capture.write_text("{}")
        code, _, error = call(runtime, "pacing", "import", "--campaign", str(self.root / "p"), "--capture", str(capture),
                              "--mode", "displayLink", "--repetition", "1", "--display-case", "iPadPro",
                              "--machine-token", "m", "--display-token", "d")
        self.assertEqual(code, 1)
        self.assertIn("prepared without a pacing analyzer", error)

    def test_pacing_import_analyze_compare_preserves_captures_and_attempts(self):
        kit = build_kit(self.root, analyzer=True)
        runtime = load_runtime(kit)
        campaign = self.root / "pacing"
        conditions = self.root / "fixed.json"
        conditions.write_text(json.dumps({"scene": "menu", "power_source": "AC"}))
        # Odd whitespace stays: imports are byte-exact, never re-serialized.
        captures = []
        for mode in ("immediate", "displayLink"):
            path = self.root / f"{mode}.json"
            path.write_bytes(b'{"pacingCapture": {"schemaVersion": 1, "mode": "' + mode.encode() + b'"}}\n  ')
            captures.append(path)
            code, _, error = call(runtime, "pacing", "import", "--campaign", str(campaign), "--capture", str(path),
                                  "--mode", mode, "--repetition", "1", "--display-case", "macBookProMotion",
                                  "--machine-token", "laptop_1", "--display-token", "builtin",
                                  "--app-executable-sha256", "c" * 64, "--conditions", str(conditions))
            self.assertEqual(code, 0, error)
        imported = campaign / "captures" / "displayLink-macBookProMotion-r1.json"
        self.assertEqual(imported.read_bytes(), captures[1].read_bytes())
        self.assertFalse(os.access(imported, os.W_OK))
        trial = json.loads(imported.with_name("displayLink-macBookProMotion-r1.trial.json").read_text())
        self.assertEqual(trial["conditions_sha256"], runtime.canonical_digest({"scene": "menu", "power_source": "AC"}))
        self.assertEqual(trial["app_source_sha256"], "unavailable")
        # Duplicate trials, bad tokens and bad digests are rejected without side effects.
        for extra in (["--machine-token", "laptop_1", "--display-token", "builtin"],
                      ["--machine-token", "has space", "--display-token", "builtin"],
                      ["--machine-token", "m", "--display-token", "d", "--app-source-sha256", "XYZ"]):
            code, _, _ = call(runtime, "pacing", "import", "--campaign", str(campaign), "--capture", str(captures[1]),
                              "--mode", "displayLink", "--repetition", "1", "--display-case", "macBookProMotion", *extra)
            self.assertEqual(code, 1, extra)
        self.assertEqual(call(runtime, "pacing", "analyze", "--campaign", str(campaign))[0], 0)
        self.assertEqual(len(list((campaign / "analyses").glob("*.analysis.json"))), 2)
        code, _, error = call(runtime, "pacing", "compare", "--campaign", str(campaign))
        self.assertEqual(code, 0, error)
        manifest = json.loads((campaign / "pacing-campaign.json").read_text())
        self.assertEqual(manifest["interface"], "swiftlight.pacing-campaign/1")
        self.assertFalse(manifest["matched_conditions_verified"])
        self.assertTrue(all(not Path(trial["capture_path"]).is_absolute() for trial in manifest["trials"]))
        self.assertNotIn("conditions", manifest["trials"][0])
        self.assertEqual(json.loads((campaign / "comparison.json").read_text())["disposition"], "defer")
        self.assertEqual(call(runtime, "pacing", "compare", "--campaign", str(campaign), "--attest-matched-conditions")[0], 1)
        call(runtime, "report", "--campaign", str(campaign))
        body = latest_report(campaign)
        self.assertEqual(body["pacing"]["comparison"]["disposition"], "defer")
        self.assertFalse(body["performance_comparison_eligible"])
        self.assertIn("analyzer disposition is defer: stub", body["ineligibility_reasons"])
        self.assertNotIn("quiet measurement window", " ".join(body["ineligibility_reasons"]))

    def test_invalid_capture_keeps_attempt_record_and_is_not_retried_in_place(self):
        kit = build_kit(self.root, analyzer=True)
        runtime = load_runtime(kit)
        campaign = self.root / "pacing"
        capture = self.root / "bad.json"
        capture.write_text('{"not": "a capture"}')
        call(runtime, "pacing", "import", "--campaign", str(campaign), "--capture", str(capture), "--mode", "displayLink",
             "--repetition", "1", "--display-case", "iPhoneProMotion", "--machine-token", "phone", "--display-token", "builtin")
        code, out, error = call(runtime, "pacing", "analyze", "--campaign", str(campaign))
        self.assertEqual(code, 1)
        self.assertIn("INVALID", out)
        stem = "displayLink-iPhoneProMotion-r1"
        self.assertEqual(json.loads((campaign / "analyses" / f"{stem}.invocation.json").read_text())["exit_code"], 2)
        self.assertEqual(call(runtime, "pacing", "analyze", "--campaign", str(campaign))[0], 0)  # nothing new to do
        call(runtime, "report", "--campaign", str(campaign))
        self.assertIn("1 imported capture(s) have no valid analysis", latest_report(campaign)["ineligibility_reasons"])

    def test_changed_analyzer_binary_is_refused(self):
        kit = build_kit(self.root, analyzer=True)
        runtime = load_runtime(kit)
        with (kit / "pacing-analyzer" / "pacing-analyzer").open("a") as stream:
            stream.write("# changed\n")
        capture = self.root / "c.json"
        capture.write_text('{"pacingCapture": {}}')
        code, _, error = call(runtime, "pacing", "import", "--campaign", str(self.root / "p"), "--capture", str(capture),
                              "--mode", "displayLink", "--repetition", "1", "--display-case", "iPadPro",
                              "--machine-token", "m", "--display-token", "d")
        self.assertEqual(code, 1)
        self.assertIn("does not match the kit manifest", error)


SENTINELS = ("192.0.2.77", "someone@example.invalid", "RAW-ERROR-SENTINEL", "APP-NAME-SENTINEL", "NESTED-SENTINEL")


def sentinel_capture(path, mode="immediate"):
    """A valid-looking envelope carrying unexpected outer and nested fields (all synthetic)."""
    path.write_text(json.dumps({"host": SENTINELS[0], "account": SENTINELS[1], "lastError": SENTINELS[2],
                                "appName": SENTINELS[3],
                                "pacingCapture": {"schemaVersion": 1, "mode": mode, "extra": {"note": SENTINELS[4]}}}))


class RepairTests(unittest.TestCase):
    """Old-red/new-green regressions for the slice10 repair1 findings (QA Q1-Q4, R1 B4/B5/N4)."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)

    def tearDown(self):
        self.temporary.cleanup()

    def eligible_abba(self, runtime, name="abba"):
        conditions = self.root / "quiet.json"
        conditions.write_text(json.dumps({"quiet_window": "yes", "power_source": "AC"}))
        campaign = self.root / name
        code, _, error = call(runtime, "pyrowave", "compare", "--campaign", str(campaign), "--baseline", "baseline",
                              "--candidate", "candidate", "--fixture", "small", "--fps", "60", "--depth", "8",
                              "--frames", "2400", "--warmup", "10", "--repetitions", "2", "--conditions", str(conditions))
        self.assertEqual(code, 0, error)
        call(runtime, "report", "--campaign", str(campaign))
        self.assertTrue(latest_report(campaign)["performance_comparison_eligible"])
        return campaign

    def report_reasons(self, runtime, campaign):
        code, _, error = call(runtime, "report", "--campaign", str(campaign))
        self.assertEqual(code, 0, error)
        body = latest_report(campaign)
        return body, " | ".join(body["ineligibility_reasons"])

    # Q1: altered or incomplete PyroWave evidence

    def test_q1_mutated_raw_sample_makes_report_ineligible(self):
        runtime = load_runtime(build_kit(self.root))
        campaign = self.eligible_abba(runtime)
        raw = campaign / "runs" / "03-candidate-paced-60.raw.json"
        value = json.loads(raw.read_text())
        value["samples"].pop()
        raw.write_text(json.dumps(value))
        body, reasons = self.report_reasons(runtime, campaign)
        self.assertFalse(body["performance_comparison_eligible"])
        self.assertIn("evidence integrity", reasons)
        self.assertIn("03-candidate-paced-60.raw.json", reasons)

    def test_q1_deleted_attempt_makes_report_ineligible(self):
        runtime = load_runtime(build_kit(self.root))
        campaign = self.eligible_abba(runtime)
        for path in (campaign / "runs").glob("08-*"):
            path.unlink()
        body, reasons = self.report_reasons(runtime, campaign)
        self.assertFalse(body["performance_comparison_eligible"])
        self.assertIn("08-baseline-paced-60", reasons)
        self.assertEqual(body["pyrowave"]["expected_runs"], 8)
        # The sealed inventory shows the attempt happened; it must not be presented as never attempted.
        self.assertEqual(body["pyrowave"]["attempted_runs"], 8)
        row = next(row for row in body["pyrowave"]["runs"] if row["run"] == "08-baseline-paced-60")
        self.assertEqual(row["result"], "attempt records missing")

    def test_q1_altered_derived_analysis_is_detected_and_not_reported(self):
        runtime = load_runtime(build_kit(self.root))
        campaign = self.eligible_abba(runtime)
        derived = campaign / "runs" / "02-candidate-paced-60.json"
        value = json.loads(derived.read_text())
        value["analysis"]["summaries_ms"]["admission_to_callback_ms"]["mean"] = 0.000001
        derived.write_text(json.dumps(value))
        body, reasons = self.report_reasons(runtime, campaign)
        self.assertFalse(body["performance_comparison_eligible"])
        self.assertIn("02-candidate-paced-60.json", reasons)
        # Reported values are recomputed from the retained raw report, never taken from the altered file.
        row = next(row for row in body["pyrowave"]["runs"] if row["run"] == "02-candidate-paced-60")
        self.assertNotEqual(row["admission_to_callback_ms"]["mean"], 0.000001)

    def test_q1_failed_campaign_lists_unattempted_runs(self):
        runtime = load_runtime(build_kit(self.root))
        campaign = self.root / "failed"
        os.environ["FAKE_PROBE_FAIL"] = "1"
        try:
            call(runtime, "pyrowave", "run", "--campaign", str(campaign), "--variant", "baseline", "--fixture", "small",
                 "--fps", "60", "--depth", "8", "--frames", "4", "--warmup", "1", "--repetitions", "3")
        finally:
            del os.environ["FAKE_PROBE_FAIL"]
        body, reasons = self.report_reasons(runtime, campaign)
        self.assertEqual(body["pyrowave"]["attempted_runs"], 1)
        self.assertEqual(body["pyrowave"]["expected_runs"], 3)
        self.assertIn("campaign status is failed", reasons)

    # Q2: imported-envelope fields must not reach a sharing export

    def pacing_campaign_with_sentinels(self, capabilities=()):
        runtime = load_runtime(build_kit(self.root, analyzer=True, capabilities=capabilities))
        campaign = self.root / "pacing"
        capture = self.root / "envelope.json"
        sentinel_capture(capture)
        code, _, error = call(runtime, "pacing", "import", "--campaign", str(campaign), "--capture", str(capture),
                              "--mode", "immediate", "--repetition", "1", "--display-case", "externalAdaptiveSyncMac",
                              "--machine-token", "mac_a", "--display-token", "external")
        self.assertEqual(code, 0, error)
        self.assertEqual(call(runtime, "pacing", "analyze", "--campaign", str(campaign))[0], 0)
        self.assertEqual(call(runtime, "pacing", "compare", "--campaign", str(campaign))[0], 0)
        # The local original stays byte-identical.
        self.assertEqual((campaign / "captures" / "immediate-externalAdaptiveSyncMac-r1.json").read_bytes(), capture.read_bytes())
        output = self.root / "share.zip"
        code, _, error = call(runtime, "export", "--campaign", str(campaign), "--output", str(output))
        self.assertEqual(code, 0, error)
        with zipfile.ZipFile(output) as archive:
            names = archive.namelist()
            text = "".join(archive.read(name).decode() for name in names)
            manifest = json.loads(archive.read("campaign/EXPORT-MANIFEST.json"))
        for sentinel in SENTINELS:
            self.assertNotIn(sentinel, text, sentinel)
        self.assertNotIn("campaign/captures/immediate-externalAdaptiveSyncMac-r1.json", names)
        return names, manifest, sha(capture)

    def test_q2_export_omits_original_envelope_when_analyzer_cannot_format(self):
        names, manifest, original = self.pacing_campaign_with_sentinels()
        entry = manifest["captures"][0]
        self.assertEqual(entry["original_sha256"], original)
        self.assertIsNone(entry["shared_sha256"])
        self.assertIn("omitted", entry["shared"])

    def test_q2_export_carries_only_the_typed_derivative(self):
        names, manifest, original = self.pacing_campaign_with_sentinels(capabilities=["format-capture"])
        self.assertIn("campaign/captures-shared/immediate-externalAdaptiveSyncMac-r1.json", names)
        entry = manifest["captures"][0]
        self.assertEqual(entry["original_sha256"], original)
        self.assertNotEqual(entry["shared_sha256"], original)
        self.assertIn("format-capture", entry["shared"])

    # Q3 / R1 B4 / N4: validate before side effects; a rejected import never reserves a slot

    def test_q3_rejected_first_import_creates_nothing_and_retry_succeeds(self):
        runtime = load_runtime(build_kit(self.root, analyzer=True))
        campaign = self.root / "pacing"
        capture = self.root / "c.json"
        capture.write_text('{"pacingCapture": {"schemaVersion": 1}}')
        base = ["pacing", "import", "--campaign", str(campaign), "--capture", str(capture), "--mode", "immediate",
                "--repetition", "1", "--display-case", "iPadPro", "--machine-token", "pad", "--display-token", "builtin"]
        bad_conditions = self.root / "bad.json"
        bad_conditions.write_text(json.dumps({"colour": "blue"}))
        for extra in (["--app-executable-sha256", "C" * 64], ["--conditions", str(bad_conditions)]):
            code, _, error = call(runtime, *base, *extra)
            self.assertEqual(code, 1, extra)
            self.assertFalse(campaign.exists(), extra)
        code, _, error = call(runtime, *base, "--app-executable-sha256", "c" * 64)
        self.assertEqual(code, 0, error)

    def test_q3_rejected_later_import_leaves_existing_campaign_unchanged(self):
        runtime = load_runtime(build_kit(self.root, analyzer=True))
        campaign = self.root / "pacing"
        capture = self.root / "c.json"
        capture.write_text('{"pacingCapture": {"schemaVersion": 1}}')
        base = ["pacing", "import", "--campaign", str(campaign), "--capture", str(capture), "--mode", "immediate",
                "--display-case", "iPadPro", "--machine-token", "pad", "--display-token", "builtin"]
        self.assertEqual(call(runtime, *base, "--repetition", "1")[0], 0)
        before = sorted(str(p.relative_to(campaign)) for p in campaign.rglob("*"))
        self.assertEqual(call(runtime, *base, "--repetition", "2", "--app-source-sha256", "A" * 64)[0], 1)
        self.assertEqual(sorted(str(p.relative_to(campaign)) for p in campaign.rglob("*")), before)
        self.assertEqual(call(runtime, *base, "--repetition", "2", "--app-source-sha256", "a" * 64)[0], 0)

    # Q4 / R1 B5: a comparison closes the campaign and reports reconcile the compared set

    def compared_campaign(self, runtime):
        campaign = self.root / "pacing"
        for repetition in (1, 2, 3):
            capture = self.root / f"c{repetition}.json"
            capture.write_text(json.dumps({"pacingCapture": {"schemaVersion": 1, "repetition": repetition}}))
            code, _, error = call(runtime, "pacing", "import", "--campaign", str(campaign), "--capture", str(capture),
                                  "--mode", "immediate", "--repetition", str(repetition), "--display-case", "iPadPro",
                                  "--machine-token", "pad", "--display-token", "builtin",
                                  "--app-executable-sha256", "c" * 64, "--app-source-sha256", "d" * 64)
            self.assertEqual(code, 0, error)
        self.assertEqual(call(runtime, "pacing", "analyze", "--campaign", str(campaign))[0], 0)
        self.assertEqual(call(runtime, "pacing", "compare", "--campaign", str(campaign), "--attest-matched-conditions")[0], 0)
        body, reasons = self.report_reasons(runtime, campaign)
        self.assertTrue(body["performance_comparison_eligible"], reasons)
        return campaign

    def test_q4_import_after_comparison_is_refused(self):
        runtime = load_runtime(build_kit(self.root, analyzer=True))
        campaign = self.compared_campaign(runtime)
        capture = self.root / "late.json"
        capture.write_text('{"pacingCapture": {"schemaVersion": 1}}')
        code, _, error = call(runtime, "pacing", "import", "--campaign", str(campaign), "--capture", str(capture),
                              "--mode", "displayLink", "--repetition", "1", "--display-case", "iPadPro",
                              "--machine-token", "pad", "--display-token", "builtin")
        self.assertEqual(code, 1)
        self.assertIn("imports and analyses are closed", error)
        self.assertFalse((campaign / "captures" / "displayLink-iPadPro-r1.json").exists())

    def test_q4_report_rejects_trials_added_changed_or_removed_after_comparison(self):
        runtime = load_runtime(build_kit(self.root, analyzer=True))
        campaign = self.compared_campaign(runtime)
        captures = campaign / "captures"
        variants = {}
        for name in ("added", "removed", "changed_sidecar"):
            copy = self.root / name
            shutil.copytree(campaign, copy)
            variants[name] = copy
        # Added: a fourth trial written behind the kit's back.
        shutil.copyfile(captures / "immediate-iPadPro-r1.json", variants["added"] / "captures" / "displayLink-iPadPro-r1.json")
        trial = json.loads((captures / "immediate-iPadPro-r1.trial.json").read_text())
        (variants["added"] / "captures" / "displayLink-iPadPro-r1.trial.json").write_text(
            json.dumps(dict(trial, mode="displayLink", capture_path="captures/displayLink-iPadPro-r1.json")))
        # Removed: one compared capture and its sidecar deleted.
        for path in (variants["removed"] / "captures").glob("immediate-iPadPro-r3.*"):
            path.chmod(0o644); path.unlink()
        # Changed: a sidecar label rewritten.
        sidecar = variants["changed_sidecar"] / "captures" / "immediate-iPadPro-r2.trial.json"
        sidecar.write_text(json.dumps(dict(json.loads(sidecar.read_text()), machine_token="other")))
        for name, copy in variants.items():
            body, reasons = self.report_reasons(runtime, copy)
            self.assertFalse(body["performance_comparison_eligible"], name)
            self.assertIn("evidence integrity", reasons, name)

    def test_q4_analyze_after_comparison_is_refused(self):
        runtime = load_runtime(build_kit(self.root, analyzer=True))
        campaign = self.compared_campaign(runtime)
        code, _, error = call(runtime, "pacing", "analyze", "--campaign", str(campaign))
        self.assertEqual(code, 1)
        self.assertIn("imports and analyses are closed", error)

    def test_q1_file_added_to_closed_pyrowave_campaign_is_reported(self):
        runtime = load_runtime(build_kit(self.root))
        campaign = self.eligible_abba(runtime)
        (campaign / "runs" / "09-baseline-paced-60.raw.json").write_text("{}")
        body, reasons = self.report_reasons(runtime, campaign)
        self.assertFalse(body["performance_comparison_eligible"])
        self.assertIn("unexpected file runs/09-baseline-paced-60.raw.json", reasons)

    def test_q2_export_refuses_files_the_kit_did_not_write(self):
        runtime = load_runtime(build_kit(self.root))
        campaign = self.eligible_abba(runtime)
        (campaign / "notes.txt").write_text("someone@example.invalid")
        output = self.root / "share.zip"
        code, _, error = call(runtime, "export", "--campaign", str(campaign), "--output", str(output))
        self.assertEqual(code, 1)
        self.assertIn("files the kit did not write", error)
        self.assertFalse(output.exists())

    def test_export_of_a_moved_campaign_replaces_its_original_location(self):
        runtime = load_runtime(build_kit(self.root))
        campaign = self.eligible_abba(runtime)
        moved = self.root / "elsewhere" / "moved-campaign"
        shutil.copytree(campaign, moved)
        output = self.root / "moved.zip"
        code, _, error = call(runtime, "export", "--campaign", str(moved), "--output", str(output))
        self.assertEqual(code, 0, error)
        with zipfile.ZipFile(output) as archive:
            text = "".join(archive.read(name).decode() for name in archive.namelist())
        self.assertNotIn(str(campaign), text)
        self.assertNotIn(str(self.root), text)

    def test_export_refuses_unknown_absolute_paths_under_private_roots(self):
        runtime = load_runtime(build_kit(self.root))
        campaign = self.eligible_abba(runtime)
        status = campaign / "status.json"
        status.write_text(json.dumps(dict(json.loads(status.read_text()), error="see /Volumes/Private Drive/log")))
        code, _, error = call(runtime, "export", "--campaign", str(campaign), "--output", str(self.root / "x.zip"))
        self.assertEqual(code, 1)
        self.assertIn("unsanitized local paths remain in status.json", error)

    def test_n4_pacing_records_do_not_impersonate_the_collection_device(self):
        runtime = load_runtime(build_kit(self.root, analyzer=True))
        campaign = self.compared_campaign(runtime)
        self.assertFalse((campaign / "environment-before.json").exists())
        self.assertFalse((campaign / "environment-after.json").exists())
        self.assertEqual(json.loads((campaign / "status.json").read_text())["status"], "compared")
        body = latest_report(campaign)
        self.assertIsNone(body["environment_before"])
        self.assertIn("declared per trial", markdown_text(campaign))


def tree_digest(directory):
    return {str(path.relative_to(directory)): sha(path) for path in sorted(directory.rglob("*")) if path.is_file()}


class ExportAuthorityTests(unittest.TestCase):
    """Old-red/new-green regressions for the slice10 repair2 findings (RQ1, RQ2 and the import residue)."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)

    def tearDown(self):
        self.temporary.cleanup()

    def export(self, runtime, campaign, name="out.zip"):
        output = self.root / name
        code, _, error = call(runtime, "export", "--campaign", str(campaign), "--output", str(output))
        self.assertEqual(code, 0, error)
        with zipfile.ZipFile(output) as archive:
            members = {name[len("campaign/"):]: archive.read(name) for name in archive.namelist()}
        return members, json.loads(members["EXPORT-MANIFEST.json"])

    # RQ1: the exported report is built from the evidence at export, never copied from reports/

    def test_rq1_edited_saved_report_is_not_exported(self):
        runtime = load_runtime(build_kit(self.root))
        campaign = RepairTests.eligible_abba(self, runtime)
        for path in (campaign / "reports").glob("*"):
            if path.suffix == ".json":
                value = json.loads(path.read_text())
                value["pyrowave"]["runs"][0]["admission_to_callback_ms"]["mean"] = 0.000001
                value["ineligibility_reasons"] = ["EDITED-REPORT"]
                path.write_text(json.dumps(value))
            else:
                path.write_text(path.read_text() + "\nEDITED-REPORT\n")
        before = tree_digest(campaign)
        members, manifest = self.export(runtime, campaign)
        self.assertFalse([name for name in members if name.startswith("reports/")])
        self.assertNotIn(b"EDITED-REPORT", b"".join(members.values()))
        exported = json.loads(members["REPORT.json"])
        self.assertTrue(exported["performance_comparison_eligible"])
        self.assertNotEqual(exported["pyrowave"]["runs"][0]["admission_to_callback_ms"]["mean"], 0.000001)
        self.assertIn("REPORT.md", members)
        self.assertEqual(sorted(entry["path"] for entry in manifest["local_reports_not_exported"]),
                         sorted(str(path.relative_to(campaign)) for path in (campaign / "reports").glob("*")))
        self.assertEqual(tree_digest(campaign), before)  # local evidence and saved reports unchanged

    def test_rq1_stale_eligible_report_is_replaced_by_current_truth(self):
        runtime = load_runtime(build_kit(self.root))
        campaign = RepairTests.eligible_abba(self, runtime)  # its saved report says eligible
        raw = campaign / "runs" / "03-candidate-paced-60.raw.json"
        value = json.loads(raw.read_text())
        value["samples"].pop()
        raw.write_text(json.dumps(value))
        members, manifest = self.export(runtime, campaign)
        exported = json.loads(members["REPORT.json"])
        self.assertFalse(exported["performance_comparison_eligible"])
        self.assertIn("03-candidate-paced-60.raw.json", " ".join(exported["ineligibility_reasons"]))
        self.assertEqual(manifest["integrity_problems"], exported["integrity_problems"])
        self.assertIn("NO", members["REPORT.md"].decode())
        self.assertNotIn(b'"performance_comparison_eligible": true', b"".join(members.values()))

    def test_rq1_failed_campaign_exports_a_current_failed_report(self):
        runtime = load_runtime(build_kit(self.root))
        campaign = self.root / "failed"
        os.environ["FAKE_PROBE_FAIL"] = "1"
        try:
            call(runtime, "pyrowave", "run", "--campaign", str(campaign), "--variant", "baseline", "--fixture", "small",
                 "--fps", "60", "--depth", "8", "--frames", "4", "--warmup", "1", "--repetitions", "3")
        finally:
            del os.environ["FAKE_PROBE_FAIL"]
        members, manifest = self.export(runtime, campaign)  # no saved report at all
        exported = json.loads(members["REPORT.json"])
        self.assertIn("campaign status is failed", exported["ineligibility_reasons"])
        self.assertEqual(manifest["local_reports_not_exported"], [])

    # RQ2: shared capture bytes are produced at export from the verified original

    def formatted_campaign(self):
        runtime = load_runtime(build_kit(self.root, analyzer=True, capabilities=["format-capture"]))
        campaign = self.root / "pacing"
        capture = self.root / "envelope.json"
        sentinel_capture(capture)
        code, _, error = call(runtime, "pacing", "import", "--campaign", str(campaign), "--capture", str(capture),
                              "--mode", "immediate", "--repetition", "1", "--display-case", "externalAdaptiveSyncMac",
                              "--machine-token", "mac_a", "--display-token", "external")
        self.assertEqual(code, 0, error)
        self.assertEqual(call(runtime, "pacing", "analyze", "--campaign", str(campaign))[0], 0)
        self.assertEqual(call(runtime, "pacing", "compare", "--campaign", str(campaign), "--attest-matched-conditions")[0], 0)
        return runtime, campaign, capture

    def test_rq2_changed_local_sharing_copy_never_crosses_export(self):
        runtime, campaign, capture = self.formatted_campaign()
        shared = campaign / "captures-shared" / "immediate-externalAdaptiveSyncMac-r1.json"
        clean = shared.read_bytes()
        value = json.loads(clean)
        value["hostName"] = "LEAK-SENTINEL"
        shared.write_text(json.dumps(value))
        before = tree_digest(campaign)
        members, manifest = self.export(runtime, campaign)
        self.assertNotIn(b"LEAK-SENTINEL", b"".join(members.values()))
        self.assertEqual(members["captures-shared/immediate-externalAdaptiveSyncMac-r1.json"], clean)
        entry = manifest["captures"][0]
        self.assertEqual(entry["original_sha256"], sha(capture))
        self.assertEqual(entry["shared_sha256"], hashlib.sha256(clean).hexdigest())
        self.assertEqual(entry["local_copy_sha256"], sha(shared))
        self.assertFalse(entry["local_copy_matches_export"])
        self.assertIn("at export", entry["shared"])
        self.assertEqual(tree_digest(campaign), before)  # the changed local copy is kept as it is

    def test_rq2_changed_original_omits_the_capture(self):
        runtime, campaign, _ = self.formatted_campaign()
        original = campaign / "captures" / "immediate-externalAdaptiveSyncMac-r1.json"
        original.chmod(0o644)
        value = json.loads(original.read_text())
        value["pacingCapture"]["extra"] = {"note": "LEAK-SENTINEL"}
        original.write_text(json.dumps(value))
        members, manifest = self.export(runtime, campaign)
        self.assertNotIn("captures-shared/immediate-externalAdaptiveSyncMac-r1.json", members)
        self.assertNotIn(b"LEAK-SENTINEL", b"".join(members.values()))
        entry = manifest["captures"][0]
        self.assertIsNone(entry["shared_sha256"])
        self.assertIn("omitted", entry["shared"])
        self.assertIn("changed after import", entry["shared"])

    def test_rq2_capture_the_analyzer_cannot_format_is_omitted(self):
        runtime = load_runtime(build_kit(self.root, analyzer=True, capabilities=["format-capture"]))
        campaign = self.root / "pacing"
        capture = self.root / "not-a-capture.json"
        capture.write_text(json.dumps({"host": "LEAK-SENTINEL"}))
        call(runtime, "pacing", "import", "--campaign", str(campaign), "--capture", str(capture), "--mode", "immediate",
             "--repetition", "1", "--display-case", "externalAdaptiveSyncMac", "--machine-token", "a", "--display-token", "b")
        call(runtime, "pacing", "analyze", "--campaign", str(campaign))
        members, manifest = self.export(runtime, campaign)
        self.assertNotIn(b"LEAK-SENTINEL", b"".join(members.values()))
        self.assertIn("omitted", manifest["captures"][0]["shared"])
        self.assertIn("could not", manifest["captures"][0]["shared"])

    # Import residue: an interrupted copy is reported with a safe recovery, not a raw error

    def test_interrupted_import_residue_is_reported_with_recovery(self):
        runtime = load_runtime(build_kit(self.root, analyzer=True))
        campaign = self.root / "pacing"
        capture = self.root / "capture.json"
        sentinel_capture(capture)
        arguments = ["pacing", "import", "--campaign", str(campaign), "--capture", str(capture), "--mode", "immediate",
                     "--display-case", "externalAdaptiveSyncMac", "--machine-token", "a", "--display-token", "b"]
        self.assertEqual(call(runtime, *arguments, "--repetition", "1")[0], 0)
        (campaign / "captures" / ".immediate-externalAdaptiveSyncMac-r2.partial").write_bytes(b"{")
        before = tree_digest(campaign)
        code, _, error = call(runtime, *arguments, "--repetition", "2")
        self.assertEqual(code, 1)
        self.assertIn("interrupted", error)
        self.assertIn("Start a new campaign", error)
        self.assertEqual(tree_digest(campaign), before)


def markdown_text(campaign):
    return sorted((campaign / "reports").glob("*.md"))[-1].read_text()


class PrepareTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        spec = importlib.util.spec_from_file_location("prepare_kit", SCRIPTS / "prepare-benchmark-kit.py")
        cls.prepare = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.prepare)

    def test_lane_requires_optimized_uninstrumented_production_and_harness(self):
        lane = self.prepare.lane_problems
        good = {"production_swift_arguments": ["-O", "-whole-module-optimization"], "compiler_argv": [], "harness_flags": ["-O"]}
        self.assertEqual(lane(good), [])
        self.assertTrue(lane(good | {"production_swift_arguments": ["-Onone"]}))
        self.assertTrue(lane(good | {"production_swift_arguments": ["-O", "-sanitize=address"]}))
        self.assertTrue(lane(good | {"harness_flags": []}))
        self.assertTrue(lane({k: v for k, v in good.items() if k != "harness_flags"}))

    def test_named_arguments_and_fixture_qualification_follow_actual_bytes(self):
        with self.assertRaises(self.prepare.PrepareError):
            self.prepare.named(["missing-path"], "--fixture")
        with self.assertRaises(self.prepare.PrepareError):
            self.prepare.named(["a=x", "a=y"], "--fixture")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "named-like-t3.bin"
            header_fixture(source)
            provenance = root / "p.json"
            provenance.write_text("{}")
            staging = root / "kit"
            staging.mkdir()
            profiles = json.loads((SCRIPTS / "pyrowave-benchmark-profiles.json").read_text())
            entry = self.prepare.add_fixture("t3", source, provenance, None, staging, profiles)
            self.assertEqual(entry["qualifies_profiles"], [])  # same geometry, different bytes
            exact = dict(profiles["t3-fhd4208-60"], fixture_sha256=sha(source), fixture_bytes=8)
            entry = self.prepare.add_fixture("t3b", source, provenance, None, staging, {"t3-fhd4208-60": exact})
            self.assertEqual(entry["qualifies_profiles"], ["t3-fhd4208-60"])
            self.assertIsNone(entry["notice"])


if __name__ == "__main__":
    unittest.main()
