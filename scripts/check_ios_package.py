#!/usr/bin/env python3
"""Tie an iOS package to the audited application, Git tree and workflow run."""

from pathlib import Path
import argparse
import hashlib
import json
import os
import plistlib
import re
import stat
import subprocess
import unicodedata
import zipfile


def digest(stream):
    result = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b''):
        result.update(block)
    return result.hexdigest()


def file_digest(path):
    with path.open('rb') as stream:
        return digest(stream)


def normalize(name):
    # Apple's filesystem and ZIP tools may use different Unicode normalizations.
    return unicodedata.normalize('NFC', name)


def inspect_package(package, app, sdk):
    root = ('Payload/' if sdk == 'iphoneos' else '') + 'OrcaSlicer.app/'
    expected = {}
    for item in app.rglob('*'):
        if item.is_symlink():
            raise ValueError('Unexpected symlink in audited app')
        if item.is_file():
            name = root + normalize(item.relative_to(app).as_posix())
            if name in expected:
                raise ValueError('Duplicate app path')
            expected[name] = item

    with (app / 'Info.plist').open('rb') as stream:
        info = plistlib.load(stream)
    if (info.get('CFBundleIdentifier') != 'com.orcaslicer.ios' or
            info.get('CFBundleExecutable') != 'OrcaSlicer' or info.get('DTPlatformName') != sdk):
        raise ValueError('Incorrect bundle, executable or platform')
    if root + 'OrcaSlicer' not in expected:
        raise ValueError('Missing app executable')

    seen = set()
    with zipfile.ZipFile(package) as archive:
        for entry in archive.infolist():
            name = normalize(entry.filename)
            mode = entry.external_attr >> 16
            if ('\\' in name or set(name.rstrip('/').split('/')).intersection({'', '.', '..'})
                    or stat.S_ISLNK(mode)):
                raise ValueError('Unsafe package path')
            if entry.is_dir() or name.startswith('__MACOSX/'):
                continue
            if name not in expected or name in seen:
                raise ValueError(f'Unexpected or duplicate file {name}')
            seen.add(name)
            if name == root + 'OrcaSlicer' and not mode & stat.S_IXUSR:
                raise ValueError('Lost executable mode during packaging')
            source = expected[name]
            with archive.open(entry) as stream:
                if entry.file_size != source.stat().st_size or digest(stream) != file_digest(source):
                    raise ValueError(f'Content mismatch for {name}')
    if seen != set(expected):
        raise ValueError(f'Missing package file {min(set(expected) - seen)}')
    return dict(package=package.name, bytes=package.stat().st_size, sha256=file_digest(package),
                files=len(seen), sdk=sdk, version=info.get('CFBundleShortVersionString'),
                executable_sha256=file_digest(app / 'OrcaSlicer'))


def source_identity(head, commit, requested):
    # A depth-one pull request checkout still contains the parent identifiers
    # in its raw commit. Record both SHAs until the two trees are compared.
    headers = commit.split('\n\n', 1)[0].splitlines()
    tree = next(line[5:] for line in headers if line.startswith('tree '))
    parents = [line[7:] for line in headers if line.startswith('parent ')]
    if not re.fullmatch('[0-9a-f]{40}', requested) or (head != requested and parents[1:] != [requested]):
        raise ValueError('The workflow source does not match this checkout')
    return dict(source=requested, checkout=head, tree=tree)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('package', type=Path)
    parser.add_argument('app', type=Path)
    parser.add_argument('sdk', choices=['iphoneos', 'iphonesimulator'])
    args = parser.parse_args()
    head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
    commit = subprocess.check_output(['git', 'cat-file', 'commit', head], text=True)
    result = source_identity(head, commit, os.environ.get('ORCA_SOURCE_SHA') or head)
    result.update(inspect_package(args.package, args.app, args.sdk))
    result.update(run=os.environ.get('GITHUB_RUN_ID'), attempt=os.environ.get('GITHUB_RUN_ATTEMPT'))
    output = args.package.with_name(args.package.name + '.json')
    output.write_text(json.dumps(result, sort_keys=True, indent=2) + '\n')
    print(f'Verified {result["files"]} packaged files against the audited app for {head}')
    print(result['sha256'], result['package'])


if __name__ == '__main__':
    main()
