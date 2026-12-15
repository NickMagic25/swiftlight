"""Portable validation of production PyroWave probe reports; no device APIs."""
import hashlib
import json
import math
from pathlib import Path
import re
import statistics
import subprocess
from datetime import datetime, timezone

SCHEMA_VERSION = 2
STAGES = ("admission_to_callback_ms", "schedule_to_callback_ms", "preparation_ms",
          "backend_preparation_ms", "backend_call_ms", "gpu_queue_ms",
          "gpu_execution_ms", "gpu_end_to_callback_ms")


def digest(path):
    result = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def canonical_digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()).hexdigest()


def distribution(values, expected):
    """Nearest-rank tails and exact missing coverage; absent durations stay null."""
    values = list(values)
    valid = sorted(float(value) for value in values
                   if isinstance(value, (int, float)) and not isinstance(value, bool)
                   and math.isfinite(value) and value >= 0)
    if len(valid) > expected:
        raise ValueError("more timing values than expected frames")
    def percentile(fraction):
        return valid[max(0, math.ceil(len(valid) * fraction) - 1)] if valid else None
    invalid = sum(value is not None and (isinstance(value, bool) or not isinstance(value, (int, float))
                  or not math.isfinite(value) or value < 0) for value in values)
    return {"count": len(valid), "missing_count": expected - len(valid), "invalid_count": invalid,
            "coverage": len(valid) / expected if expected else None,
            "mean": statistics.fmean(valid) if valid else None,
            "median": statistics.median(valid) if valid else None,
            "p95": percentile(.95), "p99": percentile(.99),
            "maximum": valid[-1] if valid else None}


def load_profile(identifier):
    if identifier is None:
        return None
    path = Path(__file__).with_name("pyrowave-benchmark-profiles.json")
    profiles = json.loads(path.read_text())
    try:
        return profiles[identifier]
    except KeyError as error:
        raise ValueError(f"unknown profile {identifier}; choose {', '.join(profiles)}") from error


def evaluate_target(report, profile, summaries):
    if profile is None:
        return {"status": "not_selected"}
    expected = {key: profile[key] for key in ("width", "height", "chroma", "bit_depth", "requested_fps")}
    expected.update(fixture_sha256=profile["fixture_sha256"], compressed_bytes=profile["fixture_bytes"])
    mismatches = [key for key, value in expected.items() if report.get(key) != value]
    if report.get("schedule_mode") != "paced":
        mismatches.append("schedule_mode")
    if mismatches:
        return {"status": "not_applicable", "mismatches": mismatches}
    metric = summaries["admission_to_callback_ms"]
    if metric["missing_count"] or report["measured_frames"] < profile["minimum_measured_frames"]:
        return {"status": "unavailable", "reason": "insufficient_sample_coverage",
                "minimum_measured_frames": profile["minimum_measured_frames"]}
    budget = profile["admission_to_callback_p95_budget_ms"]
    return {"status": "met" if metric["p95"] <= budget else "not_met",
            "authority": profile["authority"], "p95_ms": metric["p95"], "budget_ms": budget,
            "scope": "offscreen decode budget only; no live, display or performance-equivalence verdict"}


