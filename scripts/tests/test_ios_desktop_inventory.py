"""Audit desktop registrations and mobile entry points against the iOS inventory."""

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INVENTORY = ROOT / 'docs/HLSD/ios-desktop-coverage.md'
CANVAS = 'src/slic3r/GUI/GLCanvas3D.cpp'
MAIN_FRAME = 'src/slic3r/GUI/MainFrame.cpp'
GIZMOS = 'src/slic3r/GUI/Gizmos/GLGizmosManager.cpp'
HOST_FACTORY = 'src/slic3r/Utils/PrintHost.cpp'
HOST_OPTIONS = 'src/libslic3r/PrintConfig.cpp'
MOBILE = 'ios/OrcaSlicerApp/OrcaSlicerApp.swift'
MOBILE_SCENE = 'ios/OrcaSlicerApp/PlateSceneView.swift'
MOBILE_ENGINE = 'ios/OrcaSlicerApp/OrcaEngine.swift'
BASELINE = 'v2.5.4'
PORT_REVISION = '850ff77c2'

# Recognize quoted strings before comments and braces, so URLs, braces in
# labels, and commented-out gizmos cannot become registrations.
TOKEN = re.compile(r'''"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|//[^\n]*|/\*.*?\*/|[{}]''', re.S)


def code_body(source, declaration):
    source = TOKEN.sub(lambda match: ' ' if match[0].startswith(('//', '/*')) else match[0], source)
    start = source.index('{', source.index(declaration) + len(declaration))
    depth = 0
    for token in TOKEN.finditer(source, start):
        if token[0] == '{':
            depth += 1
        elif token[0] == '}':
            depth -= 1
            if depth == 0:
                return source[start + 1:token.start()]
    raise ValueError(f'Unclosed body for {declaration}')


def inline_code(cell):
    return re.findall(r'`([^`]+)`', cell)


def inventory_rows(title):
    contents = INVENTORY.read_text(encoding='utf-8')
    section = contents.split(f'\n## {title}\n', 1)[1].split('\n## ', 1)[0]
    return [line.strip('|').split('|') for line in section.splitlines() if line.startswith('| `')]


def swift_raw_cases(source, declaration):
    body = code_body(source, declaration)
    declarations = re.findall(r'^\s*case[ \t]+([^\n]*)', body, re.M)
    return {name for line in declarations for name in re.findall(r'\b(\w+)\s*=\s*"', line)}


def read_tree(path):
    return (ROOT / path).read_text(encoding='utf-8')


