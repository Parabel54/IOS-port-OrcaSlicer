"""Keep SDK/runtime selection shared by engine and standalone graphics checks."""
import hashlib
import json
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest

HELPER = Path(__file__).resolve().parents[2] / 'scripts/ios_simulator_helpers.sh'


class SimulatorRuntimeTests(unittest.TestCase):
    def test_bounded_command_preserves_stdin_and_failure_status(self):
        for code, status, marker in (("print('child-script-ran')", 0, 'child-script-ran'),
                                     ("raise SystemExit(7)", 1, '')):
            with self.subTest(code=code):
                result = subprocess.run(['bash', '-c', 'source "$1"; ios_test_run 5 python3 -',
                                         'stdin-test', str(HELPER)], input=code, capture_output=True, text=True)
                if status == 0:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn(marker, result.stdout)
                else:
                    self.assertNotEqual(result.returncode, 0, 'Child validation failure must fail the phase')

    def test_receipt_path_is_resolved_before_cold_launch(self):
        script = HELPER.with_name('test_ios_preview.sh').read_text()
        self.assertEqual(script.count('simctl get_app_container'), 1)
        lookup = script.index('simctl get_app_container')
        self.assertLess(script.index('simctl install'), lookup)
        self.assertLess(lookup, script.index('simctl launch'))
        self.assertIn('check_ios_preview_receipt.py', script[lookup:])

    def select(self, sdk, runtimes):
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory) / 'runtimes.json'
            fixture.write_text(json.dumps({'runtimes': runtimes}))
            return subprocess.run(['bash', '-c',
                                   'source "$1"; RUNTIME_FIXTURE="$2"; '
                                   'xcrun() { cat "$RUNTIME_FIXTURE"; }; ios_test_runtime "$3"',
                                   'runtime-test', str(HELPER), str(fixture), sdk],
                                  capture_output=True, text=True)

    @staticmethod
    def runtime(version, available=True):
        return {'version': version, 'isAvailable': available,
                'identifier': 'com.apple.CoreSimulator.SimRuntime.iOS-' + version.replace('.', '-')}

    def test_prefers_exact_sdk_then_available_version_in_same_family(self):
        rows = [self.runtime('26.2'), self.runtime('18.6'), self.runtime('18.5'), self.runtime('18.7', False)]
        exact = self.select('18.5', rows)
        self.assertEqual(exact.returncode, 0, exact.stderr)
        self.assertEqual(exact.stdout.strip(), self.runtime('18.5')['identifier'])
        fallback = self.select('18.4', rows)
        self.assertEqual(fallback.returncode, 0, fallback.stderr)
        self.assertEqual(fallback.stdout.strip(), self.runtime('18.6')['identifier'])

    def test_prefers_general_image_to_iphone_specific_runtime(self):
        general = self.runtime('27.2')
        specific = dict(general, identifier=general['identifier'] + '-iPhone19-4')
        for rows in ([general, specific], [specific, general]):
            selected = self.select('27.2', rows)
            self.assertEqual(selected.returncode, 0, selected.stderr)
            self.assertEqual(selected.stdout.strip(), general['identifier'])

    def test_ios27_prefers_iphone15_and_logs_an_actual_supported_fallback(self):
        prefix = "com.apple.CoreSimulator.SimDeviceType."
        runtime = self.runtime("27.2")
        for choices, expected in ((["iPhone-17", "iPhone-15"], "iPhone-15"),
                                  (["iPad-mini", "iPhone-17"], "iPhone-17"),
                                  (["iPad-mini"], None)):
            with self.subTest(choices=choices):
                runtime["supportedDeviceTypes"] = [{"identifier": prefix + d} for d in choices]
                result = subprocess.run(["bash", "-c", 'source "$1"; xcrun() { cat; }; ios_test_phone "$2"',
                                         "phone-test", str(HELPER), runtime["identifier"]],
                                        input=json.dumps({"runtimes": [runtime]}), capture_output=True, text=True)
                if expected is None:
                    self.assertNotEqual(result.returncode, 0)
                else:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.strip(), prefix + expected)

    def test_narrow_and_tablet_checks_use_supported_device_types(self):
        prefix = "com.apple.CoreSimulator.SimDeviceType."
        runtime = self.runtime("27.3")
        available = ["iPhone-15", "iPhone-16e", "iPad-mini", "iPad-Pro-13-inch-M5-12GB"]
        for family, expected in [("compact", "iPhone-16e"), ("tablet", "iPad-Pro-13-inch-M5-12GB"),
                                 ("tablet", None), ("compact", None)]:
            with self.subTest(family=family, expected=expected):
                types = available if expected else ["iPad-mini", "iPhone-18-Pro-Max"]
                runtime["supportedDeviceTypes"] = [{"identifier": prefix + d} for d in types]
                result = subprocess.run(["bash", "-c", 'source "$1"; xcrun() { cat; }; ios_test_device_type "$2" "$3"',
                                         "target-test", str(HELPER), runtime["identifier"], family],
                                        input=json.dumps({"runtimes": [runtime]}), capture_output=True, text=True)
                if expected:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.strip(), prefix + expected)
                else:
                    self.assertNotEqual(result.returncode, 0)

    def test_rejects_other_family_and_unavailable_runtime(self):
        result = self.select('18.5', [self.runtime('26.2'), self.runtime('18.5', False)])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('No available simulator runtime matches selected iOS SDK 18.5', result.stderr)


class RendererReceiptTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        path = HELPER.with_name('check_ios_preview_receipt.py')
        spec = importlib.util.spec_from_file_location('renderer_receipt', path)
        cls.module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.module)

    def receipt(self):
        return {'source': 'current-checkout', 'passed': True, 'completed': True,
                'tests': {name: True for name in self.module.EXPECTED_TESTS}}

    def test_accepts_all_required_checks_from_current_source(self):
        self.assertEqual(set(self.module.validate(self.receipt(), 'current-checkout')), self.module.EXPECTED_TESTS)

    def test_requires_the_embedded_dock_panel_result(self):
        receipt = self.receipt()
        self.assertTrue(receipt['tests'].pop('bundled_dock_panel'))
        with self.assertRaisesRegex(ValueError, 'missing required tests'):
            self.module.validate(receipt, 'current-checkout')
        receipt['tests']['bundled_dock_panel'] = False
        with self.assertRaisesRegex(ValueError, 'Renderer tests failed'):
            self.module.validate(receipt, 'current-checkout')

    def test_requires_fuzzy_slices_and_reports_python_failure(self):
        receipt = self.receipt()
        self.assertTrue(receipt['tests'].pop('bundled_fuzzy_slices'))
        with self.assertRaisesRegex(ValueError, 'missing required tests'):
            self.module.validate(receipt, 'current-checkout')
        receipt['tests']['bundled_fuzzy_slices'] = False
        receipt['diagnostics'] = {'bundled_fuzzy_slices': "No module named '_random'"}
        with self.assertRaisesRegex(ValueError, "bundled_fuzzy_slices: No module named '_random'"):
            self.module.validate(receipt, 'current-checkout')

    def test_requires_the_frame_written_by_this_renderer_run(self):
        with tempfile.TemporaryDirectory() as directory:
            receipt = Path(directory) / 'preview-renderer.json'
            frame = receipt.with_name('layered-beads.png')
            payload = b'\x89PNG\r\n\x1a\n' + b'frame digest test'
            fixtures = {}
            for name in self.module.EXPECTED_FRAMES:
                image = payload + name.encode()
                receipt.with_name(name).write_bytes(image)
                fixtures[name] = hashlib.sha256(image).hexdigest()
            data = dict(self.receipt(), frameSHA256=hashlib.sha256(payload).hexdigest(), fixtures=fixtures)
            receipt.write_text(json.dumps(data))
            with self.assertRaises(FileNotFoundError):
                self.module.validate_archive(receipt, 'current-checkout')
            frame.write_bytes(payload + b'changed')
            with self.assertRaises(ValueError):
                self.module.validate_archive(receipt, 'current-checkout')
            frame.write_bytes(payload)
            self.assertEqual(set(self.module.validate_archive(receipt, 'current-checkout')), self.module.EXPECTED_TESTS)

            half = receipt.with_name('cursor-half.png')
            full = receipt.with_name('cursor-full.png')
            full.write_bytes(half.read_bytes())
            with self.assertRaisesRegex(ValueError, 'Wrong image'):
                self.module.validate_archive(receipt, 'current-checkout')
            fixtures[full.name] = fixtures[half.name]
            receipt.write_text(json.dumps(data))
            with self.assertRaisesRegex(ValueError, 'Unchanged image'):
                self.module.validate_archive(receipt, 'current-checkout')

    def test_rejects_stale_missing_and_inconsistent_green_receipts(self):
        cases = []
        incomplete = self.receipt(); incomplete['completed'] = False; cases.append(incomplete)
        missing_completion = self.receipt(); del missing_completion['completed']; cases.append(missing_completion)
        stale = self.receipt(); stale['source'] = 'old-checkout'; cases.append(stale)
        for test in self.module.EXPECTED_TESTS:
            missing = self.receipt()
            del missing['tests'][test]
            cases.append(missing)
        failed = self.receipt(); failed['tests']['progressive_gpu'] = False; cases.append(failed)
        wrong_type = self.receipt(); wrong_type['tests']['progressive_gpu'] = 1; cases.append(wrong_type)
        empty = self.receipt(); empty['tests'] = {}; cases.append(empty)
        green = self.receipt(); green['passed'] = False; cases.append(green)
        for receipt in cases:
            with self.subTest(receipt=receipt), self.assertRaises(ValueError):
                self.module.validate(receipt, 'current-checkout')
