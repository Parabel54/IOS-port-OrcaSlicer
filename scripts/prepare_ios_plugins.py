#!/usr/bin/env python3
"""Stage the pinned iOS interpreter, pure Python dependencies and reviewed plugins."""
import argparse
import hashlib
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
URL = 'https://github.com/beeware/Python-Apple-support/releases/download/3.13-b20/Python-3.13-iOS-support.b20.tar.gz'
DIGEST = '817b564fc4cc89be39ae1b165c8e1840efcbbfa3dfdd4e66dc2937319ce229a5'
PLUGINS = ('orca_gcode_stamp_plugin_any.py', 'orca_dock_panel_plugin_any.py', 'orca_inset_plugin_any.py')


def stage_library(stdlib, library):
    library.mkdir(parents=True)
    for package in ('encodings', 'collections', 're', 'json'):
        dest = library / package
        dest.mkdir()
        for f in (stdlib / package).glob('*.py'):
            shutil.copyfile(f, dest / f.name)
    for name in ('_apple_support', '_collections_abc', '_weakrefset', 'abc', 'codecs', 'contextlib', 'copyreg',
                 'enum', 'functools', 'genericpath', 'io', 'keyword', 'operator', 'os', 'posixpath',
                 'reprlib', 'stat', 'types', 'warnings'):
        f = stdlib / (name + '.py')
        if f.exists():
            shutil.copyfile(f, library / f.name)
    shutil.copyfile(ROOT / 'ios/plugins/orca.py', library / 'orca.py')
    for plugin in PLUGINS:
        shutil.copyfile(ROOT / 'sandboxes' / plugin, library / plugin)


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
        with tarfile.open(archive) as src:
            for item in src:
                if (not item.isfile() or '..' in Path(item.name).parts or
                        not item.name.startswith((prefix, 'Python.xcframework/lib/python3.13/'))):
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
        for folder in (tmp / 'OrcaPython', framework):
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
