"""Generator checks without Xcode, SDKs, or real engine archives."""
import importlib.util
import plistlib
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

SOURCE = Path(__file__).resolve().parents[2] / 'ios/generate_xcodeproj.py'


class DocumentAssociationTests(unittest.TestCase):
    def test_native_documents_use_model_and_preset_types(self):
        info = plistlib.loads((SOURCE.parent / 'OrcaSlicerApp/Info.plist').read_bytes())
        declared = {ext: item for item in info['UTImportedTypeDeclarations']
                    for ext in item['UTTypeTagSpecification']['public.filename-extension']}
        for ext in ('stl', 'obj', 'amf', '3mf', 'orca_printer', 'orca_filament', 'orca_bundle'):
            self.assertIn(ext, declared)
        handlers = {uti for item in info['CFBundleDocumentTypes'] for uti in item['LSItemContentTypes']}
        self.assertIn('public.geometry-definition-format', handlers)
        self.assertIn('public.zip-archive', handlers)
        self.assertNotIn('public.object-code', handlers)
        self.assertFalse(info['UIRequiresFullScreen'])
        for item in info['CFBundleDocumentTypes']:
            self.assertEqual(item['LSHandlerRank'], 'Alternate')
        self.assertNotIn('NSAllowsArbitraryLoadsInLocalNetwork', info['NSAppTransportSecurity'])

    def test_imported_models_are_alternate_handlers_for_readable_types(self):
        import re
        app = SOURCE.parent / "OrcaSlicerApp"
        info = plistlib.loads((app / "Info.plist").read_bytes())
        model_types = (app / "DocumentImport.swift").read_text().split("static let modelExtensions:", 1)[1].split("]", 1)[0]
        models = set(re.findall(r'"([a-z0-9]+)"', model_types))
        expected = {"stl", "obj", "3mf", "amf", "step", "stp", "svg", "drc",
                    "glb", "gltf", "fbx", "usd", "usda", "usdc", "usdz", "abc", "ply"}
        self.assertEqual(models, expected)
        handlers = {uti: item for item in info["CFBundleDocumentTypes"] for uti in item["LSItemContentTypes"]}
        declared = {ext: item["UTTypeIdentifier"] for item in info["UTImportedTypeDeclarations"]
                    for ext in item["UTTypeTagSpecification"]["public.filename-extension"]}
        for ext in models - {"stl", "obj", "3mf", "amf"}:
            uti = "public.svg-image" if ext == "svg" else declared[ext]
            self.assertEqual(handlers[uti]["CFBundleTypeRole"], "Viewer")
            self.assertEqual(handlers[uti]["LSHandlerRank"], "Alternate")
        self.assertNotIn("public.data", handlers)
        self.assertNotIn("public.image", handlers)

    def test_gcode_is_a_viewer_document(self):
        info = plistlib.loads((SOURCE.parent / 'OrcaSlicerApp/Info.plist').read_bytes())
        declaration = next(item for item in info['UTImportedTypeDeclarations'] if item['UTTypeIdentifier'] == 'com.orcaslicer.ios.gcode')
        self.assertEqual(set(declaration['UTTypeTagSpecification']['public.filename-extension']), {'gcode', 'gco', 'g'})
        handler = next(item for item in info['CFBundleDocumentTypes'] if 'com.orcaslicer.ios.gcode' in item['LSItemContentTypes'])
        self.assertEqual(handler['CFBundleTypeRole'], 'Viewer')
        self.assertEqual(handler['LSHandlerRank'], 'Alternate')


class ProjectGenerationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / 'version.inc').write_text('set(SoftFever_VERSION "2.5.4")\n')
        (self.root / 'ios').mkdir()
        shutil.copy(SOURCE, self.root / 'ios/generate_xcodeproj.py')
        shutil.copytree(SOURCE.parent / 'licenses', self.root / 'ios/licenses')
        profiles = self.root / 'resources/profiles'
        profiles.mkdir(parents=True)
        (profiles / 'vendor.json').write_text('{}')
        for folder in ('info', 'flush', 'filament_mixing', 'handy_models'):
            resource = self.root / 'resources' / folder
            resource.mkdir()
            (resource / 'table.json').write_text('{}')
        fonts = self.root / 'resources/fonts'
        fonts.mkdir()
        (fonts / 'NanumGothic-Regular.ttf').write_bytes(b'fixture font')
        (fonts / 'OFL.txt').write_text('fixture font license')

    def generate(self, sdk, arch="arm64"):
        return subprocess.run([sys.executable, str(self.root / 'ios/generate_xcodeproj.py'),
                               '--require-engine', sdk, '--simulator-arch', arch], capture_output=True, text=True)

    def engine(self, sdk, arch="arm64"):
        archive = self.root / f'build-ios-{sdk}-{arch}/engine_bundle/lib/liborca_engine.a'
        archive.parent.mkdir(parents=True, exist_ok=True)
        archive.write_bytes(b'!<arch>\n')
        return archive

    def test_plugin_project_requires_both_runtime_and_reviewed_scripts(self):
        self.engine('iphoneos')
        def generate():
            return subprocess.run([sys.executable, str(self.root / 'ios/generate_xcodeproj.py'),
                                   '--require-engine', 'iphoneos', '--with-bundled-plugins'], capture_output=True, text=True)
        self.assertNotEqual(generate().returncode, 0)
        for name in ('Python.framework/Python', 'Python.framework/Headers/Python.h', 'Python.framework/Info.plist',
                     'OrcaPython/encodings/__init__.py', 'OrcaPython/LICENSE.txt',
                     'OrcaPython/orca.py', 'OrcaPython/orca_gcode_stamp_plugin_any.py',
                     'OrcaPython/orca_dock_panel_plugin_any.py', 'OrcaPython/orca_inset_plugin_any.py',
                     'OrcaPython/orca_fuzzy_slices_plugin_any.py', 'OrcaPython/orca_twistify_plugin_any.py',
                     'math.framework/math', '_random.framework/_random'):
            asset = self.root / 'ios/OrcaSlicerApp/Resources' / name
            asset.parent.mkdir(parents=True, exist_ok=True)
            asset.write_bytes(b'fixture')
        result = generate()
        self.assertEqual(result.returncode, 0, result.stderr)
        project = self.root / 'ios/OrcaSlicer.xcodeproj/project.pbxproj'
        pbx = project.read_text()
        self.assertEqual(pbx.count('ORCA_LINKED ORCA_BUNDLED_PLUGINS'), 2)
        self.assertIn('RemoveHeadersOnCopy', pbx)
        self.assertIn('Resources/math.framework', pbx)
        self.assertIn('Resources/_random.framework', pbx)
        self.assertIn('path = PluginHost.c;', pbx)
        self.assertIn('path = BundledDockPanel.swift;', pbx)
        self.assertIn('path = Resources/Python.framework;', pbx)
        self.assertIn('OrcaPython in Resources', pbx)
        self.assertEqual(self.generate('iphoneos').returncode, 0)
        for token in ('Python.framework', 'PluginHost.c', 'BundledDockPanel.swift', 'OrcaPython', 'ORCA_BUNDLED_PLUGINS'):
            self.assertNotIn(token, project.read_text())

    def test_marketing_version_tracks_desktop_and_requires_numeric_components(self):
        self.engine('iphoneos')
        version = self.root / 'version.inc'
        project = self.root / 'ios/OrcaSlicer.xcodeproj/project.pbxproj'
        for number in ('2.5.4', '3.11.0'):
            version.write_text(f'set(SoftFever_VERSION "{number}")\n')
            result = self.generate('iphoneos')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(project.read_text().count(f'MARKETING_VERSION = {number};'), 2)
        version.write_text('set(SoftFever_VERSION "invalid")')
        self.assertNotEqual(self.generate('iphoneos').returncode, 0)

    def test_ios_help_bundles_desktop_tips_and_records_build_workflow_provenance(self):
        self.engine('iphoneos')
        project = self.root / 'ios/OrcaSlicer.xcodeproj/project.pbxproj'
        repository = 'owner/port'
        branch = 'ios/modernization'
        revision = 'ab' * 20
        provenance = {
            'GITHUB_REPOSITORY': repository,
            'GITHUB_REF_NAME': branch,
            'GITHUB_SHA': revision,
            'GITHUB_REF_TYPE': 'branch',
            'GITHUB_EVENT_NAME': 'workflow_dispatch',
            'GITHUB_WORKFLOW_REF': f'{repository}/.github/workflows/ios-engine.yml@refs/heads/{branch}',
        }
        with mock.patch.dict('os.environ', provenance):
            result = self.generate('iphoneos')
            self.assertEqual(result.returncode, 0, result.stderr)
            pbx = project.read_text()
            self.assertIn('DesktopHelp.swift in Sources', pbx)
            self.assertIn('hints.ini in Resources', pbx)
            self.assertIn('path = "../../resources/data/hints.ini"', pbx)
            for key, value in [('REPOSITORY', repository), ('BRANCH', branch), ('SOURCE_REVISION', revision)]:
                self.assertEqual(pbx.count(f'ORCA_BUILD_{key} = "{value}";'), 2)

            with mock.patch.dict('os.environ', {'GITHUB_EVENT_NAME': 'pull_request'}):
                result = self.generate('iphoneos')
                self.assertEqual(result.returncode, 0, result.stderr)
                pbx = project.read_text()
                for key in ('REPOSITORY', 'BRANCH', 'SOURCE_REVISION'):
                    self.assertEqual(pbx.count(f'ORCA_BUILD_{key} = "";'), 2)

    def test_rejects_missing_empty_and_wrong_sdk_archives(self):
        self.assertNotEqual(self.generate('iphoneos').returncode, 0)
        self.engine('iphonesimulator')
        self.assertNotEqual(self.generate('iphoneos').returncode, 0)
        self.engine('iphoneos').write_bytes(b'')
        self.assertNotEqual(self.generate('iphoneos').returncode, 0)

    def test_linked_project_is_stable_and_refreshes_profiles(self):
        self.engine('iphoneos')
        result = self.generate('iphoneos')
        self.assertEqual(result.returncode, 0, result.stderr)
        project = self.root / 'ios/OrcaSlicer.xcodeproj/project.pbxproj'
        first = project.read_bytes()
        self.assertIn(b'ORCA_LINKED', first)
        self.assertIn(b'com.apple.product-type.bundle.ui-testing', first)
        self.assertIn(b'TEST_TARGET_NAME = OrcaSlicer', first)
        self.assertTrue((project.parent / 'xcshareddata/xcschemes/OrcaSlicerUITests.xcscheme').is_file())
        self.assertIn(b'iphoneos*', first)
        for source in (b'PrinterConnections.swift', b'ConnectionsPanel.swift', b'StartupRecovery.swift', b'StartupRecoveryView.swift', b'DocumentImport.swift', b'NativeDocumentPicker.swift', b'OrcaCloudAPI.swift', b'NativeCloudSignIn.swift', b'OrcaCloudAccount.swift', b'CloudAccountPanel.swift', b'FlashforgeClient.swift', b'NativePostProcessing.swift'):
            self.assertIn(source + b' in Sources', first)
        stale = self.root / 'ios/OrcaSlicerApp/Resources/profiles/stale.json'
        stale.write_text('{}')
        result = self.generate('iphoneos')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(first, project.read_bytes())
        self.assertFalse(stale.exists())

    def test_simulator_archive_is_never_linked_into_device_app(self):
        self.engine('iphonesimulator')
        self.assertEqual(self.generate('iphonesimulator').returncode, 0)
        project = (self.root / 'ios/OrcaSlicer.xcodeproj/project.pbxproj').read_text()
        self.assertIn('LIBRARY_SEARCH_PATHS[sdk=iphonesimulator*]', project)
        self.assertNotIn('LIBRARY_SEARCH_PATHS[sdk=iphoneos*]', project)
        self.assertNotIn('SWIFT_ACTIVE_COMPILATION_CONDITIONS[sdk=iphoneos*]', project)
        self.assertNotIn('SUPPORTED_PLATFORMS = "iphoneos iphonesimulator macosx"', project)
        self.assertIn('TARGETED_DEVICE_FAMILY = "1,2"', project)

    def test_explicit_intel_simulator_keeps_device_bundle_separate(self):
        self.engine('iphonesimulator', 'x86_64')
        self.engine('iphoneos')
        # An Intel archive must not silently satisfy the default ARM build.
        self.assertNotEqual(self.generate('iphonesimulator').returncode, 0)
        result = self.generate('iphonesimulator', 'x86_64')
        self.assertEqual(result.returncode, 0, result.stderr)
        project = (self.root / 'ios/OrcaSlicer.xcodeproj/project.pbxproj').read_text()
        self.assertIn('build-ios-iphonesimulator-x86_64/engine_bundle/lib', project)
        self.assertNotIn('build-ios-iphonesimulator-arm64/engine_bundle/lib', project)
        self.assertIn('"ARCHS[sdk=iphonesimulator*]" = x86_64;', project)
        self.assertIn('"EXCLUDED_ARCHS[sdk=iphonesimulator*]" = "arm64 i386";', project)
        self.assertIn('build-ios-iphoneos-arm64/engine_bundle/lib', project)
        self.assertNotIn('build-ios-iphoneos-x86_64', project)

    def test_bundles_engine_tables_and_rejects_missing_tables(self):
        self.engine('iphoneos')
        result = self.generate('iphoneos')
        self.assertEqual(result.returncode, 0, result.stderr)
        project = (self.root / 'ios/OrcaSlicer.xcodeproj/project.pbxproj').read_text()
        for folder in ('info', 'flush', 'filament_mixing', 'handy_models'):
            self.assertIn(f'path = Resources/{folder};', project)
            self.assertTrue((self.root / 'ios/OrcaSlicerApp/Resources' / folder / 'table.json').is_file())
        shutil.rmtree(self.root / 'resources/info')
        self.assertNotEqual(self.generate('iphoneos').returncode, 0)

    def test_excludes_desktop_binaries_and_versions_profile_cache(self):
        self.engine('iphoneos')
        profiles = self.root / 'resources/profiles'
        vendor = profiles / 'vendor'
        vendor.mkdir()
        for name in ('vendor.opc', 'plugin.DLL', 'helper.exe', 'libplugin.so.1', 'libplugin.dylib'):
            (vendor / name).write_bytes(b'not an iOS resource')
        (vendor / 'printer.json').write_text('{}')
        self.assertEqual(self.generate('iphoneos').returncode, 0)
        copied = self.root / 'ios/OrcaSlicerApp/Resources/profiles/vendor'
        self.assertEqual([p.name for p in copied.iterdir()], ['printer.json'])
        project = self.root / 'ios/OrcaSlicer.xcodeproj/project.pbxproj'
        first = project.read_text()
        self.assertIn('ORCA_PROFILE_REVISION', first)
        (vendor / 'printer.json').write_text('{"version":"2"}')
        self.assertEqual(self.generate('iphoneos').returncode, 0)
        self.assertNotEqual(first, project.read_text())

    def test_bundles_only_the_text_font_and_its_license(self):
        self.engine('iphoneos')
        source = self.root / 'resources/fonts'
        (source / 'NanumGothic-Bold.ttf').write_bytes(b'unused font')
        staged = self.root / 'ios/OrcaSlicerApp/Resources/fonts'
        staged.mkdir(parents=True)
        (staged / 'stale.ttf').write_bytes(b'stale font')
        result = self.generate('iphoneos')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual({entry.name for entry in staged.iterdir()}, {'NanumGothic-Regular.ttf', 'OFL.txt'})
        for entry in staged.iterdir():
            self.assertEqual(entry.read_bytes(), (source / entry.name).read_bytes())
        project = (self.root / 'ios/OrcaSlicer.xcodeproj/project.pbxproj').read_text()
        self.assertIn('path = Resources/fonts;', project)
        (source / 'OFL.txt').unlink()
        result = self.generate('iphoneos')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Missing Nanum Gothic font or OFL license', result.stderr)

    def test_requires_profiles(self):
        self.engine('iphoneos')
        self.assertEqual(self.generate('iphoneos').returncode, 0)
        shutil.rmtree(self.root / 'resources/profiles')
        self.assertNotEqual(self.generate('iphoneos').returncode, 0)


