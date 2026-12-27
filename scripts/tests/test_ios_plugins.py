"""Package integrity and behavior of the actual bundled desktop plugins."""
import importlib.util
import json
import re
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
    def test_manager_describes_exactly_the_packaged_desktop_scripts(self):
        native = (ROOT / "ios/OrcaSlicerApp/NativePostProcessing.swift").read_text()
        catalog = native.split("enum BundledPlugin: String", 1)[1]
        scripts = dict(re.findall(r'case \.(\w+): return "([\w]+_plugin_any.py)"', catalog))
        self.assertCountEqual(scripts.values(), packager.PLUGINS)
        for identifier, filename in scripts.items():
            with self.subTest(plugin=identifier):
                metadata = dict(re.findall(r'^# (name|version|author) = "([^"]+)"$',
                                           (ROOT / "sandboxes" / filename).read_text(), re.M))
                self.assertIn(f'case {identifier} = "{metadata["name"]}"', catalog)
                self.assertEqual(metadata["author"], "SoftFever" if identifier == "twistify" else "OrcaSlicer")
                self.assertRegex(catalog, rf'case [^:]*\.{identifier}[^:]*: return "{re.escape(metadata["version"])}"')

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
            expected = {'orca_gcode_stamp_plugin_any.py', 'orca_dock_panel_plugin_any.py',
                        'orca_inset_plugin_any.py', 'orca_fuzzy_slices_plugin_any.py', 'orca_twistify_plugin_any.py'}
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

    def test_fuzzy_slices_runs_original_script_with_live_rings(self):
        with tempfile.TemporaryDirectory() as root:
            runtime = Path(root) / 'OrcaPython'
            packager.stage_library(Path(sysconfig.get_path('stdlib')), runtime)
            code = """import sys
sys.path[:] = [sys.argv[1], sys.argv[2]]
import orca

class Job:
    def __init__(self):
        self.layer = 0
        self.edits = []
        self.stop = False

    def call(self, operation, index=0, value=0, coordinates=None):
        if operation == "cancelled":
            return self.stop
        if operation == "layers":
            return 3
        if operation == "layer":
            self.layer = index
            return 1
        if operation == "region":
            return 1
        if operation == "hole_count":
            return 1
        assert operation in {"contour", "holes", "merge"}, operation
        self.edits.append((self.layer, operation, coordinates))
        return 0

    @staticmethod
    def read(surface, ring):
        assert surface == 0
        if ring:
            return [(2000, 2000), (2000, 6000), (6000, 6000), (6000, 2000)]
        return [(0, 0), (10000, 0), (10000, 10000), (0, 10000)]

job = Job()
assert orca.dispatch_fuzzy(job.call, job.read, 0.001, 0.3, 0.8, 1, 1)
assert [(layer, op) for layer, op, _ in job.edits] == [
    (1, "contour"), (1, "holes"), (1, "merge"), (2, "contour"), (2, "holes"), (2, "merge")]
assert len(job.edits[0][2]) > 10 and job.edits[1][2][0] == 1
repeat = Job()
assert orca.dispatch_fuzzy(repeat.call, repeat.read, 0.001, 0.3, 0.8, 1, 1)
assert job.edits == repeat.edits
assert job.edits[0][2] != job.edits[3][2]
no_holes = Job()
assert orca.dispatch_fuzzy(no_holes.call, no_holes.read, 0.001, 0.3, 0.8, 0, 0)
assert [entry[0] for entry in no_holes.edits] == [0, 0, 1, 1, 2, 2]
assert all(entry[1] != "holes" for entry in no_holes.edits)
cancelled = Job()
cancelled.stop = True
assert orca.dispatch_fuzzy(cancelled.call, cancelled.read, 0.001, 0.3, 0.8, 1, 0)
assert not cancelled.edits
assert not hasattr(orca.slicing, "unscale")
"""
            shared = sysconfig.get_config_var('DESTSHARED') or sysconfig.get_path('stdlib')
            subprocess.run([sys.executable, '-I', '-S', '-B', '-c', code, str(runtime), shared], check=True)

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
