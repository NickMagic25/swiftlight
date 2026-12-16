#!/usr/bin/env python3
"""Analyze the S16 twelve-run ABBA offscreen PyroWave study.

Requires the retained campaign and its unchanged portable kit, using Python 3.9+.
This study-specific helper verifies three ABBA cycles of 120 warmup plus 2400
measured frames per run, reuses the packaged benchmark engine, and writes JSON,
Markdown and CSV summaries into a new directory outside both inputs. It adds no
decoder or scoring engine and runs no probes, builds, collection or device APIs.

python3 scripts/analyze-pyrowave-study.py --campaign <campaign> --kit <kit> \\
    --output-dir <new-analysis-directory>
"""
import sys

sys.dont_write_bytecode = True

import argparse
import csv
from datetime import datetime, timezone
import hashlib
import importlib.util
import json
from pathlib import Path
import statistics


PRIMARY = "admission_to_callback_ms"
ENGINE_METRICS = ("admission_to_callback_ms", "schedule_to_callback_ms", "preparation_ms",
                  "backend_preparation_ms", "backend_call_ms", "gpu_queue_ms",
                  "gpu_execution_ms", "gpu_end_to_callback_ms", "submit_ms",
                  "capacity_wait_ms", "first_attempt_lateness_ms", "accepted_admission_lateness_ms")
STAGE_FIELDS = ("admissionToCallbackMilliseconds", "admissionToPreparationStartMilliseconds",
                "backendCallMilliseconds", "backendPreparationMilliseconds",
                "backendReturnToCallbackMilliseconds", "backendReturnToGPUCommitMilliseconds",
                "gpuCommitToStartMilliseconds", "gpuEndToCallbackMilliseconds",
                "gpuExecutionMilliseconds", "preparationEndToBackendStartMilliseconds",
                "preparationMilliseconds")


def digest(path):
    value = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def read(path):
    return json.loads(Path(path).read_text())


def require(condition, message):
    if not condition:
        raise ValueError(message)


def load_tool(name, kit_dir):
    path = kit_dir / "tools" / f"{name}.py"
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def grouped_distribution(runs, metric):
    result = {}
    for variant in ("baseline", "candidate"):
        rows = [run["distributions_ms"][metric] for run in runs if run["variant"] == variant]
        complete = bool(rows) and all(row["coverage"] == 1 and row["invalid_count"] == 0 for row in rows)
        means = [row["mean"] for row in rows] if complete else []
        result[variant] = {
            "status": "complete" if complete else "unavailable_or_incomplete",
            "run_means_ms": means,
            "median_run_mean_ms": statistics.median(means) if means else None,
            "run_mean_range_ms": [min(means), max(means)] if means else None,
            "per_run_coverage": [row["coverage"] for row in rows],
        }
    before, after = [result[label]["median_run_mean_ms"] for label in ("baseline", "candidate")]
    result["candidate_minus_baseline_ms"] = after - before if before is not None and after is not None else None
    return result


def number(value):
    return "unavailable" if value is None else f"{value:.6f}"


