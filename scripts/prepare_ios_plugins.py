#!/usr/bin/env python3
"""Stage the pinned iOS interpreter, pure Python dependencies and reviewed plugins."""
import argparse
import hashlib
from pathlib import Path
import plistlib
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
URL = 'https://github.com/beeware/Python-Apple-support/releases/download/3.13-b20/Python-3.13-iOS-support.b20.tar.gz'
DIGEST = '817b564fc4cc89be39ae1b165c8e1840efcbbfa3dfdd4e66dc2937319ce229a5'
PLUGINS = ('orca_gcode_stamp_plugin_any.py', 'orca_dock_panel_plugin_any.py', 'orca_inset_plugin_any.py',
           'orca_fuzzy_slices_plugin_any.py', 'orca_twistify_plugin_any.py')
# Fuzzy Slices uses math.hypot and CPython's seeded Random. Twistify uses math, too. These
# are the only compiled stdlib modules needed by its reviewed call path.
EXTENSIONS = ('math', '_random')


def stage_library(stdlib, library):
    library.mkdir(parents=True)
    for package in ('encodings', 'collections', 're', 'json'):
        dest = library / package
        dest.mkdir()
        for f in (stdlib / package).glob('*.py'):
            shutil.copyfile(f, dest / f.name)
    for name in ('_apple_support', '_collections_abc', '_weakrefset', 'abc', 'codecs', 'contextlib', 'copyreg',
                 'bisect', 'enum', 'functools', 'genericpath', 'io', 'keyword', 'operator', 'os', 'posixpath',
                 'random', 'reprlib', 'stat', 'types', 'warnings'):
        f = stdlib / (name + '.py')
        if f.exists():
            shutil.copyfile(f, library / f.name)
    shutil.copyfile(ROOT / 'ios/plugins/orca.py', library / 'orca.py')
    for plugin in PLUGINS:
        shutil.copyfile(ROOT / 'sandboxes' / plugin, library / plugin)


def stage_extension(source, module, library, destination, sdk):
    # Match Apple's CPython framework loader: the import stub points to one
    # code-signed framework inside this same app and its back reference
    # identifies the original module location. No .so resource is staged.
    framework = destination / f'{module}.framework'
    framework.mkdir()
    binary = framework / module
    shutil.copyfile(source, binary)
    binary.chmod(0o755)
    target = f'Frameworks/{framework.name}/{module}'
    subprocess.run(['xcrun', 'install_name_tool', '-id', '@rpath/' + target.removeprefix('Frameworks/'), str(binary)], check=True)
    (framework / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': f'com.orcaslicer.ios.python.{module.lstrip("_")}',
        'CFBundleExecutable': module,
        'CFBundlePackageType': 'FMWK',
        'CFBundleSupportedPlatforms': ['iPhoneOS' if sdk == 'iphoneos' else 'iPhoneSimulator'],
        'MinimumOSVersion': '13.0',
        'CFBundleVersion': '1',
        'CFBundleShortVersionString': '1.0',
    }))
    stub = source.with_suffix('.fwork').name
    (library / stub).write_text(target + '\n')
    (framework / (module + '.origin')).write_text('OrcaPython/' + stub + '\n')
    return framework


def stage(archive, sdk, arch, destination):
    if hashlib.sha256(archive.read_bytes()).hexdigest() != DIGEST:
        raise ValueError('Incorrect CPython iOS support archive checksum')
    platform = 'ios-arm64' if sdk == 'iphoneos' else 'ios-arm64_x86_64-simulator'
    if sdk == 'iphoneos' and arch != 'arm64':
        raise ValueError('Device plugins require arm64')
    destination.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination) as tmp:
        # Only read the required regular files. No archive links or build
        # scripts are extracted or executed.
        tmp = Path(tmp)
        prefix = 'Python.xcframework/' + platform + '/Python.framework/'
        dynload = f'Python.xcframework/{platform}/lib-{arch}/python3.13/lib-dynload/'
        extension_paths = {f'{dynload}{module}.cpython-313-{sdk}.so' for module in EXTENSIONS}
        with tarfile.open(archive) as src:
            for item in src:
                if (not item.isfile() or '..' in Path(item.name).parts or
                        not (item.name in extension_paths or item.name.startswith((prefix, 'Python.xcframework/lib/python3.13/')))):
                    continue
                target = tmp / item.name
                target.parent.mkdir(parents=True, exist_ok=True)
                with src.extractfile(item) as reader, target.open('wb') as writer:
                    shutil.copyfileobj(reader, writer)
        stdlib = tmp / 'Python.xcframework/lib/python3.13'
        stage_library(stdlib, tmp / 'OrcaPython')
        shutil.copyfile(stdlib / 'LICENSE.txt', tmp / 'OrcaPython/LICENSE.txt')
        framework = tmp / prefix
        original = framework / 'Python'
        subprocess.run(['xcrun', 'lipo', str(original), '-thin', arch, '-output', str(tmp / 'Python')], check=True)
        (tmp / 'Python').replace(original)
        original.chmod(0o755)
        extensions = [
            stage_extension(tmp / dynload / f'{module}.cpython-313-{sdk}.so', module, tmp / 'OrcaPython', tmp, sdk)
            for module in EXTENSIONS
        ]
        for folder in (tmp / 'OrcaPython', framework, *extensions):
            target = destination / folder.name
            if target.exists():
                shutil.rmtree(target)
            shutil.move(str(folder), target)
    print('Verified CPython 3.13 support for', sdk, arch, DIGEST)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('sdk', choices=('iphoneos', 'iphonesimulator'))
    parser.add_argument('arch', choices=('arm64', 'x86_64'))
    parser.add_argument('destination', type=Path)
    parser.add_argument('--archive', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        archive = args.archive or Path(directory) / 'support.tar.gz'
        if not args.archive:
            with urllib.request.urlopen(URL, timeout=120) as incoming, archive.open('wb') as output:
                shutil.copyfileobj(incoming, output)
        stage(archive, args.sdk, args.arch, args.destination)


if __name__ == '__main__':
    main()
