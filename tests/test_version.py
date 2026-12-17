"""The release version is written in four files; they must agree before a DMG is built."""
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


def find(path, pattern):
    match = re.search(pattern, (ROOT / path).read_text(), re.M)
    if not match:
        raise AssertionError(f'no version found in {path}')
    return match.group(1)


class VersionTests(unittest.TestCase):
    def test_all_version_strings_agree(self):
        versions = {
            'bin/devpurge': find('bin/devpurge', r'^VERSION="([^"]+)"'),
            'scripts/build_mac_app.sh': find('scripts/build_mac_app.sh',
                                             r'<key>CFBundleShortVersionString</key>\s*<string>([^<]+)</string>'),
            'scripts/package_dmg.sh': find('scripts/package_dmg.sh', r'^VERSION="([^"]+)"'),
            'scripts/release_mac.sh': find('scripts/release_mac.sh', r'^VERSION="\$\{VERSION:-([^}]+)\}"'),
        }
        self.assertEqual(len(set(versions.values())), 1, versions)
        self.assertRegex(versions['bin/devpurge'], r'^\d+\.\d+\.\d+$')

    def test_build_number_is_a_positive_integer(self):
        build = find('scripts/build_mac_app.sh', r'<key>CFBundleVersion</key>\s*<string>([^<]+)</string>')
        self.assertRegex(build, r'^[1-9]\d*$')
        self.assertEqual(build, find('scripts/release_mac.sh', r'^BUILD=(\d+)$'))
        self.assertGreater(int(build), 3)

    def test_public_downloads_and_update_route_agree(self):
        html = (ROOT / 'site/index.html').read_text()
        # The last published installer must remain reachable while a new build is staged.
        version = '3.3.2'
        candidate = find('bin/devpurge', r'^VERSION="([^"]+)"')
        self.assertGreaterEqual(tuple(map(int, candidate.split('.'))), tuple(map(int, version.split('.'))))
        notes = (ROOT / f'docs/releases/{version}.md').read_text()
        self.assertIn(f'Version {version} ', html)
        releases = 'https://github.com/404kidwiz/devpurge-releases/releases'
        assets = f'{releases}/download/v{version}'
        self.assertEqual(re.findall(r'(?:href|value)="([^"]+\.dmg)"', html),
                         [f'{assets}/DevPurge-{version}.dmg'] * 4)
        self.assertIn(f'{assets}/SHA256SUMS.txt', html)
        self.assertIn(f'{assets}/DevPurge-{version}.dmg', notes)
        self.assertIn(f'{assets}/SHA256SUMS.txt', notes)
        self.assertIn(f'{releases}/latest', (ROOT / 'site/releases/index.html').read_text())
        self.assertIn(f'{releases}/latest', (ROOT / 'mac/Sources/DevPurge/DevPurgeApp.swift').read_text())
        self.assertIn('Apple Silicon', html)
        self.assertNotIn('python3 -m devpurge', html)
        self.assertNotIn('No network.', html)
        self.assertNotRegex(html, r'href="[^"]+/checkout/')

    def test_bundle_gate_rejects_bad_metadata_and_debug_marker(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp) / 'DevPurge.app'
            contents = app / 'Contents'
            binary = contents / 'MacOS/DevPurge'
            binary.parent.mkdir(parents=True)
            command = [sys.executable, str(ROOT / 'scripts/verify_mac_bundle.py'), str(app), '3.3.2']

            def check():
                return subprocess.run(command, capture_output=True).returncode

            self.assertNotEqual(check(), 0)
            info = {'CFBundleExecutable': 'DevPurge', 'CFBundleVersion': '3', 'CFBundleShortVersionString': '3.3.2'}
            (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
            self.assertNotEqual(check(), 0)
            binary.write_bytes(b'fixture only')
            self.assertEqual(check(), 0)
            command.extend(['--build', '4'])
            self.assertNotEqual(check(), 0)
            info['CFBundleVersion'] = '4'
            (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
            self.assertEqual(check(), 0)
            binary.write_bytes(b'\x00DEVPURGE-DEV-\x00' + b'x' * 131072)
            self.assertNotEqual(check(), 0)
            binary.write_bytes(b'fixture only')
            info['CFBundleShortVersionString'] = '3.3.1'
            (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
            self.assertNotEqual(check(), 0)


if __name__ == '__main__':
    unittest.main()