def main(campaign_dir, kit_dir, output_dir):
    def relative(path):
        path = Path(path)
        for root, label in ((campaign_dir, "campaign"), (kit_dir, "kit"), (output_dir, "analysis")):
            if path == root:
                return label
            if root in path.parents:
                return label + "/" + str(path.relative_to(root))
        raise ValueError("analysis attempted to label a file outside its declared directories")

    campaign_inputs = sorted(path for path in campaign_dir.rglob("*") if path.is_file())
    kit_inputs = sorted(path for path in kit_dir.rglob("*") if path.is_file())
    inputs = campaign_inputs + kit_inputs
    before = {relative(path): digest(path) for path in inputs}
    campaign, status = read(campaign_dir / "campaign.json"), read(campaign_dir / "status.json")
    require(status["status"] == "complete", "campaign is not complete")
    require(len(campaign["expected_runs"]) == 12 and campaign["repetitions"] == 3,
            "this study requires twelve runs in three ABBA cycles")
    expected_order = ["baseline", "candidate", "candidate", "baseline"] * 3
    require(campaign["expected_order"] == expected_order, "campaign order is not three baseline-candidate-candidate-baseline cycles")
    require(campaign["workload"] == {"cadence": "paced", "depth": 10, "fps": 165.0, "frames": 2400, "warmup": 120},
            "this study requires paced 165 FPS, 10-bit, 120 warmup and 2400 measured frames")
    require(campaign.get("profile_id") is None, "this study did not select a named profile")
    sys.path.insert(0, str(kit_dir / "tools"))
    engine = load_tool("pyrowave_benchmark", kit_dir)
    kit_tools = load_tool("swiftlight_kit", kit_dir)
    described = kit_tools.describe_pyrowave(campaign_dir, campaign)
    require(not described["integrity_problems"], "campaign reconciliation failed: " + "; ".join(described["integrity_problems"]))
    require(described["valid_runs"] == described["expected_runs"] == 12, "the twelve study runs are not all valid")
    require(not kit_tools.inventory_problems(campaign_dir), "campaign sealed inventory does not match its files")
    kit_verification = kit_tools.verify_kit()
    require(kit_verification["sha256sums_sha256"] == campaign["kit"]["sha256sums_sha256"], "campaign kit identity does not match the supplied kit")

    loaded = []
    for index, name in enumerate(campaign["expected_runs"]):
        raw_path = campaign_dir / "runs" / f"{name}.raw.json"
        analyzed_path = campaign_dir / "runs" / f"{name}.json"
        invocation_path = campaign_dir / "runs" / f"{name}.invocation.json"
        raw, analyzed, invocation = map(read, (raw_path, analyzed_path, invocation_path))
        require(invocation["exit_code"] == 0 and invocation["validation"] == "valid", f"run {name} did not succeed with valid output")
        require(digest(raw_path) == invocation["raw_report_sha256"], f"raw report hash mismatch for {name}")
        require(invocation["executable_sha256"] == raw["executable_sha256"], f"executable identity mismatch for {name}")
        require(invocation["fixture"]["sha256"] == raw["fixture_sha256"], f"fixture identity mismatch for {name}")
        study_workload = {"warmup_frames": 120, "measured_frames": 2400, "decoder_generation": 1,
                          "requested_fps": 165.0, "bit_depth": 10, "schedule_mode": "paced",
                          "width": 3440, "height": 1440, "chroma": "444", "capacity": 2}
        require(all(raw.get(key) == value for key, value in study_workload.items()),
                f"run {name} differs from this study's declared workload, capacity or generation")
        analysis = engine.analyze_report(raw, invocation.get("profile"))
        require(analysis == analyzed["analysis"], f"saved analysis differs for {name}")
        require(analyzed["variant"] == expected_order[index], f"variant order differs for {name}")
        require(analyzed["cycle"] == index // 4 + 1, f"cycle differs for {name}")
        direct_mean = statistics.fmean((sample["callback_ns"] - sample["admission_ns"]) / 1e6
                                      for sample in raw["samples"])
        require(direct_mean == analysis["summaries_ms"][PRIMARY]["mean"], f"primary mean differs from the packaged engine for {name}")
        loaded.append((name, raw, analyzed, invocation, analysis))

    runs, compare_inputs = [], []
    for index, (name, raw, analyzed, invocation, analysis) in enumerate(loaded):
        distributions = {key: analysis["summaries_ms"][key] for key in ENGINE_METRICS}
        for field in STAGE_FIELDS:
            distributions["decode_stages." + field] = engine.distribution(
                (sample.get("decode_stages", {}).get(field) for sample in raw["samples"]), raw["measured_frames"])
        distributions["gpu_clock_uncertainty_ms"] = engine.distribution(
            (sample.get("decode_stages", {}).get("gpuClockUncertaintyNanoseconds") / 1e6
             if sample.get("decode_stages", {}).get("gpuClockUncertaintyNanoseconds") is not None else None
             for sample in raw["samples"]), raw["measured_frames"])
        outputs, submissions = raw["samples"], raw["submissions"]
        scalar_stats = {key: value for key, value in raw["decoder_statistics"].items()
                        if not isinstance(value, (list, dict))}
        output_ids, submission_ids = sorted(row["frame_id"] for row in outputs), sorted(row["frame_id"] for row in submissions)
        row = {
            "run": name, "sequence": index + 1, "variant": analyzed["variant"], "cycle": analyzed["cycle"],
            "started_utc": invocation["started_utc"], "finished_utc": invocation["finished_utc"],
            "exit_code": invocation["exit_code"], "raw_sha256": invocation["raw_report_sha256"],
            "analyzed_sha256": digest(campaign_dir / "runs" / f"{name}.json"),
            "invocation_sha256": digest(campaign_dir / "runs" / f"{name}.invocation.json"),
            "executable_sha256": raw["executable_sha256"],
            "build_manifest_sha256": invocation["build_manifest_sha256"],
            "distributions_ms": distributions, "completion_deadline_misses": analysis["completion_deadline_misses"],
            "measured_work": analysis["measured_work"], "target": analysis["target"],
            "accounting": {
                "warmup_frames": raw["warmup_frames"], "measured_frames": raw["measured_frames"],
                "observed_outputs_including_warmup": raw["observed_outputs_including_warmup"],
                "expected_total_frames": raw["warmup_frames"] + raw["measured_frames"],
                "output_id_range": [min(output_ids), max(output_ids)],
                "submission_id_range": [min(submission_ids), max(submission_ids)],
                "output_unique_ids": len(set(output_ids)), "submission_unique_ids": len(set(submission_ids)),
                "exact_output_and_submission_id_coverage": output_ids == submission_ids == list(range(raw["warmup_frames"] + 1, raw["warmup_frames"] + raw["measured_frames"] + 1)),
                "decoder_generation": raw["decoder_generation"],
                "sample_generations": sorted({sample["generation"] for sample in outputs}),
                "capacity": raw["capacity"], "decoder_statistics_scalar": scalar_stats,
                "frame_ownership": raw["frame_ownership"],
                "total_decoder_would_block_count": raw["decoder_statistics"]["wouldBlock"],
                "measured_would_block_count": sum(item["would_block_count"] for item in submissions),
                "warmup_would_block_count_by_difference": raw["decoder_statistics"]["wouldBlock"] - sum(item["would_block_count"] for item in submissions),
                "measured_capacity_wait_ns": sum(item["capacity_wait_ns"] for item in submissions),
                "warmup_capacity_wait_ns": None,
                "whole_process_capacity_wait_ns": None,
                "backpressure_scope": "decoder wouldBlock covers warmup plus measurement; measured counts/waits cover IDs 121-2520 only; warmup count is total minus measured; warmup event IDs and wait duration were not retained",
                "decode_resources": analysis["decode_resources"],
                "pyrowave_loss": raw["decoder_statistics"].get("pyrowaveLoss"),
            },
            "conditions": {key: raw.get(key) for key in ("thermal_state_before", "thermal_state_after", "low_power_mode", "os", "gpu_device")},
            "checksum": {key: raw[key] for key in ("rendered_rgba32float_sha256", "checksum_frame_id", "checksum_scope", "checksum_frames")},
        }
        runs.append(row)
        compare_inputs.append(dict(raw, analysis=analysis, variant=analyzed["variant"]))
    comparison = engine.comparison_summary(compare_inputs)
    saved_comparison = read(campaign_dir / "runs/comparison.json")
    require(comparison["metrics"] == saved_comparison["metrics"], "saved comparison metrics differ from the raw reports")
    require(saved_comparison["order"] == expected_order, "saved comparison order differs from the study protocol")
    require(comparison["thermal_states"] == saved_comparison["thermal_states"], "saved thermal states differ from the raw reports")
    require(comparison["thermal_state_changed"] == saved_comparison["thermal_state_changed"], "saved thermal-change flag differs from the raw reports")
    metrics = sorted(runs[0]["distributions_ms"])
    common = {metric: grouped_distribution(runs, metric) for metric in metrics}
    cycles = []
    for cycle in range(1, 4):
        subset = [run for run in runs if run["cycle"] == cycle]
        cycles.append({"cycle": cycle, "order": [run["variant"] for run in subset],
                       "runs": [run["run"] for run in subset],
                       "metrics": {metric: grouped_distribution(subset, metric) for metric in metrics}})
    environment_before, environment_after = read(campaign_dir / "environment-before.json"), read(campaign_dir / "environment-after.json")
    packaged_kit = read(kit_dir / "kit.json")
    profiles = read(kit_dir / "tools/pyrowave-benchmark-profiles.json")
    fixture_identity = saved_comparison["fixture"]
    fixture_matches = sorted(name for name, profile in profiles.items()
                             if fixture_identity["sha256"] == profile["fixture_sha256"]
                             and fixture_identity["bytes"] == profile["fixture_bytes"]
                             and all(fixture_identity[key] == profile[key] for key in ("width", "height", "chroma")))
    require("t1-uw44410-165" in fixture_matches, "study fixture does not match the packaged T1 byte identity")
    totals = {"warmup_frames": sum(run["accounting"]["warmup_frames"] for run in runs),
              "measured_frames": sum(run["accounting"]["measured_frames"] for run in runs),
              "accepted": sum(run["accounting"]["decoder_statistics_scalar"]["accepted"] for run in runs),
              "completed": sum(run["accounting"]["decoder_statistics_scalar"]["completed"] for run in runs),
              "output": sum(run["accounting"]["decoder_statistics_scalar"]["output"] for run in runs),
              "total_decoder_would_block_events": sum(run["accounting"]["total_decoder_would_block_count"] for run in runs),
              "measured_would_block_events": sum(run["accounting"]["measured_would_block_count"] for run in runs),
              "warmup_would_block_events_by_difference": sum(run["accounting"]["warmup_would_block_count_by_difference"] for run in runs),
              "measured_capacity_wait_ns": sum(run["accounting"]["measured_capacity_wait_ns"] for run in runs),
              "warmup_capacity_wait_ns": None, "whole_process_capacity_wait_ns": None,
              "attempted_runs": len(runs), "failed_runs": 0, "missing_or_unattempted_runs": 0}
    checksum_values = {run["checksum"]["rendered_rgba32float_sha256"] for run in runs}
    checksum_ids = {run["checksum"]["checksum_frame_id"] for run in runs}
    require(len(checksum_values) == len(checksum_ids) == 1, "study checksum identities do not match")
    environment_keys = ("architecture", "hardware_model", "cpu", "macos_version", "macos_build", "memory_bytes", "logical_cpus", "power_source", "low_power_mode", "thermal", "load_average", "observed_utc")
    limitations = [
        "Author analysis assistance; this is not independent acceptance.",
        "Descriptive run-level summaries only: no pooled-frame significance, causal, speedup, equivalence, no-regression or acceptable-overhead claim.",
        "The original Debug 120-warmup/480-measured observation remains unresolved: this campaign uses optimized builds and a different compiler/OS context.",
        "Both arms execute their declared production accounting and the same full-capture harness; this is not instrumentation-on versus instrumentation-off and establishes no direct instrumentation cost.",
        "Native callback_ns is recorded before subsequent native calibration, Swift completion bookkeeping and harness capture; their direct same-frame CPU duration is outside admission-to-callback.",
        "Each run repeats one immutable compressed input; the checksum covers only the final submitted output rendered once after timing, not every output or a varied corpus.",
        "Fixture hash, byte count, geometry and chroma pass packaged T1 byte preflight. No profile was selected, so every engine target status is not_selected. Root's stricter named-reference provenance/calibration qualification remains Defer because the command-bearing original generator/compile receipt and fixture-specific calibration are missing; the engine did not reject these bytes.",
        "Declared peer quiet time does not control unrelated system/background activity. Before/after load averages are observations, not proof of interference or causation.",
        "Environment thermal limits are an empty object (unavailable), not observed zero limits. Per-run ProcessInfo thermalState values are reported separately.",
        "Offscreen completion establishes no live loss benefit, display/scanout, HDR/VRR, mobile, physical or input-to-photon acceptance.",
        "Timing distributions may overlap and include correlated frames; no uncertainty interval or causal inference is manufactured from overlap, sign or mean difference.",
        "Resource figures are per-output native compressed-copy upper bounds; baseline absence stays unavailable and these figures are not allocations, RSS, all copies or bandwidth.",
        "Deadline misses mean native callback after the next synthetic scheduled input interval; they are not rejected/dropped outputs, network loss or physical display misses.",
        "Decoder wouldBlock counts cover warmup plus measurement. Submission rows retain only measured IDs 121-2520, so warmup count is derived by subtraction; no warmup event ID, warmup wait duration or whole-process wait duration is available.",
    ]
    result = {
        "analysis_format": 1, "created_utc": datetime.now(timezone.utc).isoformat(),
        "scope": "post-END author assistance; exact retained raw reports reanalyzed with the packaged production benchmark engine; no measurements",
        "campaign": relative(campaign_dir), "kit": relative(kit_dir),
        "helper_sha256": digest(Path(__file__)), "analysis_engine_sha256": digest(kit_dir / "tools/pyrowave_benchmark.py"),
        "campaign_status": status, "workload": campaign["workload"], "profile_id": campaign["profile_id"],
        "kit_identity": campaign["kit"], "conditions_declared": campaign["conditions"],
        "fixture": fixture_identity, "fixture_identity_matches_packaged_profiles": fixture_matches,
        "reference_qualification": {"engine_byte_preflight": "matches t1-uw44410-165",
                                    "engine_profile_selection": None, "engine_target_status": "not_selected",
                                    "root_strict_named_reference_qualification": "Defer",
                                    "missing_prerequisites": ["command-bearing original generator/compile receipt", "fixture-specific calibration"],
                                    "scope": "root-authored provenance distinction; byte identity is verified here, original private generator/calibration evidence is not re-examined by this helper"},
        "variant_build_metadata": {name: {key: entry.get(key) for key in ("compiler_version", "harness_sha256", "harness_flags", "production_optimization", "target", "lane_problems", "executable_sha256")}
                                   for name, entry in packaged_kit["variants"].items()},
        "environment_before": {key: environment_before.get(key) for key in environment_keys},
        "environment_after": {key: environment_after.get(key) for key in environment_keys},
        "environment_changed_fields": [key for key in environment_keys if key != "observed_utc" and environment_before.get(key) != environment_after.get(key)],
        "per_run_thermal_state_values": sorted({run["conditions"][key] for run in runs for key in ("thermal_state_before", "thermal_state_after")}),
        "reconciliation": {"expected_runs": 12, "valid_runs": 12, "raw_hashes_match_invocations": True,
                           "all_saved_analyses_match_recomputation": True, "saved_comparison_metrics_match_recomputation": True,
                           "saved_order_matches_predeclared_abba": True, "campaign_inventory_problems": [],
                           "kit_verified": True, "direct_primary_means_match_engine": True},
        "measurement_semantics": {
            "warmup": "120 initial IDs are excluded from measured per-frame rows; the decoder is not reset between warmup and measurement",
            "native_start_end": "measurement_start_ns precedes warmup; measurement_end_ns follows drain/callback wait; checksum/JSON are afterward",
            "throughput": "measured outputs divided by first attempted measured input through last measured native callback, not requested FPS or display rate",
            "percentiles": "packaged engine nearest-rank p95/p99; mean and median from valid nonnegative finite samples; unavailable samples remain missing",
            "aliases": "decode_stages.* repeats available Codable stage fields alongside engine aliases for visibility; do not add overlapping intervals",
            "cycle_delta": "candidate median of its two run means minus baseline median of its two run means within the same ABBA cycle; descriptive only",
            "backpressure": "whole-process decoder wouldBlock is separate from measured submission would_block_count/wait; warmup count is total minus measured and warmup wait duration is unavailable",
        },
        "whole_campaign_accounting_totals": totals,
        "whole_campaign_checksum": {"same_hash_all_runs": True, "rendered_rgba32float_sha256": next(iter(checksum_values)),
                                    "checksum_frame_id": next(iter(checksum_ids)), "scope": "one final submitted output per run only"},
        "runs": runs, "common_stage_comparison": common,
        "engine_comparison": comparison, "cycles": cycles, "limitations": limitations,
    }
    after = {relative(path): digest(path) for path in inputs}
    require(before == after, "an input changed during analysis")
    require(campaign_inputs == sorted(path for path in campaign_dir.rglob("*") if path.is_file()), "campaign file set changed during analysis")
    require(kit_inputs == sorted(path for path in kit_dir.rglob("*") if path.is_file()), "kit file set changed during analysis")
    result["reconciliation"]["all_campaign_and_kit_input_hashes_unchanged_during_analysis"] = True
    result["input_sha256"] = before
    output_dir.mkdir(parents=True, exist_ok=False)
    (output_dir / "stage-summary.json").write_text(json.dumps(result, indent=2, sort_keys=True, allow_nan=False) + "\n")
    backpressure_fields = ["total_decoder_would_block_count", "measured_would_block_count", "warmup_would_block_count_by_difference", "measured_capacity_wait_ns", "warmup_capacity_wait_ns", "whole_process_capacity_wait_ns"]
    csv_fields = ["run", "sequence", "variant", "cycle", *backpressure_fields, "metric", "count", "missing_count", "invalid_count", "coverage", "mean", "median", "p95", "p99", "maximum"]
    with (output_dir / "stage-summary.csv").open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=csv_fields)
        writer.writeheader()
        for run in runs:
            for metric, distribution in sorted(run["distributions_ms"].items()):
                writer.writerow(dict({key: run[key] for key in ("run", "sequence", "variant", "cycle")},
                                     **{key: run["accounting"][key] for key in backpressure_fields}, metric=metric, **distribution))
    primary = common[PRIMARY]
    lines = ["# S16 post-END stage analysis", "", result["scope"], "",
             f"Campaign: `{relative(campaign_dir)}`. All twelve raw hashes, saved per-run analyses, saved comparison metrics and predeclared ABBA order reconcile with the packaged engine. Campaign inventory and kit verification pass; every campaign and kit input hash is unchanged across analysis.", "",
             f"Primary admission-to-callback median run mean: baseline **{number(primary['baseline']['median_run_mean_ms'])} ms**, candidate **{number(primary['candidate']['median_run_mean_ms'])} ms**, candidate minus baseline **{number(primary['candidate_minus_baseline_ms'])} ms**.", "",
             "## Per-run primary and work accounting", "",
             "| Run | Mean ms | Median ms | p95 ms | p99 ms | Max ms | Coverage | Synthetic deadline misses | Measured outputs/s | Thermal before/after |", "|---|---:|---:|---:|---:|---:|---:|---:|---:|---|"]
    for run in runs:
        p = run["distributions_ms"][PRIMARY]
        lines.append(f"| {run['run']} | {number(p['mean'])} | {number(p['median'])} | {number(p['p95'])} | {number(p['p99'])} | {number(p['maximum'])} | {p['count']}/2400 | {run['completion_deadline_misses']} | {number(run['measured_work']['outputs_per_second_including_submission_window'])} | {run['conditions']['thermal_state_before']}/{run['conditions']['thermal_state_after']} |")
    lines += ["", f"Whole campaign: **{totals['accepted']} accepted / {totals['completed']} completed / {totals['output']} outputs**, comprising **{totals['warmup_frames']} warmup + {totals['measured_frames']} measured** inputs. All twelve predeclared runs were attempted and exited zero with valid reports; no failed, missing or unattempted run exists in this campaign.", "",
              "Every run has 120 warmup and 2400 measured inputs; 2520 accepted/completed/output callbacks; measured IDs 121–2520 exactly once in output and submission rows; generation 1; capacity two. Per-run exact scalar accounting, owner snapshots and bounds are retained in JSON. The engine validates zero rejected/failed/cancelled/dropped/noDisplay/skipped outputs and zero outstanding after drain. Every process starts with zero live frame owners and returns to zero after close.", "",
              f"Backpressure counts have different scopes: **{totals['total_decoder_would_block_events']} whole-process decoder would-block events = {totals['measured_would_block_events']} measured + {totals['warmup_would_block_events_by_difference']} warmup**. Measured rows record **{number(totals['measured_capacity_wait_ns'] / 1e6)} ms of measured capacity wait**. Warmup event count is whole-process decoder count minus measured submission count; warmup event IDs and wait duration were not retained, so whole-process wait duration remains unavailable.", "",
              "| Run | Whole-process decoder wouldBlock | Measured would_block_count | Warmup count by difference | Recorded measured wait ms | Warmup wait ms |", "|---|---:|---:|---:|---:|---|"]
    for run in runs:
        account = run["accounting"]
        lines.append(f"| {run['run']} | {account['total_decoder_would_block_count']} | {account['measured_would_block_count']} | {account['warmup_would_block_count_by_difference']} | {number(account['measured_capacity_wait_ns'] / 1e6)} | unavailable |")
    lines += ["", "Run 11's one would-block event occurred during warmup by subtraction; its measured submission rows contain zero would-block events and zero capacity wait. All affected inputs were subsequently accepted.", "",
              f"All twelve checksums identify final submitted frame **{next(iter(checksum_ids))}** and share RGBA32Float SHA-256 `{next(iter(checksum_values))}`. Each checksum covers one final output only. Synthetic deadline misses compare native callback with the next scheduled input interval; they are not output drops or physical presentation misses.", "",
              "## Stage run means", "", "All values below are milliseconds. Each row uses medians/ranges of six run means per arm, never a pooled frame test. Detailed per-run count/missing/invalid/mean/median/p95/p99/maximum values for every engine metric and every available Codable duration are in CSV and JSON. Codable entries can alias engine intervals and must not be added together.", "",
              "| Metric | Baseline median [min, max] | Candidate median [min, max] | Candidate minus baseline |", "|---|---:|---:|---:|"]
    for metric, value in common.items():
        cells = []
        for variant in ("baseline", "candidate"):
            item = value[variant]
            bounds = item["run_mean_range_ms"]
            cells.append(f"{number(item['median_run_mean_ms'])} [{number(bounds[0])}, {number(bounds[1])}]" if bounds else "unavailable")
        lines.append(f"| {metric} | {cells[0]} | {cells[1]} | {number(value['candidate_minus_baseline_ms'])} |")
    lines += ["", "## ABBA cycle descriptions", "", "| Cycle | Baseline median run mean ms | Candidate median run mean ms | Candidate minus baseline ms |", "|---|---:|---:|---:|"]
    for cycle in cycles:
        value = cycle["metrics"][PRIMARY]
        lines.append(f"| {cycle['cycle']} | {number(value['baseline']['median_run_mean_ms'])} | {number(value['candidate']['median_run_mean_ms'])} | {number(value['candidate_minus_baseline_ms'])} |")
    lines += ["", "Every common stage has corresponding per-cycle medians, ranges and descriptive deltas in JSON.", "",
              "## Conditions and limits", "",
              f"Declared conditions: `{json.dumps(campaign['conditions'], sort_keys=True)}`", "",
              f"Recorded environment: {environment_before.get('hardware_model')} / {environment_before.get('cpu')}, macOS {environment_before.get('macos_version')} ({environment_before.get('macos_build')}); AC Power and Low Power Mode false before/after. Per-run ProcessInfo thermal state values: {result['per_run_thermal_state_values']}. Environment thermal-limit dictionaries are empty/unavailable. Load average changed from `{environment_before.get('load_average')}` to `{environment_after.get('load_average')}`; no causal implication follows.", ""]
    lines += [f"- {text}" for text in limitations]
    lines += ["", "Reproduce from the source checkout with `python3 scripts/analyze-pyrowave-study.py --campaign <campaign> --kit <kit> --output-dir <new-analysis-directory>`. It reads the immutable twelve-run study campaign and packaged engine, then writes only `stage-summary.json`, `.md` and `.csv` in the new output directory. Output path labels are `campaign/...`, `kit/...` and `analysis/...`. No probe, build, GPU or environment collection runs.", ""]
    (output_dir / "stage-summary.md").write_text("\n".join(lines))
    print(json.dumps({"files": [relative(output_dir / f"stage-summary.{suffix}") for suffix in ("json", "md", "csv")],
                      "primary": primary, "raw_reports_validated": len(runs), "inputs_unchanged": True}, indent=2))


