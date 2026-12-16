#!/usr/bin/env python3
"""Bound one native validation stage; never turn a timeout into success.

Children must remain in their inherited process group. This controls test-owned
processes, not daemons which deliberately detach into another session.
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time


def positive_seconds(value):
    seconds = float(value)
    if not math.isfinite(seconds) or seconds <= 0:
        raise argparse.ArgumentTypeError("expected finite positive seconds")
    return seconds


def utc_now():
    return datetime.now(timezone.utc).isoformat()


def digest(path):
    try:
        return hashlib.sha256(Path(path).read_bytes()).hexdigest()
    except OSError:
        return None


def group_exists(pgid):
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False


def observe_group(process, deadline, result):
    # A denied existence query is unknown, never absent or permission to signal.
    # macOS may briefly return EPERM while an owned child exits. Retry only this
    # observation, within the caller's existing phase budget.
    while True:
        process.poll()
        try:
            return group_exists(process.pid)
        except PermissionError as error:
            result["group_query_denials"] += 1
            result["last_group_query_error_errno"] = error.errno
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise
            time.sleep(min(0.02, remaining))


def wait_for_group(process, deadline, result):
    while True:
        if not observe_group(process, deadline, result):
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        time.sleep(min(0.02, remaining))


def cleanup_state():
    return {"term_sent": False, "kill_sent": False,
            "group_term_sent": False, "group_kill_sent": False,
            "leader_term_sent": False, "leader_kill_sent": False,
            "group_query_denials": 0, "last_group_query_error_errno": None,
            "group_observed_after_leader_exit": False,
            "leader_reaped": False, "process_group_gone": False}


def cleanup(process, grace, result):
    for signum, key in ((signal.SIGTERM, "term_sent"), (signal.SIGKILL, "kill_sent")):
        deadline = time.monotonic() + grace
        if not observe_group(process, deadline, result):
            result["process_group_gone"] = True
            break
        if process.returncode is not None:
            result["group_observed_after_leader_exit"] = True
        try:
            # Signal denial is not an observation: never retry it as a query.
            os.killpg(process.pid, signum)
            result[key] = True
            result["group_" + key] = True
        except ProcessLookupError:
            result["process_group_gone"] = not observe_group(process, deadline, result)
            break
        if wait_for_group(process, deadline, result):
            result["process_group_gone"] = True
            break
    process.poll()
    result["leader_reaped"] = process.returncode is not None
    return result


def cleanup_leader_after_error(process, grace, error, result):
    # A sandbox may deny group queries/signals. Still bound/reap the direct child
    # where permitted, but never claim this establishes descendant cleanup.
    result.update(error_type=type(error).__name__, error_errno=error.errno,
                  process_group_gone=False)
    for signum, key in ((signal.SIGTERM, "leader_term_sent"), (signal.SIGKILL, "leader_kill_sent")):
        try:
            process.poll()
            if process.returncode is not None:
                break
            os.kill(process.pid, signum)
            result[key] = True
            result[key.removeprefix("leader_")] = True
            process.wait(timeout=grace)
            break
        except subprocess.TimeoutExpired:
            continue
        except OSError as leader_error:
            result["leader_error_type"] = type(leader_error).__name__
            result["leader_error_errno"] = leader_error.errno
    process.poll()
    result["leader_reaped"] = process.returncode is not None
    return result


def update_record(path, record):
    # A prior interrupted write cannot reserve this invocation's temporary name.
    # Only this write's temporary is removed, including on a partial-write error.
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent,
                                         prefix="." + path.name + ".", suffix=".tmp",
                                         delete=False) as output:
            temporary = Path(output.name)
            output.write(json.dumps(record, indent=2) + "\n")
        temporary.replace(path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def failure_tail(path, stream):
    # Keep assertion/compiler diagnostics in CI without dumping the environment
    # or unbounded child output. Side logs retain the complete owned stream.
    try:
        with path.open("rb") as source:
            source.seek(0, os.SEEK_END)
            source.seek(max(0, source.tell() - 16384))
            lines = source.read(16384).decode("utf-8", errors="replace").splitlines()[-40:]
        if lines:
            print(f"native stage failure {stream} tail (max16384 bytes/40lines):", file=sys.stderr)
            print("\n".join(lines), file=sys.stderr, flush=True)
    except OSError:
        print(f"native stage failure {stream} log unavailable", file=sys.stderr)


def run(args):
    record_path = Path(args.record)
    stdout_path = record_path.with_suffix(".stdout.log")
    stderr_path = record_path.with_suffix(".stderr.log")
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        raise ValueError("a command is required")
    executable = shutil.which(command[0])
    record = {
        "schema": "swiftlight.native-stage/1", "stage": args.stage,
        "argv": command, "cwd": str(Path.cwd()), "started_at": utc_now(),
        "timeout_seconds": args.timeout, "cleanup_grace_seconds": args.grace,
        "outcome": "running", "child_exit": None, "runner_exit": None,
        "cleanup": cleanup_state(),
        "executable_sha256": digest(executable) if executable else None,
        "source_sha256": {path: digest(path) for path in args.source},
    }
    started = time.monotonic()
    process = None
    record_owned = False
    owned_logs = set()
    pending_signal = None

    def note_interruption(signum, _frame):
        # Never raise between Popen's fork and assignment of its returned owner,
        # or in the middle of an atomic receipt write. The wait loop observes it.
        nonlocal pending_signal
        if pending_signal is None:
            pending_signal = signum

    previous_handlers = {sig: signal.signal(sig, note_interruption) for sig in (signal.SIGINT, signal.SIGTERM)}
    try:
        # Refuse overwrite, including logs; an old PASS must not become this run's result.
        with record_path.open("x") as initial:
            record_owned = True
            initial.write(json.dumps(record, indent=2) + "\n")
        print(f"native stage {args.stage}: started; receipt {record_path}", file=sys.stderr, flush=True)
        if pending_signal is None:
            with stdout_path.open("xb") as output:
                owned_logs.add(stdout_path)
                with stderr_path.open("xb") as errors:
                    owned_logs.add(stderr_path)
                    process = subprocess.Popen(command, stdin=subprocess.DEVNULL,
                                               stdout=output, stderr=errors, start_new_session=True)
                    record["pid"] = process.pid
                    update_record(record_path, record)
                    while True:
                        if pending_signal is not None:
                            record["outcome"] = "interrupted"
                            break
                        remaining = args.timeout - (time.monotonic() - started)
                        if remaining <= 0:
                            record["outcome"] = "timeout"
                            break
                        try:
                            process.wait(timeout=min(0.05, remaining))
                        except subprocess.TimeoutExpired:
                            continue
                        record["outcome"] = "passed" if process.returncode == 0 else "failed"
                        break
    except OSError as error:
        record["outcome"] = "setup_failed" if process is None else "runner_failed"
        record["error_type"] = type(error).__name__
    finally:
        # A second signal must not interrupt bounded termination/receipt writing.
        for sig in previous_handlers:
            signal.signal(sig, signal.SIG_IGN)
        try:
            if pending_signal is not None:
                record["signal"] = pending_signal
                if record["outcome"] != "timeout":
                    record["outcome"] = "interrupted"
            if process:
                try:
                    cleanup(process, args.grace, record["cleanup"])
                except OSError as error:
                    cleanup_leader_after_error(process, args.grace, error, record["cleanup"])
                record["child_exit"] = process.returncode
                if record["outcome"] in ("passed", "failed") and record["cleanup"]["group_observed_after_leader_exit"]:
                    record["outcome"] = "descendants_remaining"
            else:
                record["cleanup"].update(leader_reaped=None, process_group_gone=None)
            cleanup_ok = process is None or (record["cleanup"].get("leader_reaped") and
                                             record["cleanup"].get("process_group_gone"))
            if not cleanup_ok:
                record["outcome_before_cleanup_failure"] = record["outcome"]
                record["outcome"] = "cleanup_incomplete"
            record["runner_exit"] = 0 if record["outcome"] == "passed" and cleanup_ok else 1
            record["finished_at"] = utc_now()
            record["elapsed_seconds"] = time.monotonic() - started
            record["stdout_sha256"] = digest(stdout_path) if stdout_path in owned_logs else None
            record["stderr_sha256"] = digest(stderr_path) if stderr_path in owned_logs else None
            record["artifact_sha256"] = {path: digest(path) for path in args.artifact}
            if record_owned:
                update_record(record_path, record)
        finally:
            for sig, handler in previous_handlers.items():
                signal.signal(sig, handler)
    print(f"native stage {args.stage}: {record['outcome']}; child exit {record['child_exit']}; "
          f"group gone {record['cleanup'].get('process_group_gone')}", file=sys.stderr, flush=True)
    if record["runner_exit"] != 0:
        for path, stream in ((stderr_path, "stderr"), (stdout_path, "stdout")):
            if path in owned_logs:
                failure_tail(path, stream)
    return record["runner_exit"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--record", required=True)
    parser.add_argument("--stage", required=True)
    parser.add_argument("--timeout", type=positive_seconds, default=180)
    parser.add_argument("--grace", type=positive_seconds, default=5)
    parser.add_argument("--source", action="append", default=[])
    parser.add_argument("--artifact", action="append", default=[])
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    try:
        return run(args)
    except (OSError, ValueError) as error:
        print(f"native stage runner failed: {type(error).__name__}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
