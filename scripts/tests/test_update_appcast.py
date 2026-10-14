import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET


SCRIPT = Path(__file__).resolve().parents[1] / "update-appcast.py"
spec = importlib.util.spec_from_file_location("update_appcast", SCRIPT)
update_appcast = importlib.util.module_from_spec(spec)
spec.loader.exec_module(update_appcast)
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"


class AppcastTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.path = Path(self.temporary.name) / "appcast.xml"
        self.path.write_text(
            f'<rss xmlns:sparkle="{SPARKLE}"><channel><title>Fixture</title>'
            + "".join(
                f'<item><title>Version {v}</title><sparkle:version>{v}</sparkle:version></item>'
                for v in ["3.0.0", "2.0.0", "1.0.0"]
            )
            + "</channel></rss>"
        )

    def update(self, version, url="https://example.invalid/fixture.dmg"):
        args = [str(SCRIPT), "--version", version, "--pub-date", "fixture",
                "--url", url, "--length", "1", "--signature-line",
                'sparkle:edSignature="fixture" length="1"',
                "--release-notes-url", "https://example.invalid/notes"]
        with patch.object(update_appcast, "APPCAST_PATH", str(self.path)), patch("sys.argv", args):
            update_appcast.main()

    def versions(self):
        return [element.text for element in ET.parse(self.path).iter(f"{{{SPARKLE}}}version")]

    def test_replacing_each_version_preserves_all_versions_and_order(self):
        for version in ["3.0.0", "2.0.0", "1.0.0"]:
            with self.subTest(version=version):
                self.update(version)
                self.assertEqual(self.versions(), ["3.0.0", "2.0.0", "1.0.0"])

    def test_new_version_and_repeated_update_are_idempotent(self):
        self.update("4.0.0")
        first = self.path.read_bytes()
        self.update("4.0.0")
        self.assertEqual(self.path.read_bytes(), first)
        self.assertEqual(self.versions(), ["4.0.0", "3.0.0", "2.0.0", "1.0.0"])

    def test_attributes_escape_quotes_and_ampersands(self):
        url = 'https://example.invalid/fixture?x="quoted"&y=<value>'
        self.update("4.0.0", url=url)
        enclosure = ET.parse(self.path).find("channel/item/enclosure")
        self.assertEqual(enclosure.attrib["url"], url)

    def test_creates_a_missing_appcast(self):
        self.path.unlink()
        self.update("1.0.0")
        self.assertEqual(self.versions(), ["1.0.0"])

    def test_rejects_dtd_and_entities_without_overwriting_feed(self):
        content = self.path.read_text()
        for declaration in [
            '<!DOCTYPE rss [<!ENTITY fixture "expanded">]>',
            '<!DOCTYPE rss SYSTEM "file:///nonexistent/notchly-fixture">',
        ]:
            with self.subTest(declaration=declaration):
                original = declaration + content
                self.path.write_text(original)
                with self.assertRaises(ValueError):
                    self.update("4.0.0")
                self.assertEqual(self.path.read_text(), original)


if __name__ == "__main__":
    unittest.main()
