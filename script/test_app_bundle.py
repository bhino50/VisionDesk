"""Reproduce the AVP duplicate-identifier install failure without touching a device."""
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT_DIR = str(Path(__file__).resolve().parent)
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from verify_app_bundle import verify_app_bundle


class AppBundleTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.app = Path(self.temp.name) / 'VisionDesk.app'
        self.write(self.app, 'com.example.VisionDesk')

    @staticmethod
    def write(bundle, identifier, version='0.6.8', build='28'):
        bundle.mkdir(parents=True)
        payload = {'CFBundleIdentifier': identifier}
        if version is not None:
            payload['CFBundleShortVersionString'] = version
        if build is not None:
            payload['CFBundleVersion'] = build
        (bundle / 'Info.plist').write_bytes(plistlib.dumps(payload))

    def test_frameworks_with_distinct_target_ids_are_accepted(self):
        self.write(self.app / 'Frameworks/DeskCore.framework', 'com.example.VisionDesk.DeskCore')
        self.write(self.app / 'Frameworks/DeskTransport.framework', 'com.example.VisionDesk.DeskTransport')
        self.assertEqual(len(verify_app_bundle(self.app)), 3)

    def test_global_identifier_override_reproduces_installer_refusal(self):
        for name in ['DeskCore', 'DeskTransport']:
            self.write(self.app / f'Frameworks/{name}.framework', 'com.example.VisionDesk')
        with self.assertRaisesRegex(ValueError, 'Duplicate bundle identifier'):
            verify_app_bundle(self.app)

    def test_duplicate_between_frameworks_is_rejected(self):
        for name in ['DeskCore', 'DeskTransport']:
            self.write(self.app / f'Frameworks/{name}.framework', 'com.example.Shared')
        with self.assertRaisesRegex(ValueError, 'Duplicate bundle identifier'):
            verify_app_bundle(self.app)

    def test_missing_framework_metadata_is_rejected(self):
        (self.app / 'Frameworks/DeskCore.framework').mkdir(parents=True)
        with self.assertRaises(OSError):
            verify_app_bundle(self.app)

    def test_malformed_metadata_root_is_rejected(self):
        (self.app / 'Info.plist').write_bytes(plistlib.dumps(['invalid']))
        with self.assertRaisesRegex(ValueError, 'metadata is not a dictionary'):
            verify_app_bundle(self.app)

    def test_duplicate_extension_id_is_rejected(self):
        self.write(self.app / 'PlugIns/Helper.appex', 'com.example.VisionDesk')
        with self.assertRaisesRegex(ValueError, 'Duplicate bundle identifier'):
            verify_app_bundle(self.app)

    def test_malformed_xml_metadata_is_rejected_cleanly(self):
        (self.app / 'Info.plist').write_bytes(b'<?xml version="1.0"?><plist version="1.0"><dict><key>a')
        with self.assertRaisesRegex(ValueError, 'metadata is unreadable'):
            verify_app_bundle(self.app)
        result = subprocess.run(
            [sys.executable, str(Path(__file__).resolve().parent / 'verify_app_bundle.py'), str(self.app)],
            capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn('App bundle verification failed:', result.stderr)
        self.assertNotIn('Traceback', result.stderr)

    def test_invalid_or_missing_version_metadata_is_rejected(self):
        for version, build, pattern in [
            ('0.6', '28', 'three numeric components'),
            ('01.0.0', '28', 'three numeric components'),
            (None, '28', 'three numeric components'),
            ('0.6.8', '0', 'positive integer'),
            ('0.6.8', 'abc', 'positive integer'),
            ('0.6.8', None, 'positive integer'),
        ]:
            with self.subTest(version=version, build=build):
                bad = Path(self.temp.name) / f'Bad-{version}-{build}.app'
                self.write(bad, 'com.example.VisionDesk', version=version, build=build)
                with self.assertRaisesRegex(ValueError, pattern):
                    verify_app_bundle(bad)

    def test_invalid_framework_version_is_rejected(self):
        self.write(self.app / 'Frameworks/DeskCore.framework', 'com.example.VisionDesk.DeskCore', build='0')
        with self.assertRaisesRegex(ValueError, r'DeskCore\.framework:.*positive integer'):
            verify_app_bundle(self.app)


if __name__ == '__main__':
    unittest.main()
