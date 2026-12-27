"""Validate both package layouts and the source identity without requiring Xcode."""
import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest
import zipfile

spec = importlib.util.spec_from_file_location('package_check', Path(__file__).parents[1] / 'check_ios_package.py')
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class IOSPackageTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.app = self.root / 'OrcaSlicer.app'
        self.app.mkdir()
        self.executable = self.app / 'OrcaSlicer'
        self.executable.write_bytes(b'sample app')
        self.executable.chmod(0o755)
        (self.app / 'résumé').write_bytes(b'profile')
        self.file = self.root / 'package.zip'

    def package(self, sdk='iphoneos', exclude=None, extra=None):
        (self.app / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier='com.orcaslicer.ios',
            CFBundleExecutable='OrcaSlicer', DTPlatformName=sdk)))
        root = ('Payload/' if sdk == 'iphoneos' else '') + 'OrcaSlicer.app/'
        with zipfile.ZipFile(self.file, 'w') as archive:
            for path in self.app.iterdir():
                if path.name != exclude:
                    archive.write(path, root + path.name)
            if extra:
                archive.writestr(extra, b'tampered')

    def test_device_and_simulator_have_distinct_distributions(self):
        for sdk in ['iphoneos', 'iphonesimulator']:
            self.package(sdk)
            receipt = check.inspect_package(self.file, self.app, sdk)
            self.assertEqual(receipt['files'], 3)
            self.assertEqual(receipt['sha256'], check.file_digest(self.file))
            self.assertEqual(receipt['executable_sha256'], check.file_digest(self.executable))
            other = 'iphoneos' if sdk == 'iphonesimulator' else 'iphonesimulator'
            with self.assertRaisesRegex(ValueError, 'platform'):
                check.inspect_package(self.file, self.app, other)

    def test_missing_extra_modified_or_nonexecutable_payload_is_rejected(self):
        for exclude, extra in [('résumé', None), (None, 'Payload/Other.app/Other'), (None, '../unsafe')]:
            self.package(exclude=exclude, extra=extra)
            with self.assertRaises(ValueError):
                check.inspect_package(self.file, self.app, 'iphoneos')
        self.package()
        self.executable.write_bytes(b'swappedapp')
        with self.assertRaisesRegex(ValueError, 'Content mismatch'):
            check.inspect_package(self.file, self.app, 'iphoneos')
        self.executable.chmod(0o644)
        self.package()
        with self.assertRaisesRegex(ValueError, 'executable mode'):
            check.inspect_package(self.file, self.app, 'iphoneos')

    def test_merge_source_is_second_parent_not_base_or_commit_message(self):
        head, tree, base, branch, other = (c * 40 for c in 'abcde')
        commit = f'tree {tree}\nparent {base}\nparent {branch}\n\nparent {other}'
        self.assertEqual(check.source_identity(head, commit, branch),
                         dict(source=branch, checkout=head, tree=tree))
        self.assertEqual(check.source_identity(head, commit, head)['source'], head)
        for source in [base, other, branch[:12]]:
            with self.assertRaises(ValueError):
                check.source_identity(head, commit, source)