def has_revision(revision):
    return subprocess.run(['git', 'cat-file', '-e', f'{revision}^{{commit}}'], cwd=ROOT,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def read_revision(revision, path):
    return subprocess.check_output(['git', 'show', f'{revision}:{path}'], cwd=ROOT, encoding='utf-8')


class DesktopInventoryTests(unittest.TestCase):
    def assert_inventory(self, title, registrations):
        rows = [inline_code(row[0])[0] for row in inventory_rows(title)]
        self.assertCountEqual(registrations, rows, f'Review the {title} inventory when registrations change')
        self.assertEqual(len(rows), len(set(rows)), f'Duplicate rows in {title}')

    def check_desktop(self, read):
        canvas = read(CANVAS)
        for function, toolbar, title in (
            ('_init_main_toolbar()', 'm_main_toolbar', 'Main toolbar'),
            ('_init_assemble_view_toolbar()', 'm_assemble_view_toolbar', 'Assembly toolbar'),
        ):
            body = code_body(canvas, 'bool GLCanvas3D::' + function)
            names = re.findall(r'\bitem\.name\s*=\s*"([^"]+)"', body)
            registered = re.findall(rf'\b{toolbar}\.add_item\s*\(', body)
            self.assertEqual(len(names), len(registered), f'Review extraction for {function}')
            self.assert_inventory(title, names)

        menu = code_body(canvas, 'void GLCanvas3D::_render_canvas_toolbar()')
        names = re.findall(r'\bcreate_menu_item\(\s*_utf8\(L\("([^"]+)"', menu)
        self.assertEqual(len(names), len(re.findall(r'\bcreate_menu_item\s*\(', menu)),
                         'Review extraction for the canvas menu')
        self.assert_inventory('Canvas View menu', names)

        print_actions = code_body(read(MAIN_FRAME), 'const char* print_select_type_key(')
        selectable = re.findall(r'\bcase MainFrame::\w+\s*:\s*return\s*"([^"]+)"', print_actions)
        self.assert_inventory('Slice and print actions', selectable)

        gizmos = code_body(read(GIZMOS), 'bool GLGizmosManager::init()')
        add = r'\bm_gizmos\.(?:emplace_back|push_back)\s*\('
        registrations = re.findall(add + r'\s*(?:new\s+|(?:std::)?make_unique<)(GLGizmo\w+)', gizmos)
        self.assertEqual(len(registrations), len(re.findall(add, gizmos)), 'Review extraction for gizmo registration')
        self.assert_inventory('Gizmos', registrations)

        factory = code_body(read(HOST_FACTORY), 'PrintHost* PrintHost::get_print_host(')
        hosts = dict(re.findall(r'\bcase\s+(ht\w+)\s*:\s*return\s+new\s+(\w+)', factory))
        self.assertCountEqual(hosts, re.findall(r'\bcase\s+(ht\w+)\s*:', factory))
        self.assertIn('if (tech == ptFFF)', factory)
        sla = re.search(r'\belse\s*\{\s*return\s+new\s+(\w+)', factory)
        self.assertIsNotNone(sla, 'Review the separate SLA factory route')
        hosts['ptSLA'] = sla[1]
        self.assertCountEqual(hosts.values(), re.findall(r'\breturn\s+new\s+(\w+)', factory))
        self.assert_inventory('Printer hosts', hosts)

        config = code_body(read(HOST_OPTIONS), 's_keys_map_PrintHostType')
        declared_keys = re.findall(r'\{\s*"([^"]+)"\s*,\s*(ht\w+)\s*\}', config)
        rows = inventory_rows('Printer hosts')
        self.assertCountEqual(declared_keys, [(inline_code(row[1])[0], inline_code(row[0])[0])
                                             for row in rows if inline_code(row[1])])
        self.assertEqual(hosts, {inline_code(row[0])[0]: inline_code(row[2])[0] for row in rows})

    def test_worktree_desktop_registrations_match_inventory(self):
        self.check_desktop(read_tree)

    def test_reference_desktop_registrations_match_inventory(self):
        if not has_revision(BASELINE) or not has_revision(PORT_REVISION):
            self.skipTest('Reference history absent from shallow checkout. Working-tree audit still runs.')
        for revision in (BASELINE, PORT_REVISION):
            with self.subTest(revision=revision):
                self.check_desktop(lambda path: read_revision(revision, path))

    def check_mobile_hosts(self, app, baseline=False):
        rows = inventory_rows('Printer hosts')
        routes = {name for row in rows for name in inline_code(row[3])}
        # The historical picker stays fixed as new adapters reach the current app.
        historical = {'moonraker', 'octoprint', 'prusalink', 'duet', 'flashforge', 'flashforgeTCP'}
        self.assertTrue(historical.issubset(routes))
        expected = historical if baseline else routes
        current = swift_raw_cases(app, 'enum PrinterHostType:')
        self.assertEqual(current, expected)
        for entry in ('connectPrinterHost', 'uploadGCodeToHost', 'startHostPrint', 'refreshHostJobStatus'):
            body = code_body(app, f'private func {entry}(')
            labels = re.findall(r'^\s*case\s+([^:]+):', body, re.M)
            routed = {name for label in labels for name in re.findall(r'\.(\w+)', label)}
            self.assertEqual(routed, current, f'Host picker and {entry} dispatch differ')

    def test_mobile_host_picker_and_device_actions_match_inventory(self):
        self.check_mobile_hosts(read_tree(MOBILE))

    def test_reference_host_picker_matches_inventory(self):
        if not has_revision(PORT_REVISION):
            self.skipTest('Audited iOS revision absent from shallow checkout')
        self.check_mobile_hosts(read_revision(PORT_REVISION, MOBILE), baseline=True)

    def test_mobile_toolbar_actions_reach_model_commands(self):
        app = read_tree(MOBILE)
        for entry, commands in (
            ('private var plateTabsRow:', ('engine.addPlate(', 'engine.selectPlate(', 'engine.removeCurrentPlate(', 'sliceAll()')),
            ('private func startSlice(', ('engine.slice(allPlates:',)),
            ('private func exportSlicedProject(', ('engine.exportSlicedProject()',)),
            ('private var slicedPlateFiles:', ('engine.loadSlicedArchive(', 'engine.loadGCode(')),
            ('private var plateToolsRow:', ('engine.autoOrient(', 'arrangeControls', 'engine.explode(')),
            ('private var arrangeControls:', ('engine.arrange(',)),
            ('private var modelLibrary:', ('engine.addPrimitive(', 'engine.addText(', 'await engine.arrange(spacing:')),
            ('private struct MeshToolsPanel:', ('run(.copies(', 'run(.split(toObjects: true',
                                                'run(.split(toObjects: false', 'run(.simplify(',
                                                'action: openCut', 'run(.boolean(')),
            ('private func chooseGizmo(', ('mode == .cut', 'engine.cutBounds(object:', 'planeCut = PlaneCutSetup(')),
            ('private func applyPlaneCut(', ('engine.editMesh(.cut(', 'point: plane.point', 'normal: plane.normal')),
            ('private struct LayerHeightPanel:', ('engine.editMesh(.layerHeights(', 'run(.brush(')),
        ):
            body = code_body(app, entry)
            for command in commands:
                with self.subTest(entry=entry, command=command):
                    self.assertIn(command, body)

        engine = read_tree(MOBILE_ENGINE)
        body = code_body(engine, 'func editMesh(')
        for command in ('orca_session_set_object_instances', 'orca_session_split_model', 'orca_session_lay_on_copy_face',
                        'orca_session_edit_layer_profile', 'orca_session_brush_layer_profile',
                        'orca_session_simplify_mesh', 'orca_session_cut_object_plane', 'orca_session_mesh_boolean'):
            with self.subTest(native_command=command):
                self.assertIn(command + '(', body)

    def test_mobile_modes_and_view_preferences_match_inventory(self):
        app = read_tree(MOBILE)
        scene = read_tree(MOBILE_SCENE)
        modes = {name for row in inventory_rows('Gizmos') for name in inline_code(row[1])}
        self.assertEqual(swift_raw_cases(app, 'enum GizmoMode:'), modes | {'select'})
        self.assertEqual(swift_raw_cases(scene, 'enum PlateTouchMode:'),
                         {'orbit', 'pan', 'select', 'move', 'rotate', 'scale', 'layOnFace'})
        controls = code_body(app, 'private var cameraViewMenuItems:')
        preferences = dict(re.findall(r'@AppStorage\("([^"]+)"\)\s+private var (\w+)', app))
        for title, setting, key in (
            ('3D Navigator', 'show3DNavigator', 'orca.show3DNavigator'),
            ('Zoom button', 'showZoomButton', 'orca.showZoomButton'),
            ('Axes', 'showPlateAxes', 'orca.showPlateAxes'),
            ('Gridlines', 'showPlateGridlines', 'orca.showPlateGridlines'),
        ):
            with self.subTest(control=title):
                self.assertRegex(controls, rf'Toggle\("{title}",\s*isOn:\s*\${setting}\)')
                self.assertEqual(preferences[key], setting)
        self.assertIn('Picker("Projection", selection: projectionSelection)', controls)
        self.assertEqual(preferences['orca.usePerspectiveCamera'], 'usePerspectiveCamera')
        self.assertIn('Toggle("Auto Perspective", isOn: automaticPerspectiveSelection)', controls)
        self.assertEqual(preferences['orca.autoPerspective'], 'autoPerspective')
        for title, setting in (('Overhangs', 'showPrepareOverhangs'), ('Outline', 'showPrepareOutline'),
                               ('Wireframe', 'showPrepareWireframe'), ('X-Ray', 'showPrepareXRay')):
            with self.subTest(control=title):
                self.assertRegex(controls, rf'Toggle\("{title}",\s*isOn:\s*\${setting}\)')
        self.assertEqual(preferences['orca.showPrepareOverhangs'], 'showPrepareOverhangs')
        self.assertEqual(preferences['orca.showPrepareOutline'], 'showPrepareOutline')
        stage = code_body(app, 'private var plateStage:')
        self.assertIn('showOutline: mainTab == .prepare && showPrepareOutline', stage)

        self.assertIn('Toggle("Labels", isOn: $showPrepareLabels)', controls)
        self.assertEqual(preferences['orca.showPrepareLabels'], 'showPrepareLabels')
        self.assertRegex(app, r'@AppStorage\("orca\.showPrepareLabels"\)\s+private var showPrepareLabels = false')
        self.assertRegex(stage, r'objectLabels: mainTab == \.prepare && showPrepareLabels && gizmoMode == \.select && !moveMode\s*\? engine\.prepareObjectLabels : \[\]')
        self.assertIn('orca_session_object_instance_center(', code_body(read_tree(MOBILE_ENGINE), 'var prepareObjectLabels:'))


if __name__ == '__main__':
    unittest.main()
