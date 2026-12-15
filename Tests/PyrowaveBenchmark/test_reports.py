from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from pyrowave_benchmark import analyze_report, comparison_summary, distribution, load_profile


def report():
    rows, submissions = [], []
    for identifier in [2, 3]:
        scheduled = 1_000_000_000 + identifier * 20_000_000
        rows.append({"frame_id": identifier, "generation": 1, "admission_ns": scheduled + 500_000,
                     "callback_ns": scheduled + 3_000_000, "gpu_execution_ms": 2.0})
        # A callback may precede submit's return: this is an accepted inline completion.
        submissions.append({"frame_id": identifier, "scheduled_ns": scheduled,
                            "first_attempt_ns": scheduled + 100_000,
                            "accepted_return_ns": scheduled + 4_000_000, "capacity_wait_ns": 1_000_000})
    return {"benchmark_schema_version": 2, "decoder_generation": 1, "observed_outputs_including_warmup": 3,
            "measured_frames": 2, "warmup_frames": 1,
            "requested_fps": 60, "schedule_mode": "paced", "capacity": 2,
            "samples": rows, "submissions": submissions,
            "checksum_scope": "last_output_frame_only", "checksum_frame_id": 3,
            "rendered_rgba32float_sha256": "a" * 64,
            "width": 1920, "height": 1080, "chroma": "420", "bit_depth": 8,
            "fixture_sha256": "a021a9d2dbb4fb8177457303f3fb8054884bb378bbcec4d0d2873c8140e7e75a", "compressed_bytes": 414572,
            "frame_ownership": {"before": {"live": 0}, "after_close": {"live": 0}},
            "decoder_statistics": {"accepted": 3, "completed": 3, "output": 3,
                "outstanding": 0, "failed": 0, "cancelled": 0, "dropped": 0, "rejected": 0,
                "noDisplay": 0, "skippedForPresentation": 0, "outstandingHighWater": 2}}


