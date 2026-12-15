#!/usr/bin/env python3
"""CPU-only preparation behavior tests; build tools are scripted collaborators."""
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
spec = importlib.util.spec_from_file_location("prepare_capture", ROOT / "scripts/prepare-pacing-capture.py")
prepare = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prepare)


class CapturePreparationTests(unittest.TestCase):
    def test_existing_destination_is_refused_before_tools_or_overwrite(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "existing"
            output.mkdir()
            sentinel = output / "sentinel"
            sentinel.write_bytes(b"retain")
            with patch.object(prepare, "execute") as execute:
                with self.assertRaises(FileExistsError):
                    prepare.prepare(output, "macosx")
                execute.assert_not_called()
            self.assertEqual(sentinel.read_bytes(), b"retain")

    def test_command_is_primary_optimized_unsigned_and_never_runs_app(self):
        for sdk in prepare.SDK_PLATFORMS:
            command = prepare.build_command(Path("new-output/private-build"), sdk, "arm64")
            self.assertIn("Swiftlight.xcodeproj", command)
            self.assertIn("Release", command)
            self.assertIn("-destination", command)
            self.assertNotIn("-arch", command)
            self.assertIn("ARCHS=arm64", command)
            self.assertIn("SWIFT_OPTIMIZATION_LEVEL=-O", command)
            self.assertIn("CODE_SIGNING_ALLOWED=NO", command)
            self.assertIn("DEVELOPMENT_TEAM=", command)
            self.assertIn("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) SWIFTLIGHT_BENCHMARK_CAPTURE", command)
            self.assertFalse(any(word in command for word in ("open", "install", "launch", "codesign", "security")))
        control = prepare.build_command(Path("new-output/private-build"), "macosx", "arm64", False)
        self.assertIn("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited)", control)
        self.assertNotIn("-arch", control)
        self.assertIn("ARCHS=arm64", control)
        self.assertFalse(any("BENCHMARK_CAPTURE" in word for word in control))

    def test_settings_reject_debug_unoptimized_signed_or_missing_macro(self):
        good = {"CONFIGURATION": "Release", "SWIFT_COMPILATION_MODE": "wholemodule",
                "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "SWIFTLIGHT_BENCHMARK_CAPTURE",
                "SWIFT_OPTIMIZATION_LEVEL": "-O", "CODE_SIGNING_ALLOWED": "NO"}
        prepare.validate_settings(good, True)
        for changed in [{"SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG SWIFTLIGHT_BENCHMARK_CAPTURE"},
                        {"SWIFT_ACTIVE_COMPILATION_CONDITIONS": ""},
                        {"SWIFT_OPTIMIZATION_LEVEL": "-Onone"}, {"CODE_SIGNING_ALLOWED": "YES"},
                        {"CONFIGURATION": "Debug"}, {"SWIFT_COMPILATION_MODE": "singlefile"}]:
            with self.assertRaises(ValueError):
                prepare.validate_settings(dict(good, **changed), True)
        with self.assertRaises(ValueError):
            prepare.validate_settings(good, False)

    def test_success_records_actual_bytes_and_keeps_raw_logs_private(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            root = base / "source"
            root.mkdir()
            output = base / "new-output"
            built = base / "products/Swiftlight.app/Contents/MacOS"
            built.mkdir(parents=True)
            (built / "Swiftlight").write_bytes(b"actual-scripted-executable")
            settings = {"CONFIGURATION": "Release", "SWIFT_COMPILATION_MODE": "wholemodule",
                        "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "SWIFTLIGHT_BENCHMARK_CAPTURE",
                        "SWIFT_OPTIMIZATION_LEVEL": "-O", "CODE_SIGNING_ALLOWED": "NO",
                        "TARGET_BUILD_DIR": str(base / "products"), "FULL_PRODUCT_NAME": "Swiftlight.app",
                        "EXECUTABLE_PATH": "Swiftlight.app/Contents/MacOS/Swiftlight", "MACOSX_DEPLOYMENT_TARGET": "26.0"}
            commands = []
            def execute(command, *, log=None, root=None):
                commands.append(command)
                if log is not None:
                    log.write_text("private tool output")
                if "-showBuildSettings" in command:
                    return json.dumps([{"target": "Swiftlight", "buildSettings": settings}])
                if command[-2:] == ["rev-parse", "HEAD"]:
                    return "a" * 40
                if "-archs" in command:
                    return "arm64"
                if "otool" in command:
                    return str(output / "Swiftlight.app/Contents/MacOS/Swiftlight") + ":\n\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)"
                return "scripted-tool-identity"
            with patch.object(prepare, "execute", execute), patch.object(prepare, "source_manifest", return_value={"Sources/A.swift": "b" * 64}), \
                    patch.object(prepare, "native_inputs", return_value={"libcrypto.a": "c" * 64}), patch.object(prepare.platform, "machine", return_value="arm64"):
                manifest = prepare.prepare(output, "macosx", skip_bootstrap=True, root=root)
            executable = output / manifest["executable"]
            self.assertEqual(manifest["executable_sha256"], prepare.digest(executable))
            self.assertEqual(manifest["source_manifest_sha256"], prepare.digest(output / "source-manifest.json"))
            self.assertEqual(manifest["architectures"], ["arm64"])
            self.assertEqual(manifest["deployment_target"], "26.0")
            self.assertEqual(manifest["build_configuration"], "Release")
            self.assertEqual(manifest["swift_optimization_level"], "-O")
            self.assertEqual(manifest["swift_compilation_mode"], "wholemodule")
            self.assertFalse(manifest["launched"] or manifest["installed"] or manifest["capture_overhead_measured"])
            private_runs = list((root / ".build/pacing-capture-preparation").iterdir())
            self.assertEqual(len(private_runs), 1)
            self.assertTrue((private_runs[0] / "build.log").is_file())
            self.assertFalse((output / "private-build").exists())
            self.assertFalse((output / "build.log").exists())
            public = (output / "capture.json").read_text()
            self.assertNotIn(str(base), public)
            self.assertEqual(json.loads(public)["interface"], prepare.INTERFACE)

    def test_source_changes_during_build_cannot_publish_prepared_identity(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "source"
            output = Path(temporary) / "output"
            settings = {"CONFIGURATION": "Release", "SWIFT_COMPILATION_MODE": "wholemodule",
                        "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "SWIFTLIGHT_BENCHMARK_CAPTURE",
                        "SWIFT_OPTIMIZATION_LEVEL": "-O", "CODE_SIGNING_ALLOWED": "NO"}
            def execute(command, **kwargs):
                if "-showBuildSettings" in command:
                    return json.dumps([{"target": "Swiftlight", "buildSettings": settings}])
                return "scripted-identity"
            with patch.object(prepare, "execute", execute), patch.object(prepare, "source_manifest", side_effect=[{"A.swift": "a" * 64}, {"A.swift": "b" * 64}]), \
                    patch.object(prepare, "native_inputs", return_value={"libcrypto.a": "c" * 64}), patch.object(prepare.platform, "machine", return_value="arm64"):
                with self.assertRaisesRegex(ValueError, "buildInputsChangedDuringPreparation"):
                    prepare.prepare(output, "macosx", skip_bootstrap=True, root=root)
            self.assertEqual(json.loads((output / "failure.json").read_text())["stage"], "build")
            self.assertFalse((output / "capture.json").exists())

    def test_build_failure_is_retained_and_cannot_look_prepared(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "failed"
            with patch.object(prepare, "execute", side_effect=subprocess.CalledProcessError(9, ["bootstrap"])):
                with self.assertRaises(subprocess.CalledProcessError):
                    prepare.prepare(output, "macosx", root=Path(temporary) / "source")
            failure = json.loads((output / "failure.json").read_text())
            self.assertEqual(failure["status"], "failed")
            self.assertEqual(failure["stage"], "bootstrap")
            self.assertEqual(failure["exit_code"], 9)
            self.assertFalse((output / "capture.json").exists())


if __name__ == "__main__":
    unittest.main()
