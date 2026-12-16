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


class ManualClock:
    def __init__(self):
        self.now = 100.0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        if seconds < 0:
            raise AssertionError("negative observation sleep")
        self.now += seconds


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

    def imported_runner(self):
        spec = importlib.util.spec_from_file_location("native_stage_boundary_test", RUNNER)
        runner = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(runner)
        return runner

    def inert_arguments(self):
        return argparse.Namespace(
            record=str(self.record), stage="inert-boundary-test", timeout=5,
            grace=0.5, source=[], artifact=[],
            command=[sys.executable, "-c", "import time; time.sleep(30)"],
        )

    def invoke_with_outer_term_guard(self, runner, args):
        # If the runner regresses to installing its handler too late, this
        # sentinel makes that regression fail an assertion rather than kill unittest.
        escaped = []
        previous = signal.signal(signal.SIGTERM, lambda signum, _frame: escaped.append(signum))
        try:
            code = runner.run(args)
        finally:
            signal.signal(signal.SIGTERM, previous)
        self.assertEqual(escaped, [], "runner did not own the injected signal")
        return code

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

    def test_signal_between_real_spawn_and_popen_return_keeps_exact_child_owner(self):
        runner, spawned = self.imported_runner(), []
        real_popen = subprocess.Popen

        def spawn_then_interrupt(*args, **kwargs):
            child = real_popen(*args, **kwargs)
            spawned.append(child)
            self.runners.append(child)
            self.stage_groups.add(child.pid)
            os.kill(os.getpid(), signal.SIGTERM)
            return child

        with mock.patch.object(runner.subprocess, "Popen", side_effect=spawn_then_interrupt):
            code = self.invoke_with_outer_term_guard(runner, self.inert_arguments())
        record = json.loads(self.record.read_text())
        self.assertEqual(len(spawned), 1)
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "interrupted", record)
        self.assertEqual(record["signal"], signal.SIGTERM)
        self.assertEqual(record["pid"], spawned[0].pid)
        self.assertEqual(record["child_exit"], -signal.SIGTERM)
        self.assertEqual(spawned[0].poll(), record["child_exit"])
        self.assert_clean_leader(record)

    def test_signal_during_initial_receipt_write_survives_stale_temporary(self):
        runner = self.imported_runner()
        stale = self.record.with_suffix(".tmp")
        stale.write_bytes(b"preserved interrupted-write evidence\n")
        real_open = Path.open
        injected = []

        class InterruptingWrite:
            def __init__(self, file):
                self.file = file

            def __enter__(self):
                self.file.__enter__()
                return self

            def __exit__(self, *args):
                return self.file.__exit__(*args)

            def write(self, text):
                split = len(text) // 2
                first = self.file.write(text[:split])
                injected.append(signal.SIGTERM)
                os.kill(os.getpid(), signal.SIGTERM)
                return first + self.file.write(text[split:])

        def open_with_write_signal(path, *args, **kwargs):
            file = real_open(path, *args, **kwargs)
            mode = args[0] if args else kwargs.get("mode", "r")
            if path == self.record and mode == "x":
                return InterruptingWrite(file)
            return file

        with mock.patch.object(Path, "open", new=open_with_write_signal), \
                mock.patch.object(runner.subprocess, "Popen") as spawn:
            code = self.invoke_with_outer_term_guard(runner, self.inert_arguments())
            spawn.assert_not_called()
        record = json.loads(self.record.read_text())
        self.assertEqual(injected, [signal.SIGTERM])
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "interrupted", record)
        self.assertEqual(record["signal"], signal.SIGTERM)
        self.assertIsNone(record["child_exit"])
        self.assertIsNone(record["cleanup"]["leader_reaped"])
        self.assertIsNone(record["cleanup"]["process_group_gone"])
        self.assertIn("finished_at", record)
        self.assertEqual(stale.read_bytes(), b"preserved interrupted-write evidence\n")
        self.assertEqual(list(self.work.glob(".stage.json.*.tmp")), [])

    def test_signal_during_active_pid_receipt_write_keeps_owner_and_terminal_record(self):
        runner = self.imported_runner()
        stale = self.record.with_suffix(".tmp")
        stale.write_bytes(b"unrelated stale temporary evidence\n")
        real_temporary = tempfile.NamedTemporaryFile
        injected_pids, temporary_paths, escaped = [], [], []

        class InterruptingTemporaryWrite:
            def __init__(self, file):
                self.file = file
                temporary_paths.append(Path(file.name))

            def __getattr__(self, name):
                return getattr(self.file, name)

            def __enter__(self):
                self.file.__enter__()
                return self

            def __exit__(self, *args):
                return self.file.__exit__(*args)

            def write(self, text):
                payload = json.loads(text)
                if payload["outcome"] == "running" and payload.get("pid") and not injected_pids:
                    injected_pids.append(payload["pid"])
                    owner.stage_groups.add(payload["pid"])
                    split = len(text) // 2
                    first = self.file.write(text[:split])
                    self.file.flush()
                    os.kill(os.getpid(), signal.SIGTERM)
                    return first + self.file.write(text[split:])
                return self.file.write(text)

        def temporary_with_signal(*args, **kwargs):
            return InterruptingTemporaryWrite(real_temporary(*args, **kwargs))

        owner = self
        saved_handlers = {sig: signal.getsignal(sig) for sig in (signal.SIGINT, signal.SIGTERM)}
        signal.signal(signal.SIGTERM, lambda signum, _frame: escaped.append(signum))
        expected_handlers = {sig: signal.getsignal(sig) for sig in saved_handlers}
        try:
            with mock.patch.object(runner.tempfile, "NamedTemporaryFile", side_effect=temporary_with_signal):
                code = runner.run(self.inert_arguments())
            restored_handlers = {sig: signal.getsignal(sig) for sig in saved_handlers}
        finally:
            for sig, handler in saved_handlers.items():
                signal.signal(sig, handler)
        record = json.loads(self.record.read_text())
        self.assertEqual(escaped, [], "runner did not own the active-write signal")
        self.assertEqual(restored_handlers, expected_handlers)
        self.assertEqual(injected_pids, [record["pid"]])
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "interrupted", record)
        self.assertEqual(record["signal"], signal.SIGTERM)
        self.assertEqual(record["child_exit"], -signal.SIGTERM)
        self.assertIn("finished_at", record)
        self.assert_clean_leader(record)
        with self.assertRaises(ProcessLookupError):
            os.kill(record["pid"], 0)
        self.assertGreaterEqual(len(temporary_paths), 2)
        self.assertTrue(all(not path.exists() for path in temporary_paths))
        self.assertEqual(stale.read_bytes(), b"unrelated stale temporary evidence\n")
        self.assertEqual(set(self.work.glob("*.tmp")), {stale})

    def test_group_signal_evidence_survives_later_group_query_denial(self):
        runner, delivered = self.imported_runner(), []
        real_group_exists, real_killpg = runner.group_exists, os.killpg

        def signal_group(pgid, signum):
            result = real_killpg(pgid, signum)
            if signum in (signal.SIGTERM, signal.SIGKILL):
                delivered.append(signum)
            return result

        def query_until_signal(pgid):
            if delivered:
                raise PermissionError(errno.EPERM, "test-only denial after accepted group signal")
            return real_group_exists(pgid)

        args = self.inert_arguments()
        args.timeout = 0.2
        with mock.patch.object(runner, "group_exists", side_effect=query_until_signal), \
                mock.patch.object(runner.os, "killpg", side_effect=signal_group):
            code = runner.run(args)
        record = json.loads(self.record.read_text())
        self.stage_groups.add(record["pid"])
        self.assertEqual(delivered, [signal.SIGTERM])
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "cleanup_incomplete", record)
        self.assertEqual(record["outcome_before_cleanup_failure"], "timeout")
        self.assertTrue(record["cleanup"]["term_sent"], record)
        self.assertTrue(record["cleanup"]["group_term_sent"], record)
        self.assertFalse(record["cleanup"]["group_kill_sent"], record)
        self.assertTrue(record["cleanup"]["leader_reaped"], record)
        self.assertFalse(record["cleanup"]["process_group_gone"], record)
        self.assertEqual(record["cleanup"]["error_type"], "PermissionError")
        self.assertEqual(record["cleanup"]["error_errno"], errno.EPERM)
        self.assertEqual(record["child_exit"], -signal.SIGTERM)
        with self.assertRaises(ProcessLookupError):
            os.kill(record["pid"], 0)

    def test_group_wait_retries_transient_query_denial_then_confirms_absence(self):
        runner, clock = self.imported_runner(), ManualClock()
        process = mock.Mock(pid=12345)
        result = runner.cleanup_state()
        deadline = clock.now + 0.05
        with mock.patch.object(runner, "group_exists", side_effect=[PermissionError(errno.EPERM, "inert query denial"), False]), \
                mock.patch.object(runner.time, "monotonic", side_effect=clock.monotonic), \
                mock.patch.object(runner.time, "sleep", side_effect=clock.sleep):
            gone = runner.wait_for_group(process, deadline, result)
        self.assertTrue(gone)
        self.assertEqual(result["group_query_denials"], 1)
        self.assertEqual(result["last_group_query_error_errno"], errno.EPERM)
        self.assertGreaterEqual(process.poll.call_count, 2)
        self.assertLessEqual(clock.now, deadline + 1e-9)

    def test_group_wait_persistent_query_denial_exhausts_same_absolute_deadline(self):
        runner, clock = self.imported_runner(), ManualClock()
        process = mock.Mock(pid=12345)
        result = runner.cleanup_state()
        deadline = clock.now + 0.05
        with mock.patch.object(runner, "group_exists", side_effect=PermissionError(errno.EPERM, "persistent inert denial")), \
                mock.patch.object(runner.time, "monotonic", side_effect=clock.monotonic), \
                mock.patch.object(runner.time, "sleep", side_effect=clock.sleep):
            with self.assertRaises(PermissionError) as failure:
                runner.wait_for_group(process, deadline, result)
        self.assertEqual(failure.exception.errno, errno.EPERM)
        self.assertGreaterEqual(result["group_query_denials"], 2)
        self.assertEqual(result["last_group_query_error_errno"], errno.EPERM)
        self.assertFalse(result["process_group_gone"])
        self.assertGreaterEqual(clock.now, deadline)
        self.assertLessEqual(clock.now, deadline + 1e-9)

    def test_success_tolerates_one_post_exit_query_denial_before_confirmed_absence(self):
        runner, injected = self.imported_runner(), []
        real_group_exists = runner.group_exists

        def deny_once(pgid):
            if not injected:
                injected.append(pgid)
                raise PermissionError(errno.EPERM, "one post-exit denial")
            return real_group_exists(pgid)

        args = self.inert_arguments()
        args.command = [sys.executable, "-c", "pass"]
        with mock.patch.object(runner, "group_exists", side_effect=deny_once):
            code = runner.run(args)
        record = json.loads(self.record.read_text())
        self.stage_groups.add(record["pid"])
        self.assertEqual(injected, [record["pid"]])
        self.assertEqual(code, 0)
        self.assertEqual(record["outcome"], "passed", record)
        self.assertEqual(record["cleanup"]["group_query_denials"], 1)
        self.assertEqual(record["cleanup"]["last_group_query_error_errno"], errno.EPERM)
        self.assertFalse(record["cleanup"]["term_sent"])
        self.assertNotIn("error_type", record["cleanup"])
        self.assert_clean_leader(record)

    def test_timeout_tolerates_transient_pre_signal_query_denial(self):
        runner, injected = self.imported_runner(), []
        real_group_exists = runner.group_exists

        def deny_once(pgid):
            if not injected:
                injected.append(pgid)
                raise PermissionError(errno.EPERM, "one pre-signal denial")
            return real_group_exists(pgid)

        args = self.inert_arguments()
        args.timeout, args.grace = 0.1, 1
        with mock.patch.object(runner, "group_exists", side_effect=deny_once):
            code = runner.run(args)
        record = json.loads(self.record.read_text())
        self.stage_groups.add(record["pid"])
        self.assertEqual(injected, [record["pid"]])
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "timeout", record)
        self.assertTrue(record["cleanup"]["group_term_sent"])
        self.assertGreaterEqual(record["cleanup"]["group_query_denials"], 1)
        self.assertNotIn("error_type", record["cleanup"])
        self.assert_clean_leader(record)

    def test_timeout_tolerates_query_denial_after_real_group_term(self):
        runner, delivered, injected = self.imported_runner(), [], []
        real_group_exists, real_killpg = runner.group_exists, os.killpg

        def signal_group(pgid, signum):
            result = real_killpg(pgid, signum)
            if signum in (signal.SIGTERM, signal.SIGKILL):
                delivered.append(signum)
            return result

        def deny_once_after_signal(pgid):
            if delivered and not injected:
                injected.append(pgid)
                raise PermissionError(errno.EPERM, "one exiting-group denial")
            return real_group_exists(pgid)

        args = self.inert_arguments()
        args.timeout, args.grace = 0.1, 1
        with mock.patch.object(runner, "group_exists", side_effect=deny_once_after_signal), \
                mock.patch.object(runner.os, "killpg", side_effect=signal_group):
            code = runner.run(args)
        record = json.loads(self.record.read_text())
        self.stage_groups.add(record["pid"])
        self.assertEqual(delivered, [signal.SIGTERM])
        self.assertEqual(injected, [record["pid"]])
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "timeout", record)
        self.assertTrue(record["cleanup"]["term_sent"])
        self.assertTrue(record["cleanup"]["group_term_sent"])
        self.assertGreaterEqual(record["cleanup"]["group_query_denials"], 1)
        self.assertNotIn("error_type", record["cleanup"])
        self.assert_clean_leader(record)

    def test_denied_group_signal_is_not_retried_as_a_query_or_claimed_clean(self):
        runner, denied = self.imported_runner(), []
        real_killpg = os.killpg

        def deny_delivery(pgid, signum):
            if signum:
                denied.append(signum)
                raise PermissionError(errno.EPERM, "inert signal delivery denied")
            return real_killpg(pgid, signum)

        args = self.inert_arguments()
        args.timeout, args.grace = 0.1, 1
        with mock.patch.object(runner.os, "killpg", side_effect=deny_delivery):
            code = runner.run(args)
        record = json.loads(self.record.read_text())
        self.stage_groups.add(record["pid"])
        self.assertEqual(denied, [signal.SIGTERM])
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "cleanup_incomplete", record)
        self.assertEqual(record["outcome_before_cleanup_failure"], "timeout")
        self.assertFalse(record["cleanup"]["process_group_gone"])
        self.assertFalse(record["cleanup"]["group_term_sent"])
        self.assertFalse(record["cleanup"]["group_kill_sent"])
        self.assertTrue(record["cleanup"]["leader_term_sent"])
        self.assertTrue(record["cleanup"]["term_sent"])
        self.assertTrue(record["cleanup"]["leader_reaped"])
        self.assertEqual(record["cleanup"]["group_query_denials"], 0)
        self.assertEqual(record["cleanup"]["error_type"], "PermissionError")
        self.assertEqual(record["cleanup"]["error_errno"], errno.EPERM)
        with self.assertRaises(ProcessLookupError):
            os.kill(record["pid"], 0)

    def test_failure_console_keeps_last_lines_from_both_complete_side_logs(self):
        child = self.script(
            "import sys\n"
            "print('OMITTED-STDOUT-HEAD')\n"
            "print('OMITTED-STDERR-HEAD', file=sys.stderr)\n"
            "for index in range(160):\n"
            "    print(f'OUT-LINE-{index:03d}-' + 'x' * 200)\n"
            "    print(f'ERR-LINE-{index:03d}-' + 'y' * 200, file=sys.stderr)\n"
            "print('STDOUT-FINAL-LINE')\n"
            "print('STDERR-FINAL-LINE', file=sys.stderr)\n"
            "raise SystemExit(7)\n")
        code, record, stdout, stderr = self.finish(self.start([sys.executable, child]))
        console = stdout + stderr
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "failed")
        for prefix, ending, omitted in (("OUT-LINE-", "STDOUT-FINAL-LINE", "OMITTED-STDOUT-HEAD"),
                                         ("ERR-LINE-", "STDERR-FINAL-LINE", "OMITTED-STDERR-HEAD")):
            self.assertIn(prefix + "159-", console)
            self.assertIn(ending, console)
            self.assertNotIn(prefix + "000-", console)
            self.assertNotIn(omitted, console)
            self.assertLessEqual(sum(line.startswith(prefix) for line in console.splitlines()), 40)
        self.assertLessEqual(len(console.encode()), 2 * 16384 + 4096)
        for suffix, field in ((".stdout.log", "stdout_sha256"), (".stderr.log", "stderr_sha256")):
            contents = self.record.with_suffix(suffix).read_bytes()
            self.assertGreater(len(contents), 16384)
            self.assertEqual(record[field], hashlib.sha256(contents).hexdigest())

    def test_failure_console_bounds_even_single_oversized_lines(self):
        child = self.script(
            "import sys\n"
            "print('OMITTED-OUT-START-' + 'O' * 200000 + '-OUT-END')\n"
            "print('OMITTED-ERR-START-' + 'E' * 200000 + '-ERR-END', file=sys.stderr)\n"
            "raise SystemExit(8)\n")
        code, record, stdout, stderr = self.finish(self.start([sys.executable, child]))
        console = stdout + stderr
        self.assertNotEqual(code, 0)
        self.assertEqual(record["outcome"], "failed")
        self.assertIn("-OUT-END", console)
        self.assertIn("-ERR-END", console)
        self.assertNotIn("OMITTED-OUT-START-", console)
        self.assertNotIn("OMITTED-ERR-START-", console)
        self.assertLessEqual(len(console.encode()), 2 * 16384 + 4096)
        for suffix, field in ((".stdout.log", "stdout_sha256"), (".stderr.log", "stderr_sha256")):
            contents = self.record.with_suffix(suffix).read_bytes()
            self.assertGreater(len(contents), 200000)
            self.assertEqual(record[field], hashlib.sha256(contents).hexdigest())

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