class ReportTests(unittest.TestCase):
    def test_same_frame_join_uses_ids_not_callback_order_and_allows_inline_callback(self):
        value = report()
        value["samples"].reverse()
        result = analyze_report(value)
        self.assertEqual([row["frame_id"] for row in result["same_frame_rows"]], [2, 3])
        self.assertEqual(result["summaries_ms"]["admission_to_callback_ms"]["mean"], 2.5)
        self.assertEqual(result["summaries_ms"]["capacity_wait_ms"]["mean"], 1.0)
        self.assertEqual(result["summaries_ms"]["first_attempt_lateness_ms"]["mean"], .1)
        self.assertEqual(result["completion_deadline_misses"], 0)
        self.assertEqual(result["summaries_ms"]["schedule_to_callback_ms"]["mean"], 3)
        self.assertNotIn("admission_to_callback_ms", value["samples"][0])

    def test_missing_invalid_stage_values_remain_unavailable_with_coverage(self):
        value = report()
        value["samples"][1]["gpu_execution_ms"] = float("nan")
        result = analyze_report(value)
        self.assertEqual(result["summaries_ms"]["gpu_execution_ms"]["count"], 1)
        self.assertEqual(result["summaries_ms"]["gpu_execution_ms"]["invalid_count"], 1)
        self.assertEqual(result["summaries_ms"]["gpu_execution_ms"]["coverage"], .5)
        missing = result["summaries_ms"]["gpu_queue_ms"]
        self.assertEqual(missing["missing_count"], 2)
        self.assertIsNone(missing["mean"])
        self.assertEqual(result["partial_visibility"], "unavailable_in_this_build")

    def test_new_optional_statistics_do_not_prevent_old_build_comparison(self):
        value = report()
        self.assertEqual(analyze_report(value)["partial_visibility"], "unavailable_in_this_build")
        value["decoder_statistics"]["pyrowaveLoss"] = {"partialOutputs": 0}
        self.assertEqual(analyze_report(value)["partial_visibility"], "available")

    def test_exact_last_frame_scope_is_required(self):
        for key, replacement in [("checksum_scope", "all_frames"), ("checksum_frame_id", 2),
                                  ("rendered_rgba32float_sha256", "z" * 64)]:
            value = report(); value[key] = replacement
            with self.subTest(key=key), self.assertRaises(ValueError): analyze_report(value)

    def test_duplicate_missing_warmup_and_unexpected_ids_are_rejected(self):
        for key in ["samples", "submissions"]:
            for identifiers in [[2, 2], [2], [1, 3], [2, 4]]:
                value = report()
                value[key] = [dict(value[key][0], frame_id=i) for i in identifiers]
                with self.subTest(key=key, ids=identifiers), self.assertRaises(ValueError): analyze_report(value)

    def test_stale_or_missing_generation_cannot_join_a_current_frame_id(self):
        for generation in (0, 2, None, True):
            value = report(); value["samples"][0]["generation"] = generation
            with self.subTest(generation=generation), self.assertRaises(ValueError): analyze_report(value)
        value = report(); del value["decoder_generation"]
        with self.assertRaises(ValueError): analyze_report(value)

    def test_failed_or_missing_terminal_and_leaked_ownership_cannot_look_fast(self):
        for key, replacement in [("completed", 2), ("output", 2), ("failed", 1),
                                 ("skippedForPresentation", 1), ("outstandingHighWater", 3)]:
            value = report(); value["decoder_statistics"][key] = replacement
            with self.subTest(key=key), self.assertRaises(ValueError): analyze_report(value)
        for owners in [{}, {"before": {"live": 0}, "after_close": {"live": 1}}]:
            value = report(); value["frame_ownership"] = owners
            with self.subTest(owners=owners), self.assertRaises(ValueError): analyze_report(value)

    def test_wait_and_schedule_bounds_are_not_synthetic_zero(self):
        for key, replacement in [("capacity_wait_ns", 9_000_000), ("first_attempt_ns", 0)]:
            value = report(); value["submissions"][0][key] = replacement
            with self.subTest(key=key), self.assertRaises(ValueError): analyze_report(value)

    def test_saturated_run_does_not_claim_a_paced_deadline(self):
        value = report(); value["schedule_mode"] = "saturated"
        result = analyze_report(value)
        self.assertIsNone(result["completion_deadline_misses"])
        self.assertIsNone(result["summaries_ms"]["first_attempt_lateness_ms"]["mean"])

    def test_deadline_uses_scheduled_arrival_and_joins_the_same_callback(self):
        value = report()
        value["samples"][1]["callback_ns"] += 20_000_000
        self.assertEqual(analyze_report(value)["completion_deadline_misses"], 1)

    def test_targets_require_selected_workload_and_sufficient_coverage(self):
        profile = load_profile("t3-fhd4208-60")
        value = report()
        self.assertEqual(analyze_report(value, profile)["target"]["status"], "unavailable")
        profile = dict(profile, minimum_measured_frames=2)
        self.assertEqual(analyze_report(value, profile)["target"]["status"], "met")
        profile["admission_to_callback_p95_budget_ms"] = 2
        self.assertEqual(analyze_report(value, profile)["target"]["status"], "not_met")
        value["requested_fps"] = 120
        self.assertEqual(analyze_report(value, profile)["target"]["status"], "not_applicable")

    def test_same_geometry_cheaper_fixture_cannot_claim_the_named_reference_budget(self):
        value = report(); profile = dict(load_profile("t3-fhd4208-60"), minimum_measured_frames=2)
        for field, replacement in (("fixture_sha256", "c" * 64), ("compressed_bytes", 8)):
            changed = dict(value); changed[field] = replacement
            with self.subTest(field=field):
                result = analyze_report(changed, profile)["target"]
                self.assertEqual(result["status"], "not_applicable")
                self.assertIn(field, result["mismatches"])

    def test_empty_distribution_and_zero_observed_duration_are_distinct(self):
        self.assertIsNone(distribution([None], 1)["mean"])
        self.assertEqual(distribution([0], 1)["mean"], 0)
        with self.assertRaises(ValueError): distribution([1, 2], 1)

    def test_resource_upper_bounds_have_exact_coverage_and_do_not_become_zero_when_absent(self):
        value = report()
        result = analyze_report(value)["decode_resources"]
        self.assertEqual(result["missing_count"], 2)
        self.assertIsNone(result["compressedCopyBytesUpperBound"]["sum"])
        value["samples"][0]["decode_stages"] = {"decodeResources": {
            "compressedCopyBytesUpperBound": 4096, "compressedCopyCountUpperBound": 2}}
        result = analyze_report(value)["decode_resources"]
        self.assertEqual(result["count"], 1)
        self.assertEqual(result["compressedCopyBytesUpperBound"], {"sum": 4096, "maximum": 4096})
        value["samples"][0]["decode_stages"]["decodeResources"]["compressedCopyCountUpperBound"] = -1
        with self.assertRaises(ValueError): analyze_report(value)

    def test_comparison_requires_matched_work_and_leaves_missing_stages_unavailable(self):
        runs = []
        for label in ("baseline", "candidate"):
            value = report()
            value.update(variant=label, fixture_sha256="b" * 64, gpu_device="test", os="testOS", low_power_mode=False)
            value["analysis"] = analyze_report(value)
            runs.append(value)
        result = comparison_summary(runs)
        self.assertEqual(result["metrics"]["admission_to_callback_ms"]["candidate_minus_baseline_ms"], 0)
        self.assertIsNone(result["metrics"]["gpu_queue_ms"]["candidate_minus_baseline_ms"])
        for key in ("fixture_sha256", "rendered_rgba32float_sha256", "bit_depth", "schedule_mode", "gpu_device", "low_power_mode"):
            old = runs[1][key]; runs[1][key] = "different"
            with self.subTest(key=key), self.assertRaises(ValueError): comparison_summary(runs)
            runs[1][key] = old


if __name__ == "__main__": unittest.main()
