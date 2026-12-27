from contextlib import redirect_stdout
import hashlib
import importlib.util
from io import StringIO
import json
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "check_ios_workspace_layout.py"
SPEC = importlib.util.spec_from_file_location("check_ios_workspace_layout", SCRIPT)
LAYOUT = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(LAYOUT)
SOURCE = "a" * 40
RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"
PHONE = "com.apple.CoreSimulator.SimDeviceType.iPhone-17"


def receipt(screen):
    return dict(source=SOURCE, systemVersion="27.0", simulatorModel="iPhone18,3", screen=screen,
                width=393, height=750, contentWidth=393, contentHeight=460, nativeEngine=False,
                syntheticToolpaths=20 if screen == "Preview" else 0,
                supportToolpaths=5 if screen == "Preview" else 0)


def image(width, height, seed=b""):
    return b"\x89PNG\r\n\x1a\n" + b"\x00\x00\x00\rIHDR" + struct.pack(">II", width, height) + seed


class WorkspaceLayoutReceiptTests(unittest.TestCase):
    def test_rejects_stale_native_incomplete_and_wrong_runtime_captures(self):
        LAYOUT.verify_screen(receipt("Preview"), SOURCE, "Preview", "27.0.0")
        for update in ({"source": "stale"}, {"screen": "Device"}, {"nativeEngine": True},
                       {"systemVersion": "26.0"}, {"systemVersion": "27.1"}, {"width": 0},
                       {"contentHeight": 1}, {"contentWidth": 800}, {"supportToolpaths": 0}):
            with self.subTest(update=update), self.assertRaises(ValueError):
                LAYOUT.verify_screen(dict(receipt("Preview"), **update), SOURCE, "Preview", "27.0")

    def test_legacy_capture_cannot_stand_in_for_ios27(self):
        legacy = dict(receipt("Preview"), systemVersion="18.5")
        LAYOUT.verify_screen(legacy, SOURCE, "Preview", "18.5.0")
        with self.assertRaises(ValueError):
            LAYOUT.verify_screen(legacy, SOURCE, "Preview", "27.0")

    def test_rejects_invalid_and_tiny_screenshots(self):
        self.assertEqual(LAYOUT.png_size(image(1179, 2556)), (1179, 2556))
        for data in (b"not a screenshot", image(1, 1)):
            with self.subTest(data=data), self.assertRaises(ValueError):
                LAYOUT.png_size(data)

    def test_keeps_source_target_and_per_screen_proof_in_artifact(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "app"
            evidence = Path(directory) / "evidence"
            app.mkdir()
            evidence.mkdir()
            for screen in LAYOUT.SCREENS:
                (app / f"{screen.lower()}.ready.json").write_text(json.dumps(receipt(screen)))
            (app / "layout-complete.txt").touch()
            catalog = {"devices": {RUNTIME: [{"udid": "test-phone", "state": "Booted",
                                            "deviceTypeIdentifier": PHONE}]},
                       "runtimes": [{"identifier": RUNTIME, "version": "27.0", "buildversion": "24A123"}]}

            def screenshot(command, **_):
                path = Path(command[-1])
                path.write_bytes(image(1179, 2556, path.name.encode()))

            # Exercise the host protocol here. The simulator job supplies actual
            # SwiftUI receipts and compositor screenshots through these same paths.
            with patch.object(LAYOUT.subprocess, "check_output", return_value=json.dumps(catalog)), \
                 patch.object(LAYOUT.subprocess, "run", side_effect=screenshot), redirect_stdout(StringIO()):
                LAYOUT.main([str(app), str(evidence), "test-phone", SOURCE, RUNTIME, PHONE])

            output = json.loads((evidence / "workspace-layout.json").read_text())
            self.assertEqual(output["source"], SOURCE)
            self.assertEqual(output["deviceType"], PHONE)
            self.assertEqual(output["runtimeBuild"], "24A123")
            self.assertEqual([entry["screen"] for entry in output["captures"]], list(LAYOUT.SCREENS))
            for capture in output["captures"]:
                name = capture["screen"].lower()
                self.assertTrue((app / f"{name}.captured").is_file())
                self.assertEqual(capture["sha256"], hashlib.sha256((evidence / f"{name}.png").read_bytes()).hexdigest())


if __name__ == "__main__":
    unittest.main()
