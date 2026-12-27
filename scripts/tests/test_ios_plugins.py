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

    def test_mobile_stamp_preserves_export_bytes_at_any_file_size(self):
        comment = b'; Orca press pause (host=File)'
        block = b';' + b'x' * (64 * 1024 - 2)
        large_payload = b'G1 X5\n' * 3_000_000
        cases = (
            (b'', comment + b'\n'),
            (b'G1 X5', b'G1 X5\n' + comment + b'\n'),
            (b'; first\rG1 X5\r', b'; first\r' + comment + b'\rG1 X5\r'),
            (block + b'\r\n\xff\x00\rG1 X5\n',
             block + b'\r\n' + comment + b'\r\n\xff\x00\rG1 X5\n'),
            (block + block + b'\nG1 X5', block + block + b'\n' + comment + b'\nG1 X5'),
            (b'; first\n' + large_payload, b'; first\n' + comment + b'\n' + large_payload),
        )
        with tempfile.TemporaryDirectory() as root:
            runtime = Path(root) / 'OrcaPython'
            packager.stage_library(Path(sysconfig.get_path('stdlib')), runtime)
            code = """import sys
sys.path[:] = [sys.argv[1]]
import orca
config = sys.argv[2]
for source, target in zip(sys.argv[3::2], sys.argv[4::2]):
    assert orca.dispatch(source, 'plate.gcode', 'File', config, target)
    try:
        orca.dispatch(source, 'plate.gcode', 'File', config, target)
    except FileExistsError:
        pass
    else:
        raise AssertionError('The adapter overwrote an existing working file')
"""
            paths = []
            for index, (original, _) in enumerate(cases):
                source = Path(root) / f'original {index}.gcode'
                source.write_bytes(original)
                paths.append((source, Path(root) / f'working {index}.gcode'))
            subprocess.run([sys.executable, '-I', '-S', '-B', '-c', code, str(runtime),
                            json.dumps({'stamp_text': 'Orca\r\npress\0pause'}),
                            *(str(path) for pair in paths for path in pair)], check=True)
            for (source, target), (original, expected) in zip(paths, cases):
                self.assertEqual(source.read_bytes(), original)
                self.assertEqual(target.read_bytes(), expected)

if __name__ == '__main__':
    unittest.main()