class ToolchainArchitectureTests(unittest.TestCase):
    def test_mpfr_uses_the_same_target_as_gmp(self):
        deps = SOURCE.parents[1] / 'deps'
        with tempfile.TemporaryDirectory() as directory:
            check = Path(directory) / 'dependencies.cmake'
            output = Path(directory) / 'flags.txt'
            check.write_text('set(APPLE TRUE)\nset(CMAKE_SYSTEM_NAME iOS)\n'
                             'set(CMAKE_SYSTEM_PROCESSOR x86_64)\nset(DEP_OSX_TARGET 16.0)\n'
                             'function(ExternalProject_Add)\nendfunction()\n'
                             f'include("{deps}/GMP/GMP.cmake")\n'
                             f'include("{deps}/MPFR/MPFR.cmake")\n'
                             'file(WRITE "${OUT}" "${_gmp_ccflags}\\n${_mpfr_cflags}\\n'
                             '${_gmp_ldflags}\\n${_mpfr_ldflags}\\n")\n')
            for sdk, arch, minimum in (('iPhoneOS', 'arm64', '-miphoneos-version-min=16.0'),
                                        ('iPhoneSimulator', 'arm64', '-mios-simulator-version-min=16.0'),
                                        ('iPhoneSimulator', 'x86_64', '-mios-simulator-version-min=16.0')):
                with self.subTest(sdk=sdk, arch=arch):
                    sysroot = f'/SDKs/{sdk}.sdk'
                    result = subprocess.run(['cmake', f'-DCMAKE_OSX_SYSROOT={sysroot}',
                                             f'-DCMAKE_OSX_ARCHITECTURES={arch}', f'-DOUT={output}',
                                             '-P', str(check)], capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    flags = [shlex.split(line) for line in output.read_text().splitlines()]
                    for options in flags:
                        self.assertEqual(options.count('-arch'), 1)
                        self.assertEqual(options[options.index('-arch') + 1], arch)
                        self.assertEqual(options[options.index('-isysroot') + 1], sysroot)
                        self.assertIn(minimum, options)
                        self.assertFalse(any(option.startswith('-mmacosx') for option in options))

    def test_device_and_both_simulator_architectures(self):
        toolchain = SOURCE.parents[1] / 'cmake/ios.toolchain.cmake'
        with tempfile.TemporaryDirectory() as directory:
            check = Path(directory) / 'check.cmake'
            check.write_text(f'include("{toolchain}")\n'
                             'if(NOT CMAKE_OSX_SYSROOT STREQUAL EXPECTED_SDK OR '
                             'NOT CMAKE_OSX_ARCHITECTURES STREQUAL EXPECTED_ARCH)\n'
                             '  message(FATAL_ERROR "Wrong SDK/architecture")\nendif()\n')
            for platform, sdk, arch in (('OS64', 'iphoneos', 'arm64'),
                                        ('OS64SIMULATOR', 'iphonesimulator', 'arm64'),
                                        ('SIMULATORARM64', 'iphonesimulator', 'arm64'),
                                        ('SIMULATOR64', 'iphonesimulator', 'x86_64')):
                with self.subTest(platform=platform):
                    result = subprocess.run(['cmake', f'-DPLATFORM={platform}', f'-DEXPECTED_SDK={sdk}',
                                             f'-DEXPECTED_ARCH={arch}', '-P', str(check)],
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)


class AppResourceAuditTests(unittest.TestCase):
    def test_python_framework_requires_real_bundle_contract(self):
        spec = importlib.util.spec_from_file_location('audit_ios_app', SOURCE.parents[1] / 'scripts/audit_ios_app.py')
        audit = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(audit)
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory)
            (app / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': 'OrcaSlicer'}))
            (app / 'OrcaSlicer').write_bytes(b'app')
            framework = app / 'Frameworks/Python.framework'
            framework.mkdir(parents=True)
            runtime = framework / 'Python'
            (framework / 'Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'org.python.python', 'CFBundleExecutable': 'Python'}))
            library = app / 'OrcaPython'
            (library / 'encodings').mkdir(parents=True)
            for name in ('LICENSE.txt', 'encodings/__init__.py', 'bisect.py', 'random.py'):
                (library / name).write_text('fixture')
            shutil.copy(SOURCE.parent / 'plugins/orca.py', library)
            shutil.copy(SOURCE.parents[1] / 'sandboxes/orca_gcode_stamp_plugin_any.py', library)
            shutil.copy(SOURCE.parents[1] / 'sandboxes/orca_inset_plugin_any.py', library)
            shutil.copy(SOURCE.parents[1] / 'sandboxes/orca_fuzzy_slices_plugin_any.py', library)
            shutil.copy(SOURCE.parents[1] / 'sandboxes/orca_twistify_plugin_any.py', library)
            for module in ('math', '_random'):
                extension = framework.parent / (module + '.framework')
                extension.mkdir()
                (extension / module).write_bytes(b'framework')
                (extension / 'Info.plist').write_bytes(plistlib.dumps({
                    'CFBundleExecutable': module,
                    'CFBundleIdentifier': 'com.orcaslicer.ios.python.' + module.lstrip('_'),
                }))
                stub = f'{module}.cpython-313-iphoneos.fwork'
                (extension / (module + '.origin')).write_text('OrcaPython/' + stub + '\n')
                (library / stub).write_text(f'Frameworks/{module}.framework/{module}\n')
            platform = 'IOS'
            py_link = ' @rpath/Python.framework/Python (compatibility version 3.13.0)'
            def output(command, text):
                if command[1] == 'lipo':
                    return 'arm64'
                if command[1] == 'vtool':
                    return ' platform ' + (platform if command[-1] == str(runtime) else 'IOS')
                return 'image:\n' + py_link + '\n /usr/lib/libSystem.B.dylib (compatibility version 1.0)'
            with mock.patch.object(sys, 'argv', ['audit', str(app), 'iphoneos', '--require-plugins']), \
                    mock.patch.object(audit.subprocess, 'check_output', side_effect=output):
                with self.assertRaisesRegex(SystemExit, 'Missing embedded'):
                    audit.main()
                runtime.write_bytes(b'framework')
                panel = 'orca_dock_panel_plugin_any.py'
                with self.assertRaisesRegex(SystemExit, 'Missing bundled plugin resource'):
                    audit.main()
                (library / panel).write_text('unreviewed')
                with self.assertRaisesRegex(SystemExit, 'Unreviewed'):
                    audit.main()
                shutil.copy(SOURCE.parents[1] / 'sandboxes' / panel, library)
                audit.main()
                platform = 'IOSSIMULATOR'
                with self.assertRaisesRegex(SystemExit, 'Wrong platform'):
                    audit.main()
                platform = 'IOS'
                py_link = ' /usr/lib/libc++.1.dylib (compatibility version 1.0)'
                with self.assertRaisesRegex(SystemExit, 'does not link'):
                    audit.main()
                for location in ('/usr/lib/swift/', '@rpath/'):
                    py_link = f' {location}libswiftWebKit.dylib (compatibility version 1.0)'
                    with self.assertRaisesRegex(SystemExit, 'Unsupported Swift WebKit overlay'):
                        audit.main()
                (library / 'orca.py').write_text('unreviewed')
                with self.assertRaisesRegex(SystemExit, 'Unreviewed'):
                    audit.main()

    def test_binary_platform_and_architecture_must_match_requested_target(self):
        script = SOURCE.parents[1] / 'scripts/audit_ios_app.py'
        spec = importlib.util.spec_from_file_location('audit_ios_app', script)
        audit = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(audit)
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory)
            (app / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': 'OrcaSlicer'}))
            (app / 'OrcaSlicer').write_bytes(b'\xcf\xfa\xed\xfe')
            for sdk, arch, actual_arch, platform, passes in (
                ('iphoneos', 'arm64', 'arm64', 'IOS', True),
                ('iphoneos', 'x86_64', 'x86_64', 'IOS', False),
                ('iphonesimulator', 'arm64', 'arm64', 'IOSSIMULATOR', True),
                ('iphonesimulator', 'x86_64', 'x86_64', 'IOSSIMULATOR', True),
                ('iphonesimulator', 'x86_64', 'arm64', 'IOSSIMULATOR', False),
                ('iphonesimulator', 'x86_64', 'x86_64', 'MACOS', False),
                ('iphoneos', 'arm64', 'arm64', 'IOSSIMULATOR', False),
            ):
                with self.subTest(sdk=sdk, arch=arch, actual_arch=actual_arch, platform=platform):
                    dependency = '/usr/lib/libc++.1.dylib'
                    def output(command, **kwargs):
                        if command[:3] == ['xcrun', 'lipo', '-archs']:
                            return actual_arch + '\n'
                        if command[:3] == ['xcrun', 'vtool', '-show-build']:
                            return ' platform ' + platform + '\n'
                        self.assertEqual(command[:2], ['otool', '-L'])
                        return f'OrcaSlicer:\n {dependency} (compatibility version 1.0)\n'
                    argv = ['audit', str(app), sdk, '--arch', arch]
                    with mock.patch.object(sys, 'argv', argv), mock.patch.object(audit.subprocess, 'check_output', side_effect=output):
                        if passes:
                            audit.main()
                            if sdk == 'iphonesimulator':
                                # Native 158 aborted in dyld before UIApplicationMain.
                                dependency = '/usr/lib/swift/libswiftWebKit.dylib'
                                with self.assertRaisesRegex(SystemExit, 'Unsupported Swift WebKit overlay'):
                                    audit.main()
                        else:
                            with self.assertRaises(SystemExit):
                                audit.main()

    def test_rejects_foreign_executables_and_profile_caches(self):
        script = SOURCE.parents[1] / 'scripts/audit_ios_app.py'
        spec = importlib.util.spec_from_file_location('audit_ios_app', script)
        audit = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(audit)
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory)
            (app / 'profile.json').write_text('{}')
            self.assertEqual(audit.audit_resources(app), [])
            (app / 'hidden-linux-binary').write_bytes(b'\x7fELFcontent')
            (app / 'plugin.DLL').write_bytes(b'MZcontent')
            (app / 'vendor.opc').write_bytes(b'cache')
            errors = '\n'.join(audit.audit_resources(app))
            for filename in ('hidden-linux-binary', 'plugin.DLL', 'vendor.opc'):
                self.assertIn(filename, errors)


if __name__ == '__main__':
    unittest.main()