def analyze_report(report, profile=None):
    """Join by frame ID, never by callback order or aggregate averages."""
    if report.get("benchmark_schema_version") != SCHEMA_VERSION:
        raise ValueError("report needs benchmark schema 2; rebuild the same frozen harness for both variants")
    frames, warmup = report.get("measured_frames"), report.get("warmup_frames")
    if type(frames) is not int or not 0 < frames <= 100_000 or type(warmup) is not int or not 0 <= warmup <= 10_000:
        raise ValueError("invalid frame/warmup counts")
    fps = report.get("requested_fps")
    if isinstance(fps, bool) or not isinstance(fps, (int, float)) or not math.isfinite(fps) or not 0 < fps <= 1000:
        raise ValueError("invalid requested cadence")
    if report.get("schedule_mode") not in ("paced", "saturated"):
        raise ValueError("invalid schedule mode")
    expected = set(range(warmup + 1, warmup + frames + 1))
    def indexed(rows, label):
        result = {}
        for row in rows:
            identifier = row.get("frame_id")
            if isinstance(identifier, bool) or not isinstance(identifier, (int, float)) or not float(identifier).is_integer():
                raise ValueError(f"invalid {label} frame ID")
            identifier = int(identifier)
            if identifier not in expected or identifier in result:
                raise ValueError(f"duplicate/unexpected {label} frame ID {identifier}")
            result[identifier] = dict(row)
        if result.keys() != expected:
            raise ValueError(f"incomplete {label} frame coverage")
        return result
    outputs = indexed(report.get("samples", []), "output")
    submissions = indexed(report.get("submissions", []), "submission")
    generation = report.get("decoder_generation")
    if type(generation) is not int or generation < 0 or any(type(row.get("generation")) is not int or row["generation"] != generation for row in outputs.values()):
        raise ValueError("missing or mixed decoder generations in a no-reset run")
    stats = report.get("decoder_statistics", {})
    total = frames + warmup
    required = {"accepted": total, "completed": total, "output": total, "outstanding": 0,
                "failed": 0, "cancelled": 0, "dropped": 0, "rejected": 0,
                "noDisplay": 0, "skippedForPresentation": 0}
    if report.get("observed_outputs_including_warmup") != total:
        raise ValueError("callback output count did not cover warmup and measured inputs")
    if any(type(stats.get(key)) is not int or stats[key] != value for key, value in required.items()):
        raise ValueError("decoder terminal/output accounting did not cover every admitted frame")
    if report.get("capacity") != 2 or type(stats.get("outstandingHighWater")) is not int or not 0 <= stats["outstandingHighWater"] <= 2:
        raise ValueError("decoder capacity bound was exceeded or unavailable")
    if report.get("checksum_scope") != "last_output_frame_only" or report.get("checksum_frame_id") != max(expected):
        raise ValueError("checksum must identify its actual last-frame-only scope")
    if not re.fullmatch(r"[0-9a-f]{64}", report.get("rendered_rgba32float_sha256", "")):
        raise ValueError("missing last-frame renderer checksum")
    owners = report.get("frame_ownership", {})
    before_live, after_live = owners.get("before", {}).get("live"), owners.get("after_close", {}).get("live")
    if type(before_live) is not int or type(after_live) is not int or before_live < 0 or after_live != before_live:
        raise ValueError("frame owners did not return to the process baseline after close")
    joined = []
    for identifier in sorted(expected):
        output, submit = outputs[identifier], submissions[identifier]
        first, returned, wait = (submit.get(key) for key in ("first_attempt_ns", "accepted_return_ns", "capacity_wait_ns"))
        if any(type(value) is not int or value < 0 for value in (first, returned, wait)) or not first or not returned or returned < first or wait > returned - first:
            raise ValueError("invalid same-frame submission/capacity timestamps")
        callback = output.get("callback_ns")
        admission = output.get("admission_ns")
        if any(type(value) is not int or value <= 0 for value in (callback, admission)) or callback < admission or admission < first:
            raise ValueError("invalid same-frame admission/callback timestamps")
        output["admission_to_callback_ms"] = (callback - admission) / 1e6
        row = {"frame_id": identifier, "submit_ms": (returned - first) / 1e6, "capacity_wait_ms": wait / 1e6}
        if report["schedule_mode"] == "paced":
            scheduled = submit.get("scheduled_ns")
            if type(scheduled) is not int or scheduled <= 0 or first < scheduled or callback < scheduled:
                raise ValueError("invalid paced schedule timestamps")
            row.update(first_attempt_lateness_ms=(first - scheduled) / 1e6,
                       accepted_admission_lateness_ms=(admission - scheduled) / 1e6,
                       schedule_to_callback_ms=(callback - scheduled) / 1e6,
                       completion_deadline_missed=callback > scheduled + 1e9 / fps)
            output["schedule_to_callback_ms"] = row["schedule_to_callback_ms"]
        joined.append(row)
    summaries = {key: distribution((row.get(key) for row in outputs.values()), frames) for key in STAGES}
    for key in ("submit_ms", "capacity_wait_ms", "first_attempt_lateness_ms", "accepted_admission_lateness_ms"):
        summaries[key] = distribution((row.get(key) for row in joined), frames)
    resources = [row.get("decode_stages", {}).get("decodeResources") for row in outputs.values()]
    resource_rows = [value for value in resources if isinstance(value, dict)]
    resource_fields = ("compressedCopyBytesUpperBound", "compressedCopyCountUpperBound")
    resource_summary = {"scope": "native compressed-copy upper bounds per output; not allocation, RSS, GPU memory or all copies",
                        "count": len(resource_rows), "missing_count": frames - len(resource_rows)}
    for field in resource_fields:
        values = [value.get(field) for value in resource_rows]
        if any(type(value) is not int or value < 0 for value in values):
            raise ValueError("invalid decode resource upper bound")
        resource_summary[field] = {"sum": sum(values) if values else None, "maximum": max(values) if values else None}
    span = max(row["callback_ns"] for row in outputs.values()) - min(row["first_attempt_ns"] for row in submissions.values())
    return {"status": "valid", "same_frame_rows": joined, "summaries_ms": summaries,
            "measured_work": {"outputs": frames, "first_attempt_to_last_callback_ns": span,
                              "outputs_per_second_including_submission_window": frames * 1e9 / span if span > 0 else None,
                              "scope": "measured inputs only; first attempted input to last callback, not requested FPS or display cadence"},
            "completion_deadline_misses": sum(row["completion_deadline_missed"] for row in joined) if report["schedule_mode"] == "paced" else None,
            "target": evaluate_target(report, profile, summaries),
            "decode_resources": resource_summary,
            "partial_visibility": "available" if isinstance(stats.get("pyrowaveLoss"), dict) else "unavailable_in_this_build"}


