import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("analyze_stream_latency", ROOT / "scripts/analyze-stream-latency.py")
ANALYZER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ANALYZER)


def frame():
    return {
        "frameID": 31, "generation": 9, "callbackNanoseconds": 20_000_000,
        "actualPresentationNanoseconds": 100_006_000_000,
        "firstPacketToPresentationMilliseconds": 21,
        "firstPacketToArrivalMilliseconds": 3, "arrivalToAdmissionMilliseconds": 2,
        "firstPacketToDecodeCallbackMilliseconds": 15,
        "decodeCallbackToRenderStartMilliseconds": 1, "renderCPUToCommitMilliseconds": 1,
        "commitToPresentationMilliseconds": 4, "commitToGPUStartMilliseconds": 1,
        "gpuExecutionMilliseconds": 1, "gpuEndToPresentationMilliseconds": 2,
        "decodeGPUEndToRenderStartMilliseconds": 3,
        "decodeStages": {
            "admissionToPreparationStartMilliseconds": 0, "preparationMilliseconds": 1,
            "preparationEndToBackendStartMilliseconds": 1, "backendPreparationMilliseconds": 1,
            "backendCallMilliseconds": 1, "backendReturnToCallbackMilliseconds": 6,
            "backendReturnToGPUCommitMilliseconds": 1, "gpuCommitToStartMilliseconds": 1,
            "gpuExecutionMilliseconds": 2, "gpuEndToCallbackMilliseconds": 2,
            "admissionToCallbackMilliseconds": 10, "gpuClockUncertaintyNanoseconds": 25,
        },
    }


def transport_stages():
    return {
        "payloadBytes": 1000, "partialFrame": False,
        "firstPacketToLastRequiredPacketMilliseconds": 2,
        "lastRequiredPacketToFECReadyMilliseconds": 0.5,
        "fecReadyToEnqueueMilliseconds": 0.5,
        "enqueueToQueueOfferMilliseconds": 0.1,
        "queueOfferToHandoffMilliseconds": 0.9,
        "handoffToAdmissionMilliseconds": 1,
        "firstPacketToAdmissionMilliseconds": 5,
    }


