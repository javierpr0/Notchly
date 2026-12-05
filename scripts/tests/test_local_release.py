"""Exercise local release entry points without invoking Git or real build/sign tools."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from test_verification import workflow

ROOT = Path(__file__).resolve().parents[2]

STUB = r'''
import json
import os
from pathlib import Path
import plistlib
import shutil
import sys

name = Path(sys.argv[0]).name
args = sys.argv[1:]
log = Path(os.environ['RELEASE_TEST_LOG'])
with log.open('a') as output:
    output.write(json.dumps([name, args]) + '\n')
count = len(log.read_text().splitlines())
if name in ['git', 'gh']:
    sys.exit(93)
if count == int(os.environ.get('RELEASE_TEST_FAIL_AT', '0')):
    sys.exit(37)
if name == 'xcodebuild' and '-configuration' in args and args[args.index('-configuration') + 1] == 'Release':
    folder = Path(args[args.index('-derivedDataPath') + 1]) / 'Build/Products/Release/Notchly.app/Contents'
    folder.mkdir(parents=True, exist_ok=True)
    version = next((arg.split('=', 1)[1] for arg in args if arg.startswith('MARKETING_VERSION=')), '0.0.0')
    if os.environ.get('RELEASE_TEST_BAD_VERSION') == '1':
        version = '0.0.0'
    (folder / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString': version, 'CFBundleVersion': version}))
    if os.environ.get('RELEASE_TEST_MISSING_PLIST') == '1':
        (folder / 'Info.plist').unlink()
    if os.environ.get('RELEASE_TEST_WITH_NESTED') == '1':
        framework = folder / 'Frameworks/Sparkle.framework/Versions/B'
        helper = framework / 'Updater.app/Contents/MacOS/Updater'
        helper.parent.mkdir(parents=True, exist_ok=True)
        helper.write_bytes(b'fixture Mach-O')
        helper.chmod(0o700)
elif name == 'codesign' and '--display' in args:
    identity = 'Developer ID Application: Ticketero LLC (9Y4W6PM474)'
    if os.environ.get('RELEASE_TEST_WRONG_IDENTITY') == '1':
        identity = 'Developer ID Application: Other (AAAAAAAAAA)'
    print(f'Authority={identity}')
    print('TeamIdentifier=9Y4W6PM474')
    if os.environ.get('RELEASE_TEST_NO_RUNTIME') != '1':
        print('CodeDirectory flags=0x10000(runtime)')
    if os.environ.get('RELEASE_TEST_NO_TIMESTAMP') != '1':
        print('Timestamp=fixture')
elif name == 'ditto':
    if args[0] == '-c':
        Path(args[-1]).write_bytes(b'fixture zip')
    else:
        shutil.copytree(args[0], args[1], symlinks=True)
elif name == 'xcrun' and args[:2] == ['notarytool', 'submit']:
    print(json.dumps({'status': 'Invalid' if os.environ.get('RELEASE_TEST_NOTARY_REJECT') == '1' else 'Accepted', 'id': 'fixture'}))
elif name == 'python3' and args[0] == '-c':
    os.execv(sys.executable, [sys.executable, *args])
elif name == 'file':
    print('Mach-O executable')
elif name == 'hdiutil' and args[0] == 'create':
    Path(args[-1]).write_bytes(b'new verified image')
elif name == 'hdiutil' and args[0] == 'attach':
    mount = Path(args[args.index('-mountpoint') + 1])
    shutil.copytree(Path(args[1]).parent / 'content/Notchly.app', mount / 'Notchly.app', symlinks=True)
elif name == 'hdiutil' and args[0] == 'detach':
    mount = Path(args[1]) / 'Notchly.app'
    if mount.exists():
        shutil.rmtree(mount)
'''


class LocalReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='notchly release ')
        self.addCleanup(self.temporary.cleanup)
        self.folder = Path(self.temporary.name)
        self.project = self.folder / 'project with spaces'
        (self.project / 'scripts').mkdir(parents=True)
        for name in ['release.sh', 'build-dmg.sh', 'package-dmg.sh', 'verify.sh', 'distribution-env.sh']:
            shutil.copy2(ROOT / 'scripts' / name, self.project / 'scripts' / name)
        self.changelog = self.project / 'CHANGELOG.md'
        self.changelog.write_text('## [Unreleased]\n\n## [1.2.3] - 2026-10-14\n\n[1.2.3]: https://example.invalid/compare\n')
        self.bin = self.folder / 'bin'
        self.bin.mkdir()
        for command in ['git', 'gh', 'xcodebuild', 'codesign', 'ditto', 'hdiutil', 'python3', 'xcrun', 'spctl', 'file']:
            executable = self.bin / command
            executable.write_text(f'#!{sys.executable}\n' + STUB)
            executable.chmod(0o700)
        self.build = self.folder / 'derived data'
        self.build.mkdir()
        self.artifact = self.build / 'Notchly.dmg'
        self.artifact.write_bytes(b'previous artifact')
        self.log = self.folder / 'calls.jsonl'
        mounts = self.folder / 'mounts'
        mounts.mkdir()
        key = self.folder / 'fixture.p8'
        key.write_text('fixture key')
        self.environment = {**os.environ, 'PATH': f'{self.bin}:{os.environ["PATH"]}',
                            'RELEASE_TEST_LOG': str(self.log), 'NOTCHLY_SIGNING_ENV': '/dev/null', 'TMPDIR': str(mounts),
                            'APPLE_SIGNING_IDENTITY': 'Developer ID Application: Ticketero LLC (9Y4W6PM474)',
                            'APPLE_API_KEY': 'FIXTUREKEY', 'APPLE_API_ISSUER': 'fixture-issuer',
                            'APPLE_API_KEY_PATH': str(key)}

    def run_script(self, script='build-dmg.sh', arguments=None, fail_at=0, extra_env=None):
        self.log.unlink(missing_ok=True)
        result = subprocess.run(['bash', str(self.project / 'scripts' / script),
                                 *(arguments if arguments is not None else ['1.2.3', str(self.build)])],
                                cwd=self.folder, env={**self.environment, 'RELEASE_TEST_FAIL_AT': str(fail_at),
                                                      **(extra_env or {})},
                                capture_output=True, text=True, timeout=30)
        calls = [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []
        self.assertFalse(any(name in ['git', 'gh'] for name, _ in calls), calls)
        return result, calls

    def test_release_prepares_verified_dmg_without_git_or_publication(self):
        result, calls = self.run_script('release.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.artifact.read_bytes(), b'new verified image')
        self.assertEqual([name for name, _ in calls[:7]], ['xcodebuild', 'python3', 'xcodebuild', 'python3', 'python3', 'xcodebuild', 'xcodebuild'])
        self.assertIn('test', calls[0][1])
        self.assertIn('NotchlyTests', calls[0][1])
        self.assertIn('unittest', calls[1][1])
        self.assertIn('Debug', calls[2][1])
        self.assertTrue(any('terminal_security_checks' in arg for arg in calls[3][1]))
        self.assertTrue(any('file_access_checks' in arg for arg in calls[4][1]))
        for _, args in [calls[0], calls[2], calls[5], calls[6]]:
            self.assertIn('-onlyUsePackageVersionsFromResolvedFile', args)
            self.assertIn('-disableAutomaticPackageResolution', args)
        self.assertIn('MARKETING_VERSION=1.2.3', calls[6][1])
        self.assertIn('CURRENT_PROJECT_VERSION=1.2.3', calls[6][1])
        self.assertIn('CODE_SIGNING_REQUIRED=YES', calls[6][1])
        self.assertIn('ENABLE_HARDENED_RUNTIME=YES', calls[6][1])
        self.assertIn('DEVELOPMENT_TEAM=9Y4W6PM474', calls[6][1])
        self.assertIn('CODE_SIGN_IDENTITY=' + self.environment['APPLE_SIGNING_IDENTITY'], calls[6][1])
        sign_calls = [args for name, args in calls[7:] if name == 'codesign' and '--sign' in args]
        self.assertGreaterEqual(len(sign_calls), 2)
        for args in sign_calls:
            self.assertEqual(args[args.index('--sign') + 1], self.environment['APPLE_SIGNING_IDENTITY'])
            self.assertIn('--timestamp', args)
        submits = [args for name, args in calls if name == 'xcrun' and args[:2] == ['notarytool', 'submit']]
        self.assertEqual(len(submits), 2)
        self.assertTrue(submits[0][2].endswith('.zip'))
        self.assertTrue(submits[1][2].endswith('.dmg'))
        self.assertEqual(calls[-1][1][0], 'detach')
        self.assertEqual(list(self.build.glob('.notchly-dmg.*')), [])
        self.assertEqual(list((self.folder / 'mounts').iterdir()), [])

    def test_every_failure_aborts_and_preserves_previous_artifact(self):
        success, expected = self.run_script()
        self.assertEqual(success.returncode, 0, success.stderr)
        for failure in range(1, len(expected) + 1):
            with self.subTest(failure=failure):
                self.artifact.write_bytes(b'previous artifact')
                result, calls = self.run_script(fail_at=failure)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertGreaterEqual(len(calls), failure)
                self.assertEqual([name for name, _ in calls[:failure]], [name for name, _ in expected[:failure]])
                for name, args in calls[failure:]:
                    self.assertEqual((name, args[0]), ('hdiutil', 'detach'))
                self.assertEqual(self.artifact.read_bytes(), b'previous artifact')
                self.assertEqual(list(self.build.glob('.notchly-dmg.*')), [])

    def test_wrong_identity_runtime_timestamp_or_notary_rejection_stops_distribution(self):
        for key in ['RELEASE_TEST_WRONG_IDENTITY', 'RELEASE_TEST_NO_RUNTIME', 'RELEASE_TEST_NO_TIMESTAMP', 'RELEASE_TEST_NOTARY_REJECT']:
            with self.subTest(key=key):
                result, calls = self.run_script(extra_env={key: '1'})
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.artifact.read_bytes(), b'previous artifact')
                self.assertFalse(any(name == 'hdiutil' and args[0] == 'create' for name, args in calls))
                self.assertFalse(any(name == 'xcrun' and args[:2] == ['stapler', 'staple'] for name, args in calls))

    def test_missing_apple_credentials_or_wrong_team_fails_before_build(self):
        for env in [{'APPLE_SIGNING_IDENTITY': 'Other'}, {'APPLE_API_KEY': ''}, {'APPLE_API_KEY_PATH': '/missing-key'}]:
            result, calls = self.run_script(extra_env=env)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(calls, [])
            self.assertEqual(self.artifact.read_bytes(), b'previous artifact')

    def test_nested_code_is_signed_before_parent_and_then_verified(self):
        result, calls = self.run_script(extra_env={'RELEASE_TEST_WITH_NESTED': '1'})
        self.assertEqual(result.returncode, 0, result.stderr)
        signatures = [args[-1] for name, args in calls if name == 'codesign' and '--sign' in args]
        self.assertTrue(signatures[0].endswith('/Updater.app/Contents/MacOS/Updater'))
        self.assertTrue(signatures[1].endswith('/Updater.app'))
        self.assertTrue(signatures[2].endswith('/Sparkle.framework'))
        self.assertTrue(signatures[3].endswith('/Notchly.app'))
        self.assertTrue(signatures[-1].endswith('/Notchly.dmg'))

    def test_release_propagates_verification_failure(self):
        result, calls = self.run_script('release.sh', fail_at=1)
        self.assertEqual(result.returncode, 37, result.stderr)
        self.assertEqual(len(calls), 1)
        self.assertEqual(self.artifact.read_bytes(), b'previous artifact')

    def test_versions_options_and_shell_syntax_are_rejected_before_work(self):
        marker = self.folder / 'must not execute'
        versions = ['', '1.2', 'v1.2.3-beta', '1.2.3\nextra', '--force',
                    f'1.2.$(touch "{marker}")', f'1.2.`touch "{marker}"']
        for script in ['release.sh', 'build-dmg.sh']:
            for arguments in [[], ['1.2.3', '--force'], ['1.2.3', str(self.build), 'extra']]:
                with self.subTest(script=script, arguments=arguments):
                    result, calls = self.run_script(script, arguments)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(calls, [])
            for version in versions:
                with self.subTest(script=script, version=version):
                    result, calls = self.run_script(script, [version, str(self.build)])
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(calls, [])
        self.assertFalse(marker.exists())
        self.assertEqual(self.artifact.read_bytes(), b'previous artifact')

    def test_leading_v_and_default_build_directory(self):
        result, calls = self.run_script('release.sh', ['v1.2.3'])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.project / 'build-release/Notchly.dmg').read_bytes(), b'new verified image')
        self.assertIn('MARKETING_VERSION=1.2.3', calls[6][1])

    def test_changelog_missing_section_or_link_fails_without_build(self):
        for contents in ['', '## [1.2.3]\n', '[1.2.3]: https://example.invalid\n',
                         '## [1x2x3]\n[1x2x3]: https://example.invalid\n']:
            self.changelog.write_text(contents)
            result, calls = self.run_script('release.sh')
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(calls, [])
            self.assertEqual(self.artifact.read_bytes(), b'previous artifact')

    def test_bundle_metadata_mismatch_or_missing_plist_prevents_signing(self):
        for condition in ['RELEASE_TEST_BAD_VERSION', 'RELEASE_TEST_MISSING_PLIST']:
            result, calls = self.run_script(extra_env={condition: '1'})
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(len(calls), 7)
            self.assertEqual(self.artifact.read_bytes(), b'previous artifact')

    def test_package_invalid_app_does_not_resolve_to_another_path(self):
        result, calls = self.run_script('package-dmg.sh', [str(self.folder / 'missing/Notchly.app'), str(self.artifact)])
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, [])
        self.assertEqual(self.artifact.read_bytes(), b'previous artifact')

    def test_ci_executes_the_same_packager_and_propagates_signature_failure(self):
        result, _ = self.run_script('release.sh', ['1.2.3'])
        self.assertEqual(result.returncode, 0, result.stderr)
        step = next(step for step in workflow('release.yml')['jobs']['build']['steps']
                    if 'scripts/package-dmg.sh' in step.get('run', ''))
        target = self.project / 'Notchly.dmg'
        target.write_bytes(b'previous CI artifact')
        for fail_at in [2, 0]:
            self.log.unlink(missing_ok=True)
            result = subprocess.run(['bash', '-e', '-o', 'pipefail', '-c', step['run']], cwd=self.project,
                                    env={**self.environment, 'RELEASE_TEST_FAIL_AT': str(fail_at)},
                                    capture_output=True, text=True, timeout=30)
            calls = [json.loads(line) for line in self.log.read_text().splitlines()]
            self.assertFalse(any(name in ['git', 'gh'] for name, _ in calls))
            if fail_at:
                self.assertEqual(result.returncode, 37, result.stderr)
                self.assertEqual(len(calls), fail_at)
                self.assertEqual(target.read_bytes(), b'previous CI artifact')
            else:
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(any(name == 'xcrun' and args[:2] == ['notarytool', 'submit'] for name, args in calls))
                self.assertEqual(calls[-1][1][0], 'detach')
                self.assertEqual(target.read_bytes(), b'new verified image')
            self.assertEqual(list(self.project.glob('.notchly-dmg.*')), [])

    def test_help_does_not_invoke_tools(self):
        result, calls = self.run_script('release.sh', ['--help'])
        self.assertEqual(result.returncode, 0)
        self.assertEqual(calls, [])