def workload_options(args):
    """Resolve named profiles without silently substituting requested workload."""
    profile = load_profile(args.profile)
    defaults = {"fps": 240, "frames": 480, "warmup": 120, "depth": 10}
    if profile:
        defaults = {"fps": profile["requested_fps"], "frames": profile["measured_frames"],
                    "warmup": profile["warmup_frames"], "depth": profile["bit_depth"]}
    for key, default in defaults.items():
        if getattr(args, key) is None:
            setattr(args, key, default)
    if not math.isfinite(args.fps) or not 0 < args.fps <= 1000 or not 0 < args.frames <= 100_000 or not 0 <= args.warmup <= 10_000:
        raise ValueError("invalid FPS or frame/warmup bounds")
    if profile and (args.fps != profile["requested_fps"] or args.depth != profile["bit_depth"]):
        raise ValueError("explicit FPS/depth conflicts with selected profile")
    # Frame-count overrides are useful for smoke checks, but cannot meet a target
    # requiring more samples; evaluate_target reports that as unavailable.
    return profile


def add_workload_arguments(parser):
    parser.add_argument("--profile", help="named workload from pyrowave-benchmark-profiles.json")
    parser.add_argument("--fps", type=float)
    parser.add_argument("--frames", type=int)
    parser.add_argument("--warmup", type=int)
    parser.add_argument("--depth", type=int, choices=[8, 10])
    parser.add_argument("--cadence", choices=["paced", "saturated"], default="paced")


def verify_fixture(path, profile):
    """Inspect the actual immutable header, not its filename or requested flags."""
    path = Path(path)
    size = path.stat().st_size
    if not 8 <= size <= 64 * 1024 * 1024:
        raise ValueError("fixture outside production parser size bounds")
    with path.open("rb") as stream:
        header = stream.read(8)
    first, second = int.from_bytes(header[:4], "little"), int.from_bytes(header[4:], "little")
    result = {"sha256": digest(path), "bytes": size, "width": (first & 0x3fff) + 1,
              "height": ((first >> 14) & 0x3fff) + 1, "chroma": "444" if second & (1 << 26) else "420"}
    if profile and any(result[key] != profile[key] for key in ("width", "height", "chroma")):
        raise ValueError("actual fixture geometry/chroma conflicts with selected profile")
    if profile and (result["sha256"] != profile["fixture_sha256"] or result["bytes"] != profile["fixture_bytes"]):
        raise ValueError("actual fixture payload differs from the frozen named-profile reference")
    return result


def verify_build_manifest(executable, manifest):
    if manifest.get("executable_sha256") != digest(executable):
        raise ValueError("executable no longer matches frozen build manifest")
    return manifest


