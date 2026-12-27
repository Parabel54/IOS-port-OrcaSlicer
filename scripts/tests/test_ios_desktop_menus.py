"""Compare active desktop menu registrations with documented iOS entry points."""

from collections import Counter, defaultdict
from pathlib import Path
import re
import sys
import unittest

if __package__:
    from .test_ios_desktop_inventory import code_body, has_revision, read_revision, read_tree
else:
    from test_ios_desktop_inventory import code_body, has_revision, read_revision, read_tree

DESKTOP = '74449c731fb5ebcbb13dd950aa2016feef83a76c'  # v2.5.4
MOBILE = 'de9576f3288eb99e1062c94ad4d6fc03648d0ae7'
MAIN_FRAME = 'src/slic3r/GUI/MainFrame.cpp'
TOP_BAR = 'src/slic3r/GUI/BBLTopbar.cpp'
APP = 'ios/OrcaSlicerApp/OrcaSlicerApp.swift'
ENGINE = 'ios/OrcaSlicerApp/OrcaEngine.swift'
SCENE = 'ios/OrcaSlicerApp/PlateSceneView.swift'
IMPORT = 'ios/OrcaSlicerApp/DocumentImport.swift'
CLOUD = 'ios/OrcaSlicerApp/CloudAccountPanel.swift'
DOCUMENT = Path(__file__).resolve().parents[2] / 'docs/HLSD/ios-desktop-menus.md'
PLATFORMS = {'macOS': {'__APPLE__'}, 'Windows': {'__WINDOWS__'}, 'Linux': {'__linux__'}}
MENU_MACROS = set().union(*PLATFORMS.values(), {'SLIC3R_CAD', '_MSW_DARK_MODE'})

TARGET = r'(?:m_topbar->Get(?:Top|Calib)Menu\(\)|\w+)'
LABEL = r'_L(?:_CONTEXT)?\(\s*"([^"]+)"'
ITEM = r'\bappend_(?:shortcut_item|menu_(?:(?:check|radio)_)?item)\s*\('
ITEM_TITLE = re.compile(
    rf'{ITEM}\s*({TARGET})\s*,\s*(?:Shortcut::\w+\s*,\s*(?:true|false)\s*,|[^,]+,)\s*'
    rf'(?:shortcut_label\(\s*)?(?:{LABEL}|(?:_L\(\s*)?(about_title)\b)'
)
SUBMENU = re.compile(
    rf'\bappend_submenu\(\s*(\w+),\s*(\w+),\s*wxID_ANY,\s*{LABEL}'
    rf'|({TARGET})->AppendSubMenu\(\s*(\w+),\s*{LABEL}'
)
DIRECTIVE = re.compile(r'^\s*#\s*(if|ifdef|ifndef|else|endif)\b(?:\s+(.*?))?\s*$')


def active_for_platform(body, macros):
    """Handle the literal and identifier conditions used in these menu builders."""
    levels = [True]
    active_lines = []
    for line in body.splitlines():
        if not (match := DIRECTIVE.fullmatch(line)):
            if line.lstrip().startswith('#'):
                raise ValueError(f'Review new menu preprocessor directive {line.strip()}')
            if levels[-1]:
                active_lines.append(line)
            continue
        operation, condition = match.groups()
        if operation == 'if':
            if condition not in {'0', '1'}:
                raise ValueError(f'Review new menu preprocessor condition {condition}')
            levels.append(levels[-1] and condition == '1')
        elif operation in {'ifdef', 'ifndef'}:
            if condition not in MENU_MACROS:
                raise ValueError(f'Review new menu preprocessor condition {condition}')
            enabled = condition in macros
            levels.append(levels[-1] and enabled == (operation == 'ifdef'))
        elif operation == 'else':
            levels[-1] = levels[-2] and not levels[-1]
        else:
            levels.pop()
    if len(levels) != 1:
        raise ValueError('Unclosed menu preprocessor branch')
    return '\n'.join(active_lines)


def item_names(body):
    found = ITEM_TITLE.findall(body)
    if len(found) != len(re.findall(ITEM, body)):
        raise ValueError('Review a desktop menu item with a new title expression')
    return [(target, label.replace('&', '') if label else 'About OrcaSlicer')
            for target, label, _ in found]


