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


def wait_for_group(process, seconds):
    deadline = time.monotonic() + seconds
    while True:
        process.poll()  # Reap the leader before testing group disappearance.
        if not group_exists(process.pid):
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.02)


def cleanup(process, grace):
    result = {"term_sent": False, "kill_sent": False,
              "leader_reaped": False, "process_group_gone": False}
    for signum, key in ((signal.SIGTERM, "term_sent"), (signal.SIGKILL, "kill_sent")):
        process.poll()
        if not group_exists(process.pid):
            break
        try:
            os.killpg(process.pid, signum)
            result[key] = True
        except ProcessLookupError:
            break
        if wait_for_group(process, grace):
            break
    process.poll()
    result["leader_reaped"] = process.returncode is not None
    result["process_group_gone"] = not group_exists(process.pid)
    return result


def cleanup_leader_after_error(process, grace, error):
    # A sandbox may deny group queries/signals. Still bound/reap the direct child
    # where permitted, but never claim this establishes descendant cleanup.
    result = {"error_type": type(error).__name__, "error_errno": error.errno,
              "term_sent": False, "kill_sent": False,
              "leader_reaped": False, "process_group_gone": False}
    for signum, key in ((signal.SIGTERM, "leader_term_sent"), (signal.SIGKILL, "leader_kill_sent")):
        try:
            process.poll()
            if process.returncode is not None:
                break
            process.send_signal(signum)
            result[key] = True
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


class Interrupted(Exception):
    def __init__(self, signum):
        self.signum = signum


def interrupted(signum, _frame):
    raise Interrupted(signum)


def update_record(path, record):
    temporary = path.with_suffix(".tmp")
    with temporary.open("x") as output:
        output.write(json.dumps(record, indent=2) + "\n")
    temporary.replace(path)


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
        "executable_sha256": digest(executable) if executable else None,
        "source_sha256": {path: digest(path) for path in args.source},
    }
    # Refuse overwrite, including logs; an old PASS must not become this run's result.
    with record_path.open("x") as initial:
        initial.write(json.dumps(record, indent=2) + "\n")
    started = time.monotonic()
    process = None
    print(f"native stage {args.stage}: started; receipt {record_path}", file=sys.stderr, flush=True)
    previous_handlers = {sig: signal.signal(sig, interrupted) for sig in (signal.SIGINT, signal.SIGTERM)}
    try:
        with stdout_path.open("xb") as output, stderr_path.open("xb") as errors:
            process = subprocess.Popen(command, stdin=subprocess.DEVNULL,
                                       stdout=output, stderr=errors, start_new_session=True)
            record["pid"] = process.pid
            update_record(record_path, record)
            try:
                process.wait(timeout=args.timeout)
                record["outcome"] = "passed" if process.returncode == 0 else "failed"
                if group_exists(process.pid):
                    record["outcome"] = "descendants_remaining"
            except subprocess.TimeoutExpired:
                record["outcome"] = "timeout"
    except Interrupted as error:
        record["outcome"] = "interrupted"
        record["signal"] = error.signum
    except OSError as error:
        record["outcome"] = "setup_failed" if process is None else "runner_failed"
        record["error_type"] = type(error).__name__
    finally:
        # A second signal must not interrupt bounded termination/receipt writing.
        for sig in previous_handlers:
            signal.signal(sig, signal.SIG_IGN)
        try:
            record["cleanup"] = cleanup(process, args.grace) if process else {
                "term_sent": False, "kill_sent": False,
                "leader_reaped": None, "process_group_gone": None,
            }
        except OSError as error:
            record["cleanup"] = cleanup_leader_after_error(process, args.grace, error)
        if process:
            record["child_exit"] = process.returncode
        cleanup_ok = process is None or (record["cleanup"].get("leader_reaped") and
                                         record["cleanup"].get("process_group_gone"))
        if not cleanup_ok:
            record["outcome_before_cleanup_failure"] = record["outcome"]
            record["outcome"] = "cleanup_incomplete"
        record["runner_exit"] = 0 if record["outcome"] == "passed" and cleanup_ok else 1
        record["finished_at"] = utc_now()
        record["elapsed_seconds"] = time.monotonic() - started
        record["stdout_sha256"] = digest(stdout_path)
        record["stderr_sha256"] = digest(stderr_path)
        record["artifact_sha256"] = {path: digest(path) for path in args.artifact}
        update_record(record_path, record)
        for sig, handler in previous_handlers.items():
            signal.signal(sig, handler)
    print(f"native stage {args.stage}: {record['outcome']}; child exit {record['child_exit']}; "
          f"group gone {record['cleanup'].get('process_group_gone')}", file=sys.stderr, flush=True)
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