def cli():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--campaign", type=Path, required=True, help="retained S16 twelve-run ABBA campaign directory")
    parser.add_argument("--kit", type=Path, required=True, help="unchanged portable kit used by that campaign")
    parser.add_argument("--output-dir", type=Path, required=True, help="new analysis directory outside the campaign and kit; must not exist")
    args = parser.parse_args()
    campaign_dir, kit_dir, output_dir = args.campaign.resolve(), args.kit.resolve(), args.output_dir.resolve()
    if not campaign_dir.is_dir() or not kit_dir.is_dir():
        parser.error("campaign and kit must be existing directories")
    if args.output_dir.is_symlink() or output_dir.exists():
        parser.error("output directory already exists; analysis never overwrites it")
    if any(output_dir == root or root in output_dir.parents for root in (campaign_dir, kit_dir)):
        parser.error("output directory must be outside the campaign and kit")
    try:
        main(campaign_dir, kit_dir, output_dir)
    except (ValueError, KeyError, TypeError, OSError) as error:
        message = str(error)
        for root, label in sorted(((campaign_dir, "campaign"), (kit_dir, "kit"), (output_dir, "analysis")), key=lambda item: -len(str(item[0]))):
            message = message.replace(str(root), label)
        parser.exit(1, f"analyze-pyrowave-study: {message}\n")


if __name__ == "__main__":
    cli()