def desktop_commands(source, platform):
    def body(name):
        return active_for_platform(code_body(source, 'MainFrame::' + name), PLATFORMS[platform])

    editor = body('init_menubar_as_editor()')
    roots = {}
    if platform == 'macOS':
        roots.update(re.findall(r'm_menubar->Append\(\s*(\w+),\s*wxString::Format\("&%s",\s*' + LABEL, editor))
        if set(roots.values()) != {'File', 'Edit', 'View', 'Calibration', 'Help'}:
            raise ValueError('Review macOS menu bar registrations')
        if 'm_menubar->OSXGetAppleMenu()' not in editor or 'wxID_EXIT' not in editor:
            raise ValueError('Review the macOS application menu and Quit binding')
        roots['parent_menu'] = 'OrcaSlicer'
    else:
        if 'm_topbar->SetFileMenu(fileMenu)' not in editor:
            raise ValueError('Review the desktop File popup attachment')
        roots.update(re.findall(r'm_topbar->AddDropDownSubMenu\(\s*(\w+),\s*' + LABEL, editor))
        if set(roots.values()) != {'Edit', 'View', 'Help'}:
            raise ValueError('Review the desktop dropdown submenu attachments')
        roots.update({'fileMenu': 'File', 'm_topbar->GetCalibMenu()': 'Calibration',
                      'm_topbar->GetTopMenu()': 'Topbar dropdown', 'top_menu': 'Topbar dropdown'})

    submenus = []
    for parent, child, title, other_parent, other_child, other_title in SUBMENU.findall(editor):
        parent, child, title = parent or other_parent, child or other_child, title or other_title
        roots[child] = f'{roots[parent]} → {title}'
        submenus.append(child)
    if set(submenus) != {'recent_projects_menu', 'import_menu', 'export_menu', 'input_shaping_menu'}:
        raise ValueError('Review nested menu attachments')
    if 'm_recent_projects.UseMenu(recent_projects_menu)' not in editor:
        raise ValueError('Review dynamic recent-file registration')

    if 'add_common_view_menu_items(viewMenu,' not in editor:
        raise ValueError('Review the common View command attachment')
    if 'auto helpMenu = generate_help_menu()' not in editor:
        raise ValueError('Review the common Help command attachment')
    if body('init_menubar_as_gcodeviewer()').strip():
        raise ValueError('Review newly active standalone G-code Viewer menu code')

    items = item_names(editor) + item_names(body('generate_help_menu()'))
    items += [('viewMenu', title) for _, title in item_names(body('add_common_view_menu_items('))]
    commands = []
    for target, title in items:
        menu = 'OrcaSlicer' if platform == 'macOS' and title == 'Quit' else roots[target]
        commands.append(f'{menu} → {title}')
    commands.append(roots['recent_projects_menu'])
    duplicates = Counter(commands)
    if duplicates.most_common(1)[0][1] != 1:
        raise ValueError(f'Review duplicate desktop registrations in {platform}: {duplicates}')
    return commands


def documented_commands():
    rows = re.findall(r'^\| `([^`]+)` \| ([^|]+) \| (.+) \|$', DOCUMENT.read_text(encoding='utf-8'), re.M)
    if len({path for path, _, _ in rows}) != len(rows):
        raise ValueError('Duplicate desktop command in the iOS comparison')
    commands = defaultdict(list)
    for path, targets, finding in rows:
        if not finding.startswith(('Available.', 'Partial.', 'Missing.')):
            raise ValueError(f'Add an iOS availability finding for {path}')
        for platform in PLATFORMS if targets == 'All' else targets.split(', '):
            commands[platform].append(path)
    return commands


