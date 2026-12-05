"""Exercise fail-closed verification and the workflow publication dependency."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def workflow(name):
    result = subprocess.run([
        'ruby', '-ryaml', '-rjson', '-e',
        'puts JSON.generate(YAML.load_file(ARGV.fetch(0)))',
        str(ROOT / '.github/workflows' / name),
    ], check=True, capture_output=True, text=True)
    return json.loads(result.stdout)


class VerificationTests(unittest.TestCase):
    def run_pipeline(self, fail_at):
        with tempfile.TemporaryDirectory(prefix='notchly-ci-test-') as temporary:
            folder = Path(temporary)
            log = folder / 'calls'
            stub = '''#!/bin/bash
set -eu
printf '%s %s\\n' "$(basename "$0")" "$*" >> "$VERIFY_LOG"
count=$(wc -l < "$VERIFY_LOG")
if [ "$count" -eq "$FAIL_AT" ]; then exit 37; fi
'''
            for command in ['xcodebuild', 'python3']:
                executable = folder / command
                executable.write_text(stub)
                executable.chmod(0o700)
            result = subprocess.run([
                'bash', str(ROOT / 'scripts/verify.sh'), str(folder / 'derived data'),
            ], cwd=folder, env={**os.environ, 'PATH': f'{folder}:{os.environ["PATH"]}',
                               'VERIFY_LOG': str(log), 'FAIL_AT': str(fail_at)},
                capture_output=True, text=True, timeout=10)
            return result, log.read_text().splitlines()

    def test_each_failure_stops_later_tests_builds_and_fixture(self):
        for failure in range(1, 7):
            with self.subTest(failure=failure):
                result, calls = self.run_pipeline(failure)
                self.assertEqual(result.returncode, 37, result.stderr)
                self.assertEqual(len(calls), failure)

    def test_success_runs_all_required_checks_in_order_with_locked_packages(self):
        result, calls = self.run_pipeline(0)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 6)
        self.assertTrue(calls[0].startswith('xcodebuild test '))
        self.assertIn('-scheme NotchlyTests', calls[0])
        self.assertIn('python3 -m unittest discover -s scripts/tests -v', calls[1])
        self.assertIn('-configuration Debug', calls[2])
        self.assertIn('terminal_security_checks_2026_10_14.py --products ', calls[3])
        self.assertIn('/Build/Products/Debug', calls[3])
        self.assertIn('file_access_checks_2026_10_14.py', calls[4])
        self.assertIn('-configuration Release', calls[5])
        for call in [calls[0], calls[2], calls[5]]:
            self.assertIn('-onlyUsePackageVersionsFromResolvedFile', call)
            self.assertIn('-disableAutomaticPackageResolution', call)

    def test_release_requires_same_verification_as_pr_and_main(self):
        checks = workflow('tests.yml')
        release = workflow('release.yml')
        triggers = checks.get('on', checks.get('true'))
        self.assertIn('pull_request', triggers)
        self.assertIn('main', triggers['push']['branches'])
        self.assertIn('workflow_call', triggers)
        self.assertEqual(release['jobs']['verification']['uses'], './.github/workflows/tests.yml')
        self.assertEqual(release['jobs']['build']['needs'], 'verification')
        self.assertNotIn('if', release['jobs']['build'])
        self.assertEqual(checks['permissions'], {'contents': 'read'})
        self.assertEqual(release['permissions'], {'contents': 'read'})
        for job in checks['jobs'].values():
            self.assertNotIn('continue-on-error', job)
            for step in job['steps']:
                self.assertNotIn('continue-on-error', step)
        commands = '\n'.join(step.get('run', '') for step in checks['jobs']['verify']['steps'])
        self.assertIn('bash scripts/verify.sh', commands)

    def test_release_version_rejects_malformed_tags_without_shell_evaluation(self):
        step = next(step for step in workflow('release.yml')['jobs']['build']['steps']
                    if step.get('id') == 'version')
        with tempfile.TemporaryDirectory(prefix='notchly-tag-test-') as temporary:
            folder = Path(temporary)
            output = folder / 'github output'
            marker = folder / 'must-not-execute'
            tags = ['v1.2.3', 'v1.2', 'v1.2.3-beta', 'v1.2.3\nextra',
                    f'v1.2.$(touch {marker})', f'v1.2.`touch {marker}`']
            for tag in tags:
                with self.subTest(tag=tag):
                    output.unlink(missing_ok=True)
                    result = subprocess.run(['bash', '-e', '-o', 'pipefail', '-c', step['run']],
                                            env={**os.environ, 'GITHUB_REF_NAME': tag,
                                                 'GITHUB_OUTPUT': str(output)},
                                            capture_output=True, text=True, timeout=5)
                    if tag == 'v1.2.3':
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(output.read_text(), 'version=1.2.3\ntag=v1.2.3\n')
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertFalse(output.exists())
                    self.assertFalse(marker.exists())

    def test_release_requires_real_developer_id_and_notarizes_before_publication(self):
        steps = workflow('release.yml')['jobs']['build']['steps']
        import_index = next(i for i, step in enumerate(steps) if step.get('name') == 'Import Apple distribution credentials')
        build_index = next(i for i, step in enumerate(steps) if step.get('name') == 'Build Release')
        pack_index = next(i for i, step in enumerate(steps) if 'scripts/package-dmg.sh' in step.get('run', ''))
        publish_index = next(i for i, step in enumerate(steps) if 'gh release create' in step.get('run', ''))
        self.assertLess(import_index, build_index)
        self.assertLess(build_index, pack_index)
        self.assertLess(pack_index, publish_index)
        self.assertIn('CODE_SIGNING_REQUIRED=YES', steps[build_index]['run'])
        self.assertIn('DEVELOPMENT_TEAM=9Y4W6PM474', steps[build_index]['run'])
        self.assertNotIn('CODE_SIGN_IDENTITY="-"', steps[build_index]['run'])
        self.assertIn('APPLE_DEVELOPER_ID_P12', steps[import_index]['env'])
        self.assertIn('APPLE_API_KEY_P8', steps[import_index]['env'])
        self.assertNotIn('continue-on-error', steps[pack_index])

    def test_release_appcast_artifact_precedes_publication_without_git_writes(self):
        steps = workflow('release.yml')['jobs']['build']['steps']
        artifacts = [(i, step) for i, step in enumerate(steps)
                     if step.get('uses', '').startswith('actions/upload-artifact@')]
        self.assertEqual(len(artifacts), 1)
        artifact_index, artifact = artifacts[0]
        self.assertEqual(artifact['with']['path'], 'appcast.xml')
        self.assertEqual(artifact['with']['if-no-files-found'], 'error')
        publication = next(i for i, step in enumerate(steps) if 'gh release create' in step.get('run', ''))
        self.assertLess(artifact_index, publication)
        for step in steps:
            self.assertNotIn('continue-on-error', step)
            if step.get('name') == 'Remove temporary signing credentials':
                self.assertEqual(step.get('if'), 'always()')
            else:
                self.assertNotIn('if', step)
            command = step.get('run', '')
            for mutation in ['git add', 'git commit', 'git push', 'git config', '|| true']:
                self.assertNotIn(mutation, command)
            if step.get('uses', '').startswith('actions/checkout@'):
                self.assertFalse(step['with']['persist-credentials'])
