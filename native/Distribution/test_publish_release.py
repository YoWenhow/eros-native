import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from publish_release import preview_release, verify_assets, wait_for_release
from update_source import asset_url, digest


class PublishReleaseTests(unittest.TestCase):
    def test_draft_uses_asset_digest_and_previews_the_formal_url(self):
        with tempfile.TemporaryDirectory() as directory:
            ipa = Path(directory) / "Ehako-1.20-Build421-unsigned.ipa"
            ipa.write_bytes(b"synthetic ipa")
            draft_url = asset_url("421", ipa.name).replace("/build421/", "/untagged-example/")
            asset = {"name": ipa.name, "size": ipa.stat().st_size, "digest": "sha256:" + digest(ipa),
                     "browser_download_url": draft_url}
            draft_url_page = "https://github.com/YoWenhow/Ehako/releases/tag/untagged-example"
            draft = {"draft": True, "html_url": draft_url_page, "assets": [asset]}
            self.assertEqual(verify_assets(draft, [ipa], "421"), [])
            preview = preview_release(draft, "421")
            self.assertFalse(preview["draft"])
            self.assertEqual(preview["html_url"], "https://github.com/YoWenhow/Ehako/releases/tag/build421")
            self.assertEqual(draft["html_url"], draft_url_page)
            self.assertEqual(preview["assets"][0]["browser_download_url"], asset_url("421", ipa.name))
            self.assertEqual(draft["assets"][0]["browser_download_url"], draft_url)
            self.assertEqual(verify_assets(preview, [ipa], "421"), [])
            with self.assertRaisesRegex(ValueError, "Unexpected asset URL"):
                verify_assets({"draft": False, "assets": [asset]}, [ipa], "421")

    def test_release_readback_waits_until_published(self):
        public = {"draft": False}
        read = Mock(side_effect=[None, {"draft": True}, public])
        with patch("publish_release.time.sleep") as delay:
            result = wait_for_release(read, lambda item: not item["draft"], "never published")
        self.assertEqual(result, public)
        self.assertEqual(read.call_count, 3)
        self.assertEqual(delay.call_count, 2)
