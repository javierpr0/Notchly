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
elif name == 'ditto':
    shutil.copytree(args[0], args[1], symlinks=True)
elif name == 'hdiutil' and args[0] == 'create':
    Path(args[-1]).write_bytes(b'new verified image')
'''


class LocalReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='notchly release ')
        self.addCleanup(self.temporary.cleanup)
        self.folder = Path(self.temporary.name)
        self.project = self.folder / 'project with spaces'
        (self.project / 'scripts').mkdir(parents=True)
        for name in ['release.sh', 'build-dmg.sh', 'package-dmg.sh', 'verify.sh']:
            shutil.copy2(ROOT / 'scripts' / name, self.project / 'scripts' / name)
        self.changelog = self.project / 'CHANGELOG.md'
        self.changelog.write_text('## [Unreleased]\n\n## [1.2.3] - 2026-10-14\n\n[1.2.3]: https://example.invalid/compare\n')
        self.bin = self.folder / 'bin'
        self.bin.mkdir()
        for command in ['git', 'gh', 'xcodebuild', 'codesign', 'ditto', 'hdiutil', 'python3']:
            executable = self.bin / command
            executable.write_text(f'#!{sys.executable}\n' + STUB)
            executable.chmod(0o700)
        self.build = self.folder / 'derived data'
        self.build.mkdir()
        self.artifact = self.build / 'Notchly.dmg'
        self.artifact.write_bytes(b'previous artifact')
        self.log = self.folder / 'calls.jsonl'
        self.environment = {**os.environ, 'PATH': f'{self.bin}:{os.environ["PATH"]}',
                            'RELEASE_TEST_LOG': str(self.log)}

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
        self.assertEqual([name for name, _ in calls], ['xcodebuild', 'python3', 'xcodebuild', 'python3', 'python3',
                                                     'xcodebuild', 'xcodebuild', 'codesign', 'codesign',
                                                     'ditto', 'codesign', 'hdiutil', 'hdiutil'])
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
        for i in [8, 10]:
            self.assertIn('--verify', calls[i][1])
            self.assertIn('--strict', calls[i][1])
        self.assertEqual(calls[-1][1][0], 'verify')
        self.assertEqual(list(self.build.glob('.notchly-dmg.*')), [])

    def test_every_failure_aborts_and_preserves_previous_artifact(self):
        for failure in range(1, 14):
            with self.subTest(failure=failure):
                result, calls = self.run_script(fail_at=failure)
                self.assertEqual(result.returncode, 37, result.stderr)
                self.assertEqual(len(calls), failure)
                self.assertEqual(self.artifact.read_bytes(), b'previous artifact')
                self.assertEqual(list(self.build.glob('.notchly-dmg.*')), [])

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
                self.assertEqual([name for name, _ in calls], ['codesign', 'codesign', 'ditto', 'codesign', 'hdiutil', 'hdiutil'])
                self.assertEqual(target.read_bytes(), b'new verified image')
            self.assertEqual(list(self.project.glob('.notchly-dmg.*')), [])

    def test_help_does_not_invoke_tools(self):
        result, calls = self.run_script('release.sh', ['--help'])
        self.assertEqual(result.returncode, 0)
        self.assertEqual(calls, [])
