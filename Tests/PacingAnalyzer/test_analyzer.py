"""Portable analyzer content controls; injected production-reducer data, no hardware."""
import copy
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


class PacingAnalyzerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory(prefix="pacing-analyzer-tests-", dir=ROOT / ".build")
        cls.work = Path(cls.temporary.name)
        cls.bundle = cls.work / "analyzer"
        prepared = os.environ.get("PACING_ANALYZER_DIR")
        if prepared:
            shutil.copytree(prepared, cls.bundle)
        else:
            subprocess.run([sys.executable, str(ROOT / "scripts/prepare-pacing-analyzer.py"),
                            "--output", str(cls.bundle)], check=True, capture_output=True)
        cls.binary = cls.bundle / "pacing-analyzer"
        cls.fixtures = cls.work / "fixtures"
        cls.fixtures.mkdir()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
        cls.generator = cls.work / "fixture-generator"
        subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", "-O", "-target",
            platform.machine() + "-apple-macosx14.0", "-sdk", sdk, "-module-cache-path", str(cls.work / "ModuleCache"),
            str(ROOT / "Sources/shared/SwiftlightCore/StreamPacingCapture.swift"),
            str(ROOT / "Sources/shared/SwiftlightCore/StreamPacingEvaluation.swift"),
            str(ROOT / "Tests/PacingAnalyzer/fixtures.swift"), "-o", str(cls.generator)], check=True, capture_output=True)
        subprocess.run([str(cls.generator), str(cls.fixtures)], check=True, capture_output=True)
        cls.serial = 0

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    def fresh(self, suffix):
        type(self).serial += 1
        return self.work / (str(self.serial) + "-" + suffix)

    def invoke(self, *args, binary=None, success=True, env=None):
        result = subprocess.run([str(binary or self.binary), *map(str, args)],
                                capture_output=True, text=True, env=env)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
            self.assertRegex(result.stderr, r"^Pacing analyzer failed \[[A-Za-z.]+\]: [^\n]+[.]\n$")
        return result

    def trial(self, name):
        path = self.fixtures / (name + ".json")
        snapshot = json.loads(path.read_text())
        return {"mode": snapshot["plan"]["mode"], "repetition": snapshot["plan"]["repetition"],
            "display_case": snapshot["plan"]["displayCase"], "capture_path": str(path.relative_to(self.work)),
            "capture_sha256": hashlib.sha256(path.read_bytes()).hexdigest(), "machine_token": "machine_1",
            "display_token": "display-1", "conditions_sha256": "a" * 64,
            "app_executable_sha256": "b" * 64, "app_source_sha256": "c" * 64}

    def campaign(self, build=False):
        names = (["build-" + mode + "-" + str(rep) for mode in ["immediate", "displayLink", "experimentalSourcePaced"]
                  for rep in range(1, 4)] if build else ["drop-immediate-" + str(rep) for rep in range(1, 4)])
        return {"interface": "swiftlight.pacing-campaign/1", "matched_conditions_verified": True,
                "trials": [self.trial(name) for name in names]}

    def compare(self, campaign, success=True):
        path, output = self.fresh("campaign.json"), self.fresh("comparison.json")
        path.write_text(json.dumps(campaign))
        self.invoke("compare", "--campaign", path, "--output", output, success=success)
        return json.loads(output.read_text()) if success else None

    def analyze(self, path):
        output = self.fresh("analysis.json")
        self.invoke("analyze", "--input", path, "--output", output)
        return json.loads(output.read_text())

    def format_capture(self, path, binary=None):
        output = self.fresh("formatted-capture.json")
        self.invoke("format-capture", "--input", path, "--output", output, binary=binary)
        return output

    @classmethod
    def semantic_evaluation(cls, value, field=None):
        # Codable enum-key dictionaries are alternating key/value arrays whose
        # iteration order is unspecified. Normalize those maps only; preserve
        # every metric, identity, reason and chronological array element exactly.
        if field in {"terminals", "populations"} and isinstance(value, list):
            if len(value) % 2 or len(set(value[::2])) != len(value) // 2:
                raise AssertionError("invalid enum-key map")
            return {value[index]: cls.semantic_evaluation(value[index + 1]) for index in range(0, len(value), 2)}
        if isinstance(value, dict):
            return {key: cls.semantic_evaluation(item, key) for key, item in value.items()}
        if isinstance(value, list):
            return [cls.semantic_evaluation(item) for item in value]
        return value

    def assert_same_evaluation(self, before, after):
        self.assertEqual(self.semantic_evaluation(before["evaluation"]), self.semantic_evaluation(after["evaluation"]))

    def test_interface_binds_self_sources_and_preparer_after_relocation_without_tools(self):
        relocated = self.fresh("relocated")
        shutil.copytree(self.bundle, relocated)
        environment = dict(os.environ, PATH="/nonexistent")
        data = json.loads(self.invoke("--interface", binary=relocated / "pacing-analyzer", env=environment).stdout)
        self.assertEqual(data, json.loads((relocated / "analyzer.json").read_text()))
        self.assertEqual(data["executable_sha256"], hashlib.sha256((relocated / "pacing-analyzer").read_bytes()).hexdigest())
        self.assertEqual(data["minimum_macos"], "14.0")
        self.assertEqual(data["max_input_bytes"], 1_073_741_824)
        self.assertEqual(data["capabilities"], ["format-capture"])
        self.assertIn("Tests/PacingAnalyzer/main.swift", data["source_sha256"])
        self.assertIn("scripts/prepare-pacing-analyzer.py", data["source_sha256"])
        sources = json.dumps(data["source_sha256"], sort_keys=True, separators=(",", ":")).encode()
        self.assertEqual(data["source_manifest_sha256"], hashlib.sha256(sources).hexdigest())
        analysis = self.fresh("relocated-analysis.json")
        self.invoke("analyze", "--input", self.fixtures / "drop-immediate-1.json", "--output", analysis,
                    binary=relocated / "pacing-analyzer", env=environment)
        self.assertTrue(json.loads(analysis.read_text())["evaluation"]["prescribedWindowComplete"])
        formatted = self.fresh("relocated-formatted.json")
        self.invoke("format-capture", "--input", self.fixtures / "drop-immediate-1.json", "--output", formatted,
                    binary=relocated / "pacing-analyzer", env=environment)
        self.assertEqual(json.loads(formatted.read_text())["schemaVersion"], 1)

    def test_actual_complete_drop_and_build_controls_remain_nonphysical(self):
        for build, expected in [(False, "drop"), (True, "build")]:
            result = self.compare(self.campaign(build))
            self.assertEqual(result["disposition"], expected)
            self.assertEqual(result["production_comparison"]["disposition"], expected)
            self.assertEqual(result["metadata_status"], "matched")
            self.assertFalse(result["physical_acceptance_established"])
            self.assertTrue(all(trial["evaluation"]["prescribedWindowComplete"] for trial in result["trials"]))
            self.assertTrue(all(trial["evaluation"]["plan"]["warmupSeconds"] == 120 for trial in result["trials"]))

    def test_missing_metadata_and_known_unknown_known_mismatches_defer(self):
        fields = ["machine_token", "display_token", "conditions_sha256", "app_executable_sha256", "app_source_sha256"]
        for field in fields:
            with self.subTest(field=field):
                campaign = self.campaign()
                campaign["trials"][1][field] = "unavailable"
                result = self.compare(campaign)
                self.assertEqual(result["disposition"], "defer")
                self.assertEqual(result["metadata_status"], "unavailable")
                self.assertNotIn("production_comparison", result)
                campaign["trials"][2][field] = "other" if field.endswith("token") else "d" * 64
                result = self.compare(campaign)
                self.assertEqual(result["disposition"], "defer")
                self.assertEqual(result["metadata_status"], "mismatch")

    def test_incomplete_truncated_and_short_protocol_are_valid_defer(self):
        empty = self.campaign(); empty["trials"] = []
        self.assertEqual(self.compare(empty)["disposition"], "defer")
        for name in ["short", "truncated", "short-warmup"]:
            analyzed = self.analyze(self.fixtures / (name + ".json"))
            self.assertEqual(analyzed["disposition"], "defer")
            campaign = self.campaign()
            campaign["trials"][0] = self.trial(name)
            result = self.compare(campaign)
            self.assertEqual(result["disposition"], "defer")
            if name == "short-warmup":
                self.assertIn("protocolMismatch", result["reasons"])
                self.assertTrue(analyzed["evaluation"]["prescribedWindowComplete"])
            else:
                self.assertFalse(analyzed["evaluation"]["prescribedWindowComplete"])

    def test_attestation_does_not_override_recorded_display_contradiction(self):
        path = self.fresh("changed-display.json")
        raw = json.loads((self.fixtures / "drop-immediate-2.json").read_text())
        next(event for event in raw["runtime"] if event["kind"] == "display")["display"]["maximumDrawableCount"] = 2
        path.write_text(json.dumps(raw))
        campaign = self.campaign()
        campaign["trials"][1]["capture_path"] = path.name
        campaign["trials"][1]["capture_sha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
        result = self.compare(campaign)
        self.assertEqual(result["disposition"], "defer")
        self.assertIn("displayCohortMismatch", result["reasons"])

    def test_raw_and_envelope_analysis_do_not_echo_unrelated_sidecars(self):
        raw = json.loads((self.fixtures / "drop-immediate-1.json").read_text())
        path = self.fresh("envelope.json")
        path.write_text(json.dumps({"schemaVersion": 5, "pacingCapture": raw,
                                    "unrelated": "DO_NOT_ECHO_PERSONAL_PAYLOAD"}))
        result = self.analyze(path)
        self.assertEqual(result["evaluation"]["accounting"]["intendedFrames"], 842)
        self.assertNotIn("DO_NOT_ECHO", json.dumps(result))
        self.assertNotIn(str(self.work), json.dumps(result))

    def test_campaign_reports_status_without_echoing_valid_tokens_or_private_sidecars(self):
        campaign = self.campaign()
        for trial in campaign["trials"]:
            trial["machine_token"] = "DO_NOT_ECHO_MACHINE_LABEL"
            trial["display_token"] = "DO_NOT_ECHO_DISPLAY_LABEL"
        campaign["private_conditions_sidecar"] = {"arbitrary": "DO_NOT_ECHO_PRIVATE_SIDECAR"}
        result = self.compare(campaign)
        self.assertEqual(result["disposition"], "drop")
        self.assertNotIn("DO_NOT_ECHO", json.dumps(result))
        self.assertNotIn(str(self.work), json.dumps(result))

    def test_format_capture_drops_outer_and_nested_fields_without_changing_evaluation(self):
        clean = json.loads((self.fixtures / "drop-immediate-1.json").read_text())
        clean["exclusions"] = [{"startSeconds": 10, "endSeconds": 11, "reason": "warmup"}]
        for envelope in [False, True]:
            with self.subTest(envelope=envelope):
                raw = copy.deepcopy(clean)
                marker = "OPAQUE_TEST_PAYLOAD_MUST_NOT_BE_SHARED"
                raw["future_field"] = {"opaque": marker}
                for field in ["sourceClock", "localClock", "presentationScope"]:
                    raw[field] = marker
                for container in [raw["plan"], raw["plan"]["reference"], raw["plan"]["budgets"],
                                  raw["frames"][0], raw["presentations"][0], raw["runtime"][0],
                                  raw["exclusions"][0], raw["aggregates"][0]]:
                    container["future_field"] = {"opaque": marker}
                next(event for event in raw["runtime"] if event["kind"] == "display")["display"]["future_field"] = marker
                value = {"schemaVersion": 5, "pacingCapture": raw, "future_field": marker} if envelope else raw
                source = self.fresh("sharing-input.json"); source.write_text(json.dumps(value))
                original = source.read_bytes()
                before = self.analyze(source)
                output = self.format_capture(source)
                formatted = json.loads(output.read_text())
                self.assertEqual(source.read_bytes(), original)
                self.assertEqual(set(formatted), set(clean))
                self.assertNotIn("analyzer_interface", formatted)
                self.assertNotIn("pacingCapture", formatted)
                self.assertNotIn("future_field", output.read_text())
                self.assertNotIn(marker, output.read_text())
                for field in ["sourceClock", "localClock", "presentationScope"]:
                    self.assertEqual(formatted[field], clean[field])
                after = self.analyze(output)
                self.assert_same_evaluation(before, after)
                self.assertEqual(before["capture_sha256"], hashlib.sha256(original).hexdigest())
                self.assertEqual(after["capture_sha256"], hashlib.sha256(output.read_bytes()).hexdigest())
                self.assertNotEqual(before["capture_sha256"], after["capture_sha256"])

    @unittest.skipUnless(os.environ.get("PACING_ANALYZER_PRODUCER_INPUT_DIR"), "actual serializer envelopes not supplied")
    def test_format_actual_mac_and_mobile_serializer_envelopes_preserves_evaluation(self):
        directory = Path(os.environ["PACING_ANALYZER_PRODUCER_INPUT_DIR"])
        # Inputs are retained output from complete production serializers with
        # documented CPU platform/clock/path facades, not live app/device captures.
        for name in ["mac.json", "mobile.json"]:
            with self.subTest(producer=name):
                source = directory / name; original = source.read_bytes()
                raw = json.loads(original)
                self.assertEqual(raw["schemaVersion"], 5)
                self.assertEqual(raw["pacingCapture"]["schemaVersion"], 1)
                before = self.analyze(source)
                output = self.format_capture(source)
                formatted = json.loads(output.read_text())
                self.assertEqual(set(formatted), set(raw["pacingCapture"]))
                self.assertNotIn("pacingCapture", formatted)
                self.assertEqual(source.read_bytes(), original)
                self.assert_same_evaluation(before, self.analyze(output))

    def test_format_rejects_unsupported_malformed_overwrite_and_tampered_identity(self):
        clean = json.loads((self.fixtures / "drop-immediate-1.json").read_text())
        for change in [lambda raw: raw.update(schemaVersion=2),
                       lambda raw: raw["plan"].update(kind="OPAQUE_MUST_NOT_ECHO"),
                       lambda raw: raw["plan"]["budgets"].update(frameRecords=999_999),
                       lambda raw: raw.update(frames=[{"future_field": "OPAQUE_MUST_NOT_ECHO"}])]:
            raw = copy.deepcopy(clean); change(raw)
            source = self.fresh("invalid-format.json"); source.write_text(json.dumps(raw))
            output = self.fresh("unused-format.json")
            result = self.invoke("format-capture", "--input", source, "--output", output, success=False)
            self.assertFalse(output.exists())
            self.assertNotIn("OPAQUE_MUST_NOT_ECHO", result.stderr)
        source = self.fresh("future-nested-schema.json")
        raw = copy.deepcopy(clean); raw["schemaVersion"] = 2
        source.write_text(json.dumps({"schemaVersion": 5, "pacingCapture": raw}))
        self.invoke("format-capture", "--input", source, "--output", self.fresh("unused.json"), success=False)
        output = self.fresh("existing-format.json"); output.write_bytes(b"KEEP")
        self.invoke("format-capture", "--input", self.fixtures / "drop-immediate-1.json", "--output", output, success=False)
        self.assertEqual(output.read_bytes(), b"KEEP")
        bundle = self.fresh("tampered-formatter"); shutil.copytree(self.bundle, bundle)
        manifest = json.loads((bundle / "analyzer.json").read_text()); manifest["capabilities"] = []
        (bundle / "analyzer.json").write_text(json.dumps(manifest))
        self.invoke("format-capture", "--input", self.fixtures / "drop-immediate-1.json", "--output", self.fresh("unused.json"),
                    binary=bundle / "pacing-analyzer", success=False)

    def test_schema_hash_labels_duplicates_and_bad_metadata_fail_safely(self):
        for target in ["raw", "envelope"]:
            raw = json.loads((self.fixtures / "drop-immediate-1.json").read_text())
            raw["schemaVersion"] = 999
            path = self.fresh("bad-schema.json")
            path.write_text(json.dumps(raw if target == "raw" else {"pacingCapture": raw}))
            self.invoke("analyze", "--input", path, "--output", self.fresh("unused.json"), success=False)
        base = self.campaign()
        changes = [lambda c: c.update(interface="future/2"),
                   lambda c: c["trials"].append(copy.deepcopy(c["trials"][0])),
                   lambda c: c["trials"][0].update(capture_sha256="0" * 64),
                   lambda c: c["trials"][0].update(mode="displayLink"),
                   lambda c: c["trials"][0].update(repetition=4),
                   lambda c: c["trials"][0].update(display_case="iPadPro"),
                   lambda c: c["trials"][0].update(machine_token="not a token"),
                   lambda c: c["trials"][0].update(app_source_sha256="A" * 64)]
        for change in changes:
            campaign = copy.deepcopy(base); change(campaign)
            self.compare(campaign, success=False)

    def test_failure_codes_identify_checks_without_echoing_private_sentinels(self):
        sentinel = "DO_NOT_ECHO_PRIVATE_SENTINEL"
        campaign = self.campaign(); campaign["trials"][0]["machine_token"] = sentinel + "/invalid"
        path = self.fresh("private-campaign.json"); path.write_text(json.dumps(campaign))
        result = self.invoke("compare", "--campaign", path, "--output", self.fresh("unused.json"), success=False)
        self.assertIn("[campaign.invalid]", result.stderr)
        self.assertNotIn(sentinel, result.stderr)
        self.assertNotIn(str(self.work), result.stderr)
        campaign = self.campaign(); campaign["trials"][0]["mode"] = "displayLink"
        path = self.fresh("mode-campaign.json"); path.write_text(json.dumps(campaign))
        result = self.invoke("compare", "--campaign", path, "--output", self.fresh("unused.json"), success=False)
        self.assertIn("[campaign.modeMismatch]", result.stderr)
        bad = self.fresh("private-capture.json"); bad.write_text(sentinel)
        result = self.invoke("analyze", "--input", bad, "--output", self.fresh("unused.json"), success=False)
        self.assertIn("[capture.invalid]", result.stderr)
        self.assertNotIn(sentinel, result.stderr)

    def test_missing_capture_and_app_identity_are_unavailable_not_fabricated(self):
        for field in ["capture_sha256", "machine_token", "display_token", "conditions_sha256", "app_executable_sha256", "app_source_sha256"]:
            campaign = self.campaign(); campaign["trials"][1].pop(field)
            result = self.compare(campaign)
            self.assertEqual(result["disposition"], "defer")
            self.assertEqual(result["metadata_status"], "unavailable")

    def test_output_and_preparation_refuse_overwrite_and_identity_tampering(self):
        output = self.fresh("immutable.json"); output.write_bytes(b"KEEP")
        self.invoke("analyze", "--input", self.fixtures / "drop-immediate-1.json", "--output", output, success=False)
        self.assertEqual(output.read_bytes(), b"KEEP")
        result = subprocess.run([sys.executable, str(ROOT / "scripts/prepare-pacing-analyzer.py"),
                                 "--output", str(self.bundle)], capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        for field, value in [("executable_sha256", "0" * 64), ("source_revision", "0" * 40)]:
            bundle = self.fresh("tampered"); shutil.copytree(self.bundle, bundle)
            path = bundle / "analyzer.json"; manifest = json.loads(path.read_text()); manifest[field] = value
            path.write_text(json.dumps(manifest))
            self.invoke("--interface", binary=bundle / "pacing-analyzer", success=False)

    def test_oversized_sparse_capture_is_rejected_before_reading_data(self):
        path = self.fresh("oversized.json")
        with path.open("wb") as output:
            output.truncate(1_073_741_825)
        self.invoke("analyze", "--input", path, "--output", self.fresh("unused.json"), success=False)

    def test_full_profile_421_seconds_at_240_fps_imports_without_truncating(self):
        directory = self.fresh("full-profile"); directory.mkdir()
        subprocess.run([str(self.generator), str(directory), "--full-profile"], check=True, capture_output=True)
        path = directory / "full-profile-240.json"
        self.assertLess(path.stat().st_size, 1_073_741_824)
        result = self.analyze(path)
        evaluation = result["evaluation"]
        self.assertEqual(evaluation["accounting"]["intendedFrames"], 101_040)
        self.assertEqual(evaluation["accounting"]["observedFrames"], 101_040)
        self.assertTrue(evaluation["prescribedWindowComplete"])
        self.assertGreaterEqual(evaluation["evaluatedCadenceSeconds"], 300)
        self.assertEqual(evaluation["plan"]["budgets"]["frameRecords"], 262_144)
        self.assertFalse(result["physical_acceptance_established"])
        original = path.read_bytes()
        formatted = self.format_capture(path)
        self.assertEqual(path.read_bytes(), original)
        self.assert_same_evaluation(result, self.analyze(formatted))


if __name__ == "__main__":
    unittest.main(verbosity=2)
