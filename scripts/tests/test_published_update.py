import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("published_update", ROOT / "scripts/published-update.py")
update = importlib.util.module_from_spec(spec)
spec.loader.exec_module(update)


class PublishedUpdateTests(unittest.TestCase):
    def setUp(self):
        self.data = b"synthetic dmg data"
        self.sha = hashlib.sha256(self.data).hexdigest()
        self.repo = "owner/repo"
        self.version = "0.35.0"
        self.release = {
            "tag_name": "v0.35.0", "draft": False, "prerelease": False,
            "published_at": "2026-12-06T00:28:25Z",
            "assets": [{"name": "Notchly.dmg", "state": "uploaded",
                        "size": len(self.data), "digest": "sha256:" + self.sha,
                        "browser_download_url": "https://github.com/owner/repo/releases/download/v0.35.0/Notchly.dmg"}],
        }

    def validate(self, release=None, sha=None, version=None):
        return update.validate_release(release if release is not None else self.release,
                                       self.repo, version or self.version, sha or self.sha)

    def test_exact_published_artifact(self):
        metadata = self.validate()
        self.assertEqual(metadata["size"], len(self.data))
        self.assertEqual(metadata["pub_date"], "Sun, 06 Dec 2026 00:28:25 +0000")
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / "Notchly.dmg"
            file.write_bytes(self.data)
            update.validate_file(file, metadata, self.sha)
            file.write_bytes(b"x" * len(self.data))
            with self.assertRaises(ValueError):
                update.validate_file(file, metadata, self.sha)
            file.write_bytes(self.data + b"x")
            with self.assertRaises(ValueError):
                update.validate_file(file, metadata, self.sha)

    def test_rejects_unpublished_mismatched_or_unbounded_assets(self):
        for field, value in [("draft", True), ("prerelease", True), ("tag_name", "v0.34.0")]:
            with self.subTest(field=field):
                release = {**self.release, field: value}
                with self.assertRaises(ValueError):
                    self.validate(release)
        for field, value in [("state", "new"), ("digest", "sha256:" + "0" * 64),
                             ("size", update.MAX_DMG_BYTES + 1), ("size", -1),
                             ("browser_download_url", "https://example.invalid/file")]:
            with self.subTest(field=field):
                release = copy.deepcopy(self.release)
                release["assets"][0][field] = value
                with self.assertRaises(ValueError):
                    self.validate(release)
        release = copy.deepcopy(self.release)
        release["assets"] *= 2
        with self.assertRaises(ValueError):
            self.validate(release)
        for version in ["0.35.0\n", "../0.35.0", "0.35.0;echo hello"]:
            with self.assertRaises(ValueError):
                self.validate(version=version)
        with self.assertRaises(ValueError):
            self.validate(sha="0" * 63)

    def test_workflow_signs_only_after_exact_dmg_and_identity_checks(self):
        path = ROOT / ".github/workflows/sign-published-update.yml"
        result = subprocess.run(["ruby", "-ryaml", "-rjson", "-e",
                                 "puts JSON.generate(YAML.load_file(ARGV.fetch(0)))", str(path)],
                                check=True, capture_output=True, text=True)
        workflow = json.loads(result.stdout)
        self.assertEqual(workflow["permissions"], {"contents": "read"})
        job = workflow["jobs"]["appcast"]
        self.assertEqual(job["if"], "github.ref == 'refs/heads/main'")
        steps = job["steps"]
        download = next(i for i,s in enumerate(steps) if s.get("name") == "Download and verify the published DMG")
        sign = next(i for i,s in enumerate(steps) if s.get("name") == "Sign the verified update and generate appcast")
        upload = next(i for i,s in enumerate(steps) if s.get("uses","").startswith("actions/upload-artifact@"))
        self.assertLess(download, sign)
        self.assertLess(sign, upload)
        self.assertIn("releases/latest", steps[download]["run"])
        self.assertIn("codesign --verify --deep --strict", steps[download]["run"])
        self.assertIn("xcrun stapler validate", steps[download]["run"])
        self.assertIn("SUPublicEDKey", steps[download]["run"])
        self.assertNotIn("SPARKLE_PRIVATE_KEY", steps[download].get("env",{}))
        self.assertIn("verify-sparkle-signature.swift", steps[sign]["run"])
        self.assertLess(steps[sign]["run"].index("verify-sparkle-signature.swift"),
                        steps[sign]["run"].index("update-appcast.py"))
        self.assertEqual(steps[upload]["with"]["path"], "appcast.xml")
        for step in steps:
            self.assertNotIn("continue-on-error", step)
            for mutation in ["git add", "git commit", "git push", "gh release create"]:
                self.assertNotIn(mutation, step.get("run",""))

    def test_signature_requires_embedded_public_key_and_exact_bytes(self):
        verifier = ROOT / "scripts/verify-sparkle-signature.swift"
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            file = root / "fixture.dmg"
            file.write_bytes(self.data)
            source = root / "fixture.swift"
            source.write_text('''import Foundation
import CryptoKit
let key = Curve25519.Signing.PrivateKey()
let other = Curve25519.Signing.PrivateKey()
let bytes = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
print(key.publicKey.rawRepresentation.base64EncodedString())
print(other.publicKey.rawRepresentation.base64EncodedString())
print(try key.signature(for: bytes).base64EncodedString())
''')
            fixture = subprocess.check_output(["swift", str(source), str(file)], text=True, timeout=30)
            public, other, signature = fixture.strip().splitlines()
            executable = root / "verify"
            subprocess.run(["swiftc", str(verifier), "-o", str(executable)], check=True, capture_output=True, timeout=30)
            def check(key, signed):
                return subprocess.run([str(executable), str(file), key, signed],
                                      capture_output=True, text=True, timeout=5).returncode
            self.assertEqual(check(public, signature), 0)
            self.assertNotEqual(check(other, signature), 0)
            self.assertNotEqual(check(public, "invalid"), 0)
            file.write_bytes(self.data + b"!")
            self.assertNotEqual(check(public, signature), 0)
