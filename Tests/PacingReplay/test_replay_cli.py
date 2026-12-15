"""Content oracles for the production-core replay CLI; no app/native/GPU work."""
from pathlib import Path
import json
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / '.build/pacing-cli-tests'


class PacingReplayCommandTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        OUT.mkdir(parents=True, exist_ok=True)
        with (OUT / 'compile.log').open('wb') as log:
            subprocess.run([sys.executable, str(ROOT / 'scripts/replay-pacing.py'),
                            '--scenario', 'perfect', '--output', str(OUT / 'perfect.json')],
                           cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True)
        cls.binary = ROOT / '.build/pacing-replay/pacing-replay'

    def scenario(self, name, raw=False):
        path = OUT / (name + '.json')
        args = [str(self.binary), '--scenario', name, '--output', str(path)]
        if raw:
            args += ['--capture-output', str(OUT / (name + '-capture.json'))]
        subprocess.run(args, cwd=ROOT, check=True, capture_output=True)
        result = json.loads(path.read_text())
        self.assertEqual(result['evidenceKind'], 'deterministicReplay')
        self.assertFalse(result['physicalAcceptanceEstablished'])
        self.assertEqual(result['intended'], result['terminal'])
        return result

    def test_perfect_capture_has_full_accounting_and_actual_complete_scored_window(self):
        result = json.loads((OUT / 'perfect.json').read_text())
        self.assertEqual(result['intended'], 25_260)
        self.assertEqual(result['presented'], result['intended'])
        self.assertEqual(result['admitted'], result['intended'])
        self.assertEqual(result['decoded'], result['intended'])
        self.assertEqual(result['terminal'], result['intended'])
        self.assertEqual(result['coverage'], 1)
        self.assertAlmostEqual(result['score'], 1)
        self.assertTrue(result['complete'])
        self.assertTrue(result['prescribedWindowComplete'])
        self.assertFalse(result['physicalAcceptanceEstablished'])

    def test_smooth_half_delivery_cannot_pass(self):
        result = self.scenario('half-delivery')
        self.assertEqual(result['intended'], 50_520)
        self.assertEqual(result['coverage'], 0.5)
        self.assertAlmostEqual(result['score'], 0)
        self.assertFalse(result['passesCadence'])

    def test_one_censor_is_kept_without_an_implicit_zero_censor_threshold(self):
        result = self.scenario('censored', raw=True)
        self.assertEqual(result['censored'], 1)
        self.assertEqual(result['explicitZero'], 0)
        self.assertGreater(result['coverage'], 0.995)
        self.assertTrue(result['passesCadence'])
        raw = json.loads((OUT / 'censored-capture.json').read_text())
        frame = next(f for f in raw['frames'] if f['hostFrameID'] == 20_003)
        self.assertNotIn('generation', frame)
        self.assertEqual(frame['terminal'], 'censored')

    def test_explicit_zero_is_not_relabelled_as_a_censor_or_gpu_presentation(self):
        result = self.scenario('explicit-zero')
        self.assertEqual(result['explicitZero'], 1)
        self.assertEqual(result['censored'], 0)
        self.assertEqual(result['presented'], result['intended'] - 1)

    def test_truncated_and_unavailable_references_cannot_supply_a_passing_run(self):
        truncated = self.scenario('truncated')
        self.assertFalse(truncated['complete'])
        self.assertFalse(truncated['prescribedWindowComplete'])
        self.assertIn('truncatedCapture', truncated['reasons'])
        unavailable = self.scenario('unavailable-reference')
        self.assertFalse(unavailable['passesCadence'])
        self.assertIn('unavailableReference', unavailable['reasons'])

    def test_mobile_slot_sequence_is_separate_from_raw_source_cadence(self):
        result = self.scenario('ninety-on-120')
        self.assertEqual(result['displayCase'], 'iPadPro')
        self.assertTrue(result['reference']['inferred'])
        self.assertTrue(result['reference']['feasible'])
        self.assertGreaterEqual(result['score'], 0.995)
        self.assertLess(result['rawSourceScore'], result['score'])
        self.assertTrue(result['passesCadence'])

    def test_full_transition_has_all_three_source_epochs_and_recoveries(self):
        result = self.scenario('transition')
        self.assertEqual(result['epochCount'], 3)
        self.assertTrue(result['prescribedWindowComplete'])
        self.assertTrue(result['passesCadence'])

    def test_modular_rtp_wrap_does_not_become_a_false_discontinuity(self):
        result = self.scenario('rtp-wrap')
        self.assertEqual(result['epochCount'], 1)
        self.assertTrue(result['passesCadence'])

    def test_variable_source_is_retained_without_a_fake_steady_rate_pass(self):
        result = self.scenario('variable-source')
        self.assertGreater(result['intended'], 0)
        self.assertEqual(result['runKind'], 'variableSource')
        self.assertFalse(result['passesCadence'])
        self.assertIn('inconsistentSource', result['reasons'])

    def test_raw_and_existing_diagnostics_envelope_round_trip_without_echoing_unrelated_fields(self):
        original = self.scenario('explicit-zero', raw=True)
        raw = json.loads((OUT / 'explicit-zero-capture.json').read_text())
        envelope = OUT / 'envelope.json'
        envelope.write_text(json.dumps({'pacingCapture': raw, 'ignored': 'DO_NOT_ECHO_UNRELATED_PAYLOAD'}))
        result_path = OUT / 'roundtrip.json'
        subprocess.run([str(self.binary), '--input', str(envelope), '--output', str(result_path)], check=True)
        result = json.loads(result_path.read_text())
        self.assertEqual(result['terminal'], original['terminal'])
        self.assertEqual(result['explicitZero'], 1)
        self.assertNotIn('DO_NOT_ECHO_UNRELATED_PAYLOAD', result_path.read_text())

    def test_invalid_flags_fail_without_silently_running_a_default_scenario(self):
        for args in [['--unknown', 'value'], ['--scenario'], ['--scenario', 'perfect', '--scenario', 'perfect'],
                     ['--scenario', 'perfect', '--input', 'capture.json']]:
            result = subprocess.run([str(self.binary), *args], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, '')
            self.assertIn('invalid arguments or capture', result.stderr)

    def test_unknown_capture_schema_is_not_silently_relabelled_as_version_one(self):
        self.scenario('explicit-zero', raw=True)
        raw = json.loads((OUT / 'explicit-zero-capture.json').read_text())
        raw['schemaVersion'] = 999
        path = OUT / 'future-schema.json'
        path.write_text(json.dumps(raw))
        result = subprocess.run([str(self.binary), '--input', str(path)], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, '')


if __name__ == '__main__':
    unittest.main(verbosity=2)
