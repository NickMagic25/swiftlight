"""CLI tests using inert Python children, never native validation inputs."""

import argparse
import errno
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


REPO = Path(__file__).resolve().parents[2]
RUNNER = REPO / "scripts" / "run-native-stage.py"


@unittest.skipUnless(os.name == "posix", "the runner owns POSIX process groups")
class NativeStageRunnerTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="swiftlight-native-runner-")
        self.work = Path(self.temporary.name).resolve()
        self.record = self.work / "stage.json"
        self.runners = []
        self.stage_groups = set()

    def tearDown(self):
        # Failure of an expectation must not leave the test's inert children alive.
        for process in self.runners:
            if process.poll() is None:
                process.terminate()
                try:
                    process.communicate(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.communicate(timeout=3)
        for pgid in self.stage_groups:
            try:
                os.killpg(pgid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        self.temporary.cleanup()

    def script(self, body, name="child.py"):
        path = self.work / name
        path.write_text(body)
        return path

    def start(self, command, *, timeout=3, grace=0.5, extra=()):
        argv = [sys.executable, str(RUNNER), "--record", str(self.record),
                "--stage", "inert-test", f"--timeout={timeout}", f"--grace={grace}",
                *extra, "--", *map(str, command)]
        process = subprocess.Popen(argv, cwd=self.work, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   text=True, start_new_session=True)
        self.runners.append(process)
        return process

    def finish(self, process):
        stdout, stderr = process.communicate(timeout=10)
        record = json.loads(self.record.read_text()) if self.record.exists() else None
        if record and record.get("pid"):
            self.stage_groups.add(record["pid"])
        return process.returncode, record, stdout, stderr

    def wait_for_marker(self, marker, process):
        deadline = time.monotonic() + 4
        while not marker.exists():
            if process.poll() is not None:
                stdout, stderr = process.communicate()
                self.fail(f"runner exited before child readiness: {stdout!r} {stderr!r}")
            if time.monotonic() >= deadline:
                self.fail("inert child did not announce readiness")
            time.sleep(0.02)
        identity = json.loads(marker.read_text())
        self.stage_groups.add(identity["pgid"])
        return identity

    def assert_clean_leader(self, record):
        self.assertTrue(record["cleanup"]["leader_reaped"], record)
        self.assertTrue(record["cleanup"]["process_group_gone"], record)
        with self.assertRaises(ProcessLookupError):
            os.killpg(record["pid"], 0)

    def test_success_keeps_streams_and_content_identities(self):
        artifact = self.work / "artifact.txt"
        child = self.script(
            "from pathlib import Path\nimport sys\n"
            "print('ordinary stdout')\nprint('ordinary stderr', file=sys.stderr)\n"
            f"Path({str(artifact)!r}).write_text('owned artifact')\n")
        code, record, _, _ = self.finish(self.start(
            [sys.executable, child], extra=["--source", str(child),
                                           "--artifact", str(artifact)]))
        self.assertEqual(code, 0)
        self.assertEqual(record["outcome"], "passed")
        self.assertEqual(record["child_exit"], 0)
        self.assertEqual(record["runner_exit"], code)
        self.assertEqual(record["argv"], [sys.executable, str(child)])
        self.assertEqual(record["cwd"], str(self.work))
        self.assertIsNotNone(record["executable_sha256"])
        self.assertEqual(record["source_sha256"][str(child)],
                         hashlib.sha256(child.read_bytes()).hexdigest())
        self.assertEqual(record["artifact_sha256"][str(artifact)],
                         hashlib.sha256(artifact.read_bytes()).hexdigest())
        for suffix, expected, field in ((".stdout.log", b"ordinary stdout\n", "stdout_sha256"),
                                        (".stderr.log", b"ordinary stderr\n", "stderr_sha256")):
            contents = self.record.with_suffix(suffix).read_bytes()
            self.assertEqual(contents, expected)
            self.assertEqual(record[field], hashlib.sha256(contents).hexdigest())
        self.assertGreaterEqual(record["elapsed_seconds"], 0)
        self.assertIn("started_at", record)
        self.assertIn("finished_at", record)
        self.assert_clean_leader(record)

    def test_nonzero_child_is_failed_and_keeps_exact_exit(self):
        code, record, _, _ = self.finish(self.start(
            [sys.executable, "-c", "raise SystemExit(7)"]))
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "failed")
        self.assertEqual(record["child_exit"], 7)
        self.assertEqual(record["runner_exit"], code)
        self.assert_clean_leader(record)

    def test_missing_executable_has_terminal_setup_receipt(self):
        code, record, _, _ = self.finish(self.start([self.work / "not-an-executable"]))
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "setup_failed")
        self.assertEqual(record["error_type"], "FileNotFoundError")
        self.assertIsNone(record["child_exit"])
        self.assertEqual(record["runner_exit"], code)
        self.assertIsNone(record["cleanup"]["leader_reaped"])
        self.assertIsNone(record["cleanup"]["process_group_gone"])
        self.assertIn("finished_at", record)

    def test_timeout_stays_failure_when_term_handler_exits_zero(self):
        ready, terminated = self.work / "ready.json", self.work / "terminated.txt"
        child = self.script(
            "import json, os, signal, sys\nfrom pathlib import Path\n"
            "def terminate(_signal, _frame):\n"
            f"    Path({str(terminated)!r}).write_text('TERM handled')\n"
            "    sys.exit(0)\n"
            "signal.signal(signal.SIGTERM, terminate)\n"
            f"Path({str(ready)!r}).write_text(json.dumps({{'pid': os.getpid(), 'pgid': os.getpgrp()}}))\n"
            "while True: signal.pause()\n")
        process = self.start([sys.executable, child], timeout=1)
        self.wait_for_marker(ready, process)
        code, record, _, _ = self.finish(process)
        self.assertEqual(terminated.read_text(), "TERM handled")
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "timeout")
        self.assertEqual(record["child_exit"], 0)
        self.assertTrue(record["cleanup"]["term_sent"])
        self.assert_clean_leader(record)

    def test_sigterm_of_runner_records_interruption_and_reaps_child(self):
        ready = self.work / "ready.json"
        child = self.script(
            "import json, os, signal\nfrom pathlib import Path\n"
            f"Path({str(ready)!r}).write_text(json.dumps({{'pid': os.getpid(), 'pgid': os.getpgrp()}}))\n"
            "while True: signal.pause()\n")
        process = self.start([sys.executable, child], timeout=5)
        self.wait_for_marker(ready, process)
        process.send_signal(signal.SIGTERM)
        code, record, _, _ = self.finish(process)
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "interrupted", record)
        self.assertEqual(record["signal"], signal.SIGTERM)
        self.assertEqual(record["child_exit"], -signal.SIGTERM)
        self.assertTrue(record["cleanup"]["term_sent"])
        self.assert_clean_leader(record)

    def test_exited_leader_does_not_hide_term_resistant_descendant(self):
        ready = self.work / "descendant-ready.json"
        descendant = self.script(
            "import json, os, signal\nfrom pathlib import Path\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            f"Path({str(ready)!r}).write_text(json.dumps({{'pid': os.getpid(), 'pgid': os.getpgrp()}}))\n"
            "while True: signal.pause()\n", "descendant.py")
        leader = self.script(
            "from pathlib import Path\nimport subprocess, sys, time\n"
            f"subprocess.Popen([sys.executable, {str(descendant)!r}])\n"
            "deadline = time.monotonic() + 3\n"
            f"while not Path({str(ready)!r}).exists():\n"
            "    if time.monotonic() >= deadline: raise SystemExit(9)\n"
            "    time.sleep(0.01)\n"
            "raise SystemExit(0)\n")
        process = self.start([sys.executable, leader], timeout=5, grace=0.15)
        identity = self.wait_for_marker(ready, process)
        code, record, _, _ = self.finish(process)
        self.assertEqual(record["pid"], identity["pgid"])
        self.assertNotEqual(code, 0)
        self.assertEqual(record["child_exit"], 0)
        self.assertTrue(record["cleanup"]["leader_reaped"])
        self.assertTrue(record["cleanup"]["term_sent"])
        self.assertTrue(record["cleanup"]["kill_sent"])
        if record["cleanup"]["process_group_gone"]:
            self.assertEqual(record["outcome"], "descendants_remaining")
            with self.assertRaises(ProcessLookupError):
                os.killpg(identity["pgid"], 0)
        else:
            # Some systems retain orphan zombies beyond this bounded grace.
            # A truthful incomplete receipt is allowed, never a fabricated pass.
            self.assertEqual(record["outcome"], "cleanup_incomplete")
            self.assertEqual(record["outcome_before_cleanup_failure"], "descendants_remaining")

    def test_group_query_denial_reaps_leader_without_claiming_group_cleanup(self):
        spec = importlib.util.spec_from_file_location("native_stage_denial_test", RUNNER)
        runner = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(runner)
        args = argparse.Namespace(
            record=str(self.record), stage="injected-group-denial", timeout=0.2,
            grace=0.5, source=[], artifact=[],
            command=[sys.executable, "-c", "import time; time.sleep(30)"],
        )
        denial_text = "test-only group-query denial detail"
        with mock.patch.object(runner, "group_exists",
                               side_effect=PermissionError(errno.EPERM, denial_text)):
            code = runner.run(args)
        record = json.loads(self.record.read_text())
        self.stage_groups.add(record["pid"])
        self.assertNotEqual(code, 0)
        self.assertEqual(record["runner_exit"], code)
        self.assertEqual(record["outcome"], "cleanup_incomplete")
        self.assertEqual(record["outcome_before_cleanup_failure"], "timeout")
        self.assertEqual(record["child_exit"], -signal.SIGTERM)
        self.assertTrue(record["cleanup"]["leader_reaped"], record)
        self.assertTrue(record["cleanup"]["leader_term_sent"], record)
        self.assertFalse(record["cleanup"]["process_group_gone"])
        self.assertEqual(record["cleanup"]["error_type"], "PermissionError")
        self.assertEqual(record["cleanup"]["error_errno"], errno.EPERM)
        self.assertNotIn(denial_text, self.record.read_text())
        # The fallback's real direct-child effect is independently observable,
        # while the receipt still refuses to infer descendant cleanup.
        with self.assertRaises(ProcessLookupError):
            os.kill(record["pid"], 0)

    def test_existing_receipt_is_not_overwritten_or_executed(self):
        original = b'{"preserved": "prior result"}\n'
        self.record.write_bytes(original)
        marker = self.work / "must-not-run"
        process = self.start([sys.executable, "-c",
                              f"from pathlib import Path; Path({str(marker)!r}).touch()"])
        code, _, _, _ = self.finish(process)
        self.assertNotEqual(code, 0)
        self.assertEqual(self.record.read_bytes(), original)
        self.assertFalse(marker.exists())
        self.assertFalse(self.record.with_suffix(".stdout.log").exists())
        self.assertFalse(self.record.with_suffix(".stderr.log").exists())

    def test_existing_log_is_preserved_and_reported_as_setup_failure(self):
        log = self.record.with_suffix(".stdout.log")
        log.write_bytes(b"prior stdout\n")
        marker = self.work / "must-not-run"
        code, record, _, _ = self.finish(self.start(
            [sys.executable, "-c", f"from pathlib import Path; Path({str(marker)!r}).touch()"]))
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "setup_failed")
        self.assertEqual(record["error_type"], "FileExistsError")
        self.assertEqual(log.read_bytes(), b"prior stdout\n")
        self.assertFalse(marker.exists())

    def test_nonfinite_and_nonpositive_deadlines_rejected_before_execution(self):
        marker = self.work / "must-not-run"
        for option in ("timeout", "grace"):
            for value in ("nan", "NaN", "inf", "-inf", "0", "-1"):
                with self.subTest(option=option, value=value):
                    kwargs = {option: value}
                    code, record, _, stderr = self.finish(self.start(
                        [sys.executable, "-c",
                         f"from pathlib import Path; Path({str(marker)!r}).touch()"], **kwargs))
                    self.assertEqual(code, 2)
                    self.assertIsNone(record)
                    self.assertIn("finite positive seconds", stderr)
                    self.assertFalse(marker.exists())


if __name__ == "__main__":
    unittest.main()