def run_probe(executable, fixture, output, args, profile, manifest):
    """Preserve command, failure and raw output before deriving valid metrics."""
    executable, fixture, output = map(lambda value: Path(value).resolve(), (executable, fixture, output))
    raw_path = output.with_suffix(".raw.json")
    invocation_path = output.with_suffix(".invocation.json")
    stdout_path = output.with_suffix(".stdout.log")
    stderr_path = output.with_suffix(".stderr.log")
    # Failed attempts may have no output report. Their command/log evidence is
    # still a completed use of this run path, and must never be silently reused.
    for path in (output, raw_path, invocation_path, stdout_path, stderr_path):
        if path.exists() or path.is_symlink():
            raise ValueError(f"refusing to overwrite an existing run artifact: {path}")
    output.parent.mkdir(parents=True, exist_ok=True)
    verify_build_manifest(executable, manifest)
    fixture_identity = verify_fixture(fixture, profile)
    command = [str(executable), str(fixture), str(args.fps), str(args.frames), str(args.warmup),
               str(args.depth), str(output), args.cadence]
    timeout = max(60, (args.frames + args.warmup) / args.fps * 2 + 30)
    invocation = {"argv": command, "started_utc": datetime.now(timezone.utc).isoformat(),
                  "timeout_seconds": timeout, "fixture": fixture_identity,
                  "executable_sha256": digest(executable), "build_manifest_sha256": canonical_digest(manifest),
                  "profile_id": args.profile, "profile": profile, "profile_sha256": canonical_digest(profile) if profile else None}
    try:
        completed = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
        invocation["exit_code"] = completed.returncode
        stdout, stderr = completed.stdout, completed.stderr
    except subprocess.TimeoutExpired as error:
        invocation.update(exit_code=None, failure="timeout")
        stdout, stderr = error.stdout or "", error.stderr or ""
        stdout = stdout.decode(errors="replace") if isinstance(stdout, bytes) else stdout
        stderr = stderr.decode(errors="replace") if isinstance(stderr, bytes) else stderr
    except OSError as error:
        invocation.update(exit_code=None, failure="launch_error")
        stdout, stderr = "", str(error)
    stdout_path.write_text(stdout)
    stderr_path.write_text(stderr)
    invocation["finished_utc"] = datetime.now(timezone.utc).isoformat()
    if output.is_file():
        # Preserve literal native bytes before parsing, validation or rewriting
        # the analysis report, even when the process returned a failure code.
        with raw_path.open("xb") as stream:
            stream.write(output.read_bytes())
        invocation["raw_report_path"] = str(raw_path)
        invocation["raw_report_sha256"] = digest(raw_path)
    invocation_path.write_text(json.dumps(invocation, indent=2, sort_keys=True) + "\n")
    if invocation["exit_code"] != 0:
        raise ValueError(f"probe failed ({invocation.get('failure', invocation['exit_code'])}); see {invocation_path}")
    # Parse the preserved bytes; the output path may subsequently hold analysis.
    try:
        report = json.loads(raw_path.read_bytes())
        if digest(executable) != invocation["executable_sha256"] or report.get("executable_sha256") != invocation["executable_sha256"]:
            raise ValueError("executed binary identity changed or differs from reported identity")
        if digest(fixture) != fixture_identity["sha256"] or report.get("fixture_sha256") != fixture_identity["sha256"]:
            raise ValueError("executed fixture identity changed or differs from reported identity")
        expected = {"requested_fps": args.fps, "measured_frames": args.frames,
                    "warmup_frames": args.warmup, "bit_depth": args.depth, "schedule_mode": args.cadence}
        expected.update({key: fixture_identity[key] for key in ("width", "height", "chroma")})
        if any(report.get(key) != value for key, value in expected.items()):
            raise ValueError("reported workload differs from invoked workload")
        report["analysis"] = analyze_report(report, profile)
        report["build_manifest_sha256"] = canonical_digest(manifest)
        report["profile_id"] = args.profile
        report["profile_sha256"] = canonical_digest(profile) if profile else None
        output.write_text(json.dumps(report, indent=2, sort_keys=True, allow_nan=False) + "\n")
        invocation["validation"] = "valid"
        return report
    except (ValueError, KeyError, TypeError, OSError) as error:
        invocation["validation"] = "invalid"
        invocation["validation_error"] = str(error)
        raise
    finally:
        invocation_path.write_text(json.dumps(invocation, indent=2, sort_keys=True) + "\n")


def comparison_summary(runs):
    """Describe matched complete runs; this is not a significance/equivalence test."""
    if not runs:
        raise ValueError("no comparison runs")
    keys = ("fixture_sha256", "rendered_rgba32float_sha256", "checksum_scope", "checksum_frame_id",
            "width", "height", "chroma", "bit_depth", "requested_fps", "schedule_mode",
            "measured_frames", "warmup_frames", "capacity", "gpu_device", "os", "low_power_mode")
    for key in keys:
        if any(key not in run or run[key] != runs[0].get(key) for run in runs):
            raise ValueError(f"comparison mismatch: {key}")
    metrics = {}
    for metric in STAGES + ("submit_ms", "capacity_wait_ms", "accepted_admission_lateness_ms"):
        grouped = {label: [run["analysis"]["summaries_ms"][metric] for run in runs if run["variant"] == label]
                   for label in ("baseline", "candidate")}
        result = {}
        for label, values in grouped.items():
            complete = bool(values) and all(value["coverage"] == 1 and value["invalid_count"] == 0 for value in values)
            means = [value["mean"] for value in values] if complete else []
            result[label] = {"status": "complete" if complete else "unavailable_or_incomplete",
                             "run_means_ms": means, "median_run_mean_ms": statistics.median(means) if means else None,
                             "run_mean_range_ms": [min(means), max(means)] if means else None}
        before, after = (result[label]["median_run_mean_ms"] for label in ("baseline", "candidate"))
        result["candidate_minus_baseline_ms"] = after - before if before is not None and after is not None else None
        result["candidate_delta_percent"] = (after / before - 1) * 100 if before and after is not None else None
        metrics[metric] = result
    thermal = [{"variant": run["variant"], "before": run.get("thermal_state_before"),
                "after": run.get("thermal_state_after")} for run in runs]
    return {"scope": "descriptive matched offscreen runs; no speedup, equivalence, no-regression, display or live verdict",
            "metrics": metrics, "thermal_states": thermal,
            "thermal_state_changed": len({value for row in thermal for key, value in row.items() if key != "variant"}) > 1,
            "checksum_scope": "last_output_frame_only"}