class StreamLatencyAnalysisTests(unittest.TestCase):
    def analyze(self, frames, gpu=None, **fields):
        payload = {"schemaVersion": 5, "phase": "streaming", "renderer": {"presentationTimings": frames}}
        if gpu is not None:
            payload["renderer"]["completedFrameTimings"] = gpu
        payload.update(fields)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "capture.json"
            path.write_text(json.dumps(payload))
            return ANALYZER.analyze(path)

    def test_native_and_render_paths_reconcile_on_the_same_frames(self):
        sample = frame()
        gpu = {**sample, "succeeded": True, "firstPacketToGPUEndMilliseconds": 19,
               "decodeCallbackToGPUEndMilliseconds": 4}
        gpu.pop("actualPresentationNanoseconds")
        report = self.analyze([sample], [gpu])
        for name in ["nativeDecode", "nativeCPUDecode", "nativeGPU", "coarse", "gpu"]:
            path = report["matchedPaths"][name]
            self.assertEqual(path["completeCount"], 1)
            self.assertEqual(path["sumMinusTotalMilliseconds"]["mean"], 0)
        independent = report["independentGPUSubmissions"]
        self.assertEqual(independent["matchedPaths"]["nativeGPUToRenderGPUEnd"]["completeCount"], 1)
        self.assertEqual(independent["matchedPaths"]["nativeGPUToRenderGPUEnd"]["sumMinusTotalMilliseconds"]["mean"], 0)
        self.assertEqual(report["decodeGPUClockUncertaintyNanoseconds"]["mean"], 25)
        self.assertEqual(independent["decodeGPUClockUncertaintyNanoseconds"]["mean"], 25)
        self.assertEqual(report["presentationMetricsMilliseconds"]["decodeStages.gpuExecutionMilliseconds"]["mean"], 2)
        self.assertEqual(report["presentationMetricsMilliseconds"]["gpuExecutionMilliseconds"]["mean"], 1)

    def test_older_export_stages_stay_missing_without_substituting_vt_or_other_frames(self):
        complete = frame()
        older = frame(); older["frameID"] = 32
        older.pop("decodeStages"); older.pop("decodeGPUEndToRenderStartMilliseconds")
        older["admissionToVTSubmitMilliseconds"] = 4
        older["vtSubmitToDecodeCallbackMilliseconds"] = 6
        report = self.analyze([complete, older])
        self.assertEqual(report["matchedPaths"]["coarse"]["completeCount"], 2)
        self.assertEqual(report["matchedPaths"]["nativeGPU"]["completeCount"], 1)
        self.assertEqual(report["matchedPaths"]["nativeGPU"]["incompleteCount"], 1)
        metric = report["presentationMetricsMilliseconds"]["decodeStages.backendCallMilliseconds"]
        self.assertEqual((metric["count"], metric["missing"], metric["invalid"]), (1, 1, 0))
        legacy = self.analyze([older])
        self.assertIsNone(legacy["presentationMetricsMilliseconds"]["decodeStages.backendCallMilliseconds"]["mean"])
        self.assertIsNone(legacy["decodeGPUClockUncertaintyNanoseconds"]["mean"])

    def test_invalid_nested_values_exclude_the_entire_matched_path(self):
        samples = []
        for value in [-1, True, "NaN"]:
            sample = frame(); sample["frameID"] += len(samples)
            sample["decodeStages"]["backendCallMilliseconds"] = value
            samples.append(sample)
        report = self.analyze(samples)
        metric = report["presentationMetricsMilliseconds"]["decodeStages.backendCallMilliseconds"]
        self.assertEqual((metric["count"], metric["missing"], metric["invalid"]), (0, 0, 3))
        self.assertEqual(report["matchedPaths"]["nativeGPU"]["completeCount"], 0)
        self.assertEqual(report["matchedPaths"]["coarse"]["completeCount"], 3)
        self.assertIsNone(ANALYZER.metric_value({"decodeStages": None}, "decodeStages.backendCallMilliseconds"))

    def test_mismatched_path_residuals_and_failed_gpu_submissions_remain_explicit(self):
        sample = frame(); sample["decodeStages"]["backendCallMilliseconds"] = 2
        failed = {**sample, "succeeded": False, "firstPacketToGPUEndMilliseconds": 19}
        report = self.analyze([sample], [failed])
        self.assertEqual(report["matchedPaths"]["nativeDecode"]["sumMinusTotalMilliseconds"]["mean"], 1)
        independent = report["independentGPUSubmissions"]
        self.assertEqual(independent["failedCount"], 1)
        self.assertEqual(independent["matchedPaths"]["nativeDecode"]["completeCount"], 0)
        self.assertEqual(independent["metricsMilliseconds"]["decodeStages.backendCallMilliseconds"]["count"], 0)

    def test_transport_subdivision_reconciles_through_presentation_and_gpu_end(self):
        sample = frame(); sample["transportStages"] = transport_stages()
        gpu = {**sample, "succeeded": True, "firstPacketToGPUEndMilliseconds": 19}
        report = self.analyze([sample], [gpu])
        for name in ["transport", "transportAvailability", "transportAndNativeGPU"]:
            path = report["matchedPaths"][name]
            self.assertEqual(path["completeCount"], 1)
            self.assertAlmostEqual(path["sumMinusTotalMilliseconds"]["mean"], 0)
        path = report["independentGPUSubmissions"]["matchedPaths"]["transportAndNativeGPUToRenderGPUEnd"]
        self.assertEqual(path["completeCount"], 1)
        self.assertAlmostEqual(path["sumMinusTotalMilliseconds"]["mean"], 0)

    def test_transport_missing_partial_and_invalid_stages_do_not_become_zero(self):
        complete = frame(); complete["transportStages"] = transport_stages()
        partial = frame(); partial["transportStages"] = transport_stages()
        partial["transportStages"]["partialFrame"] = True
        partial["transportStages"].pop("firstPacketToLastRequiredPacketMilliseconds")
        partial["transportStages"].pop("lastRequiredPacketToFECReadyMilliseconds")
        invalid = frame(); invalid["transportStages"] = transport_stages()
        invalid["transportStages"]["queueOfferToHandoffMilliseconds"] = -1
        legacy = frame()
        report = self.analyze([complete, partial, invalid, legacy])
        path = report["matchedPaths"]["transport"]
        self.assertEqual((path["completeCount"], path["incompleteCount"]), (1, 3))
        metric = report["presentationMetricsMilliseconds"]["transportStages.firstPacketToLastRequiredPacketMilliseconds"]
        self.assertEqual((metric["count"], metric["missing"], metric["invalid"]), (2, 2, 0))
        payload = report["transportPayload"]
        self.assertEqual(payload["partialFrameCount"], 1)
        self.assertEqual(payload["payloadCorrelations"][ANALYZER.TRANSPORT_TOTAL]["count"], 2)
        self.assertIsNone(payload["payloadCorrelations"][ANALYZER.TRANSPORT_TOTAL]["pearsonR"])

    def test_transport_correlations_use_only_paired_complete_frame_payloads(self):
        samples = []
        for index in range(2):
            sample = frame(); sample["frameID"] += index
            sample["transportStages"] = transport_stages()
            sample["transportStages"]["payloadBytes"] = (index + 1) * 1000
            sample["transportStages"]["firstPacketToLastRequiredPacketMilliseconds"] = index + 1
            sample["firstPacketToPresentationMilliseconds"] = (index + 1) * 21
            samples.append(sample)
        # Large unmatched durations/payloads must not contaminate the paired population.
        missing = frame(); missing["firstPacketToPresentationMilliseconds"] = 1000
        unknown_status = frame(); unknown_status["transportStages"] = {"payloadBytes": 1_000_000}
        report = self.analyze([*samples, missing, unknown_status])
        payload = report["transportPayload"]
        correlation = payload["payloadCorrelations"][ANALYZER.TOTAL]
        self.assertEqual((correlation["count"], correlation["excludedCount"]), (2, 2))
        self.assertEqual(correlation["pearsonR"], 1)
        self.assertEqual(correlation["payloadBytes"]["mean"], 1500)
        self.assertEqual(correlation["milliseconds"]["mean"], 31.5)
        rate = payload["payloadBitsPerReceiveSpanMegabitsPerSecond"]
        self.assertEqual((rate["count"], rate["excludedCount"], rate["mean"]), (2, 2, 8))

    def test_invalid_payload_sizes_and_zero_receive_span_are_not_rate_samples(self):
        samples = []
        for value in [0, -1, True, 1.5, "1000"]:
            sample = frame(); sample["transportStages"] = transport_stages()
            sample["transportStages"]["payloadBytes"] = value
            samples.append(sample)
        zero_span = frame(); zero_span["transportStages"] = transport_stages()
        zero_span["transportStages"]["firstPacketToLastRequiredPacketMilliseconds"] = 0
        report = self.analyze([*samples, zero_span])
        payload = report["transportPayload"]
        self.assertEqual((payload["payloadBytes"]["count"], payload["payloadBytes"]["invalid"]), (1, 5))
        self.assertEqual(payload["payloadBitsPerReceiveSpanMegabitsPerSecond"]["count"], 0)
        self.assertIsNone(payload["payloadBitsPerReceiveSpanMegabitsPerSecond"]["mean"])
        self.assertIsNone(payload["payloadCorrelations"][ANALYZER.TOTAL]["pearsonR"])

    def test_legacy_transport_and_raw_clock_fields_do_not_infer_intervals(self):
        sample = frame()
        sample["transportStages"] = {"firstPacketNanoseconds": 1, "lastRequiredPacketNanoseconds": 4}
        report = self.analyze([sample])
        self.assertEqual(report["matchedPaths"]["transport"]["completeCount"], 0)
        self.assertIsNone(report["transportPayload"]["payloadBytes"]["mean"])
        self.assertIsNone(report["transportPayload"]["payloadCorrelations"][ANALYZER.TOTAL]["pearsonR"])
        self.assertEqual(report["matchedPaths"]["coarse"]["completeCount"], 1)

    def test_actual_backend_is_never_inferred_from_request_or_legacy_export(self):
        legacy = self.analyze([frame()])
        self.assertIsNone(legacy["actualTransportBackend"])
        self.assertIsNone(legacy["requestedTransportBackend"])
        requested = self.analyze([frame()], settings={"transportBackend": "swiftNative"})
        self.assertIsNone(requested["actualTransportBackend"])
        self.assertEqual(requested["requestedTransportBackend"], "swiftNative")
        distinct = self.analyze([frame()], settings={"transportBackend": "commonC"},
                                actualTransportBackend="swiftNative")
        self.assertEqual(distinct["actualTransportBackend"], "swiftNative")
        self.assertEqual(distinct["requestedTransportBackend"], "commonC")
        unknown = self.analyze([frame()], settings={"transportBackend": "futureBackend"},
                               actualTransportBackend="futureBackend")
        self.assertIsNone(unknown["actualTransportBackend"])
        self.assertIsNone(unknown["requestedTransportBackend"])

    def test_network_observations_preserve_measured_zero_and_do_not_substitute_requested_fps(self):
        report = self.analyze([frame()], interface="en6", rttMilliseconds=0, rttVarianceMilliseconds=0,
            settings={"fps": 165}, stream={"networkJitterMilliseconds": 0, "receivedFramesPerSecond": 0,
                "networkRoundTrip": {"sampleCount": 3, "minimumMilliseconds": 0,
                                     "averageMilliseconds": 0, "maximumMilliseconds": 0}})
        network = report["networkObservations"]
        self.assertEqual(network["interfaceName"], "en6")
        self.assertEqual(network["latestRTTMilliseconds"], 0)
        self.assertEqual(network["latestRTTDeviationMilliseconds"], 0)
        self.assertEqual(network["frameArrivalVariationMilliseconds"], 0)
        self.assertEqual(network["observedReceivedFramesPerSecond"], 0)
        self.assertEqual(network["networkRoundTrip"]["sampleCount"], 3)
        missing = self.analyze([frame()], settings={"fps": 165})["networkObservations"]
        self.assertIsNone(missing["observedReceivedFramesPerSecond"])
        self.assertIsNone(missing["latestRTTMilliseconds"])
        self.assertIsNone(missing["frameArrivalVariationMilliseconds"])

    def test_network_observations_reject_invalid_values_and_unbounded_interface_strings(self):
        for value in [-1, True, "NaN", float("nan"), float("inf")]:
            network = ANALYZER.network_observations(
                {"rttMilliseconds": value, "rttVarianceMilliseconds": value},
                {"networkJitterMilliseconds": value, "receivedFramesPerSecond": value})
            for key in ["latestRTTMilliseconds", "latestRTTDeviationMilliseconds",
                        "frameArrivalVariationMilliseconds", "observedReceivedFramesPerSecond"]:
                self.assertIsNone(network[key])
        for value in ["en0\n", "10.0.0.1", "e" * 65, "é", 6]:
            self.assertIsNone(ANALYZER.network_observations({"interface": value}, {})["interfaceName"])
        for summary in [None, {"sampleCount": 0}, {"sampleCount": True},
                        {"sampleCount": 3, "minimumMilliseconds": 2,
                         "averageMilliseconds": 1, "maximumMilliseconds": 4}]:
            self.assertIsNone(ANALYZER.network_observations({}, {"networkRoundTrip": summary})["networkRoundTrip"])

    def test_build_identity_only_preserves_bounded_versions_and_existing_source_hashes(self):
        report = self.analyze([frame()], appVersion="0.2.0-beta.1", appBuild="42", buildConfiguration="release",
            capture={"sourceRevision": "A" * 40, "sourceTreeSHA256": "B" * 64, "unrelated": "private"})
        self.assertEqual(report["appBuild"], "42")
        self.assertEqual(report["buildIdentity"], {
            "appVersion": "0.2.0-beta.1", "appBuild": "42", "buildConfiguration": "release",
            "sourceRevision": "a" * 40, "sourceTreeSHA256": "b" * 64})
        legacy = self.analyze([frame()])["buildIdentity"]
        self.assertTrue(all(value is None for value in legacy.values()))
        invalid = self.analyze([frame()], appVersion="10.0.0.1", appBuild="42\nprivate", buildConfiguration="unknown",
            capture={"sourceRevision": "invalid", "sourceTreeSHA256": "f" * 65})["buildIdentity"]
        self.assertTrue(all(value is None for value in invalid.values()))


if __name__ == "__main__":
    unittest.main()
