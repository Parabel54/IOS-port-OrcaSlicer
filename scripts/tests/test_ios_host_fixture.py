import subprocess
import sys
import unittest
from pathlib import Path


SCRIPTS = Path(__file__).resolve().parents[1]


class MacFixtureTests(unittest.TestCase):
    def test_helpers_cannot_hold_output_open_after_success_failure_or_signal(self):
        # Simulate an abandoned server that inherited the fixture's stderr.
        # capture_output will still be waiting for EOF if the server survives.
        for action, code in (("pass", 0), ("sys.exit(7)", 7), ("os.kill(os.getpid(), 9)", 137)):
            with self.subTest(action=action):
                test = (
                    "import os, subprocess, sys; "
                    "subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)']); "
                    "print('ready', flush=True); " + action
                )
                result = subprocess.run([sys.executable, 'run_ios_host_fixture.py', sys.executable, '-c', test],
                                        cwd=SCRIPTS, capture_output=True, text=True, timeout=10)
                self.assertIn('ready', result.stdout)
                self.assertEqual(result.returncode, code, result.stderr)

    def test_timeout_is_a_failure(self):
        command = ("from run_ios_host_fixture import run; import sys; "
                   "sys.exit(run([sys.executable, '-c', 'import time; time.sleep(30)'], timeout=0.25))")
        result = subprocess.run([sys.executable, '-B', '-c', command], cwd=SCRIPTS,
                                capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 124, result.stderr)
        self.assertIn('timed out', result.stderr)