class DesktopMenusTests(unittest.TestCase):
    def check_desktop(self, read):
        documented = documented_commands()
        self.assertEqual(set(documented), set(PLATFORMS))
        for platform in PLATFORMS:
            with self.subTest(platform=platform):
                self.assertCountEqual(desktop_commands(read(MAIN_FRAME), platform), documented[platform])

        topbar = read(TOP_BAR)
        for name, popup in [('OnFileToolItem', 'm_file_menu'), ('OnDropdownToolItem', '&m_top_menu'),
                            ('OnCalibToolItem', '&m_calib_menu')]:
            self.assertIn(f'PopupMenu({popup},', code_body(topbar, 'BBLTopbar::' + name + '('))
        self.assertIn('m_file_menu = file_menu', code_body(topbar, 'BBLTopbar::SetFileMenu('))
        self.assertIn('m_top_menu.AppendSubMenu(sub_menu, title)', code_body(topbar, 'BBLTopbar::AddDropDownSubMenu('))

    def test_worktree_desktop_menus(self):
        self.check_desktop(read_tree)

    def test_reference_desktop_menus(self):
        if not has_revision(DESKTOP):
            self.skipTest('Pinned desktop commit absent from this checkout')
        self.check_desktop(lambda path: read_revision(DESKTOP, path))

    def check_mobile(self, read):
        app = read(APP)
        engine = read(ENGINE)
        for source, declaration, anchors in (
            (app, 'private var fileProjectMenu:', (
                'requestDocumentPicker(.model(append: false))', 'requestDocumentPicker(.model(append: true))',
                'requestDocumentPicker(.settings(preset: nil))',
                'saveNamedProject()' if read is read_tree else 'engine.saveProject3MF(',
                'ModelExportFormat.allCases', 'exportPreviewToolpaths(from: button)',
                'exportSlicedProject(from: button)', 'exportSlicedProject(allPlates: true',
                'exportUserPresetsZip(from: button)', 'engine.exportConfigJSON()', 'showDockPanel = true',
                'showCalibration = true',
            )),
            (app, 'private func headerBar(', (
                'engine.undo()', 'engine.redo()', 'cameraViewMenu', 'showWizard = true',
                'showPreferences = true', 'showShortcuts = true', 'showAbout = true',
            )),
            (app, 'private var compactControls:', ('ShareLink(item: gcode)', 'Export G-code')),
            (app, 'private var objectPickerRow:', (
                'engine.duplicateSelected()', 'engine.deleteSelected()', 'engine.clearPlateWithUndo()',
                'objectChip(title: "All"',
            ) + (('engine.allObjectsSelected', 'engine.selectAllObjects()', 'engine.hasObjectSelection')
                 if read is read_tree else ('engine.selectedObjectIndex = -1',))),
            (app, 'private var plateTabsRow:', ('engine.duplicateCurrentPlate()',)),
            (app, 'private var cameraViewMenuItems:', (
                '"Fit plate"', 'CameraPreset.allCases', 'selectCameraView(view)', '"Perspective"',
                '"Orthographic"', '"Auto Perspective"', '"3D Navigator"', '"Gridlines"',
                '"Overhangs"', '"Outline"', '"Labels"',
            )),
            (app, 'private var calibrationSheet:', (
                'temperatureCalibrationSection' if read is read_tree else 'engine.prepareTempTower(',
                'engine.prepareFlowRate(',
                'pressureAdvanceSection' if read is read_tree else 'engine.preparePressureAdvance(',
                'engine.prepareRetraction(',
            )),
            (engine, 'enum ModelExportFormat:', (
                '"Export all objects as one STL…"', '"Export all objects as STLs…"',
                '"Export all objects as one DRC…"', '"Export all objects as DRCs…"', '"Export Generic 3MF…"',
            )),
            (engine, 'func exportModels(', ('orca_session_export_models_with_draco_bits(' if read is read_tree else 'orca_session_export_models(',)),
            (engine, 'func rememberRecent(', ('recentModelPaths = list',)),
            (read(SCENE), 'enum CameraPreset:', (
                'front = "Front"', 'right = "Right"', 'back = "Back"', 'left = "Left"',
                'top = "Top"', 'bottom = "Bottom"', 'plate = "Plate"',
            )),
            (read(CLOUD), 'var body: some View', ('await account.sync()', 'pluginSection')),
            (read(CLOUD), 'private var pluginSection:',
             ('CloudPluginInventory(account: account',) if read is read_tree else ('Browse Plugin Hub', 'await account.loadPlugins()')),
        ):
            with self.subTest(entry=declaration):
                entry = code_body(source, declaration)
                for anchor in anchors:
                    self.assertIn(anchor, entry)

        model_extensions = re.search(r'modelExtensions: Set<String> = \[([^\]]+)\]', read(IMPORT), flags=re.S)
        self.assertIsNotNone(model_extensions)
        extensions = set(re.findall(r'"([^"]+)"', model_extensions[1]))
        self.assertTrue({'3mf', 'stl', 'step', 'svg', 'obj', 'amf'} <= extensions)
        self.assertNotIn('zip', extensions, 'Generic Open must preserve preset ZIP routing')
        if read is read_tree:
            cloud = read(CLOUD)
            inventory = code_body(cloud, 'struct CloudPluginInventory:')
            for anchor in ('Browse Plugin Hub', 'await account.loadPlugins()', 'account.loadPluginChangelog('):
                self.assertIn(anchor, inventory)
            manager = code_body(cloud, 'struct PluginManagerView:')
            for anchor in ('BundledPlugin.allCases.filter', 'CloudPluginInventory(', 'PluginManagerRow('):
                self.assertIn(anchor, manager)
            self.assertIn('showPlugins = true', code_body(app, 'private var fileProjectMenu:'))
            self.assertIn('PluginManagerView(engine: engine, account: cloudAccount)', app)
            self.assertIn('engine.recentModelPaths', app)
            calibration = code_body(app, 'private var calibrationSheet:')
            temperature = code_body(app, 'private var temperatureCalibrationSection:')
            self.assertIn('TemperatureCalibrationMaterial.allCases', temperature)
            self.assertIn('$temperatureRange.step', temperature)
            self.assertIn('loadTemperatureCalibration()', temperature)
            self.assertIn('engine.prepareTemperatureTower(', code_body(app, 'private func loadTemperatureCalibration('))
            self.assertIn('orca_session_prepare_temperature_tower(', code_body(engine, 'func prepareTemperatureTower('))
            pressure = code_body(app, 'private var pressureAdvanceSection:')
            self.assertIn('loadPressureAdvance(kind)', pressure)
            self.assertIn('engine.preparePressureAdvance(request)', code_body(app, 'private func loadPressureAdvance('))
            self.assertIn('request.apply(to: worker, prepare: true)', code_body(engine, 'func preparePressureAdvance('))
            request = code_body(engine, 'struct PressureAdvanceRequest:')
            for call in ('orca_session_prepare_pressure_advance(', 'orca_session_restore_pressure_advance('):
                self.assertIn(call, request)
            for action in ('motionCalibrationSection', 'calibrationTowerSection(.maxFlow', 'calibrationTowerSection(.vfa'):
                self.assertIn(action, calibration)
            for entry in ('orca_session_prepare_tower(', 'orca_session_prepare_motion'):
                self.assertIn(entry, engine)
            self.assertIn('resetWorkspaceLayout()', code_body(app, 'private var cameraViewMenuItems:'))
            self.assertIn('showSpeedDial = true', code_body(app, 'private func headerBar('))
            dial = code_body(app, 'private var workspaceActions:')
            for action in ['chooseGizmo(mode)', 'selectWorkspace(tab)', 'selectCameraView(angle)',
                           'editModelClipboard(.paste, target: transformTarget)', 'showDockPanel = true', 'requestDocumentPicker(.modelArchive)']:
                self.assertIn(action, dial)
            self.assertIn('requestDocumentPicker(.modelArchive)', app)
            self.assertIn('ModelZIPArchive.read(', app)
            self.assertIn('engine.forgetRecent(', app)
            for command in ('cut', 'copy', 'paste'):
                self.assertIn(f'editModelClipboard(.{command},', app)
            self.assertIn('await engine.startNewProject()', app)
            self.assertIn('engine.saveProject3MF(allPlates: true)', app)
            menu = code_body(app, 'private var fileProjectMenu:')
            self.assertIn('promptProjectName()', menu)
            self.assertIn('promptProjectName(chooseLocation: true)', menu)
            self.assertIn('add("save-as",', dial)
            save_as = code_body(app, 'private func saveNamedProject(')
            self.assertIn('await engine.saveProject3MF(allPlates: true, title: projectName)', save_as)
            self.assertIn('projectExport = ProjectExport(files: files)', save_as)
            self.assertIn('exportingFiles: export.files', app)
            picker = read('ios/OrcaSlicerApp/NativeDocumentPicker.swift')
            self.assertIn('UIDocumentPickerViewController(forExporting: exportingFiles, asCopy: true)', picker)
            self.assertIn('Toggle("Show G-code Window", isOn: $showGCodeWindow)', app)
            overlay = code_body(app, 'private var previewCommandOverlay:')
            for anchor in ('source.location(at: engine.previewToolheadMove', 'PreviewGCodeWindow(source:', 'showGCodeWindow = false'):
                self.assertIn(anchor, overlay)
            self.assertNotIn('DisclosureGroup("G-code source"', app)
        else:
            self.assertNotIn('recentModelPaths', app)
            self.assertIn('DisclosureGroup("G-code source"', app)

    def test_worktree_ios_routes(self):
        self.check_mobile(read_tree)

    def test_reference_ios_routes(self):
        if not has_revision(MOBILE):
            self.skipTest('Pinned iOS commit absent from this checkout')
        self.check_mobile(lambda path: read_revision(MOBILE, path))


if __name__ == '__main__':
    if sys.argv[1:] == ['--inventory']:
        if not has_revision(DESKTOP):
            raise SystemExit(f'Pinned desktop commit {DESKTOP} is absent from this checkout')
        source = read_revision(DESKTOP, MAIN_FRAME)
        for platform in PLATFORMS:
            print(f'[{platform}]')
            print(*sorted(desktop_commands(source, platform)), sep='\n')
    else:
        unittest.main()
