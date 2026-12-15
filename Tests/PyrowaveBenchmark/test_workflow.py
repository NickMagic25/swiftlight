from argparse import Namespace
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from test_reports import report as complete_report

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
sys.path.insert(0, str(SCRIPTS))
from pyrowave_benchmark import digest, run_probe, verify_build_manifest, verify_fixture, workload_options

spec = importlib.util.spec_from_file_location("benchmark_runner", SCRIPTS / "benchmark-pyrowave.py")
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


def options(**overrides):
    return Namespace(**({"profile": None, "fps": 60, "frames": 2, "warmup": 1, "depth": 8, "cadence": "paced"} | overrides))


def fixture(path, width=1920, height=1080, chroma444=False):
    path.write_bytes(((width - 1) | ((height - 1) << 14)).to_bytes(4, "little") +
                     (int(chroma444) << 26).to_bytes(4, "little"))


class WorkflowTests(unittest.TestCase):
    def test_actual_header_overrules_filename_and_rejects_wrong_named_workload(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "pretend-4k-444.bin"
            fixture(path)
            actual = verify_fixture(path, None)
            self.assertEqual((actual["width"], actual["height"], actual["chroma"]), (1920, 1080, "420"))
            args = options(profile="t1-uw44410-165", fps=None, depth=None, frames=None, warmup=None)
            profile = workload_options(args)
            self.assertEqual((args.fps, args.frames, args.depth), (165, 2400, 10))
            with self.assertRaises(ValueError): verify_fixture(path, profile)
            # Geometry alone is insufficient: a header-only same-size workload
            # cannot stand in for the expensive frozen reference payload.
            fixture(path, width=3440, height=1440, chroma444=True)
            self.assertEqual(verify_fixture(path, None)["bytes"], 8)
            with self.assertRaisesRegex(ValueError, "frozen named-profile reference"):
                verify_fixture(path, profile)
        with self.assertRaises(ValueError): workload_options(options(profile="t1-uw44410-165", fps=60))
        with self.assertRaises(ValueError): workload_options(options(fps=float("nan")))

    def test_changed_executable_cannot_reuse_frozen_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "probe"
            executable.write_bytes(b"first binary")
            manifest = {"executable_sha256": digest(executable)}
            verify_build_manifest(executable, manifest)
            executable.write_bytes(b"changed binary")
            with self.assertRaises(ValueError): verify_build_manifest(executable, manifest)

    def test_link_selection_uses_description_and_product_not_leftover_objects(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            link = root / "Objects.LinkFileList"
            linked = root / "CPyrowaveBridge.build/current.o"
            link.write_text(f"{linked}\n{root / 'Unrelated.build/main.o'}\n")
            # A stale object actually exists, but isn't a current link input.
            (root / "stale.swift.o").write_bytes(b"obsolete")
            current = root / "SwiftlightVideo.build/current.swift.o"
            self.assertEqual(runner.select_objects({"objects": [str(current)]}, link), [current, linked])

    def test_module_header_observation_follows_actual_umbrella_and_explicit_header(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); (root / "include").mkdir()
            header = root / "include/api.h"; header.write_text("typedef int real_api;")
            modulemap = root / "module.modulemap"
            modulemap.write_text('module Actual { umbrella "include" header "include/api.h" export * }')
            self.assertEqual(runner.module_headers([modulemap]), [header.resolve()])

    def test_failed_process_preserves_exact_command_exit_and_logs_without_metrics(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); executable = root / "probe"; executable.write_bytes(b"binary")
            source = root / "fixture.bin"; fixture(source)
            output = root / "attempt.json"
            with patch("pyrowave_benchmark.subprocess.run", return_value=subprocess.CompletedProcess([], 17, "partial stdout", "decode failure")):
                with self.assertRaisesRegex(ValueError, "probe failed"):
                    run_probe(executable, source, output, options(), None, {"executable_sha256": digest(executable)})
            invocation = json.loads(output.with_suffix(".invocation.json").read_text())
            self.assertEqual(invocation["exit_code"], 17)
            self.assertEqual(invocation["argv"], [str(executable.resolve()), str(source.resolve()), "60", "2", "1", "8", str(output.resolve()), "paced"])
            self.assertEqual(output.with_suffix(".stderr.log").read_text(), "decode failure")
            self.assertFalse(output.exists())
            self.assertNotIn("validation", invocation)

    def test_wrong_report_identity_is_rejected_without_overwriting_raw_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); executable = root / "probe"; executable.write_bytes(b"binary")
            source = root / "fixture.bin"; fixture(source)
            output = root / "attempt.json"
            raw = '{"executable_sha256": "wrong"}'
            def execute(*unused, **kwargs):
                output.write_text(raw)
                return subprocess.CompletedProcess([], 0, "", "")
            with patch("pyrowave_benchmark.subprocess.run", side_effect=execute):
                with self.assertRaisesRegex(ValueError, "binary identity"):
                    run_probe(executable, source, output, options(), None, {"executable_sha256": digest(executable)})
            invocation = json.loads(output.with_suffix(".invocation.json").read_text())
            self.assertEqual(invocation["validation"], "invalid")
            self.assertEqual(output.read_text(), raw)
            self.assertEqual(invocation["raw_report_sha256"], digest(output))
            self.assertEqual(output.with_suffix(".raw.json").read_text(), raw)
            self.assertEqual(invocation["raw_report_path"], str(output.with_suffix(".raw.json").resolve()))

    def test_success_retains_native_report_bytes_separately_from_augmented_output(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); executable = root / "probe"; executable.write_bytes(b"binary")
            source = root / "fixture.bin"; fixture(source)
            output = root / "attempt.json"
            value = complete_report()
            value.update(executable_sha256=digest(executable), fixture_sha256=digest(source), compressed_bytes=8)
            raw = ("\n" + json.dumps(value, separators=(",", ":")) + "\n\n").encode()
            def execute(*unused, **kwargs):
                output.write_bytes(raw)
                return subprocess.CompletedProcess([], 0, "", "")
            with patch("pyrowave_benchmark.subprocess.run", side_effect=execute):
                result = run_probe(executable, source, output, options(), None, {"executable_sha256": digest(executable)})
            raw_path = output.with_suffix(".raw.json")
            self.assertTrue(raw_path.is_file(), "native raw bytes must survive augmented report serialization")
            self.assertEqual(raw_path.read_bytes(), raw)
            self.assertNotEqual(output.read_bytes(), raw)
            self.assertEqual(result["analysis"]["status"], "valid")
            invocation = json.loads(output.with_suffix(".invocation.json").read_text())
            self.assertEqual(invocation["raw_report_path"], str(raw_path.resolve()))
            self.assertEqual(invocation["raw_report_sha256"], digest(raw_path))
            self.assertNotEqual(invocation["raw_report_sha256"], digest(output))

    def test_any_existing_run_sidecar_prevents_retry_from_overwriting_failed_evidence(self):
        for suffix in (".invocation.json", ".stdout.log", ".stderr.log", ".raw.json"):
            with self.subTest(suffix=suffix), tempfile.TemporaryDirectory() as directory:
                root = Path(directory); executable = root / "probe"; executable.write_bytes(b"binary")
                source = root / "fixture.bin"; fixture(source)
                output = root / "attempt.json"
                prior = output.with_suffix(suffix); prior.write_bytes(b"prior failed-attempt evidence\n")
                self.assertFalse(output.exists())
                with patch("pyrowave_benchmark.subprocess.run", return_value=subprocess.CompletedProcess([], 17, "replacement stdout", "replacement stderr")) as execute:
                    with self.assertRaisesRegex(ValueError, "refusing to overwrite"):
                        run_probe(executable, source, output, options(), None, {"executable_sha256": digest(executable)})
                    execute.assert_not_called()
                self.assertEqual(prior.read_bytes(), b"prior failed-attempt evidence\n")


if __name__ == "__main__": unittest.main()
