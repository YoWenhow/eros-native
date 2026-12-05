import copy
import hashlib
from html.parser import HTMLParser
import json
from pathlib import Path
import plistlib
import re
import struct
import tempfile
import unittest
from urllib.parse import parse_qs, quote, urlsplit
from zipfile import ZipFile

import update_source as updater

ROOT = Path(__file__).resolve().parents[2]
DISTRIBUTION = Path(__file__).resolve().parent
LAUNCH_PAGE = ROOT / "docs/sideload/index.html"
PAGES_BASE = "https://yowenhow.github.io/eros-native/sideload/"
CLIENTS = {"altstore-classic": "AltStore Classic", "sidestore": "SideStore", "feather": "Feather"}


class Anchors(HTMLParser):
    def __init__(self):
        super().__init__()
        self.links = {}
        self.sections = set()

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        if tag == "section":
            self.sections.add(attributes["id"])
        if tag == "a" and attributes.get("href"):
            href = attributes["href"]
            self.links[urlsplit(href).scheme or href] = href


class UpdateSourceTests(unittest.TestCase):
    def entry(self, version, build):
        return {
            "version": version,
            "buildVersion": str(build),
            "date": "2026-12-02T20:56:53Z",
            "downloadURL": updater.asset_url(build, updater.filename_for(version, build)),
            "size": 31101083,
            "minOSVersion": "27.0",
            "sha256": "0" * 64,
        }

    def test_existing_source_retains_only_latest_release_per_version(self):
        source = updater.read_json(DISTRIBUTION / "source.json")
        app = updater.merge(source, [])["apps"][0]
        versions = app["versions"]
        self.assertEqual(len(versions), len({item["version"] for item in versions}))
        self.assertEqual([item["buildVersion"] for item in versions if item["version"] == "0.30"], ["300"])
        self.assertEqual(app["appPermissions"], source["apps"][0]["appPermissions"])

    def test_migration_mirrors_latest_build_for_older_clients(self):
        source = updater.read_json(DISTRIBUTION / "source.json")
        app = source["apps"][0]
        for key in ("version", "versionDate", "versionDescription", "downloadURL", "size"):
            app.pop(key, None)
        migrated = updater.merge(source, [])
        latest = app["versions"][0]
        migrated_app = migrated["apps"][0]
        self.assertEqual(migrated["sourceURL"], updater.SOURCE_URL)
        self.assertEqual(migrated_app["versions"][0], latest)
        self.assertEqual(migrated_app["version"], latest["version"])
        self.assertEqual(migrated_app["versionDate"], latest["date"])
        self.assertEqual(migrated_app["downloadURL"], latest["downloadURL"])
        self.assertEqual(migrated_app["size"], latest["size"])
        self.assertEqual(migrated_app.get("versionDescription"), latest.get("localizedDescription"))

        mismatches = {
            "version": "0.41",
            "versionDate": "2025-01-01T00:00:00Z",
            "downloadURL": "https://example.invalid/ErosNative.ipa",
            "size": latest["size"] + 1,
            "versionDescription": "Wrong latest notes",
        }
        for key, value in mismatches.items():
            with self.subTest(key=key):
                altered = copy.deepcopy(migrated)
                altered["apps"][0][key] = value
                with self.assertRaisesRegex(ValueError, "Legacy app version fields differ"):
                    updater.validate(altered)

    def test_new_build_replaces_its_version_and_keeps_other_versions(self):
        source = updater.empty_source()
        permissions = source["apps"][0]["appPermissions"]
        oldest = self.entry("0.30", 296)
        old_minor = self.entry("0.40", 304)
        newer = self.entry("0.40", 330)
        new_version = self.entry("0.50", 349)
        updated = updater.merge(source, [(event, permissions) for event in (newer, oldest, new_version, old_minor)])
        app = updated["apps"][0]
        self.assertEqual(app["versions"], [new_version, newer, oldest])
        self.assertEqual(app["downloadURL"], new_version["downloadURL"])
        self.assertNotIn("versionDescription", app)
        self.assertEqual(updater.merge(updated, [(old_minor, permissions)]), updated)
        self.assertEqual(updater.merge(updated, [(new_version, permissions)]), updated)
        changed = newer | {"size": newer["size"] + 1}
        with self.assertRaisesRegex(ValueError, "already-listed Build"):
            updater.merge(updated, [(changed, permissions)])

    def test_rejects_corrupt_json_and_unsafe_asset_urls(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "source.json"
            source.write_text("{")
            with self.assertRaises(json.JSONDecodeError):
                updater.read_json(source)
        source = updater.read_json(DISTRIBUTION / "source.json")
        source["apps"][0]["versions"][0]["downloadURL"] = "https://example.invalid/ErosNative.ipa"
        with self.assertRaisesRegex(ValueError, "asset metadata"):
            updater.validate(source)

    def test_verified_digest_must_match_the_actual_asset_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            ipa = Path(directory) / updater.filename_for("0.30", 300)
            content = b"original"
            ipa.write_bytes(content)
            expected = hashlib.sha256(content).hexdigest()
            asset = {"name": ipa.name, "size": len(content),
                     "browser_download_url": updater.asset_url(300, ipa.name), "digest": "sha256:" + expected}
            self.assertEqual(updater.verify_asset([asset], "300", ipa), expected)
            ipa.write_bytes(b"tampered")
            with self.assertRaisesRegex(ValueError, "Wrong release digest"):
                updater.verify_asset([asset], "300", ipa)

    def test_release_notes_follow_verified_asset_and_legacy_preview(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            icon = root / "AppIcon.png"
            icon.write_bytes(b"fixture icon")
            ipa = root / updater.filename_for("0.40", 330)
            with ZipFile(ipa, "w") as archive:
                archive.writestr(updater.APP_PATH + "AppIcon.png", icon.read_bytes())
                archive.writestr(updater.APP_PATH + "ErosNative", struct.pack("<8I", 0xFEEDFACF, 0, 0, 0, 0, 0, 0, 0))
                archive.writestr(updater.APP_PATH + "Info.plist", plistlib.dumps({
                    "CFBundleIdentifier": updater.APP_IDENTIFIER,
                    "CFBundlePackageType": "APPL",
                    "CFBundleExecutable": "ErosNative",
                    "CFBundleSupportedPlatforms": ["iPhoneOS"],
                    "CFBundleShortVersionString": "0.40",
                    "CFBundleVersion": "330",
                    "MinimumOSVersion": "27.0",
                }))
            sums = root / "SHA256SUMS"
            sums.write_text(f"{updater.digest(ipa)}  {ipa.name}\n")
            release = {
                "tag_name": "build330",
                "html_url": f"{updater.REPOSITORY}/releases/tag/build330",
                "draft": False,
                "prerelease": False,
                "published_at": "2026-12-04T12:00:00Z",
                "assets": [{
                    "name": asset.name,
                    "size": asset.stat().st_size,
                    "browser_download_url": updater.asset_url(330, asset.name),
                    "digest": "sha256:" + updater.digest(asset),
                } for asset in (ipa, sums)],
                "body": "  - 下载界面调整\r\n- 设置样式调整\r\n",
            }
            release_path = root / "release.json"
            updater.write_json(release_path, release)
            verified = updater.release_entry(release_path, ipa, sums, icon)
            notes = "- 下载界面调整\n- 设置样式调整"
            self.assertEqual(verified[0]["localizedDescription"], notes)
            source = updater.merge(updater.empty_source(), [verified])
            self.assertEqual(source["apps"][0]["versionDescription"], notes)

            release["body"] = "修正发布说明"
            updater.write_json(release_path, release)
            updated_entry = updater.release_entry(release_path, ipa, sums, icon)
            updated = updater.merge(source, [updated_entry])
            self.assertEqual(updated["apps"][0]["versionDescription"], "修正发布说明")
            self.assertEqual(updated["apps"][0]["versions"][0], verified[0] | {"localizedDescription": "修正发布说明"})

            release["body"] = "broken\0notes"
            updater.write_json(release_path, release)
            with self.assertRaisesRegex(ValueError, "Invalid public release notes"):
                updater.release_entry(release_path, ipa, sums, icon)

    def test_private_and_development_signed_ipas_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            ipa = Path(directory) / "test.ipa"
            with ZipFile(ipa, "w") as archive:
                archive.writestr(updater.APP_PATH + "Info.plist",
                                 plistlib.dumps({"CFBundleIdentifier": "org.example.private"}))
            with self.assertRaisesRegex(ValueError, "unexpected Bundle ID"):
                updater.read_ipa(ipa, Path("unused"))
            with ZipFile(ipa, "w") as archive:
                archive.writestr(updater.APP_PATH + "embedded.mobileprovision", b"fixture")
            with self.assertRaisesRegex(ValueError, "Signed or provisioned"):
                updater.read_ipa(ipa, Path("unused"))
        header = struct.pack("<8I", 0xFEEDFACF, 0, 0, 0, 1, 16, 0, 0)
        signed = header + struct.pack("<4I", 0x1D, 16, 48, 8)
        self.assertFalse(updater.is_unsigned_executable(signed))

    def test_readme_badges_are_accessible_and_pages_pass_the_same_source(self):
        readme_template = DISTRIBUTION / "public-readme.patch"
        readme_path = readme_template if readme_template.exists() else ROOT / "README.md"
        readme = readme_path.read_text()
        self.assertIn("## 从源码构建", readme)
        self.assertEqual(readme.count(updater.SOURCE_URL), 1)
        for key, label in CLIENTS.items():
            self.assertIn(f'href="{PAGES_BASE}#{key}"', readme)
            self.assertIn(f'alt="{label}" width="144" height="36"', readme)
            png = (DISTRIBUTION / "badges" / (key + ".png")).read_bytes()
            self.assertEqual(png[:8], b"\x89PNG\r\n\x1a\n")
            self.assertEqual(struct.unpack_from(">II", png, 16), (288, 72))
        html = LAUNCH_PAGE.read_text()
        page = Anchors()
        page.feed(html)
        self.assertEqual(page.sections, set(CLIENTS))
        self.assertIn("<code>" + updater.SOURCE_URL + "</code>", html)
        for scheme in ("altstore-classic", "sidestore"):
            route = page.links[scheme]
            self.assertEqual(route, f"{scheme}://source?url={quote(updater.SOURCE_URL, safe='')}")
            self.assertEqual(parse_qs(urlsplit(route).query), {"url": [updater.SOURCE_URL]})
        self.assertEqual(page.links["feather"], "feather://source/" + updater.SOURCE_URL)
        custom_links = re.findall(r'href="((?:altstore-classic|sidestore|feather)://[^"]+)"', html)
        self.assertEqual(len(custom_links), 3)


if __name__ == "__main__":
    unittest.main()
