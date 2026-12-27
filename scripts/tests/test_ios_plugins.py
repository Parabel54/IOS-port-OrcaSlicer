"""Package integrity and behavior of the actual bundled desktop plugins."""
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
            expected = {'orca_gcode_stamp_plugin_any.py', 'orca_dock_panel_plugin_any.py', 'orca_inset_plugin_any.py'}
            self.assertEqual({p.name for p in runtime.glob('*_plugin_*.py')}, expected)
            for plugin in expected:
                self.assertEqual((runtime / plugin).read_bytes(), (ROOT / 'sandboxes' / plugin).read_bytes())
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

    def test_desktop_dock_panel_uses_current_plate_and_its_own_callbacks(self):
        with tempfile.TemporaryDirectory() as root:
            runtime = Path(root) / 'OrcaPython'
            packager.stage_library(Path(sysconfig.get_path('stdlib')), runtime)
            code = """import sys
sys.path[:] = [sys.argv[1]]
import json
import orca
from orca_dock_panel_plugin_any import PAGE

def dispatch(action, objects=None, **request):
    return json.loads(orca.dispatch_dock_panel(json.dumps(dict(
        action=action, objects=[] if objects is None else objects, **request))))

def post(panel_id, command, objects=None):
    return dispatch('message', objects, panel_id=panel_id, message={'command': command})

opened = dispatch('open')
panel_id = opened['panel_id']
assert opened == dict(panel_id=panel_id, visible=True, closed=False, messages=[], html=PAGE,
                      title='Dock Panel Demo', width=320, height=480, dock='right'), opened
objects = [{'name': 'Bracket ü <test>', 'volumes': 2, 'instances': 3},
           {'name': '', 'volumes': 1, 'instances': 0}]
refreshed = post(panel_id, 'refresh', objects)
assert refreshed == dict(panel_id=panel_id, visible=True, closed=False, messages=[
    {'command': 'objects', 'objects': [objects[0], dict(objects[1], name='(unnamed)')]}]), refreshed
new_objects = [{'name': 'Changed plate', 'volumes': 7, 'instances': 1}]
assert post(panel_id, 'refresh', new_objects)['messages'] == [{'command': 'objects', 'objects': new_objects}]
assert post(panel_id, 'refresh')['messages'] == [{'command': 'objects', 'objects': []}]

hidden = post(panel_id, 'hide')
assert hidden == dict(panel_id=panel_id, visible=False, closed=False, messages=[]), hidden
assert dispatch('open') == opened
closed = dispatch('close', panel_id=panel_id)
assert closed == dict(panel_id=panel_id, visible=False, closed=True, messages=[]), closed
assert dispatch('close', panel_id=panel_id) == closed

reopened = dispatch('open')
new_id = reopened['panel_id']
assert new_id > panel_id and reopened == dict(opened, panel_id=new_id), reopened
assert post(panel_id, 'hide') == closed
assert dispatch('close', panel_id=panel_id) == closed
assert post(new_id, 'refresh', new_objects)['visible']
for invalid in (dict(action='message', panel_id=new_id, message='refresh', objects=[]),
                dict(action='message', panel_id=True, message={'command': 'hide'}, objects=[]),
                dict(action='message', panel_id=new_id, message={}, objects=[{'name': 'Bad', 'volumes': -1}])):
    try:
        orca.dispatch_dock_panel(json.dumps(invalid))
    except (TypeError, ValueError):
        pass
    else:
        raise AssertionError(invalid)
assert dispatch('open') == reopened
large = [{'name': 'x' * 80_000, 'volumes': 1, 'instances': 1}]
assert post(new_id, 'refresh', large)['messages'] == [{'command': 'objects', 'objects': large}]
assert dispatch('close', panel_id=new_id)['closed']
"""
            subprocess.run([sys.executable, '-I', '-S', '-B', '-c', code, str(runtime)], check=True)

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
