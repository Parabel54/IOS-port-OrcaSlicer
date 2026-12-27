#!/usr/bin/env python3
"""Reject desktop binaries/caches and non-Apple dylib dependencies in an iOS app."""
import argparse
from pathlib import Path
import re
import subprocess


def audit_resources(app):
    errors = []
    for path in app.rglob('*'):
        if not path.is_file():
            continue
        if path.suffix.lower() in {'.opc', '.dll', '.exe', '.so', '.pdb', '.lib', '.a'} or '.so.' in path.name.lower():
            errors.append(f'Desktop binary or cache: {path.relative_to(app)}')
        with path.open('rb') as stream:
            magic = stream.read(4)
        if magic == b'\x7fELF' or magic[:2] == b'MZ':
            errors.append(f'Linux/Windows executable: {path.relative_to(app)}')
    return errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('sdk', choices=['iphoneos', 'iphonesimulator'])
    parser.add_argument('--arch', choices=['arm64', 'x86_64'], default='arm64')
    parser.add_argument('--require-plugins', action='store_true')
    args = parser.parse_args()
    if args.sdk == 'iphoneos' and args.arch != 'arm64':
        parser.error('Device apps must use arm64')
    if not args.app.is_dir():
        parser.error('App bundle does not exist')
    errors = audit_resources(args.app)
    if errors:
        raise SystemExit('\n'.join(errors))
    import plistlib
    with (args.app / 'Info.plist').open('rb') as stream:
        info = plistlib.load(stream)
    executable = args.app / info['CFBundleExecutable']
    binaries = [executable] + list((args.app / 'Frameworks').glob('*.dylib'))
    frameworks = args.app / 'Frameworks'
    python = frameworks / 'Python.framework' / 'Python'
    python_id = '@rpath/Python.framework/Python'
    extension_names = ('math', '_random')
    extension_binaries = {module: frameworks / (module + '.framework') / module for module in extension_names}
    allowed_frameworks = {python.parent, *(binary.parent for binary in extension_binaries.values())}
    unexpected = [f.name for f in args.app.rglob('*.framework') if f not in allowed_frameworks]
    if unexpected:
        raise SystemExit(f'Unexpected embedded frameworks: {unexpected}')
    has_python = python.is_file()
    if args.require_plugins and not has_python:
        raise SystemExit('Missing embedded Python framework')
    if not has_python and any(binary.parent.exists() for binary in extension_binaries.values()):
        raise SystemExit('Python extension without bundled interpreter')
    if has_python:
        if python.is_symlink() or python.parent.is_symlink():
            raise SystemExit('Unexpected Python framework link')
        with (python.parent / 'Info.plist').open('rb') as stream:
            runtime = plistlib.load(stream)
        if runtime.get('CFBundleIdentifier') != 'org.python.python' or runtime.get('CFBundleExecutable') != 'Python':
            raise SystemExit('Unexpected Python framework identity')
        if (python.parent / 'Headers').exists():
            raise SystemExit('Remove Python development headers before packaging')
        library = args.app / 'OrcaPython'
        for file in ('LICENSE.txt', 'encodings/__init__.py', 'orca.py', 'orca_gcode_stamp_plugin_any.py',
                     'orca_dock_panel_plugin_any.py', 'orca_inset_plugin_any.py', 'orca_fuzzy_slices_plugin_any.py',
                     'orca_twistify_plugin_any.py', 'bisect.py', 'random.py'):
            if not (library / file).is_file():
                raise SystemExit(f'Missing bundled plugin resource: {file}')
        for script, reference in [('orca.py', 'ios/plugins/orca.py'),
                                  ('orca_inset_plugin_any.py', 'sandboxes/orca_inset_plugin_any.py'),
                                  ('orca_fuzzy_slices_plugin_any.py', 'sandboxes/orca_fuzzy_slices_plugin_any.py'),
                                  ('orca_twistify_plugin_any.py', 'sandboxes/orca_twistify_plugin_any.py'),
                                  ('orca_dock_panel_plugin_any.py', 'sandboxes/orca_dock_panel_plugin_any.py'),
                                  ('orca_gcode_stamp_plugin_any.py', 'sandboxes/orca_gcode_stamp_plugin_any.py')]:
            if (library / script).read_bytes() != (Path(__file__).resolve().parents[1] / reference).read_bytes():
                raise SystemExit(f'Unreviewed bundled plugin source: {script}')
        binaries.append(python)
        for module, binary in extension_binaries.items():
            if not binary.is_file() or binary.is_symlink() or binary.parent.is_symlink():
                raise SystemExit(f'Missing or linked Python extension: {module}')
            with (binary.parent / 'Info.plist').open('rb') as stream:
                extension = plistlib.load(stream)
            stub = f'{module}.cpython-313-{args.sdk}.fwork'
            if (extension.get('CFBundleIdentifier') != f'com.orcaslicer.ios.python.{module.lstrip("_")}'
                    or extension.get('CFBundleExecutable') != module
                    or (library / stub).read_text().strip() != f'Frameworks/{module}.framework/{module}'
                    or (binary.parent / (module + '.origin')).read_text().strip() != 'OrcaPython/' + stub):
                raise SystemExit(f'Unexpected Python extension identity or import stub: {module}')
            binaries.append(binary)
        expected_stubs = {f'{module}.cpython-313-{args.sdk}.fwork' for module in extension_names}
        stubs = list(library.rglob('*.fwork'))
        if any(stub.is_symlink() for stub in stubs) or {str(stub.relative_to(library)) for stub in stubs} != expected_stubs:
            raise SystemExit('Unexpected bundled Python extension import stub')
    linked_python = False
    expected = 'IOS' if args.sdk == 'iphoneos' else 'IOSSIMULATOR'
    for binary in binaries:
        architectures = subprocess.check_output(['xcrun', 'lipo', '-archs', str(binary)], text=True).split()
        if architectures != [args.arch]:
            raise SystemExit(f'Wrong architecture for {binary.name}: {architectures}, expected {args.arch}')
        build = subprocess.check_output(['xcrun', 'vtool', '-show-build', str(binary)], text=True)
        platforms = re.findall(r'^\s*platform\s+(\S+)', build, flags=re.MULTILINE)
        if not platforms or any(platform != expected for platform in platforms):
            raise SystemExit(f'Wrong platform for {binary.name}: {platforms}, expected {expected}')
        linked = subprocess.check_output(['otool', '-L', str(binary)], text=True)
        for line in linked.splitlines()[1:]:
            dependency = line.strip().split(' (', 1)[0]
            # The iOS 18.5 runtime does not ship the Swift WebKit overlay.
            # The plugin panel must use the callback API in WebKit.framework.
            if Path(dependency).name == 'libswiftWebKit.dylib':
                raise SystemExit(f'Unsupported Swift WebKit overlay in {binary.name}: {dependency}')
            if binary in extension_binaries.values() and dependency == f'@rpath/{binary.parent.name}/{binary.name}':
                continue
            if dependency == python_id and has_python and binary in (executable, python, *extension_binaries.values()):
                linked_python |= binary == executable
                continue
            if dependency.startswith(('/System/Library/', '/usr/lib/', '@rpath/libswift')):
                continue
            raise SystemExit(f'Unexpected dynamic dependency in {binary.name}: {dependency}')
    if has_python and not linked_python:
        raise SystemExit('App does not link its bundled interpreter')
    print(f'PASS: {args.sdk} bundle has no desktop executables/caches and uses audited iOS binaries and runtime dependencies')


if __name__ == '__main__':
    main()
