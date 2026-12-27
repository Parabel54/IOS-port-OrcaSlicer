"""Package integrity and post-export behavior of the actual bundled desktop plugin."""
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import sysconfig
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('stage_plugins', ROOT / 'scripts/prepare_ios_plugins.py')
packager = importlib.util.module_from_spec(spec)
spec.loader.exec_module(packager)


class PluginTests(unittest.TestCase):
    def test_incorrect_archive_is_rejected_before_extraction(self):
        with tempfile.TemporaryDirectory() as root:
            archive = Path(root) / 'support.tar.gz'
            archive.write_bytes(b'corrupt')
            with self.assertRaisesRegex(ValueError, 'checksum'):
                packager.stage(archive, 'iphoneos', 'arm64', Path(root) / 'staged')
            self.assertFalse((Path(root) / 'staged').exists())

    def test_desktop_script_runs_with_only_bundled_python_files(self):
        with tempfile.TemporaryDirectory() as root:
            runtime = Path(root) / 'OrcaPython'
            packager.stage_library(Path(sysconfig.get_path('stdlib')), runtime)
            self.assertEqual((runtime / packager.PLUGIN).read_bytes(), (ROOT / 'sandboxes' / packager.PLUGIN).read_bytes())
            self.assertEqual([p.name for p in runtime.glob('*_plugin_*.py')], [packager.PLUGIN])
            path = Path(root) / 'plate.gcode'
            path.write_bytes(b'; generated\nG1 X5\n')
            code = """import sys
sys.path[:] = [sys.argv[1]]
import orca
assert orca.dispatch(sys.argv[2], 'plate.gcode', 'File', sys.argv[3])
assert orca.dispatch(sys.argv[2], 'plate.gcode', 'OctoPrint', '{}')
assert len(orca._registered) == 1
"""
            subprocess.run([sys.executable, '-I', '-S', '-B', '-c', code, str(runtime), str(path),
                            json.dumps({'stamp_text': 'Orca ü\r\nM112'})], check=True)
            self.assertEqual(path.read_text(), '; generated\n; processed by the OrcaSlicer G-code Stamp plugin '
                             '(host=OctoPrint)\n; Orca ü M112 (host=File)\nG1 X5\n')

if __name__ == '__main__':
    unittest.main()
