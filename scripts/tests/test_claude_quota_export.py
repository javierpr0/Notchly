import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "export-claude-quota.py"


class ClaudeQuotaExportTests(unittest.TestCase):
    def test_only_documented_quota_aggregates_are_retained(self):
        with tempfile.TemporaryDirectory() as home:
            source = {"session_id": "private", "transcript_path": "/private/path", "credentials": "secret",
                      "rate_limits": {"five_hour": {"used_percentage": 23, "resets_at": 2000, "secret": "ignored"}}}
            result = subprocess.run([sys.executable, str(SCRIPT)], input=json.dumps(source), text=True,
                                    capture_output=True, env={**os.environ, "HOME": home})
            self.assertEqual(result.returncode, 0)
            file = pathlib.Path(home) / ".notchly/claude-quota.json"
            data = json.loads(file.read_text())
            self.assertEqual(set(data), {"observedAt", "rate_limits"})
            self.assertEqual(data["rate_limits"]["five_hour"], {"used_percentage": 23, "resets_at": 2000})
            self.assertEqual(file.stat().st_mode & 0o777, 0o600)
            self.assertNotIn("private", result.stdout)

    def test_missing_windows_and_symlinked_directory_do_not_write(self):
        with tempfile.TemporaryDirectory() as home:
            result = subprocess.run([sys.executable, str(SCRIPT)], input="{}", text=True,
                                    capture_output=True, env={**os.environ, "HOME": home})
            self.assertEqual(result.returncode, 0)
            self.assertFalse((pathlib.Path(home) / ".notchly").exists())
            outside = pathlib.Path(home) / "outside"
            outside.mkdir(mode=0o700)
            (pathlib.Path(home) / ".notchly").symlink_to(outside)
            result = subprocess.run([sys.executable, str(SCRIPT)],
                                    input='{"rate_limits":{"five_hour":{"used_percentage":2}}}', text=True,
                                    capture_output=True, env={**os.environ, "HOME": home})
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(list(outside.iterdir()), [])
